package preconfblocks

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"math"
	"math/big"
	"net/http"
	"net/http/httptest"
	"os"
	"reflect"
	"testing"
	"time"

	"github.com/ethereum-optimism/optimism/op-service/eth"
	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/core/types"
	"github.com/ethereum/go-ethereum/log"
	"github.com/labstack/echo/v4"
	"github.com/libp2p/go-libp2p/core/peer"
	"github.com/stretchr/testify/require"
	"github.com/stretchr/testify/suite"

	"github.com/taikoxyz/taiko-mono/packages/taiko-client/internal/testutils"
	"github.com/taikoxyz/taiko-mono/packages/taiko-client/pkg/preconf"
	"github.com/taikoxyz/taiko-mono/packages/taiko-client/pkg/rpc"
	"github.com/taikoxyz/taiko-mono/packages/taiko-client/pkg/utils"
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

func TestHighestKnownUnsafeL2PayloadBlockID(t *testing.T) {
	newEnvelope := func(id, timestamp uint64) *eth.ExecutionPayloadEnvelope {
		return &eth.ExecutionPayloadEnvelope{ExecutionPayload: &eth.ExecutionPayload{
			BlockNumber: eth.Uint64Quantity(id),
			BlockHash:   common.BytesToHash(testutils.RandomBytes(32)),
			ParentHash:  common.BytesToHash(testutils.RandomBytes(32)),
			Timestamp:   eth.Uint64Quantity(timestamp),
			ExtraData:   []byte{0, 0, 0, 0, 0, 0, 1},
		}}
	}
	server := &PreconfBlockAPIServer{envelopesCache: newEnvelopeQueue()}
	server.highestUnsafeL2PayloadBlockID.Store(10)
	start := time.Now()
	at := func(seconds int) time.Time { return start.Add(time.Duration(seconds) * time.Second) }
	known := func(seconds int) uint64 {
		return server.highestKnownUnsafeL2PayloadBlockID(context.Background(), at(seconds))
	}

	server.cacheUnattachedGossip(newEnvelope(16, 116), "", at(0))
	require.Equal(t, uint64(10), known(0))

	block15, block12 := newEnvelope(15, 115), newEnvelope(12, 112)
	server.cacheUnattachedGossip(block15, "peer", at(0))
	server.cacheUnattachedGossip(block15, "peer", at(90))
	server.cacheUnattachedGossip(block12, "peer", at(110))
	require.Equal(t, uint64(15), known(110))
	require.Equal(t, uint64(12), known(121))
	require.Equal(t, uint64(10), known(230))

	server.chainSyncer = &stubPreconfBlockChainSyncer{err: &preconf.BlockHashMismatchError{
		BlockID:  12,
		Expected: block12.ExecutionPayload.BlockHash,
	}}
	envelopes := []*preconf.Envelope{envelopeFromMessage(block12)}
	_, err := server.insertPreconfBlocksFromEnvelopes(context.Background(), envelopes, true)
	require.Error(t, err)
	require.Equal(t, uint64(10), known(121))

	server.highestUnsafeL2PayloadBlockID.Store(19)
	require.Equal(t, uint64(19), known(300))

	// A response caches a block before its gossip arrives.
	block21 := newEnvelope(21, 142)
	server.tryPutEnvelopeIntoCache(block21, "peer")
	require.Equal(t, uint64(19), known(300))

	server.cacheUnattachedGossip(block21, "peer", at(300))
	require.Equal(t, uint64(21), known(300))

	// Backfilling missing ancestors through responses turns the whole envelope cache over within the TTL.
	server.cacheUnattachedGossip(newEnvelope(22, 143), "peer", at(300))
	for range maxTrackedPayloads {
		server.tryPutEnvelopeIntoCache(newEnvelope(11, 111), "peer")
	}
	require.Equal(t, uint64(22), known(300))
}

func TestLateGossipKeepsCacheOrder(t *testing.T) {
	newEnvelope := func(id uint64, parentHash common.Hash) *eth.ExecutionPayloadEnvelope {
		return &eth.ExecutionPayloadEnvelope{ExecutionPayload: &eth.ExecutionPayload{
			BlockNumber: eth.Uint64Quantity(id),
			BlockHash:   testutils.RandomHash(),
			ParentHash:  parentHash,
			Timestamp:   eth.Uint64Quantity(100 + id),
			ExtraData:   []byte{0, 0, 0, 0, 0, 0, 1},
		}}
	}
	server := &PreconfBlockAPIServer{envelopesCache: newEnvelopeQueue()}
	block10, block11 := newEnvelope(10, testutils.RandomHash()), newEnvelope(11, testutils.RandomHash())

	// Before the server is sync-ready, a response caches block 10, then gossip delivers block 11 and a late
	// copy of block 10.
	server.tryPutEnvelopeIntoCache(block10, "peer")
	server.cacheUnattachedGossip(block11, "peer", time.Now())
	server.cacheUnattachedGossip(block10, "peer", time.Now())

	// ImportPendingBlocksFromCache replays only this envelope, and derivation may already cover block 10.
	require.Equal(t, block11.ExecutionPayload.BlockNumber, server.envelopesCache.getLatestEnvelope().Payload.BlockNumber)

	// Block 11 of a second chain is missing. A response caches its child A, then gossip delivers a sibling B
	// and a late copy of A.
	parentHash := testutils.RandomHash()
	childA, childB := newEnvelope(12, parentHash), newEnvelope(12, parentHash)
	server.tryPutEnvelopeIntoCache(childA, "peer")
	server.cacheUnattachedGossip(childB, "peer", time.Now())
	server.cacheUnattachedGossip(childA, "peer", time.Now())

	// ImportChildBlocksFromCache imports the first of equally long forks, which the late copy must not change.
	children := server.envelopesCache.getChildren(11, parentHash)
	require.Len(t, children, 1)
	require.Equal(t, childB.ExecutionPayload.BlockHash, children[0].Payload.BlockHash)
}

func TestUnattachedGossipFullStoreRecordsNewGossip(t *testing.T) {
	var records unattachedGossip
	start := time.Now()
	for i := range uint64(maxTrackedPayloads) {
		records.record(&eth.ExecutionPayload{BlockNumber: eth.Uint64Quantity(i), BlockHash: testutils.RandomHash()}, start)
	}

	// A full store of expired records forgets the record received first to make room.
	later := start.Add(unattachedPayloadTTL)
	records.record(&eth.ExecutionPayload{BlockNumber: 1000, BlockHash: testutils.RandomHash(), Timestamp: 1}, later)
	require.Equal(t, uint64(1000), records.highest(start, 0))
}

func TestUnattachedGossipReplayKeepsFirstReceipt(t *testing.T) {
	server := &PreconfBlockAPIServer{envelopesCache: newEnvelopeQueue()}
	server.highestUnsafeL2PayloadBlockID.Store(10)
	block := &eth.ExecutionPayloadEnvelope{ExecutionPayload: &eth.ExecutionPayload{
		BlockNumber: 12,
		BlockHash:   testutils.RandomHash(),
		ParentHash:  testutils.RandomHash(),
		Timestamp:   112,
		ExtraData:   []byte{0, 0, 0, 0, 0, 0, 1},
	}}
	start := time.Now()
	known := func(at time.Time) uint64 { return server.highestKnownUnsafeL2PayloadBlockID(context.Background(), at) }

	server.cacheUnattachedGossip(block, "peer", start)
	require.Equal(t, uint64(12), known(start))

	// op-node forgets a gossip message after 65 s and accepts the same block up to 11 times, so any peer can
	// deliver it again after its record has expired.
	replay := start.Add(unattachedPayloadTTL + time.Second)
	server.cacheUnattachedGossip(block, "peer", replay)
	require.Equal(t, uint64(10), known(replay))
}

type stubPreconfBlockChainSyncer struct {
	err error
}

func (s *stubPreconfBlockChainSyncer) InsertPreconfBlocksFromEnvelopes(
	context.Context,
	[]*preconf.Envelope,
	bool,
) ([]*types.Header, error) {
	return nil, s.err
}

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
// first envelope whose hash is in mismatched.
type recordingChainSyncer struct {
	mismatched map[common.Hash]bool
	inserted   []*preconf.Envelope
}

func (r *recordingChainSyncer) InsertPreconfBlocksFromEnvelopes(
	_ context.Context,
	envelopes []*preconf.Envelope,
	_ bool,
) ([]*types.Header, error) {
	for _, envelope := range envelopes {
		if r.mismatched[envelope.Payload.BlockHash] {
			return nil, fmt.Errorf(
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
	}
	return make([]*types.Header, len(envelopes)), nil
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

	syncer := &recordingChainSyncer{mismatched: map[common.Hash]bool{d3.Payload.BlockHash: true}}
	server := &PreconfBlockAPIServer{envelopesCache: newEnvelopeQueue(), chainSyncer: syncer}
	for _, envelope := range []*preconf.Envelope{a2, a3, d3} {
		server.envelopesCache.put(uint64(envelope.Payload.BlockNumber), envelope)
	}
	require.Equal(t, []*preconf.Envelope{a2, d3}, server.envelopesCache.getChildren(1, parent.Payload.BlockHash))

	require.NoError(t, server.ImportChildBlocksFromCache(context.Background(), parent))
	require.Equal(t, []*preconf.Envelope{a2, a3}, syncer.inserted)
	require.False(t, server.envelopesCache.hasExact(3, d3.Payload.BlockHash))
	require.Equal(t, uint64(3), server.highestUnsafeL2PayloadBlockID.Load())
}

// signedPayloadChainSyncer inserts envelopes in order, and fails with a block hash mismatch on the
// first envelope whose payload differs from the signed payload for its hash.
type signedPayloadChainSyncer struct {
	signed   map[common.Hash]eth.ExecutionPayload
	inserted []*preconf.Envelope
}

func (s *signedPayloadChainSyncer) InsertPreconfBlocksFromEnvelopes(
	_ context.Context,
	envelopes []*preconf.Envelope,
	_ bool,
) ([]*types.Header, error) {
	for _, envelope := range envelopes {
		if !reflect.DeepEqual(s.signed[envelope.Payload.BlockHash], *envelope.Payload) {
			return nil, &preconf.BlockHashMismatchError{
				BlockID:  uint64(envelope.Payload.BlockNumber),
				Expected: envelope.Payload.BlockHash,
				Actual:   common.Hash{0xff},
			}
		}
		s.inserted = append(s.inserted, envelope)
	}
	return make([]*types.Header, len(envelopes)), nil
}

func TestChildImportUsesGossipPayloadOverEarlierResponse(t *testing.T) {
	parent := &preconf.Envelope{Payload: &eth.ExecutionPayload{BlockNumber: 5, BlockHash: common.Hash{5}}}
	gossip := &eth.ExecutionPayloadEnvelope{ExecutionPayload: &eth.ExecutionPayload{
		BlockNumber: 6,
		BlockHash:   common.Hash{6},
		ParentHash:  parent.Payload.BlockHash,
		Timestamp:   106,
		ExtraData:   []byte{0, 0, 0, 0, 0, 0, 1},
	}}
	syncer := &signedPayloadChainSyncer{
		signed: map[common.Hash]eth.ExecutionPayload{gossip.ExecutionPayload.BlockHash: *gossip.ExecutionPayload},
	}
	server := &PreconfBlockAPIServer{envelopesCache: newEnvelopeQueue(), chainSyncer: syncer}
	server.highestUnsafeL2PayloadBlockID.Store(4)
	now := time.Now()

	// A response is signed over the block hash only, so any peer can send the hash with another payload
	// before the block's gossip arrives.
	response := *gossip.ExecutionPayload
	response.Timestamp = 107
	server.tryPutEnvelopeIntoCache(&eth.ExecutionPayloadEnvelope{ExecutionPayload: &response}, "peer")
	server.cacheUnattachedGossip(gossip, "peer", now)
	require.Equal(t, uint64(6), server.highestKnownUnsafeL2PayloadBlockID(context.Background(), now))

	// Block 5 arrives, so the import of cached block 6 must use the gossip payload.
	server.highestUnsafeL2PayloadBlockID.Store(5)
	require.NoError(t, server.ImportChildBlocksFromCache(context.Background(), parent))
	require.Equal(t, uint64(6), server.highestKnownUnsafeL2PayloadBlockID(context.Background(), now))
	require.Len(t, syncer.inserted, 1)
}

func TestMismatchedResponseKeepsGossipRecord(t *testing.T) {
	head := &preconf.Envelope{Payload: &eth.ExecutionPayload{BlockNumber: 4, BlockHash: common.Hash{4}}}
	gossip := &eth.ExecutionPayloadEnvelope{ExecutionPayload: &eth.ExecutionPayload{
		BlockNumber: 9,
		BlockHash:   common.Hash{9},
		ParentHash:  common.Hash{8},
		Timestamp:   109,
		ExtraData:   []byte{0, 0, 0, 0, 0, 0, 1},
	}}
	syncer := &signedPayloadChainSyncer{
		signed: map[common.Hash]eth.ExecutionPayload{gossip.ExecutionPayload.BlockHash: *gossip.ExecutionPayload},
	}
	server := &PreconfBlockAPIServer{envelopesCache: newEnvelopeQueue(), chainSyncer: syncer}
	server.highestUnsafeL2PayloadBlockID.Store(4)
	now := time.Now()

	server.cacheUnattachedGossip(gossip, "peer", now)
	require.Equal(t, uint64(9), server.highestKnownUnsafeL2PayloadBlockID(context.Background(), now))

	// A peer copies block 9's hash and hash signature into a response for block 5 on the local head.
	server.tryPutEnvelopeIntoCache(&eth.ExecutionPayloadEnvelope{ExecutionPayload: &eth.ExecutionPayload{
		BlockNumber: 5,
		BlockHash:   gossip.ExecutionPayload.BlockHash,
		ParentHash:  head.Payload.BlockHash,
		Timestamp:   105,
		ExtraData:   []byte{0, 0, 0, 0, 0, 0, 1},
	}}, "peer")
	require.NoError(t, server.ImportChildBlocksFromCache(context.Background(), head))
	require.Equal(t, uint64(9), server.highestKnownUnsafeL2PayloadBlockID(context.Background(), now))
	require.Empty(t, syncer.inserted)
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

func (s *PreconfBlockAPIServerTestSuite) TestStatusReportsUnattachablePayloadAsBehind() {
	head, err := s.RPCClient.L2.HeaderByNumber(context.Background(), nil)
	s.Nil(err)
	s.Equal(head.Number.Uint64(), s.status().HighestUnsafeL2PayloadBlockID)

	// The other operator kept sequencing while this node restarted, so the peer's block builds on a
	// parent this node never received.
	ahead := head.Number.Uint64() + 2
	block := &eth.ExecutionPayloadEnvelope{ExecutionPayload: &eth.ExecutionPayload{
		BlockNumber: eth.Uint64Quantity(ahead),
		BlockHash:   common.BytesToHash(testutils.RandomBytes(32)),
		ParentHash:  common.BytesToHash(testutils.RandomBytes(32)),
		Timestamp:   eth.Uint64Quantity(head.Time + 2),
		ExtraData:   []byte{0, 0, 0, 0, 0, 0, 1},
	}}

	// A response is signed over its block hash only, so its block number proves nothing until executed.
	quit, err := s.s.TryImportingPayload(context.Background(), nil, block, peer.ID("remote"), false)
	s.Nil(err)
	s.True(quit)
	s.Equal(head.Number.Uint64(), s.status().HighestUnsafeL2PayloadBlockID)

	// The gossip and response topics are consumed independently, so the same block's gossip can come second.
	quit, err = s.s.TryImportingPayload(context.Background(), nil, block, peer.ID("remote"), true)
	s.Nil(err)
	s.True(quit)

	// Catalyst only sequences when its L2 head equals this ID, so reporting the local head here
	// would let the operator build on a chain the network has already extended.
	s.Equal(ahead, s.status().HighestUnsafeL2PayloadBlockID)
}

func (s *PreconfBlockAPIServerTestSuite) TestStatusSkipsOlderGossipOnlyWhileBuiltBlockIsCanonical() {
	head, err := s.RPCClient.L2.HeaderByNumber(context.Background(), nil)
	s.Nil(err)
	gossip := func(id, timestamp uint64) {
		quit, err := s.s.TryImportingPayload(context.Background(), nil, &eth.ExecutionPayloadEnvelope{
			ExecutionPayload: &eth.ExecutionPayload{
				BlockNumber: eth.Uint64Quantity(id),
				BlockHash:   testutils.RandomHash(),
				ParentHash:  testutils.RandomHash(),
				Timestamp:   eth.Uint64Quantity(timestamp),
				ExtraData:   []byte{0, 0, 0, 0, 0, 0, 1},
			},
		}, peer.ID("remote"), true)
		s.Nil(err)
		s.True(quit)
	}

	// This node built the head, then a block from the branch it replaced arrives late.
	s.s.latestBuiltBlock.Store(head)
	gossip(head.Number.Uint64()+5, head.Time)
	s.Equal(head.Number.Uint64(), s.status().HighestUnsafeL2PayloadBlockID)

	// A P2P reorg replaced this node's block with another one at the same height.
	replaced := types.CopyHeader(head)
	replaced.Extra = append(replaced.Extra, 1)
	s.s.latestBuiltBlock.Store(replaced)
	s.Equal(head.Number.Uint64()+5, s.status().HighestUnsafeL2PayloadBlockID)

	// An L1 proposal rolled the chain back below this node's block.
	rolledBack := types.CopyHeader(head)
	rolledBack.Number = new(big.Int).Add(head.Number, common.Big1)
	s.s.latestBuiltBlock.Store(rolledBack)
	s.Equal(head.Number.Uint64()+5, s.status().HighestUnsafeL2PayloadBlockID)

	// While the built block is canonical, newer gossip still counts.
	s.s.latestBuiltBlock.Store(head)
	gossip(head.Number.Uint64()+6, head.Time+1)
	s.Equal(head.Number.Uint64()+6, s.status().HighestUnsafeL2PayloadBlockID)
}

// status returns the server's /status response.
func (s *PreconfBlockAPIServerTestSuite) status() Status {
	rec := httptest.NewRecorder()
	s.Nil(s.s.GetStatus(echo.New().NewContext(httptest.NewRequest(http.MethodGet, "/status", nil), rec)))

	var status Status
	s.Nil(json.Unmarshal(rec.Body.Bytes(), &status))
	return status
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
