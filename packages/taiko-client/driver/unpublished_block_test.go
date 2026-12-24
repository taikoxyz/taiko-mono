package driver

import (
	"bytes"
	"context"
	"errors"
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
)

// faultySigner runs fault before each signature. It signs only when fault returns nil.
type faultySigner struct {
	p2p.Signer
	fault atomic.Pointer[func() error]

	mutex  sync.Mutex
	signed []common.Hash
}

func (f *faultySigner) set(fault func() error) { f.fault.Store(&fault) }

func (f *faultySigner) Sign(
	ctx context.Context,
	domain [32]byte,
	chainID *big.Int,
	message []byte,
) (*[65]byte, error) {
	if err := (*f.fault.Load())(); err != nil {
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

func signerDown() error { return errors.New("signer unavailable") }
func signerUp() error   { return nil }

// useFaultySigner gives the driver a signer that is down, and makes the driver the current operator, so that
// the gossip validators accept its blocks. It returns the signer and what the driver gossips.
func (s *DriverTestSuite) useFaultySigner() (*faultySigner, *pubsub.Subscription) {
	signer := &faultySigner{Signer: s.d.p2pSigner}
	signer.set(signerDown)
	s.d.preconfBlockServer.SetP2PSigner(signer)
	s.d.preconfBlockServer.UpdateLookahead(&preconfblocks.Lookahead{CurrOperator: s.operator()})

	topic := "/taiko/" + s.RPCClient.L2.ChainID.String() + "/0/preconfBlocks"
	//nolint:staticcheck // the driver already joined the topic, so it cannot be joined again.
	gossip, err := s.d.p2pNode.GossipSub().Subscribe(topic)
	s.Require().NoError(err)
	return signer, gossip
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

func (s *DriverTestSuite) heads() (*types.Header, uint64) {
	s.ProposeAndInsertEmptyBlocks(s.p, s.d.ChainSyncer().EventSyncer())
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

	endOfSequencing := true
	block := s.insertUnsigned(l1Head, head+1, func(body *preconfblocks.BuildPreconfBlockRequestBody) {
		body.EndOfSequencing = &endOfSequencing
	})

	// The signer now takes requests but does not answer.
	asked, answer := make(chan struct{}), make(chan struct{})
	reportAsked := sync.OnceFunc(func() { close(asked) })
	letAnswer := sync.OnceFunc(func() { close(answer) })
	defer letAnswer()
	signer.set(func() error {
		reportAsked()
		<-answer
		return nil
	})
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	go s.d.preconfBlockServer.PublishUnpublishedBlocksLoop(ctx)
	s.requireClosed(asked, "the driver never tried to sign the block again")

	served := make(chan struct{})
	go func() {
		s.d.preconfBlockServer.SetSyncReady(true)
		close(served)
	}()
	s.requireClosed(served, "the preconfirmation server waits for the signer")

	letAnswer()
	envelope := s.requireGossiped(gossip, block)
	s.False(envelope.EndOfSequencing != nil && *envelope.EndOfSequencing)
}

func (s *DriverTestSuite) TestNeverSignsBlockReplacedDuringSignerOutage() {
	l1Head, head := s.heads()
	signer, gossip := s.useFaultySigner()
	replaced := s.insertUnsigned(l1Head, head+1)

	signer.set(signerUp)
	res := s.insertPreconfBlock(s.preconfServerURL, l1Head, head+1, replaced.Time+1)
	s.Require().True(res.IsSuccess(), res.String())
	replacement, err := s.RPCClient.L2.HeaderByNumber(context.Background(), replaced.Number)
	s.Require().NoError(err)
	s.Require().NotEqual(replaced.Hash(), replacement.Hash())
	s.requireGossiped(gossip, replacement)

	s.requireOnlyNextPublished(signer, gossip, l1Head, replaced)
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

	s.requireOnlyNextPublished(signer, gossip, l1Head, derived)
}

// requireOnlyNextPublished leaves the block after `settled` unsigned too, then requires the driver to publish
// that one and never to sign `settled`. The driver goes through its unsigned blocks oldest first.
func (s *DriverTestSuite) requireOnlyNextPublished(
	signer *faultySigner,
	gossip *pubsub.Subscription,
	l1Head *types.Header,
	settled *types.Header,
) {
	signer.set(signerDown)
	next := s.insertUnsigned(l1Head, settled.Number.Uint64()+1)

	signer.set(signerUp)
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	go s.d.preconfBlockServer.PublishUnpublishedBlocksLoop(ctx)

	s.requireGossiped(gossip, next)
	s.False(signer.hasSigned(settled.Hash()))
}
