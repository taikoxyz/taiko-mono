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
	"github.com/ethereum/go-ethereum/log"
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

func TestOnUnsafeL2ResponseKeepsResponseThatMatchesItsHash(t *testing.T) {
	s := newResponseTestServer(t)
	block := newPreconfResponse(t).ExecutionPayload
	altered := newPreconfResponse(t)
	altered.ExecutionPayload.ParentHash = common.Hash{8}

	require.NoError(t, s.OnUnsafeL2Response(t.Context(), "", altered))
	require.True(t, s.envelopesCache.hasExact(uint64(block.BlockNumber), block.BlockHash))
	require.False(t, s.responseSeenCache.Contains(block.BlockHash))

	for _, response := range []*eth.ExecutionPayloadEnvelope{newPreconfResponse(t), altered} {
		require.NoError(t, s.OnUnsafeL2Response(t.Context(), "", response))
		require.Equal(t, block, s.envelopesCache.get(uint64(block.BlockNumber), block.BlockHash).Payload)
		require.True(t, s.responseSeenCache.Contains(block.BlockHash))
	}
}

func TestOnUnsafeL2ResponseKeepsThePositionOfAReplacedEnvelope(t *testing.T) {
	s := newResponseTestServer(t)
	altered := newPreconfResponse(t)
	altered.ExecutionPayload.ParentHash = common.Hash{8}
	next := newPreconfResponse(t)
	next.ExecutionPayload.BlockNumber++

	for _, response := range []*eth.ExecutionPayloadEnvelope{altered, next, newPreconfResponse(t)} {
		require.NoError(t, s.OnUnsafeL2Response(t.Context(), "", response))
	}
	require.Equal(t, next.ExecutionPayload, s.envelopesCache.getLatestEnvelope().Payload)
}

func TestOnUnsafeL2ResponseKeepsResponseWhenTheL2NodeFails(t *testing.T) {
	s := newResponseTestServer(t)
	block := newPreconfResponse(t).ExecutionPayload
	altered := newPreconfResponse(t)
	altered.ExecutionPayload.ParentHash = common.Hash{8}
	require.NoError(t, s.OnUnsafeL2Response(t.Context(), "", altered))

	el := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		_, err := fmt.Fprint(w, `{"jsonrpc":"2.0","id":1,"result":"0x1"}`)
		require.NoError(t, err)
	}))
	l2, err := rpc.NewEthClient(t.Context(), el.URL, 0)
	require.NoError(t, err)
	el.Close()
	s.syncReady, s.rpc = true, &rpc.Client{L2: l2}

	require.ErrorContains(
		t, s.OnUnsafeL2Response(t.Context(), "", newPreconfResponse(t)), "failed to fetch header by hash",
	)
	require.Equal(t, block, s.envelopesCache.get(uint64(block.BlockNumber), block.BlockHash).Payload)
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

type stubPreconfBlockChainSyncer struct {
	headers []*types.Header
	err     error
}

func (s *stubPreconfBlockChainSyncer) InsertPreconfBlocksFromEnvelopes(
	context.Context,
	[]*preconf.Envelope,
	bool,
) ([]*types.Header, error) {
	return s.headers, s.err
}

func (*stubPreconfBlockChainSyncer) WithoutInsertions(f func() error) error { return f() }

func TestInsertPreconfBlocksFromEnvelopesEvictsMismatchedEnvelope(t *testing.T) {
	mismatched := &preconf.Envelope{
		Payload: &eth.ExecutionPayload{BlockNumber: 2, BlockHash: common.Hash{2}},
	}
	other := &preconf.Envelope{
		Payload: &eth.ExecutionPayload{BlockNumber: 3, BlockHash: common.Hash{3}},
	}

	server := &PreconfBlockAPIServer{
		envelopesCache: newEnvelopeQueue(),
		chainSyncer: &stubPreconfBlockChainSyncer{err: fmt.Errorf(
			"failed to insert preconfirmation block 2: %w",
			&preconf.BlockHashMismatchError{BlockID: 2, Expected: common.Hash{2}, Actual: common.Hash{4}},
		)},
	}
	server.envelopesCache.put(2, mismatched)
	server.envelopesCache.put(3, other)

	_, err := server.insertPreconfBlocksFromEnvelopes(context.Background(), []*preconf.Envelope{mismatched, other}, true)
	var mismatch *preconf.BlockHashMismatchError
	require.ErrorAs(t, err, &mismatch)
	require.False(t, server.envelopesCache.hasExact(2, common.Hash{2}))
	require.True(t, server.envelopesCache.hasExact(3, common.Hash{3}))

	// Other insertion errors leave the cache unchanged.
	server.chainSyncer = &stubPreconfBlockChainSyncer{err: errors.New("engine unavailable")}
	_, err = server.insertPreconfBlocksFromEnvelopes(context.Background(), []*preconf.Envelope{other}, true)
	require.ErrorContains(t, err, "engine unavailable")
	require.True(t, server.envelopesCache.hasExact(3, common.Hash{3}))
}

// recordingChainSyncer inserts envelopes in order, and fails with a block hash mismatch on the
// first envelope whose hash is in mismatched, returning the headers inserted before it.
type recordingChainSyncer struct {
	mismatched map[common.Hash]bool
	inserted   []*preconf.Envelope
}

func (r *recordingChainSyncer) InsertPreconfBlocksFromEnvelopes(
	_ context.Context,
	envelopes []*preconf.Envelope,
	_ bool,
) ([]*types.Header, error) {
	var headers []*types.Header
	for _, envelope := range envelopes {
		if r.mismatched[envelope.Payload.BlockHash] {
			return headers, fmt.Errorf(
				"failed to insert preconfirmation block %d: %w",
				envelope.Payload.BlockNumber,
				&preconf.BlockHashMismatchError{
					BlockID:  uint64(envelope.Payload.BlockNumber),
					Expected: envelope.Payload.BlockHash,
					Actual:   common.Hash{0xff},
				},
			)
		}
		r.inserted = append(r.inserted, envelope)
		headers = append(headers, &types.Header{Number: new(big.Int).SetUint64(uint64(envelope.Payload.BlockNumber))})
	}
	return headers, nil
}

func (*recordingChainSyncer) WithoutInsertions(f func() error) error { return f() }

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

	syncer := &recordingChainSyncer{mismatched: map[common.Hash]bool{d3.Payload.BlockHash: true}}
	server := &PreconfBlockAPIServer{envelopesCache: newEnvelopeQueue(), chainSyncer: syncer}
	for _, envelope := range []*preconf.Envelope{a2, a3, d3} {
		server.envelopesCache.put(uint64(envelope.Payload.BlockNumber), envelope)
	}
	require.Equal(t, []*preconf.Envelope{a2, d3}, server.envelopesCache.getChildren(1, parent.Payload.BlockHash))

	require.NoError(t, server.ImportChildBlocksFromCache(context.Background(), parent))
	require.Equal(t, []*preconf.Envelope{a2, a3}, syncer.inserted)
	require.False(t, server.envelopesCache.hasExact(3, d3.Payload.BlockHash))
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
	txList, err := utils.Compress([]byte{0xc0})
	require.NoError(t, err)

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
			engine := httptest.NewServer(http.HandlerFunc(func(http.ResponseWriter, *http.Request) {
				t.Error("unexpected engine write before importing the cached parent")
			}))
			t.Cleanup(engine.Close)
			client, err := rpc.NewJWTEngineClient(engine.URL, common.Hash{1}.Hex())
			require.NoError(t, err)
			t.Cleanup(client.Close)
			s.rpc.L2Engine = client

			requests, err := lru.New[common.Hash, struct{}](maxTrackedPayloads)
			require.NoError(t, err)
			s.blockRequestsCache = requests
			var replayed []*preconf.Envelope
			s.chainSyncer = insertFunc(func(envelopes []*preconf.Envelope) ([]*types.Header, error) {
				replayed = envelopes
				return nil, errors.New("engine unavailable")
			})
			tt.orphan.Transactions = []eth.Data{txList}
			parent := &preconf.Envelope{Payload: tt.orphan}
			s.envelopesCache.put(uint64(tt.orphan.BlockNumber), parent)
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
	go func() {
		s.NotPanics(func() {
			log.Error("Start test preconfirmation block server", "error", s.s.Start(uint64(testutils.RandomPort())))
		})
	}()
}

func (s *PreconfBlockAPIServerTestSuite) TestCheckLookaheadHandover() {
	curr := common.HexToAddress("0xAAA0000000000000000000000000000000000000")
	next := common.HexToAddress("0xBBB0000000000000000000000000000000000000")

	la := &Lookahead{
		CurrOperator: curr,
		NextOperator: next,
		CurrRanges: []SlotRange{
			{Start: 0, End: 32}, // Full epoch 0
		},
		NextRanges: []SlotRange{
			{Start: 32, End: 64}, // Next epoch 1
		},
		UpdatedAt: time.Now().UTC(),
	}

	tests := []struct {
		name       string
		globalSlot uint64
		wantErr    error
	}{
		// Inside CurrRanges
		{name: "curr range early slot", globalSlot: 10, wantErr: nil},
		{name: "curr range at handover slot", globalSlot: 28, wantErr: nil},
		{name: "curr range after handover", globalSlot: 30, wantErr: nil},

		// Inside NextRanges (next epoch)
		{name: "next range next epoch", globalSlot: 33, wantErr: nil},

		// Slot outside all ranges
		{name: "outside all ranges", globalSlot: 70, wantErr: errSlotOutsideSequencingWindow},
	}

	for _, tt := range tests {
		s.T().Run(tt.name, func(t *testing.T) {
			s.s.lookahead = la
			s.s.rpc.L1Beacon = &rpc.BeaconClient{
				SlotsPerEpoch: 32,
			}

			s.Equal(tt.wantErr, s.s.CheckLookaheadHandover(tt.globalSlot))
		})
	}
}

func (s *PreconfBlockAPIServerTestSuite) TestCanShutdown() {
	curr := common.HexToAddress("0xAAA0000000000000000000000000000000000000")
	next := common.HexToAddress("0xBBB0000000000000000000000000000000000000")

	la := &Lookahead{
		CurrOperator: curr,
		NextOperator: next,
		CurrRanges:   []SlotRange{{Start: 0, End: 24}},
		NextRanges:   []SlotRange{{Start: 24, End: 32}},
		UpdatedAt:    time.Now().UTC(),
	}
	// Ranges entirely in the future, to exercise the imminence margin.
	laFuture := &Lookahead{
		CurrOperator: curr,
		NextOperator: next,
		CurrRanges:   []SlotRange{{Start: 100, End: 124}},
		NextRanges:   []SlotRange{{Start: 200, End: 208}},
		UpdatedAt:    time.Now().UTC(),
	}

	tests := []struct {
		name         string
		setLookahead bool
		setBeacon    bool
		lookahead    *Lookahead
		globalSlot   uint64
		want         bool
	}{
		{name: "lookahead nil → safe", setLookahead: false, setBeacon: true, globalSlot: 10, want: true},
		{name: "beacon nil → safe", setLookahead: true, setBeacon: false, globalSlot: 10, want: true},
		{name: "slot inside curr range → unsafe", setLookahead: true, setBeacon: true, globalSlot: 10, want: false},
		{name: "slot at curr range boundary start → unsafe", setLookahead: true, setBeacon: true, globalSlot: 0, want: false},
		{
			name:         "slot at curr range boundary end-1 → unsafe",
			setLookahead: true, setBeacon: true, globalSlot: 23, want: false,
		},
		{name: "slot inside next range → unsafe", setLookahead: true, setBeacon: true, globalSlot: 28, want: false},
		{
			name:         "slot at next range boundary end-1 → unsafe",
			setLookahead: true, setBeacon: true, globalSlot: 31, want: false,
		},
		{name: "slot outside both ranges → safe", setLookahead: true, setBeacon: true, globalSlot: 50, want: true},
		{
			name:         "curr range starts beyond margin → safe",
			setLookahead: true, setBeacon: true, lookahead: laFuture,
			globalSlot: 100 - shutdownImminenceMarginSlots - 1, want: true,
		},
		{
			name:         "curr range starts exactly at margin → unsafe",
			setLookahead: true, setBeacon: true, lookahead: laFuture,
			globalSlot: 100 - shutdownImminenceMarginSlots, want: false,
		},
		{
			name:         "slot just before curr range start → unsafe",
			setLookahead: true, setBeacon: true, lookahead: laFuture, globalSlot: 99, want: false,
		},
		{
			name:         "next range starts exactly at margin → unsafe",
			setLookahead: true, setBeacon: true, lookahead: laFuture,
			globalSlot: 200 - shutdownImminenceMarginSlots, want: false,
		},
		{
			name:         "between ranges, both beyond margin → safe",
			setLookahead: true, setBeacon: true, lookahead: laFuture, globalSlot: 150, want: true,
		},
		{
			name:         "past all ranges → safe",
			setLookahead: true, setBeacon: true, lookahead: laFuture, globalSlot: 208, want: true,
		},
	}

	for _, tt := range tests {
		s.T().Run(tt.name, func(t *testing.T) {
			if tt.setLookahead {
				if tt.lookahead != nil {
					s.s.lookahead = tt.lookahead
				} else {
					s.s.lookahead = la
				}
			} else {
				s.s.lookahead = nil
			}
			if tt.setBeacon {
				s.s.rpc.L1Beacon = &rpc.BeaconClient{SlotsPerEpoch: 32}
			} else {
				s.s.rpc.L1Beacon = nil
			}
			s.Equal(tt.want, s.s.CanShutdown(tt.globalSlot))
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
	s.s.gossipSubTopicPeers = nil
	s.False(s.s.hasPreconfBlockRequestPeers())

	s.s.gossipSubTopicPeers = new(stubTopicPeerLister)
	s.False(s.s.hasPreconfBlockRequestPeers())

	topicPeers := &stubTopicPeerLister{peers: []peer.ID{"peer"}}
	s.s.gossipSubTopicPeers = topicPeers
	s.True(s.s.hasPreconfBlockRequestPeers())
	s.Equal(s.requestTopic(), topicPeers.lastTopic)
}

// requestTopic returns the preconfirmation block request topic for the test chain.
func (s *PreconfBlockAPIServerTestSuite) requestTopic() string {
	return fmt.Sprintf("/taiko/%s/0/requestPreconfBlocks", s.RPCClient.L2.ChainID.String())
}

func (s *PreconfBlockAPIServerTestSuite) TestShutdown() {
	s.Nil(s.s.Shutdown(context.Background()))
}

func TestPreconfBlockAPIServerTestSuite(t *testing.T) {
	suite.Run(t, new(PreconfBlockAPIServerTestSuite))
}
