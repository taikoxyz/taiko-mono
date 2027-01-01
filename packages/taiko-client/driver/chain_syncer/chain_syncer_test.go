package chainsyncer

import (
	"context"
	"math/big"
	"net/http/httptest"
	"os"
	"testing"
	"time"

	"github.com/ethereum-optimism/optimism/op-service/txmgr"
	"github.com/ethereum/go-ethereum"
	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/common/hexutil"
	"github.com/ethereum/go-ethereum/core"
	"github.com/ethereum/go-ethereum/core/types"
	"github.com/ethereum/go-ethereum/crypto"
	"github.com/ethereum/go-ethereum/params"
	gethrpc "github.com/ethereum/go-ethereum/rpc"
	"github.com/stretchr/testify/require"
	"github.com/stretchr/testify/suite"

	"github.com/taikoxyz/taiko-mono/packages/taiko-client/bindings/encoding"
	"github.com/taikoxyz/taiko-mono/packages/taiko-client/bindings/manifest"
	shastaBindings "github.com/taikoxyz/taiko-mono/packages/taiko-client/bindings/shasta"
	"github.com/taikoxyz/taiko-mono/packages/taiko-client/driver/chain_syncer/beaconsync"
	"github.com/taikoxyz/taiko-mono/packages/taiko-client/driver/state"
	"github.com/taikoxyz/taiko-mono/packages/taiko-client/internal/testutils"
	"github.com/taikoxyz/taiko-mono/packages/taiko-client/pkg/jwt"
	"github.com/taikoxyz/taiko-mono/packages/taiko-client/pkg/rpc"
	"github.com/taikoxyz/taiko-mono/packages/taiko-client/proposer"
	builder "github.com/taikoxyz/taiko-mono/packages/taiko-client/proposer/transaction_builder"
)

type ChainSyncerTestSuite struct {
	testutils.ClientTestSuite
	s               *L2ChainSyncer
	p               *proposer.Proposer
	proposalBuilder *builder.BlobTransactionBuilder
}

func (s *ChainSyncerTestSuite) SetupTest() {
	s.ClientTestSuite.SetupTest()

	state, err := state.New(context.Background(), s.RPCClient)
	s.Nil(err)

	s.s = New(
		context.Background(),
		s.RPCClient,
		state,
		false,
		s.ParseL1HttpURLFromEnv(),
		nil,
	)

	var (
		l1ProposerPrivKey = s.KeyFromEnv("L1_PROPOSER_PRIVATE_KEY")
		prop              = new(proposer.Proposer)
	)
	jwtSecret, err := jwt.ParseSecretFromFile(os.Getenv("JWT_SECRET"))
	s.Nil(err)

	s.Nil(prop.InitFromConfig(context.Background(), &proposer.Config{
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
	s.p = prop

	s.proposalBuilder = builder.NewBlobTransactionBuilder(
		s.RPCClient,
		common.HexToAddress(os.Getenv("INBOX")),
		common.HexToAddress(os.Getenv("L2_SUGGESTED_FEE_RECIPIENT")),
		1_000_000,
	)
}

func (s *ChainSyncerTestSuite) TestPreconfImportsPendingOnStart() {
	// The preconf import gate must start closed, so that a driver restart landing
	// between a beacon sync and the first event sync insertion can not re-open
	// imports while the head L1 origin base is still missing.
	s.True(s.s.preconfImportsPending)
}

func (s *ChainSyncerTestSuite) TestSync() {
	s.Nil(s.s.Sync())
}

func TestChainDataStillSyncing(t *testing.T) {
	tests := []struct {
		name     string
		progress *ethereum.SyncProgress
		want     bool
	}{
		{"notSyncing", nil, false},
		{"blockDownloadInProgress", &ethereum.SyncProgress{CurrentBlock: 1, HighestBlock: 2}, true},
		{"stateHealInProgress", &ethereum.SyncProgress{CurrentBlock: 2, HighestBlock: 2, HealingTrienodes: 5}, true},
		{"bytecodeHealInProgress", &ethereum.SyncProgress{CurrentBlock: 2, HighestBlock: 2, HealingBytecode: 1}, true},
		{
			"txIndexBackfillOnly",
			&ethereum.SyncProgress{CurrentBlock: 2, HighestBlock: 2, TxIndexRemainingBlocks: 100},
			false,
		},
		{
			"stateIndexBackfillOnly",
			&ethereum.SyncProgress{CurrentBlock: 2, HighestBlock: 2, StateIndexRemaining: 7},
			false,
		},
		{"chainDataComplete", &ethereum.SyncProgress{CurrentBlock: 2, HighestBlock: 2}, false},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			require.Equal(t, tt.want, chainDataStillSyncing(tt.progress))
		})
	}
}

func TestSyncPostponesEventSyncWhileExecutionEngineSyncing(t *testing.T) {
	l2Client := newSyncingEthClient(t)
	tracker := beaconsync.NewSyncProgressTracker(l2Client)
	tracker.UpdateMeta(common.Big1)

	syncer := &L2ChainSyncer{
		ctx:             context.Background(),
		rpc:             &rpc.Client{L2: l2Client},
		progressTracker: tracker,
	}

	require.NoError(t, syncer.Sync())
	require.True(t, tracker.Triggered())
	require.False(t, tracker.Finished())
}

// syncingEL is an L2 execution engine that is still downloading blocks.
type syncingEL struct{}

func (syncingEL) ChainId() hexutil.Uint64 { return 1 }

func (syncingEL) Syncing() map[string]hexutil.Uint64 {
	return map[string]hexutil.Uint64{"startingBlock": 0, "currentBlock": 1, "highestBlock": 2}
}

func newSyncingEthClient(t *testing.T) *rpc.EthClient {
	t.Helper()

	server := gethrpc.NewServer()
	t.Cleanup(server.Stop)
	require.NoError(t, server.RegisterName("eth", syncingEL{}))
	endpoint := httptest.NewServer(server)
	t.Cleanup(endpoint.Close)

	client, err := rpc.NewEthClient(context.Background(), endpoint.URL, time.Second)
	require.NoError(t, err)
	return client
}

func TestShouldEnablePreconfImportsAfterEventSync(t *testing.T) {
	tests := []struct {
		name                string
		headL1OriginWritten bool
		nextProposalID      *big.Int
		expected            bool
	}{
		{
			name:                "ready when head L1 origin exists",
			headL1OriginWritten: true,
			nextProposalID:      common.Big2,
			expected:            true,
		},
		{
			name:                "ready before first proposal",
			headL1OriginWritten: false,
			nextProposalID:      common.Big1,
			expected:            true,
		},
		{
			name:                "not ready without head L1 origin after proposals exist",
			headL1OriginWritten: false,
			nextProposalID:      common.Big2,
			expected:            false,
		},
		{
			name:                "not ready without any signal",
			headL1OriginWritten: false,
			nextProposalID:      nil,
			expected:            false,
		},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			if got := shouldEnablePreconfImports(tt.headL1OriginWritten, tt.nextProposalID); got != tt.expected {
				t.Fatalf("expected %v, got %v", tt.expected, got)
			}
		})
	}
}

func (s *ChainSyncerTestSuite) TestAheadOfProtocolVerifiedHead() {
	s.True(s.s.AheadOfHeadToSync(0))
}

func (s *ChainSyncerTestSuite) TestShastaInvalidBlobs() {
	head, err := s.RPCClient.L2.BlockByNumber(context.Background(), nil)
	s.Nil(err)

	protocolCfg, err := s.RPCClient.ShastaClients.Inbox.GetConfig(nil)
	s.Nil(err)

	l1StateRoot, l1Height, err := s.RPCClient.GetSyncedL1SnippetFromAnchor(head.Transactions()[0])
	s.Nil(err)
	s.NotEqual(common.Hash{}, l1StateRoot)
	s.Equal(common.HexToAddress(os.Getenv("L2_SUGGESTED_FEE_RECIPIENT")), head.Coinbase())
	s.NotZero(l1Height)

	txCandidate, err := s.proposalBuilder.Build(
		context.Background(),
		[]types.Transactions{{}},
	)
	s.Nil(err)
	b, err := builder.SplitToBlobs([]byte{0x1})
	s.Nil(err)
	txCandidate.Blobs = b
	s.Nil(s.p.SendTx(context.Background(), txCandidate))
	s.Nil(s.s.EventSyncer().ProcessL1Blocks(context.Background()))

	head2, err := s.RPCClient.L2.BlockByNumber(context.Background(), nil)
	s.Nil(err)
	s.Equal(head.NumberU64()+1, head2.NumberU64())
	s.Equal(1, len(head2.Transactions()))
	s.Equal(head.GasLimit(), head2.GasLimit())
	s.Less(head.Time(), head2.Time())
	s.Equal(crypto.PubkeyToAddress(s.KeyFromEnv("L1_PROPOSER_PRIVATE_KEY").PublicKey), head2.Coinbase())
	s.GreaterOrEqual(len(head.Extra()), 1)
	s.GreaterOrEqual(len(head2.Extra()), 1)
	s.Equal(head.Extra()[0], head2.Extra()[0])
	s.Equal(protocolCfg.BasefeeSharingPctg, core.DecodeShastaBasefeeSharingPctg(head2.Header().Extra))

	l1StateRoot2, l1Height2, err := s.RPCClient.GetSyncedL1SnippetFromAnchor(head2.Transactions()[0])
	s.Nil(err)
	s.NotZero(l1Height2)
	s.NotEqual(common.Hash{}, l1StateRoot2)
	s.Equal(l1Height, l1Height2)
}

func (s *ChainSyncerTestSuite) TestShastaValidBlobs() {
	head, err := s.RPCClient.L2.BlockByNumber(context.Background(), nil)
	s.Nil(err)

	l1StateRoot, l1Height, err := s.RPCClient.GetSyncedL1SnippetFromAnchor(head.Transactions()[0])
	s.Nil(err)
	s.NotEqual(common.Hash{}, l1StateRoot)

	protocolCfg, err := s.RPCClient.ShastaClients.Inbox.GetConfig(nil)
	s.Nil(err)

	txCandidate, err := s.proposalBuilder.Build(
		context.Background(),
		[]types.Transactions{{}},
	)
	s.Nil(err)
	s.Nil(s.p.SendTx(context.Background(), txCandidate))
	s.Nil(s.s.EventSyncer().ProcessL1Blocks(context.Background()))

	head2, err := s.RPCClient.L2.BlockByNumber(context.Background(), nil)
	s.Nil(err)
	s.Equal(head.NumberU64()+1, head2.NumberU64())
	s.Equal(1, len(head2.Transactions()))
	s.Equal(head.GasLimit(), head2.GasLimit())
	s.Less(head.Time(), head2.Time())
	s.Equal(head.Coinbase(), head2.Coinbase())
	s.Equal(head.Extra()[0], head2.Extra()[0])
	s.Equal(protocolCfg.BasefeeSharingPctg, core.DecodeShastaBasefeeSharingPctg(head2.Header().Extra))

	l1StateRoot2, l1Height2, err := s.RPCClient.GetSyncedL1SnippetFromAnchor(head2.Transactions()[0])
	s.Nil(err)
	s.NotEqual(common.Hash{}, l1StateRoot2)
	s.NotZero(l1Height2)
	s.Less(l1Height, l1Height2)
}

func (s *ChainSyncerTestSuite) TestShastaProposalWithOneBlobAndMultipleBlocks() {
	head1, err := s.RPCClient.L2.BlockByNumber(context.Background(), nil)
	s.Nil(err)

	nonce, err := s.RPCClient.L2.NonceAt(context.Background(), s.TestAddr, nil)
	s.Nil(err)

	batches := 5
	txBatch := make([]types.Transactions, batches)

	for i := 0; i < batches; i++ {
		testTx, err := testutils.AssembleTestTx(
			s.RPCClient.L2,
			s.TestAddrPrivKey,
			nonce,
			&s.TestAddr,
			common.Big1,
			nil,
		)
		s.Nil(err)
		txBatch[i] = types.Transactions{testTx}
		nonce++
	}

	l1Head, err := s.RPCClient.L1.BlockByNumber(context.Background(), nil)
	s.Nil(err)

	// Make the proposal block timestamp reach the final manifest block timestamp.
	s.SetNextBlockTimestamp(l1Head.Time() + uint64(batches) - 1)

	txCandidate, err := s.proposalBuilder.Build(
		context.Background(),
		txBatch,
	)
	s.Nil(err)
	s.Nil(s.p.SendTx(context.Background(), txCandidate))
	s.Nil(s.s.EventSyncer().ProcessL1Blocks(context.Background()))

	for i := 1; i <= batches; i++ {
		head, err := s.RPCClient.L2.BlockByNumber(
			context.Background(),
			new(big.Int).SetUint64(head1.Number().Uint64()+uint64(i)),
		)
		s.Nil(err)
		s.Equal(2, len(head.Transactions()))
		s.Equal(txBatch[i-1][0].Hash(), head.Transactions()[1].Hash())
	}
}

func (s *ChainSyncerTestSuite) TestShastaProposalsWithForcedInclusion() {
	s.proposeWithForcedInclusion(1)
}

// A forced inclusion with more than one block becomes a default block, and the normal source after it stays.
func (s *ChainSyncerTestSuite) TestShastaProposalsWithInvalidForcedInclusion() {
	s.proposeWithForcedInclusion(2)
}

func (s *ChainSyncerTestSuite) proposeWithForcedInclusion(forcedBlocks int) {
	head, err := s.RPCClient.L2.BlockByNumber(context.Background(), nil)
	s.Nil(err)

	nonce, err := s.RPCClient.L2.NonceAt(context.Background(), s.TestAddr, nil)
	s.Nil(err)

	forcedTxs := make(types.Transactions, forcedBlocks)
	sourceManifest := &manifest.DerivationSourceManifest{}
	for i := range forcedTxs {
		forcedTxs[i], err = testutils.AssembleTestTx(
			s.RPCClient.L2,
			s.TestAddrPrivKey,
			nonce+uint64(i),
			&s.TestAddr,
			common.Big1,
			nil,
		)
		s.Nil(err)
		sourceManifest.Blocks = append(sourceManifest.Blocks, &manifest.BlockManifest{
			Coinbase:          s.TestAddr,
			AnchorBlockNumber: head.NumberU64(),
			GasLimit:          head.GasLimit(),
			Transactions:      types.Transactions{forcedTxs[i]},
		})
	}

	derivationSourceManifestBytes, err := builder.EncodeSourceManifest(sourceManifest)
	s.Nil(err)

	b, err := builder.SplitToBlobs(derivationSourceManifestBytes)
	s.Nil(err)

	inbox := common.HexToAddress(os.Getenv("INBOX"))
	config, err := s.RPCClient.ShastaClients.Inbox.GetConfig(nil)
	s.Nil(err)
	data, err := encoding.ShastaInboxABI.Pack("saveForcedInclusion", shastaBindings.LibBlobsBlobReference{
		BlobStartIndex: 0,
		NumBlobs:       1,
		Offset:         common.Big0,
	})
	s.Nil(err)
	s.Nil(s.p.SendTx(context.Background(), &txmgr.TxCandidate{
		To:     &inbox,
		TxData: data,
		Blobs:  b,
		Value: new(big.Int).Mul(
			new(big.Int).SetUint64(config.ForcedInclusionFeeInGwei), new(big.Int).SetUint64(params.GWei)),
	}))

	// Forced inclusion is prepended ahead of the normal source and will consume
	// the first post-parent timestamp slot, so advance L1 once before building
	// the proposer source manifest.
	l1Head, err := s.RPCClient.L1.BlockByNumber(context.Background(), nil)
	s.Nil(err)
	s.SetNextBlockTimestamp(l1Head.Time() + 1)
	s.L1Mine()

	txCandidate, err := s.proposalBuilder.Build(
		context.Background(),
		[]types.Transactions{{}},
	)
	s.Nil(err)
	txCandidate.GasLimit = 0
	s.Nil(s.p.SendTx(context.Background(), txCandidate))
	s.Nil(s.s.EventSyncer().ProcessL1Blocks(context.Background()))

	head2, err := s.RPCClient.L2.BlockByNumber(context.Background(), nil)
	s.Nil(err)
	s.Equal(head.NumberU64()+2, head2.NumberU64())
	s.Equal(1, len(head2.Transactions()))
	s.Equal(common.HexToAddress(os.Getenv("L2_SUGGESTED_FEE_RECIPIENT")), head2.Coinbase())

	forcedIncludedHeader1, err := s.RPCClient.L2.BlockByNumber(
		context.Background(),
		new(big.Int).SetUint64(head.NumberU64()+1),
	)
	s.Nil(err)
	s.Equal(head2.NumberU64()-1, forcedIncludedHeader1.NumberU64())
	if forcedBlocks == 1 {
		s.Equal(2, len(forcedIncludedHeader1.Transactions()))
		s.Equal(forcedTxs[0].Hash(), forcedIncludedHeader1.Transactions()[1].Hash())
	} else {
		s.Equal(1, len(forcedIncludedHeader1.Transactions()))
	}
	s.Equal(crypto.PubkeyToAddress(s.KeyFromEnv("L1_PROPOSER_PRIVATE_KEY").PublicKey), forcedIncludedHeader1.Coinbase())
	s.NotEqual(s.TestAddr, forcedIncludedHeader1.Coinbase())
	s.Greater(head2.Header().Time, forcedIncludedHeader1.Header().Time)

	// The queue is empty now, so the next proposal has one block, on top of both blocks of this one.
	s.L1Mine()
	s.Nil(s.p.ProposeTxLists(context.Background(), []types.Transactions{{}}))
	s.Nil(s.s.EventSyncer().ProcessL1Blocks(context.Background()))

	head3, err := s.RPCClient.L2.BlockByNumber(context.Background(), nil)
	s.Nil(err)
	s.Equal(head2.Hash(), head3.ParentHash())
	s.Equal(1, len(head3.Transactions()))
}

func TestChainSyncerTestSuite(t *testing.T) {
	suite.Run(t, new(ChainSyncerTestSuite))
}
