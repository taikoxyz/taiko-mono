package preconfblocks

import (
	"context"
	"errors"
	"fmt"
	"math"
	"math/big"
	"net/http"
	"net/http/httptest"
	"os"
	"testing"
	"time"

	"github.com/ethereum-optimism/optimism/op-service/eth"
	"github.com/ethereum/go-ethereum"
	"github.com/ethereum/go-ethereum/accounts/abi/bind"
	"github.com/ethereum/go-ethereum/common"
	consensus "github.com/ethereum/go-ethereum/consensus/taiko"
	"github.com/ethereum/go-ethereum/core/rawdb"
	"github.com/ethereum/go-ethereum/core/types"
	"github.com/ethereum/go-ethereum/crypto"
	"github.com/ethereum/go-ethereum/trie"
	lru "github.com/hashicorp/golang-lru/v2"
	"github.com/labstack/echo/v4"
	"github.com/libp2p/go-libp2p/core/peer"
	"github.com/stretchr/testify/require"
	"github.com/stretchr/testify/suite"

	"github.com/taikoxyz/taiko-mono/packages/taiko-client/bindings/encoding"
	shastaBindings "github.com/taikoxyz/taiko-mono/packages/taiko-client/bindings/shasta"
	"github.com/taikoxyz/taiko-mono/packages/taiko-client/internal/testutils"
	"github.com/taikoxyz/taiko-mono/packages/taiko-client/pkg/preconf"
	"github.com/taikoxyz/taiko-mono/packages/taiko-client/pkg/rpc"
	"github.com/taikoxyz/taiko-mono/packages/taiko-client/pkg/utils"
	anchortxvalidator "github.com/taikoxyz/taiko-mono/packages/taiko-client/prover/anchor_tx_validator"
)

func TestValidateExecutionPayloadExtraData(t *testing.T) {
	server := new(PreconfBlockAPIServer)
	for _, tt := range []struct {
		name      string
		extraData eth.BytesMax32
		wantErr   string
	}{
		{"empty", nil, "invalid Shasta extra data length"},
		{"short", []byte{0, 0, 0, 0, 0, 1}, "invalid Shasta extra data length"},
		{"long", []byte{0, 0, 0, 0, 0, 0, 0, 1}, "invalid Shasta extra data length"},
		{"out of range", []byte{101, 0, 0, 0, 0, 0, 1}, "base fee sharing percentage"},
		{"minimum", []byte{0, 0, 0, 0, 0, 0, 1}, "only one transaction list is allowed"},
		{"maximum", []byte{100, 0, 0, 0, 0, 0, 1}, "only one transaction list is allowed"},
	} {
		t.Run(tt.name, func(t *testing.T) {
			err := server.ValidateExecutionPayload(&eth.ExecutionPayload{
				Timestamp:     1,
				FeeRecipient:  common.Address{1},
				GasLimit:      1,
				BaseFeePerGas: eth.Uint256Quantity{1},
				ExtraData:     tt.extraData,
			})
			require.ErrorContains(t, err, tt.wantErr)
		})
	}
}

func TestValidateP2PExecutionPayloadTxListSize(t *testing.T) {
	server := new(PreconfBlockAPIServer)
	newPayload := func(txList []byte) *eth.ExecutionPayload {
		compressed, err := utils.Compress(txList)
		require.NoError(t, err)

		return &eth.ExecutionPayload{
			Timestamp:     1,
			FeeRecipient:  common.Address{1},
			GasLimit:      1,
			BaseFeePerGas: eth.Uint256Quantity{1},
			ExtraData:     []byte{0, 0, 0, 0, 0, 0, 1},
			Transactions:  []eth.Data{compressed},
		}
	}

	var (
		remotePeer = peer.ID("remote")
		oversized  = newPayload(make([]byte, maxP2PDecompressedTxListBytes+1))
	)
	require.ErrorContains(t, server.validateP2PExecutionPayload(remotePeer, oversized), "exceeds")
	// Payloads built through the preconfirmation API keep the full transactions list, and so do
	// replays from the local cache, which can hold such payloads.
	require.ErrorContains(t, server.ValidateExecutionPayload(oversized), "invalid RLP bytes")
	require.ErrorContains(t, server.validateP2PExecutionPayload("", oversized), "invalid RLP bytes")

	require.ErrorContains(
		t,
		server.validateP2PExecutionPayload(remotePeer, newPayload([]byte{0xc0})),
		"empty transactions list",
	)
}

func TestTryPutEnvelopeIntoCacheRejectsInvalidExtraData(t *testing.T) {
	server := &PreconfBlockAPIServer{envelopesCache: newEnvelopeQueue()}
	hash := common.Hash{1}
	server.tryPutEnvelopeIntoCache(&eth.ExecutionPayloadEnvelope{
		ExecutionPayload: &eth.ExecutionPayload{
			BlockNumber: 1,
			BlockHash:   hash,
			ExtraData:   []byte{101, 0, 0, 0, 0, 0, 1},
		},
	}, "")
	require.False(t, server.envelopesCache.hasExact(1, hash))
}

// goldenTouchCaller answers every contract call with the golden touch address.
type goldenTouchCaller struct{ bind.ContractBackend }

func (goldenTouchCaller) CallContract(context.Context, ethereum.CallMsg, *big.Int) ([]byte, error) {
	return common.LeftPadBytes(consensus.GoldenTouchAccount.Bytes(), 32), nil
}

// newResponseTestServer creates a server that caches valid responses, since it is not ready to
// insert blocks.
func newResponseTestServer(t *testing.T) *PreconfBlockAPIServer {
	anchor, err := shastaBindings.NewShastaAnchor(common.Address{}, goldenTouchCaller{})
	require.NoError(t, err)
	validator, err := anchortxvalidator.New(
		common.Address{}, common.Big1, &rpc.Client{ShastaClients: &rpc.ShastaClients{Anchor: anchor}},
	)
	require.NoError(t, err)
	seen, err := lru.New[common.Hash, time.Time](maxTrackedPayloads)
	require.NoError(t, err)

	return &PreconfBlockAPIServer{
		anchorValidator:   validator,
		envelopesCache:    newEnvelopeQueue(),
		responseSeenCache: seen,
	}
}

// newPreconfResponse builds the response that a node sends for a block with an anchor transaction.
func newPreconfResponse(t *testing.T) *eth.ExecutionPayloadEnvelope {
	key, err := crypto.HexToECDSA(encoding.GoldenTouchPrivKey)
	require.NoError(t, err)
	anchorTx, err := types.SignNewTx(key, types.LatestSignerForChainID(common.Big1), &types.DynamicFeeTx{
		ChainID: common.Big1,
		To:      new(common.Address),
		Data:    encoding.ShastaAnchorABI.Methods["anchorV4"].ID,
	})
	require.NoError(t, err)

	txs := types.Transactions{anchorTx}
	block := types.NewBlockWithHeader(&types.Header{
		UncleHash:        types.EmptyUncleHash,
		Coinbase:         common.Address{1},
		Root:             common.Hash{2},
		TxHash:           types.DeriveSha(txs, trie.NewStackTrie(nil)),
		ReceiptHash:      common.Hash{3},
		Difficulty:       big.NewInt(4),
		Number:           big.NewInt(5),
		GasLimit:         46_000_000,
		GasUsed:          21_000,
		Time:             6,
		Extra:            []byte{0, 0, 0, 0, 0, 0, 1},
		BaseFee:          big.NewInt(7),
		WithdrawalsHash:  &types.EmptyWithdrawalsHash,
		BlobGasUsed:      new(uint64),
		ExcessBlobGas:    new(uint64),
		ParentBeaconRoot: new(common.Hash),
		RequestsHash:     &types.EmptyRequestsHash,
	}).WithBody(types.Body{Transactions: txs})

	response, err := blockToEnvelope(block, nil, nil, &[65]byte{1})
	require.NoError(t, err)
	return response
}

func TestImportPendingBlocksFromCacheWaitsForMessageHandlers(t *testing.T) {
	s := newResponseTestServer(t)
	block := newPreconfResponse(t).ExecutionPayload
	require.NoError(t, s.OnUnsafeL2Response(t.Context(), "", newPreconfResponse(t)))

	// A message handler holds the mutex while it changes the cache.
	s.mutex.Lock()
	imported := make(chan error, 1)
	go func() { imported <- s.ImportPendingBlocksFromCache(t.Context()) }()
	time.Sleep(50 * time.Millisecond)
	s.envelopesCache.remove(uint64(block.BlockNumber), block.BlockHash)
	s.mutex.Unlock()

	require.NoError(t, <-imported)
	require.Nil(t, s.envelopesCache.getLatestEnvelope())
}

func TestOnUnsafeL2ResponseIgnoresForcedInclusionFlag(t *testing.T) {
	s := newResponseTestServer(t)
	response, forcedInclusion := newPreconfResponse(t), true
	response.IsForcedInclusion = &forcedInclusion

	require.NoError(t, s.OnUnsafeL2Response(t.Context(), "", response))
	require.False(t, s.envelopesCache.getLatestEnvelope().IsForcedInclusion)
}

func TestImportChildBlocksFromCacheSkipsMismatchedEnvelope(t *testing.T) {
	newEnvelope := func(id uint64, hash, parentHash common.Hash) *preconf.Envelope {
		return &preconf.Envelope{Payload: &eth.ExecutionPayload{
			BlockNumber: eth.Uint64Quantity(id),
			BlockHash:   hash,
			ParentHash:  parentHash,
		}}
	}
	var (
		parent = newEnvelope(1, common.Hash{1}, common.Hash{})
		a2     = newEnvelope(2, common.Hash{2}, parent.Payload.BlockHash)
		a3     = newEnvelope(3, common.Hash{3}, a2.Payload.BlockHash)
		// Same chain length as a3, and cached last so it is the first longest chain found.
		d3 = newEnvelope(3, common.Hash{0xd3}, a2.Payload.BlockHash)
	)

	var inserted []*preconf.Envelope
	syncer := insertFunc(func(envelopes []*preconf.Envelope) ([]*types.Header, error) {
		var headers []*types.Header
		for _, envelope := range envelopes {
			if envelope == d3 {
				return headers, fmt.Errorf("failed to insert preconfirmation block 3: %w",
					&preconf.BlockHashMismatchError{BlockID: 3, Expected: d3.Payload.BlockHash})
			}
			inserted = append(inserted, envelope)
			headers = append(headers, &types.Header{Number: new(big.Int).SetUint64(uint64(envelope.Payload.BlockNumber))})
		}
		return headers, nil
	})
	server := &PreconfBlockAPIServer{envelopesCache: newEnvelopeQueue(), chainSyncer: syncer}
	for _, envelope := range []*preconf.Envelope{a2, a3, d3} {
		server.envelopesCache.put(envelope)
	}
	require.Equal(t, []*preconf.Envelope{a2, d3}, server.envelopesCache.getChildren(1, parent.Payload.BlockHash))

	require.NoError(t, server.ImportChildBlocksFromCache(context.Background(), parent))
	require.Equal(t, []*preconf.Envelope{a2, a3}, inserted)
	require.False(t, server.envelopesCache.hasExact(3, d3.Payload.BlockHash))
	require.True(t, server.envelopesCache.hasExact(2, a2.Payload.BlockHash))
	require.Equal(t, uint64(3), server.highestUnsafeL2PayloadBlockID)
}

func TestTryImportingPayloadCachesBlockThatSkipsAHeight(t *testing.T) {
	head := &types.Header{Number: big.NewInt(100), Difficulty: common.Big1, Extra: []byte{}}
	next := &types.Header{Number: big.NewInt(101), Difficulty: common.Big1, Extra: []byte{}, ParentHash: head.Hash()}
	s := newStatusTestServer(101)
	useStatusTestEL(t, s, 100, head, next)
	msg := &eth.ExecutionPayloadEnvelope{ExecutionPayload: &eth.ExecutionPayload{
		BlockNumber: 102,
		BlockHash:   common.Hash{0xb},
		ParentHash:  head.Hash(),
		ExtraData:   []byte{0, 0, 0, 0, 0, 0, 1},
	}}

	cached, err := s.TryImportingPayload(
		t.Context(), &rawdb.L1Origin{BlockID: head.Number, L2BlockHash: head.Hash()}, msg, "remote",
	)
	require.NoError(t, err)
	require.True(t, cached)
	require.True(t, s.envelopesCache.hasExact(102, msg.ExecutionPayload.BlockHash))
}

func TestTryImportingPayloadCachesChildOfUnimportedOrphan(t *testing.T) {
	head := &types.Header{Number: big.NewInt(100), Difficulty: common.Big1, Extra: []byte{}}
	next := &types.Header{Number: big.NewInt(101), Difficulty: common.Big1, Extra: []byte{}, ParentHash: head.Hash()}

	for _, tt := range []struct {
		name       string
		orphan     *eth.ExecutionPayload
		wantReplay bool
	}{
		{
			name:   "at head L1 origin",
			orphan: &eth.ExecutionPayload{BlockNumber: 100, BlockHash: common.Hash{0xa}, ParentHash: head.ParentHash},
		},
		{
			name:       "above head L1 origin",
			orphan:     &eth.ExecutionPayload{BlockNumber: 101, BlockHash: common.Hash{0xa}, ParentHash: head.Hash()},
			wantReplay: true,
		},
	} {
		t.Run(tt.name, func(t *testing.T) {
			s := newStatusTestServer(101)
			useStatusTestEL(t, s, 100, head, next)

			requests, err := lru.New[common.Hash, struct{}](maxTrackedPayloads)
			require.NoError(t, err)
			s.blockRequestsCache = requests
			var replayed []*preconf.Envelope
			s.chainSyncer = insertFunc(func(envelopes []*preconf.Envelope) ([]*types.Header, error) {
				replayed = envelopes
				return nil, errors.New("engine unavailable")
			})
			parent := &preconf.Envelope{Payload: tt.orphan}
			s.envelopesCache.put(parent)
			child := &eth.ExecutionPayloadEnvelope{ExecutionPayload: &eth.ExecutionPayload{
				BlockNumber: tt.orphan.BlockNumber + 1,
				BlockHash:   common.Hash{0xb},
				ParentHash:  tt.orphan.BlockHash,
				ExtraData:   []byte{0, 0, 0, 0, 0, 0, 1},
			}}

			cached, err := s.TryImportingPayload(
				t.Context(), &rawdb.L1Origin{BlockID: head.Number, L2BlockHash: head.Hash()}, child, "remote",
			)
			require.NoError(t, err)
			require.True(t, cached)
			require.True(t, s.envelopesCache.hasExact(
				uint64(child.ExecutionPayload.BlockNumber), child.ExecutionPayload.BlockHash,
			))
			if tt.wantReplay {
				require.Equal(t, []*preconf.Envelope{parent}, replayed)
			} else {
				require.Empty(t, replayed)
			}
			require.True(t, s.envelopesCache.hasExact(uint64(tt.orphan.BlockNumber), tt.orphan.BlockHash))
		})
	}
}

type PreconfBlockAPIServerTestSuite struct {
	testutils.ClientTestSuite
	s *PreconfBlockAPIServer
}

type stubTopicPeerLister struct {
	peers     []peer.ID
	lastTopic string
}

func (s *stubTopicPeerLister) ListPeers(topic string) []peer.ID {
	s.lastTopic = topic
	return s.peers
}

func (s *PreconfBlockAPIServerTestSuite) SetupTest() {
	s.ClientTestSuite.SetupTest()
	server, err := New(
		"*",
		nil,
		common.Address{},
		common.HexToAddress(os.Getenv("TAIKO_ANCHOR")),
		nil,
		s.RPCClient,
		nil,
	)
	s.Nil(err)
	s.s = server
}

func (s *PreconfBlockAPIServerTestSuite) TestCheckLookaheadHandover() {
	s.s.lookahead = &Lookahead{
		CurrRanges: []SlotRange{{Start: 0, End: 32}},
		NextRanges: []SlotRange{{Start: 32, End: 64}},
	}

	s.Nil(s.s.CheckLookaheadHandover(10))
	s.Nil(s.s.CheckLookaheadHandover(33))
	s.ErrorIs(s.s.CheckLookaheadHandover(64), errSlotOutsideSequencingWindow)
}

func (s *PreconfBlockAPIServerTestSuite) TestCanShutdown() {
	la := &Lookahead{CurrRanges: []SlotRange{{Start: 0, End: 24}}, NextRanges: []SlotRange{{Start: 24, End: 32}}}
	// Ranges entirely in the future, to exercise the imminence margin.
	laFuture := &Lookahead{
		CurrRanges: []SlotRange{{Start: 100, End: 124}},
		NextRanges: []SlotRange{{Start: 200, End: 208}},
	}

	for _, tt := range []struct {
		name       string
		lookahead  *Lookahead
		globalSlot uint64
		want       bool
	}{
		{"no ranges", new(Lookahead), 10, true},
		{"inside curr range", la, 10, false},
		{"first slot of curr range", la, 0, false},
		{"last slot of curr range", laFuture, 123, false},
		{"inside next range", la, 28, false},
		{"last slot of next range", la, 31, false},
		{"outside both ranges", la, 50, true},
		{"curr range starts beyond margin", laFuture, 100 - shutdownImminenceMarginSlots - 1, true},
		{"curr range starts at margin", laFuture, 100 - shutdownImminenceMarginSlots, false},
		{"just before curr range", laFuture, 99, false},
		{"next range starts at margin", laFuture, 200 - shutdownImminenceMarginSlots, false},
		{"between ranges, beyond margin", laFuture, 150, true},
		{"past all ranges", laFuture, 208, true},
	} {
		s.Run(tt.name, func() {
			s.s.lookahead = tt.lookahead
			s.Equal(tt.want, s.s.canShutdownLocked(tt.globalSlot))
		})
	}
}

func (s *PreconfBlockAPIServerTestSuite) TestJWTSkipPath() {
	cases := []struct {
		path string
		want bool
	}{
		{"/", true},
		{"/healthz", true},
		{"/status", true},
		{"/preconfBlocks", false},
		{"/ws", false},
		{"/anything-else", false},
		{"", false},
	}

	for _, tc := range cases {
		s.T().Run(tc.path, func(t *testing.T) {
			e := echo.New()
			req := httptest.NewRequest(http.MethodGet, "http://example.com"+tc.path, nil)
			rec := httptest.NewRecorder()
			c := e.NewContext(req, rec)
			c.SetPath(tc.path)
			s.Equal(tc.want, jwtSkipPath(c))
		})
	}
}

func (s *PreconfBlockAPIServerTestSuite) TestTryPutEnvelopeIntoCache() {
	totalCached := s.s.envelopesCache.totalCached
	isForcedInculsion := true
	peerID := new(peer.ID)

	msg := &eth.ExecutionPayloadEnvelope{
		ExecutionPayload: &eth.ExecutionPayload{
			BlockNumber: eth.Uint64Quantity(new(big.Int).SetBytes(testutils.RandomBytes(32)).Uint64()),
			BlockHash:   common.BytesToHash(testutils.RandomBytes(32)),
			ExtraData:   []byte{0, 0, 0, 0, 0, 0, 1},
		},
		Signature:         &[65]byte{},
		IsForcedInclusion: &isForcedInculsion,
	}

	s.s.tryPutEnvelopeIntoCache(msg, *peerID)
	s.Equal(totalCached+1, s.s.envelopesCache.totalCached)

	cached := s.s.envelopesCache.getLatestEnvelope()
	s.NotNil(cached)
	s.Equal(msg.ExecutionPayload.BlockNumber, cached.Payload.BlockNumber)
	s.Equal(msg.ExecutionPayload.BlockHash, cached.Payload.BlockHash)
	s.Equal(*msg.IsForcedInclusion, cached.IsForcedInclusion)
	s.Equal(msg.Signature, cached.Signature)

	s.s.tryPutEnvelopeIntoCache(msg, *peerID)
	s.Equal(totalCached+1, s.s.envelopesCache.totalCached)
}

func (s *PreconfBlockAPIServerTestSuite) TestImportMissingAncientsSkipsRequestWithoutTopicPeers() {
	topicPeers := new(stubTopicPeerLister) // Nobody is subscribed to the request topic.
	s.s.gossipSubTopicPeers = topicPeers

	progress, err := s.RPCClient.L2ExecutionEngineSyncProgress(context.Background())
	s.Nil(err)
	s.False(progress.IsSyncing())

	// Sit above the sync tip, so the very-old-block skip does not apply and the walk
	// actually reaches the publish path.
	tip := progress.HighestOriginBlockID.Uint64()
	s.Less(tip, math.MaxUint64-requestSyncMargin-1)

	parentHash := common.HexToHash("0x1234")
	envelope := &preconf.Envelope{Payload: &eth.ExecutionPayload{
		BlockNumber: eth.Uint64Quantity(tip + requestSyncMargin + 1),
		ParentHash:  parentHash,
	}}

	s.NotNil(s.s.ImportMissingAncientsFromCache(context.Background(), envelope, nil))

	// The publish was skipped, so the de-duplication slot must stay free: otherwise the
	// `Contains` check would short-circuit every later payload asking for the same parent.
	s.False(s.s.blockRequestsCache.Contains(parentHash))
	s.Equal(s.requestTopic(), topicPeers.lastTopic)
}

func (s *PreconfBlockAPIServerTestSuite) TestHasPreconfBlockRequestPeers() {
	topicPeers := &stubTopicPeerLister{peers: []peer.ID{"peer"}}
	s.s.gossipSubTopicPeers = topicPeers
	s.True(s.s.hasPreconfBlockRequestPeers())
	s.Equal(s.requestTopic(), topicPeers.lastTopic)
}

// requestTopic returns the preconfirmation block request topic for the test chain.
func (s *PreconfBlockAPIServerTestSuite) requestTopic() string {
	return fmt.Sprintf("/taiko/%s/0/requestPreconfBlocks", s.RPCClient.L2.ChainID.String())
}

func TestPreconfBlockAPIServerTestSuite(t *testing.T) {
	suite.Run(t, new(PreconfBlockAPIServerTestSuite))
}
