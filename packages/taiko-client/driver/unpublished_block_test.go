package driver

import (
	"bytes"
	"context"
	"errors"
	"math"
	"math/big"
	"net/http"
	"os"
	"slices"
	"sync"
	"sync/atomic"
	"time"

	"github.com/ethereum-optimism/optimism/op-node/p2p"
	"github.com/ethereum-optimism/optimism/op-node/rollup"
	"github.com/ethereum-optimism/optimism/op-service/eth"
	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/core/types"
	"github.com/ethereum/go-ethereum/crypto"
	"github.com/golang/snappy"
	pubsub "github.com/libp2p/go-libp2p-pubsub"

	preconfblocks "github.com/taikoxyz/taiko-mono/packages/taiko-client/driver/preconf_blocks"
	"github.com/taikoxyz/taiko-mono/packages/taiko-client/pkg/rpc"
)

// faultySigner runs fault with each message before it signs it. It signs only when fault returns nil.
type faultySigner struct {
	p2p.Signer
	fault atomic.Pointer[func(message []byte) error]

	mutex  sync.Mutex
	signed []common.Hash
}

func (f *faultySigner) set(fault func(message []byte) error) { f.fault.Store(&fault) }

func (f *faultySigner) Sign(
	ctx context.Context,
	domain [32]byte,
	chainID *big.Int,
	message []byte,
) (*[65]byte, error) {
	if err := (*f.fault.Load())(message); err != nil {
		return nil, err
	}
	f.mutex.Lock()
	f.signed = append(f.signed, common.BytesToHash(message))
	f.mutex.Unlock()
	return f.Signer.Sign(ctx, domain, chainID, message)
}

func (f *faultySigner) hasSigned(hash common.Hash) bool {
	f.mutex.Lock()
	defer f.mutex.Unlock()
	return slices.Contains(f.signed, hash)
}

func signerUp([]byte) error   { return nil }
func signerDown([]byte) error { return errors.New("signer unavailable") }

// signerDownForGossip signs block hashes, but not the gossip messages that carry the blocks.
func signerDownForGossip(message []byte) error {
	if isBlockHash(message) {
		return nil
	}
	return signerDown(message)
}

func isBlockHash(message []byte) bool { return len(message) == common.HashLength }

// hangOnce makes the signer keep the first message that matches waiting, and sign all others. It returns a
// channel that is closed once that message arrives, and a function that lets the signer answer it.
func (f *faultySigner) hangOnce(matches func(message []byte) bool) (asked <-chan struct{}, letAnswer func()) {
	arrived, answer := make(chan struct{}), make(chan struct{})
	var hung atomic.Bool
	f.set(func(message []byte) error {
		if matches(message) && hung.CompareAndSwap(false, true) {
			close(arrived)
			<-answer
		}
		return nil
	})
	return arrived, sync.OnceFunc(func() { close(answer) })
}

// useFaultySigner gives the driver a signer that is down, and makes the driver the current operator, so that
// the gossip validators accept its blocks. It returns the signer and what the driver gossips.
func (s *DriverTestSuite) useFaultySigner() (*faultySigner, *pubsub.Subscription) {
	signer := &faultySigner{Signer: s.d.p2pSigner}
	signer.set(signerDown)
	s.d.preconfBlockServer.SetP2PSigner(signer)
	s.d.preconfBlockServer.UpdateLookahead(&preconfblocks.Lookahead{
		CurrOperator: s.operator(),
		CurrRanges:   []preconfblocks.SlotRange{{Start: 0, End: math.MaxUint64}},
	})
	s.d.rpc.L1Beacon = &rpc.BeaconClient{SecondsPerSlot: math.MaxUint64, SlotsPerEpoch: 32}

	topic := "/taiko/" + s.RPCClient.L2.ChainID.String() + "/0/preconfBlocks"
	//nolint:staticcheck // the driver already joined the topic, so it cannot be joined again.
	gossip, err := s.d.p2pNode.GossipSub().Subscribe(topic)
	s.Require().NoError(err)
	return signer, gossip
}

// startNextEpoch moves the driver's beacon clock from epoch 0, which useFaultySigner set, to epoch 1.
func (s *DriverTestSuite) startNextEpoch() {
	s.d.rpc.L1Beacon = &rpc.BeaconClient{SecondsPerSlot: 1_000_000_000, SlotsPerEpoch: 1}
	s.Require().Equal(uint64(1), s.d.rpc.L1Beacon.CurrentEpoch())
}

// publishUnpublished runs the driver's loop until the test ends.
func (s *DriverTestSuite) publishUnpublished() {
	ctx, cancel := context.WithCancel(context.Background())
	s.T().Cleanup(cancel)
	go s.d.preconfBlockServer.PublishUnpublishedBlocksLoop(ctx)
}

func (s *DriverTestSuite) operator() common.Address {
	key, err := crypto.ToECDSA(common.FromHex(os.Getenv("L1_PROPOSER_PRIVATE_KEY")))
	s.Require().NoError(err)
	return crypto.PubkeyToAddress(key.PublicKey)
}

// insertUnsigned builds a block while the signer is down and returns its header.
func (s *DriverTestSuite) insertUnsigned(
	l1Head *types.Header,
	blockID uint64,
	edits ...func(*preconfblocks.BuildPreconfBlockRequestBody),
) *types.Header {
	res := s.insertPreconfBlock(s.preconfServerURL, l1Head, blockID, l1Head.Time, edits...)
	s.Require().Equal(http.StatusInternalServerError, res.StatusCode())
	header, err := s.RPCClient.L2.HeaderByNumber(context.Background(), new(big.Int).SetUint64(blockID))
	s.Require().NoError(err)
	s.Require().Empty(s.originSignature(blockID))
	return header
}

// insertSigned builds a block whose hash the signer signs, and returns its header.
func (s *DriverTestSuite) insertSigned(
	l1Head *types.Header,
	blockID uint64,
	timestamp uint64,
	edits ...func(*preconfblocks.BuildPreconfBlockRequestBody),
) *types.Header {
	res := s.insertPreconfBlock(s.preconfServerURL, l1Head, blockID, timestamp, edits...)
	s.Require().True(res.IsSuccess(), res.String())
	header, err := s.RPCClient.L2.HeaderByNumber(context.Background(), new(big.Int).SetUint64(blockID))
	s.Require().NoError(err)
	s.Require().NotEmpty(s.originSignature(blockID))
	return header
}

func endOfSequencing(body *preconfblocks.BuildPreconfBlockRequestBody) {
	ends := true
	body.EndOfSequencing = &ends
}

func endsSequencing(envelope *eth.ExecutionPayloadEnvelope) bool {
	return envelope.EndOfSequencing != nil && *envelope.EndOfSequencing
}

func (s *DriverTestSuite) originSignature(blockID uint64) [65]byte {
	origin, err := s.RPCClient.L2.L1OriginByID(context.Background(), new(big.Int).SetUint64(blockID))
	s.Require().NoError(err)
	return origin.Signature
}

// requireGossiped waits for the next gossiped block and requires it to be the given one, with the operator's
// signature, which this node must also have stored.
func (s *DriverTestSuite) requireGossiped(
	gossip *pubsub.Subscription,
	want *types.Header,
) *eth.ExecutionPayloadEnvelope {
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()
	message, err := gossip.Next(ctx)
	s.Require().NoError(err)
	data, err := snappy.Decode(nil, message.Data)
	s.Require().NoError(err)
	data = data[65:]
	envelope := new(eth.ExecutionPayloadEnvelope)
	s.Require().NoError(envelope.UnmarshalSSZ(uint32(len(data)), bytes.NewReader(data)))

	s.Equal(want.Hash(), envelope.ExecutionPayload.BlockHash)
	s.Require().NotNil(envelope.Signature)
	signingHash, err := p2p.BlockSigningHash(
		&rollup.Config{L2ChainID: s.RPCClient.L2.ChainID}, envelope.ExecutionPayload.BlockHash.Bytes(),
	)
	s.Require().NoError(err)
	signer, err := crypto.SigToPub(signingHash[:], envelope.Signature[:])
	s.Require().NoError(err)
	s.Equal(s.operator(), crypto.PubkeyToAddress(*signer))
	s.Equal(*envelope.Signature, s.originSignature(want.Number.Uint64()))
	return envelope
}

// deriveBlocks proposes to L1 and lets the driver derive the proposed blocks. The beacon clock of these tests
// serves no blobs, so the driver takes them from the test's blob server.
func (s *DriverTestSuite) deriveBlocks() {
	clock := s.d.rpc.L1Beacon
	s.d.rpc.L1Beacon = nil
	s.ProposeAndInsertEmptyBlocks(s.p, s.d.ChainSyncer().EventSyncer())
	s.d.rpc.L1Beacon = clock
}

func (s *DriverTestSuite) heads() (*types.Header, uint64) {
	s.deriveBlocks()
	l1Head, err := s.RPCClient.L1.HeaderByNumber(context.Background(), nil)
	s.Require().NoError(err)
	l2Head, err := s.RPCClient.L2.HeaderByNumber(context.Background(), nil)
	s.Require().NoError(err)
	return l1Head, l2Head.Number.Uint64()
}

func (s *DriverTestSuite) requireClosed(done <-chan struct{}, failure string) {
	select {
	case <-done:
	case <-time.After(10 * time.Second):
		s.Require().Fail(failure)
	}
}

func (s *DriverTestSuite) TestPublishesBlockAfterSignerOutage() {
	l1Head, head := s.heads()
	signer, gossip := s.useFaultySigner()
	block := s.insertUnsigned(l1Head, head+1, endOfSequencing)

	asked, letAnswer := signer.hangOnce(func([]byte) bool { return true })
	defer letAnswer()
	s.publishUnpublished()
	s.requireClosed(asked, "the driver never tried to sign the block again")

	served := make(chan struct{})
	go func() {
		s.d.preconfBlockServer.SetSyncReady(true)
		close(served)
	}()
	s.requireClosed(served, "the preconfirmation server waits for the signer")

	letAnswer()
	// The builder was told that this block failed, so it did not end the sequencing.
	s.False(endsSequencing(s.requireGossiped(gossip, block)))
}

func (s *DriverTestSuite) TestPublishesBlockAfterGossipSignerOutage() {
	l1Head, head := s.heads()
	signer, gossip := s.useFaultySigner()
	signer.set(signerDownForGossip)
	block := s.insertSigned(l1Head, head+1, l1Head.Time, endOfSequencing)

	signer.set(signerUp)
	s.publishUnpublished()
	s.True(endsSequencing(s.requireGossiped(gossip, block)))
}

func (s *DriverTestSuite) TestLateBlockDoesNotEndSequencingOfNextEpoch() {
	l1Head, head := s.heads()
	signer, gossip := s.useFaultySigner()
	signer.set(signerDownForGossip)
	block := s.insertSigned(l1Head, head+1, l1Head.Time, endOfSequencing)

	s.startNextEpoch()
	signer.set(signerUp)
	s.publishUnpublished()
	s.False(endsSequencing(s.requireGossiped(gossip, block)))
}

func (s *DriverTestSuite) TestLateBlockDoesNotEndSequencingOfEpochStartedWhileSignerAnswers() {
	l1Head, head := s.heads()
	signer, gossip := s.useFaultySigner()
	signer.set(signerDownForGossip)
	block := s.insertSigned(l1Head, head+1, l1Head.Time, endOfSequencing)

	asked, letAnswer := signer.hangOnce(func([]byte) bool { return true })
	defer letAnswer()
	s.publishUnpublished()
	s.requireClosed(asked, "the driver never tried to publish the block again")

	s.startNextEpoch()
	letAnswer()
	s.False(endsSequencing(s.requireGossiped(gossip, block)))
}

func (s *DriverTestSuite) TestNewBlockEndsSequencingOfItsEpochWhenSignedInTheNext() {
	s.requireEndsSequencingOfItsEpoch(signerUp)
}

func (s *DriverTestSuite) TestNewBlockEndsSequencingOfItsEpochWhenNotSignedUntilTheNext() {
	s.requireEndsSequencingOfItsEpoch(signerDownForGossip)
}

// requireEndsSequencingOfItsEpoch builds the last block of epoch 0, and starts epoch 1 before the signer
// answers for the block's gossip message.
func (s *DriverTestSuite) requireEndsSequencingOfItsEpoch(answer func(message []byte) error) {
	l1Head, head := s.heads()
	signer, gossip := s.useFaultySigner()
	signer.set(func(message []byte) error {
		if !isBlockHash(message) {
			s.startNextEpoch()
		}
		return answer(message)
	})
	block := s.insertSigned(l1Head, head+1, l1Head.Time, endOfSequencing)

	signer.set(signerUp)
	s.publishUnpublished()
	s.False(endsSequencing(s.requireGossiped(gossip, block)))

	ended, ok := s.d.preconfBlockServer.GetSequencingEndedForEpoch(0)
	s.True(ok)
	s.Equal(block.Hash(), ended)
	_, ok = s.d.preconfBlockServer.GetSequencingEndedForEpoch(1)
	s.False(ok)
}

func (s *DriverTestSuite) TestNeverSignsBlockReplacedDuringSignerOutage() {
	l1Head, head := s.heads()
	signer, gossip := s.useFaultySigner()
	replaced := s.insertUnsigned(l1Head, head+1)

	signer.set(signerUp)
	replacement := s.insertSigned(l1Head, head+1, replaced.Time+1)
	s.Require().NotEqual(replaced.Hash(), replacement.Hash())
	s.requireGossiped(gossip, replacement)

	next := s.insertUnsignedAfter(signer, l1Head, replaced)
	s.publishUnpublished()
	s.requireGossiped(gossip, next)
	s.False(signer.hasSigned(replaced.Hash()))
}

func (s *DriverTestSuite) TestNeverPublishesBlockReplacedWhileSignerAnswers() {
	l1Head, head := s.heads()
	signer, gossip := s.useFaultySigner()
	replaced := s.insertUnsigned(l1Head, head+1)

	asked, letAnswer := signer.hangOnce(func(message []byte) bool { return !isBlockHash(message) })
	defer letAnswer()
	s.publishUnpublished()
	s.requireClosed(asked, "the driver never tried to publish the block again")

	replacement := s.insertSigned(l1Head, head+1, replaced.Time+1)
	s.Require().NotEqual(replaced.Hash(), replacement.Hash())
	s.requireGossiped(gossip, replacement)

	letAnswer()
	s.requireGossiped(gossip, s.insertUnsignedAfter(signer, l1Head, replaced))
}

func (s *DriverTestSuite) TestNeverSignsBlockDerivedFromL1DuringSignerOutage() {
	l1Head, head := s.heads()
	signer, gossip := s.useFaultySigner()
	derived := s.insertUnsigned(l1Head, head+1)

	_, err := s.RPCClient.L2Engine.SetHeadL1Origin(context.Background(), derived.Number)
	s.Require().NoError(err)
	defer func() {
		_, err := s.RPCClient.L2Engine.SetHeadL1Origin(context.Background(), new(big.Int).SetUint64(head))
		s.NoError(err)
	}()

	next := s.insertUnsignedAfter(signer, l1Head, derived)
	s.publishUnpublished()
	s.requireGossiped(gossip, next)
	s.False(signer.hasSigned(derived.Hash()))
}

func (s *DriverTestSuite) TestDropsNewBlockReplacedByL1WhileItsHashIsSigned() {
	s.requireDropsBlockReplacedByL1(isBlockHash, signerUp)
}

func (s *DriverTestSuite) TestDropsNewBlockReplacedByL1WhileItsGossipIsSigned() {
	s.requireDropsBlockReplacedByL1(func(message []byte) bool { return !isBlockHash(message) }, signerUp)
}

func (s *DriverTestSuite) TestDropsNewBlockReplacedByL1WhenItsGossipIsNotSigned() {
	s.requireDropsBlockReplacedByL1(func(message []byte) bool { return !isBlockHash(message) }, signerDownForGossip)
}

// requireDropsBlockReplacedByL1 builds a block, and derives another one at its height from L1 before the signer
// answers the first message that matches.
func (s *DriverTestSuite) requireDropsBlockReplacedByL1(
	matches func(message []byte) bool,
	answer func(message []byte) error,
) {
	l1Head, head := s.heads()
	signer, gossip := s.useFaultySigner()
	var derived atomic.Bool
	signer.set(func(message []byte) error {
		if matches(message) && derived.CompareAndSwap(false, true) {
			s.deriveBlocks()
		}
		return answer(message)
	})
	res := s.insertPreconfBlock(s.preconfServerURL, l1Head, head+1, l1Head.Time, endOfSequencing)
	s.Require().True(derived.Load())
	s.Equal(http.StatusInternalServerError, res.StatusCode())
	s.Empty(s.originSignature(head + 1))
	_, ok := s.d.preconfBlockServer.GetSequencingEndedForEpoch(0)
	s.False(ok)

	// The driver gossips a new block before it answers, so a replaced block would come first.
	signer.set(signerUp)
	l1Head, head = s.heads()
	s.requireGossiped(gossip, s.insertSigned(l1Head, head+1, l1Head.Time))
}

func (s *DriverTestSuite) TestPublishesNewBlockThatCouldNotBeCheckedOnceSigned() {
	gossip, block := s.insertUnchecked(func() {})
	s.publishUnpublished()
	// The builder was told that this block failed, so it did not end the sequencing.
	s.False(endsSequencing(s.requireGossiped(gossip, block)))
}

func (s *DriverTestSuite) TestDropsNewBlockReplacedByL1ThatCouldNotBeCheckedOnceSigned() {
	gossip, _ := s.insertUnchecked(s.deriveBlocks)
	s.publishUnpublished()
	l1Head, head := s.heads()
	s.requireGossiped(gossip, s.insertSigned(l1Head, head+1, l1Head.Time))
}

// insertUnchecked builds the last block of epoch 0. While its gossip message is signed, meanwhile runs and the
// L2 node becomes unreachable, so that the driver cannot check whether the block is still canonical. The node is
// back when insertUnchecked returns what the driver gossips and the block at that height.
func (s *DriverTestSuite) insertUnchecked(meanwhile func()) (*pubsub.Subscription, *types.Header) {
	unreachable, err := rpc.NewEthClient(context.Background(), os.Getenv("L2_WS"), 0)
	s.Require().NoError(err)
	unreachable.Close()

	l1Head, head := s.heads()
	signer, gossip := s.useFaultySigner()
	l2 := s.d.rpc.L2
	signer.set(func(message []byte) error {
		if !isBlockHash(message) {
			meanwhile()
			s.d.rpc.L2 = unreachable
		}
		return nil
	})
	res := s.insertPreconfBlock(s.preconfServerURL, l1Head, head+1, l1Head.Time, endOfSequencing)
	s.Require().Same(unreachable, s.d.rpc.L2)
	s.d.rpc.L2 = l2
	signer.set(signerUp)

	s.Equal(http.StatusInternalServerError, res.StatusCode())
	_, ok := s.d.preconfBlockServer.GetSequencingEndedForEpoch(0)
	s.False(ok)
	block, err := s.RPCClient.L2.HeaderByNumber(context.Background(), new(big.Int).SetUint64(head+1))
	s.Require().NoError(err)
	return gossip, block
}

// insertUnsignedAfter leaves the block after `settled` unsigned too, and then lets the signer sign again. The
// driver publishes its unsigned blocks oldest first, so once it publishes this one, it is done with `settled`.
func (s *DriverTestSuite) insertUnsignedAfter(
	signer *faultySigner,
	l1Head *types.Header,
	settled *types.Header,
) *types.Header {
	signer.set(signerDown)
	next := s.insertUnsigned(l1Head, settled.Number.Uint64()+1)
	signer.set(signerUp)
	return next
}
