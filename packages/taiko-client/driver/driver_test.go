package driver

import (
	"context"
	"fmt"
	"math/big"
	"math/rand"
	"os"
	"slices"
	"testing"
	"time"

	"github.com/ethereum-optimism/optimism/op-service/eth"
	"github.com/ethereum-optimism/optimism/op-service/txmgr"
	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/common/hexutil"
	"github.com/ethereum/go-ethereum/core/types"
	"github.com/ethereum/go-ethereum/crypto"
	"github.com/ethereum/go-ethereum/log"
	"github.com/go-resty/resty/v2"
	"github.com/holiman/uint256"
	"github.com/libp2p/go-libp2p/core/peer"
	"github.com/stretchr/testify/suite"

	"github.com/taikoxyz/taiko-mono/packages/taiko-client/bindings/encoding"
	anchortxconstructor "github.com/taikoxyz/taiko-mono/packages/taiko-client/driver/anchor_tx_constructor"
	blocksInserter "github.com/taikoxyz/taiko-mono/packages/taiko-client/driver/chain_syncer/event/blocks_inserter"
	preconfblocks "github.com/taikoxyz/taiko-mono/packages/taiko-client/driver/preconf_blocks"
	"github.com/taikoxyz/taiko-mono/packages/taiko-client/internal/testutils"
	"github.com/taikoxyz/taiko-mono/packages/taiko-client/pkg/jwt"
	"github.com/taikoxyz/taiko-mono/packages/taiko-client/pkg/preconf"
	"github.com/taikoxyz/taiko-mono/packages/taiko-client/pkg/rpc"
	"github.com/taikoxyz/taiko-mono/packages/taiko-client/pkg/utils"
	"github.com/taikoxyz/taiko-mono/packages/taiko-client/proposer"
)

type DriverTestSuite struct {
	testutils.ClientTestSuite
	p                *proposer.Proposer
	d                *Driver
	preconfServerURL string
}

func (s *DriverTestSuite) SetupTest() {
	s.ClientTestSuite.SetupTest()

	// InitFromConfig driver
	jwtSecret, err := jwt.ParseSecretFromFile(os.Getenv("JWT_SECRET"))
	s.Nil(err)
	s.NotEmpty(jwtSecret)

	d := new(Driver)

	// Get default in-memory db p2p configs
	p2pConfig, p2pSignerConfig := s.defaultCliP2PConfigs()
	preconfServerPort := uint64(testutils.RandomPort())

	s.Nil(d.InitFromConfig(context.Background(), &Config{
		ClientConfig: &rpc.ClientConfig{
			L1Endpoint:         os.Getenv("L1_WS"),
			L2Endpoint:         os.Getenv("L2_WS"),
			L2EngineEndpoint:   os.Getenv("L2_AUTH"),
			InboxAddress:       common.HexToAddress(os.Getenv("INBOX")),
			TaikoAnchorAddress: common.HexToAddress(os.Getenv("TAIKO_ANCHOR")),
			JwtSecret:          string(jwtSecret),
		},
		BlobServerEndpoint:     s.ParseL1HttpURLFromEnv(),
		P2PConfigs:             p2pConfig,
		P2PSignerConfigs:       p2pSignerConfig,
		PreconfBlockServerPort: preconfServerPort,
	}))
	s.d = d
	s.d.preconfBlockServer.SetSyncReady(true)

	go func() {
		if err := s.d.preconfBlockServer.Start(preconfServerPort); err != nil {
			log.Error("Failed to start preconfirmation block server", "port", preconfServerPort, "error", err)
		}
	}()

	s.preconfServerURL = fmt.Sprintf("http://localhost:%v", preconfServerPort)

	// InitFromConfig proposer
	s.InitProposer()
}

func (s *DriverTestSuite) TestProcessL1Blocks() {
	l2Head1, err := s.d.rpc.L2.HeaderByNumber(context.Background(), nil)
	s.Nil(err)

	s.Nil(s.d.ChainSyncer().EventSyncer().ProcessL1Blocks(context.Background()))

	// Propose a valid L2 block
	s.ProposeAndInsertValidBlock(s.p, s.d.ChainSyncer().EventSyncer())

	l2Head2, err := s.d.rpc.L2.HeaderByNumber(context.Background(), nil)
	s.Nil(err)

	s.Greater(l2Head2.Number.Uint64(), l2Head1.Number.Uint64())

	// Empty blocks
	s.ProposeAndInsertEmptyBlocks(s.p, s.d.ChainSyncer().EventSyncer())

	l2Head3, err := s.d.rpc.L2.HeaderByNumber(context.Background(), nil)
	s.Nil(err)

	s.Greater(l2Head3.Number.Uint64(), l2Head2.Number.Uint64())

	for _, height := range []uint64{l2Head3.Number.Uint64(), l2Head3.Number.Uint64() - 1} {
		header, err := s.d.rpc.L2.HeaderByNumber(context.Background(), new(big.Int).SetUint64(height))
		s.Nil(err)

		anchorTx, err := s.d.rpc.L2.TransactionInBlock(context.Background(), header.Hash(), 0)
		s.Nil(err)

		method, err := encoding.ShastaAnchorABI.MethodById(anchorTx.Data())
		s.Nil(err)
		s.Equal("anchorV4", method.Name)
	}
}

// deriveTwoAndRevertL1 derives two proposals, checks that the driver sees no L1 reorg, and reverts L1 to
// the block before them. It returns the L2 head before them, and the L1 and L2 heads after them.
func (s *DriverTestSuite) deriveTwoAndRevertL1() (l2Head1, l1Head2, l2Head2 *types.Header) {
	snapshotID := s.SetL1Snapshot()
	l2Head1, err := s.d.rpc.L2.HeaderByNumber(context.Background(), nil)
	s.Nil(err)

	s.ProposeAndInsertValidBlock(s.p, s.d.ChainSyncer().EventSyncer())
	m := s.ProposeAndInsertValidBlock(s.p, s.d.ChainSyncer().EventSyncer())

	l1Head2, err = s.d.rpc.L1.HeaderByNumber(context.Background(), nil)
	s.Nil(err)
	l2Head2, err = s.d.rpc.L2.HeaderByNumber(context.Background(), nil)
	s.Nil(err)
	s.Equal(l2Head1.Number.Uint64()+2, l2Head2.Number.Uint64())

	id := m.GetEventData().Id
	headL1Origin, err := s.RPCClient.L2Engine.LastL1OriginByBatchID(context.Background(), id)
	s.Nil(err)
	s.Equal(l2Head2.Hash(), headL1Origin.L2BlockHash)

	res, err := s.RPCClient.CheckL1Reorg(context.Background(), id)
	s.Nil(err)
	s.False(res.IsReorged)

	s.RevertL1Snapshot(snapshotID)
	return l2Head1, l1Head2, l2Head2
}

func (s *DriverTestSuite) TestCheckL1ReorgToHigherFork() {
	l2Head1, l1Head2, l2Head2 := s.deriveTwoAndRevertL1()
	// The driver sees the shorter chain before it holds a new proposal.
	s.L1Mine()
	// evm_revert also rolled back the proposer's L1 nonce, so start with a new proposer.
	s.InitProposer()
	s.Nil(s.d.ChainSyncer().EventSyncer().ProcessL1Blocks(context.Background()))

	// Propose ten blocks on another fork
	for i := 0; i < 10; i++ {
		s.ProposeAndInsertValidBlock(s.p, s.d.ChainSyncer().EventSyncer())
	}

	l1Head4, err := s.d.rpc.L1.HeaderByNumber(context.Background(), nil)
	s.Nil(err)

	s.Greater(l1Head4.Number.Uint64(), l1Head2.Number.Uint64())

	l2Head3, err := s.d.rpc.L2.HeaderByNumber(context.Background(), nil)
	s.Nil(err)

	s.Equal(l2Head1.Number.Uint64()+10, l2Head3.Number.Uint64())

	parent, err := s.d.rpc.L2.HeaderByNumber(context.Background(), new(big.Int).SetUint64(l2Head1.Number.Uint64()+1))
	s.Nil(err)
	s.Equal(parent.ParentHash, l2Head1.Hash())
	s.NotEqual(parent.Hash(), l2Head2.ParentHash)
}

func (s *DriverTestSuite) TestCheckL1ReorgToLowerFork() {
	l2Head1, l1Head2, l2Head2 := s.deriveTwoAndRevertL1()
	s.InitProposer()

	// Propose one blocks on another fork
	s.ProposeValidBlock(s.p)

	l1Head4, err := s.d.rpc.L1.HeaderByNumber(context.Background(), nil)
	s.Nil(err)

	s.Less(l1Head4.Number.Uint64(), l1Head2.Number.Uint64())

	s.Nil(s.d.ChainSyncer().EventSyncer().ProcessL1Blocks(context.Background()))

	l2Head3, err := s.d.rpc.L2.HeaderByNumber(context.Background(), nil)
	s.Nil(err)

	parent, err := s.d.rpc.L2.HeaderByHash(context.Background(), l2Head3.ParentHash)
	s.Nil(err)
	s.Equal(l2Head3.Number.Uint64(), l2Head2.Number.Uint64()-1)
	s.Equal(parent.Hash(), l2Head1.Hash())
}

func (s *DriverTestSuite) TestCheckL1ReorgToSameHeightFork() {
	l2Head1, _, l2Head2 := s.deriveTwoAndRevertL1()
	s.InitProposer()

	// Propose two blocks on another fork
	s.ProposeValidBlock(s.p)
	s.ProposeValidBlock(s.p)

	s.Nil(s.d.ChainSyncer().EventSyncer().ProcessL1Blocks(context.Background()))

	l2Head3, err := s.d.rpc.L2.HeaderByNumber(context.Background(), nil)
	s.Nil(err)

	parent, err := s.d.rpc.L2.HeaderByHash(context.Background(), l2Head3.ParentHash)
	s.Nil(err)
	s.Equal(l2Head3.Number.Uint64(), l2Head2.Number.Uint64())
	s.NotEqual(l2Head3.Hash(), l2Head2.Hash())
	s.Equal(parent.ParentHash, l2Head1.Hash())
}

func (s *DriverTestSuite) TestDoSyncNoNewL2Blocks() {
	s.Nil(s.d.l2ChainSyncer.Sync())
}

func (s *DriverTestSuite) TestL1Current() {
	s.Nil(s.d.state.ResetL1Current(s.d.ctx, common.Big1))
}

func (s *DriverTestSuite) TestInsertPreconfBlocks() {
	s.ProposeAndInsertEmptyBlocks(s.p, s.d.ChainSyncer().EventSyncer())

	l1Head1, err := s.d.rpc.L1.HeaderByNumber(context.Background(), nil)
	s.Nil(err)

	l2Head1, err := s.d.rpc.L2.HeaderByNumber(context.Background(), nil)
	s.Nil(err)

	res, err := resty.New().R().Get(s.preconfServerURL + "/healthz")
	s.Nil(err)
	s.True(res.IsSuccess())

	// Try to insert two preconfirmation blocks
	s.True(s.insertPreconfBlock(l1Head1, l2Head1.Number.Uint64()+1, l1Head1.Time).IsSuccess())
	l2Head2, err := s.d.rpc.L2.BlockByNumber(context.Background(), nil)
	s.Nil(err)

	s.Equal(2, len(l2Head2.Transactions()))

	l1Origin, err := s.RPCClient.L2.L1OriginByID(context.Background(), new(big.Int).Add(l2Head1.Number, common.Big1))
	s.Nil(err)
	s.Equal(l2Head2.Number().Uint64(), l1Origin.BlockID.Uint64())
	s.Equal(l2Head2.Hash(), l1Origin.L2BlockHash)
	s.Equal(common.Hash{}, l1Origin.L1BlockHash)
	s.True(l1Origin.IsPreconfBlock())

	s.True(s.insertPreconfBlock(l1Head1, l2Head1.Number.Uint64()+2, l1Head1.Time).IsSuccess())
	l2Head3, err := s.d.rpc.L2.BlockByNumber(context.Background(), nil)
	s.Nil(err)

	s.Equal(2, len(l2Head3.Transactions()))

	s.Equal(l2Head2.Hash(), l2Head3.ParentHash())
}

func (s *DriverTestSuite) TestOnUnsafeL2Payload() {
	s.ProposeAndInsertEmptyBlocks(s.p, s.d.ChainSyncer().EventSyncer())

	l2Head1, err := s.d.rpc.L2.HeaderByNumber(context.Background(), nil)
	s.Nil(err)

	l1Head, err := s.d.rpc.L1.HeaderByNumber(context.Background(), nil)
	s.Nil(err)

	anchorConstructor := anchortxconstructor.New(s.d.rpc)

	baseFee, err := s.RPCClient.CalculateBaseFee(context.Background(), l2Head1)
	s.Nil(err)

	anchorTx, err := anchorConstructor.AssembleAnchorV4Tx(
		context.Background(),
		l2Head1,
		l1Head.Number,
		l1Head.Hash(),
		l1Head.Root,
		baseFee,
	)
	s.Nil(err)

	baseFeeValue, overflow := uint256.FromBig(anchorTx.GasFeeCap())
	s.False(overflow)

	b, err := utils.EncodeAndCompress(types.Transactions{anchorTx})
	s.Nil(err)

	payload := &eth.ExecutionPayload{
		ParentHash:    l2Head1.Hash(),
		FeeRecipient:  s.TestAddr,
		PrevRandao:    eth.Bytes32(testutils.RandomHash()),
		BlockNumber:   eth.Uint64Quantity(l2Head1.Number.Uint64() + 1),
		GasLimit:      eth.Uint64Quantity(l2Head1.GasLimit),
		Timestamp:     eth.Uint64Quantity(l1Head.Time + 1),
		ExtraData:     l2Head1.Extra,
		BaseFeePerGas: eth.Uint256Quantity(*baseFeeValue),
		Transactions:  []eth.Data{b},
		Withdrawals:   &types.Withdrawals{},
	}

	s.Nil(s.d.preconfBlockServer.OnUnsafeL2Payload(
		context.Background(),
		peer.ID(testutils.RandomBytes(32)),
		&eth.ExecutionPayloadEnvelope{ExecutionPayload: payload, HeaderDifficulty: l2Head1.Difficulty},
	))

	l2Head2, err := s.d.rpc.L2.BlockByNumber(context.Background(), nil)
	s.Nil(err)
	s.Equal(l2Head1.Number.Uint64()+1, l2Head2.Number().Uint64())
	s.Equal(payload.ParentHash, l2Head2.ParentHash())
	s.Equal(payload.FeeRecipient, l2Head2.Coinbase())
	s.Equal(uint64(payload.GasLimit), l2Head2.GasLimit())
	s.Equal(uint64(payload.Timestamp), l2Head2.Time())
	s.Equal([]byte(payload.ExtraData), l2Head2.Extra())
	s.Zero(anchorTx.GasFeeCap().Cmp(l2Head2.BaseFee()))
	s.Equal(1, len(l2Head2.Transactions()))
	s.Equal(anchorTx.Hash(), l2Head2.Transactions()[0].Hash())
}

func (s *DriverTestSuite) TestOnUnsafeL2PayloadWithMismatchedBlockHash() {
	s.ProposeAndInsertEmptyBlocks(s.p, s.d.ChainSyncer().EventSyncer())

	l2Head1, err := s.d.rpc.L2.HeaderByNumber(context.Background(), nil)
	s.Nil(err)

	l1Head, err := s.d.rpc.L1.HeaderByNumber(context.Background(), nil)
	s.Nil(err)

	anchorConstructor := anchortxconstructor.New(s.d.rpc)

	baseFee, err := s.RPCClient.CalculateBaseFee(context.Background(), l2Head1)
	s.Nil(err)

	anchorTx, err := anchorConstructor.AssembleAnchorV4Tx(
		context.Background(),
		l2Head1,
		l1Head.Number,
		l1Head.Hash(),
		l1Head.Root,
		baseFee,
	)
	s.Nil(err)

	baseFeeValue, overflow := uint256.FromBig(anchorTx.GasFeeCap())
	s.False(overflow)

	b, err := utils.EncodeAndCompress(types.Transactions{anchorTx})
	s.Nil(err)

	newEnvelope := func(blockHash common.Hash) *eth.ExecutionPayloadEnvelope {
		return &eth.ExecutionPayloadEnvelope{
			ExecutionPayload: &eth.ExecutionPayload{
				BlockHash:     blockHash,
				ParentHash:    l2Head1.Hash(),
				FeeRecipient:  s.TestAddr,
				PrevRandao:    eth.Bytes32(testutils.RandomHash()),
				BlockNumber:   eth.Uint64Quantity(l2Head1.Number.Uint64() + 1),
				GasLimit:      eth.Uint64Quantity(l2Head1.GasLimit),
				Timestamp:     eth.Uint64Quantity(l1Head.Time + 1),
				ExtraData:     l2Head1.Extra,
				BaseFeePerGas: eth.Uint256Quantity(*baseFeeValue),
				Transactions:  []eth.Data{b},
				Withdrawals:   &types.Withdrawals{},
			},
			HeaderDifficulty: l2Head1.Difficulty,
		}
	}

	s.Nil(s.d.preconfBlockServer.OnUnsafeL2Payload(
		context.Background(),
		peer.ID(testutils.RandomBytes(32)),
		newEnvelope(common.Hash{}),
	))

	l2Head2, err := s.d.rpc.L2.HeaderByNumber(context.Background(), nil)
	s.Nil(err)
	s.Equal(l2Head1.Number.Uint64()+1, l2Head2.Number.Uint64())

	l1Origin2, err := s.d.rpc.L2.L1OriginByID(context.Background(), l2Head2.Number)
	s.Nil(err)
	s.Equal(l2Head2.Hash(), l1Origin2.L2BlockHash)

	// A payload at the same height whose block hash differs from the block it builds is not
	// imported, and the head and the L1 origin at that height stay as they were.
	mismatchEnvelope := newEnvelope(testutils.RandomHash())
	signature := [65]byte(testutils.RandomBytes(65))
	mismatchEnvelope.Signature = &signature
	err = s.d.preconfBlockServer.OnUnsafeL2Payload(
		context.Background(),
		peer.ID(testutils.RandomBytes(32)),
		mismatchEnvelope,
	)
	var mismatch *preconf.BlockHashMismatchError
	s.ErrorAs(err, &mismatch)

	l2Head3, err := s.d.rpc.L2.HeaderByNumber(context.Background(), nil)
	s.Nil(err)
	s.Equal(l2Head2.Hash(), l2Head3.Hash())
	_, err = s.d.rpc.L2.HeaderByHash(context.Background(), mismatch.Actual)
	s.ErrorContains(err, "not found")

	// A late child can trigger the same failed import through the cache.
	s.d.preconfBlockServer.SetSyncReady(false)
	s.gossip(mismatchEnvelope)
	s.d.preconfBlockServer.SetSyncReady(true)
	child := newEnvelope(testutils.RandomHash())
	child.ExecutionPayload.BlockNumber++
	child.ExecutionPayload.ParentHash = mismatchEnvelope.ExecutionPayload.BlockHash
	s.Require().NoError(s.d.preconfBlockServer.OnUnsafeL2Payload(
		context.Background(), peer.ID(testutils.RandomBytes(32)), child,
	))
	afterReplay, err := s.d.rpc.L2.L1OriginByID(context.Background(), l2Head2.Number)
	s.Require().NoError(err)
	s.Equal(l1Origin2, afterReplay)

	// A batch that fails part way returns the headers of the blocks it inserted before the failure.
	headers, err := s.d.ChainSyncer().EventSyncer().BlocksInserter().InsertPreconfBlocksFromEnvelopes(
		context.Background(),
		[]*preconf.Envelope{
			{Payload: newEnvelope(common.Hash{}).ExecutionPayload, HeaderDifficulty: l2Head1.Difficulty},
			{Payload: mismatchEnvelope.ExecutionPayload, HeaderDifficulty: l2Head1.Difficulty},
		},
		false,
	)
	s.ErrorAs(err, &mismatch)
	l2Head4, err := s.d.rpc.L2.HeaderByNumber(context.Background(), nil)
	s.Nil(err)
	s.NotEqual(l2Head2.Hash(), l2Head4.Hash())
	s.Require().Len(headers, 1)
	s.Equal(l2Head4.Hash(), headers[0].Hash())
}

func (s *DriverTestSuite) TestOnUnsafeL2PayloadWithInvalidPayload() {
	s.ProposeAndInsertEmptyBlocks(s.p, s.d.ChainSyncer().EventSyncer())

	l2Head1, err := s.d.rpc.L2.HeaderByNumber(context.Background(), nil)
	s.Nil(err)

	b, err := utils.Compress(testutils.RandomBytes(32))
	s.Nil(err)

	baseFee, overflow := uint256.FromBig(common.Big256)
	s.False(overflow)

	payload := &eth.ExecutionPayload{
		ParentHash:    l2Head1.Hash(),
		FeeRecipient:  s.TestAddr,
		PrevRandao:    eth.Bytes32(testutils.RandomHash()),
		BlockNumber:   eth.Uint64Quantity(l2Head1.Number.Uint64() + 1),
		GasLimit:      eth.Uint64Quantity(l2Head1.GasLimit),
		Timestamp:     eth.Uint64Quantity(time.Now().Unix()),
		ExtraData:     l2Head1.Extra,
		BaseFeePerGas: eth.Uint256Quantity(*baseFee),
		Transactions:  []eth.Data{b},
		Withdrawals:   &types.Withdrawals{},
	}

	s.Nil(s.d.preconfBlockServer.OnUnsafeL2Payload(
		context.Background(),
		peer.ID(testutils.RandomBytes(32)),
		&eth.ExecutionPayloadEnvelope{ExecutionPayload: payload, HeaderDifficulty: l2Head1.Difficulty},
	))

	l2Head2, err := s.d.rpc.L2.BlockByNumber(context.Background(), nil)
	s.Nil(err)
	s.Equal(l2Head1.Number.Uint64(), l2Head2.Number().Uint64())
	s.Equal(l2Head1.Hash(), l2Head2.Hash())
}

// envelopeOf returns the gossip message that carries the given block.
func (s *DriverTestSuite) envelopeOf(block *types.Block) *eth.ExecutionPayloadEnvelope {
	baseFee, overflow := uint256.FromBig(block.BaseFee())
	s.False(overflow)

	b, err := utils.EncodeAndCompress(block.Transactions())
	s.Nil(err)

	return &eth.ExecutionPayloadEnvelope{
		ExecutionPayload: &eth.ExecutionPayload{
			BlockHash:     block.Hash(),
			ParentHash:    block.ParentHash(),
			FeeRecipient:  block.Coinbase(),
			PrevRandao:    eth.Bytes32(block.MixDigest()),
			BlockNumber:   eth.Uint64Quantity(block.NumberU64()),
			GasLimit:      eth.Uint64Quantity(block.GasLimit()),
			Timestamp:     eth.Uint64Quantity(block.Time()),
			ExtraData:     block.Extra(),
			BaseFeePerGas: eth.Uint256Quantity(*baseFee),
			Transactions:  []eth.Data{b},
			Withdrawals:   &types.Withdrawals{},
		},
		HeaderDifficulty: block.Difficulty(),
	}
}

// gossip hands the given message to the driver as if a random peer had sent it.
func (s *DriverTestSuite) gossip(envelope *eth.ExecutionPayloadEnvelope) {
	s.Nil(s.d.preconfBlockServer.OnUnsafeL2Payload(
		context.Background(), peer.ID(testutils.RandomBytes(32)), envelope,
	))
}

func (s *DriverTestSuite) TestGossipMessagesRandomReorgs() {
	if os.Getenv("L2_NODE") != "l2_geth" {
		s.T().Skip("This test is only applicable for L2 Geth node, since it returns blocks in forks when " +
			"querying by hash.")
	}
	s.ProposeAndInsertEmptyBlocks(s.p, s.d.ChainSyncer().EventSyncer())

	l1Head, err := s.d.rpc.L1.HeaderByNumber(context.Background(), nil)
	s.Nil(err)
	l2Head1, err := s.d.rpc.L2.HeaderByNumber(context.Background(), nil)
	s.Nil(err)

	headL1Origin, err := s.RPCClient.L2.HeadL1Origin(context.Background())
	s.Nil(err)
	s.Equal(l2Head1.Number.Uint64(), headL1Origin.BlockID.Uint64())

	snapshotID := s.SetL1Snapshot()

	var (
		lenForkA = rand.Intn(6) + 3
		forkA    = make([]*types.Block, 0)
		lenForkB = lenForkA + rand.Intn(3) + 1
		forkB    = make([]*types.Block, 0)
	)

	for i := 0; i < lenForkA; i++ {
		s.ProposeAndInsertValidBlock(s.p, s.d.ChainSyncer().EventSyncer())
	}

	l2Head2, err := s.d.rpc.L2.HeaderByNumber(context.Background(), nil)
	s.Nil(err)
	s.Greater(l2Head2.Number.Uint64(), l2Head1.Number.Uint64())

	for i := l2Head1.Number.Uint64() + 1; i <= l2Head2.Number.Uint64(); i++ {
		block, err := s.RPCClient.L2.BlockByNumber(context.Background(), new(big.Int).SetUint64(i))
		s.Nil(err)
		forkA = append(forkA, block)
	}

	s.RevertL1Snapshot(snapshotID)
	s.L1Mine()
	s.SetHead(l2Head1.Number)
	s.d.state.SetL1Current(l1Head)
	s.Nil(s.d.ChainSyncer().Sync())
	s.InitProposer()

	snapshotID = s.SetL1Snapshot()

	for i := 0; i < lenForkB; i++ {
		s.ProposeAndInsertEmptyBlocks(s.p, s.d.ChainSyncer().EventSyncer())
	}

	l2Head3, err := s.d.rpc.L2.HeaderByNumber(context.Background(), nil)
	s.Nil(err)
	s.Greater(l2Head3.Number.Uint64(), l2Head2.Number.Uint64())

	for i := l2Head1.Number.Uint64() + 1; i <= l2Head3.Number.Uint64(); i++ {
		block, err := s.RPCClient.L2.BlockByNumber(context.Background(), new(big.Int).SetUint64(i))
		s.Nil(err)
		forkB = append(forkB, block)
	}

	s.RevertL1Snapshot(snapshotID)
	s.L1Mine()
	s.SetHead(l2Head1.Number)
	s.d.state.SetL1Current(l1Head)
	s.Nil(s.d.ChainSyncer().Sync())

	headL1Origin, err = s.RPCClient.L2.HeadL1Origin(context.Background())
	s.Nil(err)
	s.Equal(l2Head1.Number.Uint64(), headL1Origin.BlockID.Uint64())

	l2Head4, err := s.d.rpc.L2.HeaderByNumber(context.Background(), nil)
	s.Nil(err)
	s.Equal(l2Head1.Number.Uint64(), l2Head4.Number.Uint64())

	// Randomly gossip preconfirmation messages based on the blocks
	// in the forkA and forkB
	blocks := append(forkA, forkB...)
	for i := len(blocks) - 1; i > 0; i-- {
		j := rand.Intn(i + 1)
		blocks[i], blocks[j] = blocks[j], blocks[i]
	}

	for _, block := range blocks {
		s.gossip(s.envelopeOf(block))
	}

	l2Head5, err := s.d.rpc.L2.BlockByNumber(context.Background(), nil)
	s.Nil(err)

	// The last gossiped block decides which fork is canonical.
	tip, other := forkA[len(forkA)-1], forkB[len(forkB)-1]
	if !slices.Contains(forkA, blocks[len(blocks)-1]) {
		tip, other = other, tip
	}
	s.Equal(tip.Hash(), l2Head5.Hash())

	headL1Origin, err = s.RPCClient.L2.HeadL1Origin(context.Background())
	s.Nil(err)
	s.Equal(l2Head1.Number.Uint64(), headL1Origin.BlockID.Uint64())

	ok, err := blocksInserter.IsBasedOnCanonicalChain(
		context.Background(),
		s.RPCClient,
		&preconf.Envelope{Payload: &eth.ExecutionPayload{
			BlockNumber: eth.Uint64Quantity(other.NumberU64()),
			ParentHash:  other.ParentHash(),
		}},
	)
	s.Nil(err)
	s.False(ok)
}

func (s *DriverTestSuite) TestOnUnsafeL2PayloadWithMissingAncients() {
	s.ProposeAndInsertEmptyBlocks(s.p, s.d.ChainSyncer().EventSyncer())

	l2Head1, err := s.d.rpc.L2.BlockByNumber(context.Background(), nil)
	s.Nil(err)

	headL1Origin, err := s.RPCClient.L2.HeadL1Origin(context.Background())
	s.Nil(err)
	s.Equal(l2Head1.Number().Uint64(), headL1Origin.BlockID.Uint64())

	snapshotID := s.SetL1Snapshot()

	for i := 0; i < rand.Intn(6)+5; i++ {
		s.ProposeAndInsertEmptyBlocks(s.p, s.d.ChainSyncer().EventSyncer())
	}

	l2Head2, err := s.d.rpc.L2.HeaderByNumber(context.Background(), nil)
	s.Nil(err)
	s.Greater(l2Head2.Number.Uint64(), l2Head1.Number().Uint64())

	blocks := []*types.Block{}
	for i := l2Head1.Number().Uint64() + 1; i <= l2Head2.Number.Uint64(); i++ {
		block, err := s.RPCClient.L2.BlockByNumber(context.Background(), new(big.Int).SetUint64(i))
		s.Nil(err)
		blocks = append(blocks, block)
	}

	s.RevertL1Snapshot(snapshotID)
	s.SetHead(l2Head1.Number())

	// Randomly gossip preconfirmation messages with missing ancients
	for _, i := range rand.Perm(len(blocks)) {
		// Keep the first two blocks back.
		if i < 2 {
			continue
		}
		s.gossip(s.envelopeOf(blocks[i]))

		// Also gossip some random blocks
		for _, parentHash := range []common.Hash{testutils.RandomHash(), blocks[i].ParentHash()} {
			noise := s.envelopeOf(blocks[i])
			noise.ExecutionPayload.BlockHash = testutils.RandomHash()
			noise.ExecutionPayload.ParentHash = parentHash
			noise.ExecutionPayload.PrevRandao = eth.Bytes32(testutils.RandomHash())
			s.gossip(noise)
		}
	}

	l2Head4, err := s.d.rpc.L2.BlockByNumber(context.Background(), nil)
	s.Nil(err)
	s.Equal(l2Head1.Number().Uint64(), l2Head4.Number().Uint64())

	// Insert the two missing ancients. The closed import gate only caches the first one.
	s.d.preconfBlockServer.SetSyncReady(false)
	s.gossip(s.envelopeOf(blocks[0]))
	s.d.preconfBlockServer.SetSyncReady(true)
	s.gossip(s.envelopeOf(blocks[1]))

	l2Head5, err := s.d.rpc.L2.BlockByNumber(context.Background(), nil)
	s.Nil(err)
	s.Equal(l2Head2.Number.Uint64(), l2Head5.Number().Uint64())
}

func (s *DriverTestSuite) TestSyncerImportPendingBlocksFromCache() {
	s.ProposeAndInsertEmptyBlocks(s.p, s.d.ChainSyncer().EventSyncer())

	l2Head1, err := s.d.rpc.L2.BlockByNumber(context.Background(), nil)
	s.Nil(err)

	headL1Origin, err := s.RPCClient.L2.HeadL1Origin(context.Background())
	s.Nil(err)
	s.Equal(l2Head1.Number().Uint64(), headL1Origin.BlockID.Uint64())

	snapshotID := s.SetL1Snapshot()

	for i := 0; i < rand.Intn(3)+2; i++ {
		s.ProposeAndInsertEmptyBlocks(s.p, s.d.ChainSyncer().EventSyncer())
	}

	l2Head2, err := s.d.rpc.L2.HeaderByNumber(context.Background(), nil)
	s.Nil(err)
	s.Greater(l2Head2.Number.Uint64(), l2Head1.Number().Uint64())

	// The closed import gate makes the driver only cache the blocks.
	s.d.preconfBlockServer.SetSyncReady(false)
	for i := l2Head1.Number().Uint64() + 1; i <= l2Head2.Number.Uint64(); i++ {
		block, err := s.RPCClient.L2.BlockByNumber(context.Background(), new(big.Int).SetUint64(i))
		s.Nil(err)

		s.gossip(s.envelopeOf(block))
	}
	s.d.preconfBlockServer.SetSyncReady(true)

	s.RevertL1Snapshot(snapshotID)
	s.SetHead(l2Head1.Number())

	s.Nil(s.d.ChainSyncer().SetUpEventSync(headL1Origin.BlockID.Uint64()))

	l2Head3, err := s.d.rpc.L2.HeaderByNumber(context.Background(), nil)
	s.Nil(err)
	// SetUpEventSync must not import the cache: event sync has not written the head L1 origin yet.
	s.Equal(l2Head1.Number().Uint64(), l2Head3.Number.Uint64())
	s.Equal(l2Head1.Hash(), l2Head3.Hash())

	s.Nil(s.d.preconfBlockServer.ImportPendingBlocksFromCache(context.Background()))

	l2Head4, err := s.d.rpc.L2.HeaderByNumber(context.Background(), nil)
	s.Nil(err)
	s.Equal(l2Head2.Number.Uint64(), l2Head4.Number.Uint64())
	s.Equal(l2Head2.Hash(), l2Head4.Hash())

	headL1Origin, err = s.RPCClient.L2.HeadL1Origin(context.Background())
	s.Nil(err)
	s.Equal(l2Head1.Number().Uint64(), headL1Origin.BlockID.Uint64())
}

func (s *DriverTestSuite) InitProposer() {
	var (
		l1ProposerPrivKey = s.KeyFromEnv("L1_PROPOSER_PRIVATE_KEY")
		p                 = new(proposer.Proposer)
	)

	jwtSecret, err := jwt.ParseSecretFromFile(os.Getenv("JWT_SECRET"))
	s.Nil(err)
	s.NotEmpty(jwtSecret)

	s.Nil(p.InitFromConfig(context.Background(), &proposer.Config{
		ClientConfig: &rpc.ClientConfig{
			L1Endpoint:         os.Getenv("L1_WS"),
			L2Endpoint:         os.Getenv("L2_WS"),
			L2EngineEndpoint:   os.Getenv("L2_AUTH"),
			JwtSecret:          string(jwtSecret),
			InboxAddress:       common.HexToAddress(os.Getenv("INBOX")),
			TaikoAnchorAddress: common.HexToAddress(os.Getenv("TAIKO_ANCHOR")),
		},
		L2SuggestedFeeRecipient: common.HexToAddress(os.Getenv("L2_SUGGESTED_FEE_RECIPIENT")),
		ProposeInterval:         1024 * time.Hour,
		MaxTxListsPerEpoch:      1,
		TxmgrConfigs: &txmgr.CLIConfig{
			L1RPCURL:                  os.Getenv("L1_WS"),
			NumConfirmations:          0,
			SafeAbortNonceTooLowCount: txmgr.DefaultBatcherFlagValues.SafeAbortNonceTooLowCount,
			PrivateKey:                common.Bytes2Hex(crypto.FromECDSA(l1ProposerPrivKey)),
			FeeLimitMultiplier:        txmgr.DefaultBatcherFlagValues.FeeLimitMultiplier,
			FeeLimitThresholdGwei:     txmgr.DefaultBatcherFlagValues.FeeLimitThresholdGwei,
			MinBaseFeeGwei:            txmgr.DefaultBatcherFlagValues.MinBaseFeeGwei,
			MinTipCapGwei:             txmgr.DefaultBatcherFlagValues.MinTipCapGwei,
			ResubmissionTimeout:       txmgr.DefaultBatcherFlagValues.ResubmissionTimeout,
			ReceiptQueryInterval:      1 * time.Second,
			NetworkTimeout:            txmgr.DefaultBatcherFlagValues.NetworkTimeout,
			TxSendTimeout:             txmgr.DefaultBatcherFlagValues.TxSendTimeout,
			TxNotInMempoolTimeout:     txmgr.DefaultBatcherFlagValues.TxNotInMempoolTimeout,
		},
	}))
	s.p = p
}

func TestDriverTestSuite(t *testing.T) {
	suite.Run(t, new(DriverTestSuite))
}

// insertPreconfBlock inserts a preconfirmation block with the given parameters.
func (s *DriverTestSuite) insertPreconfBlock(
	anchoredL1Block *types.Header,
	l2BlockID uint64,
	timestamp uint64,
	edits ...func(*preconfblocks.BuildPreconfBlockRequestBody),
) *resty.Response {
	nonce, err := s.RPCClient.L2.NonceAt(context.Background(), s.TestAddr, nil)
	s.Nil(err)

	to := common.BytesToAddress(testutils.RandomBytes(32))
	signedTx, err := testutils.AssembleTestTx(s.RPCClient.L2, s.TestAddrPrivKey, nonce, &to, common.Big0, nil)
	s.Nil(err)

	parent, err := s.d.rpc.L2.HeaderByNumber(context.Background(), new(big.Int).SetUint64(l2BlockID-1))
	s.Nil(err)
	if timestamp <= parent.Time {
		timestamp = parent.Time + 1
	}

	baseFee, err := s.RPCClient.CalculateBaseFee(context.Background(), parent)
	s.Nil(err)

	coreState, err := s.RPCClient.GetCoreState(nil)
	s.Nil(err)

	inboxConfig, err := s.RPCClient.ShastaClients.Inbox.GetConfig(nil)
	s.Nil(err)

	extraData, err := encoding.EncodeShastaExtraData(inboxConfig.BasefeeSharingPctg, coreState.NextProposalId)
	s.Nil(err)

	anchortxConstructor := anchortxconstructor.New(s.d.rpc)

	anchorTx, err := anchortxConstructor.AssembleAnchorV4Tx(
		context.Background(),
		parent,
		anchoredL1Block.Number,
		anchoredL1Block.Hash(),
		anchoredL1Block.Root,
		baseFee,
	)
	s.Nil(err)

	b, err := utils.EncodeAndCompress(types.Transactions{anchorTx, signedTx})
	s.Nil(err)

	reqBody := &preconfblocks.BuildPreconfBlockRequestBody{
		ExecutableData: &preconfblocks.ExecutableData{
			ParentHash:    parent.Hash(),
			FeeRecipient:  s.operator(),
			Number:        l2BlockID,
			GasLimit:      parent.GasLimit,
			ExtraData:     hexutil.Bytes(extraData),
			Timestamp:     timestamp,
			Transactions:  b,
			BaseFeePerGas: baseFee.Uint64(),
		},
	}

	for _, edit := range edits {
		edit(reqBody)
	}

	// Try to propose a preconfirmation block
	res, err := resty.New().
		R().
		SetBody(reqBody).
		Post(s.preconfServerURL + "/preconfBlocks")
	s.Nil(err)
	log.Info("Preconfirmation block creation response", "body", res.String())
	return res
}
