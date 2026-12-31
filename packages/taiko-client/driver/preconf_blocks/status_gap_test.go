package preconfblocks

import (
	"context"
	"encoding/json"
	"errors"
	"math/big"
	"net/http"
	"net/http/httptest"
	"testing"
	"time"

	"github.com/ethereum-optimism/optimism/op-service/eth"
	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/common/hexutil"
	"github.com/ethereum/go-ethereum/core/rawdb"
	"github.com/ethereum/go-ethereum/core/types"
	lru "github.com/hashicorp/golang-lru/v2"
	"github.com/labstack/echo/v4"
	"github.com/stretchr/testify/require"

	"github.com/taikoxyz/taiko-mono/packages/taiko-client/bindings/encoding"
	"github.com/taikoxyz/taiko-mono/packages/taiko-client/bindings/metadata"
	shastaBindings "github.com/taikoxyz/taiko-mono/packages/taiko-client/bindings/shasta"
	"github.com/taikoxyz/taiko-mono/packages/taiko-client/pkg/preconf"
	"github.com/taikoxyz/taiko-mono/packages/taiko-client/pkg/rpc"
)

type insertFunc func([]*preconf.Envelope) ([]*types.Header, error)

func (insert insertFunc) InsertPreconfBlocksFromEnvelopes(
	_ context.Context,
	envelopes []*preconf.Envelope,
	_ bool,
) ([]*types.Header, error) {
	return insert(envelopes)
}

func (insertFunc) WithoutInsertions(f func() error) error { return f() }

func newStatusTestServer(head uint64) *PreconfBlockAPIServer {
	s := &PreconfBlockAPIServer{
		rpc:            new(rpc.Client),
		envelopesCache: newEnvelopeQueue(),
		pendingGossip:  make(map[common.Hash]pendingGossip),
	}
	s.setUnsafeHead(head)
	return s
}

// useStatusTestEL points the server at an L2 engine that reports headL1Origin as its head L1
// origin and serves canonical headers by number.
func useStatusTestEL(t *testing.T, s *PreconfBlockAPIServer, headL1Origin uint64, canonical ...*types.Header) {
	el := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var req struct {
			ID     int
			Method string
			Params []json.RawMessage
		}
		if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
			t.Error(err)
			return
		}
		var result any
		switch req.Method {
		case "eth_chainId":
			result = "0x1"
		case "taiko_headL1Origin":
			result = &rawdb.L1Origin{BlockID: new(big.Int).SetUint64(headL1Origin)}
		case "eth_getBlockByNumber":
			var number hexutil.Uint64
			if err := json.Unmarshal(req.Params[0], &number); err != nil {
				t.Error(err)
				return
			}
			for _, header := range canonical {
				if header.Number.Uint64() == uint64(number) {
					result = header
				}
			}
		case "eth_getBlockByHash":
			var hash common.Hash
			if err := json.Unmarshal(req.Params[0], &hash); err != nil {
				t.Error(err)
				return
			}
			for _, header := range canonical {
				if header.Hash() == hash {
					result = header
				}
			}
		default:
			t.Errorf("unexpected RPC: %s", req.Method)
		}
		if err := json.NewEncoder(w).Encode(map[string]any{"jsonrpc": "2.0", "id": req.ID, "result": result}); err != nil {
			t.Error(err)
		}
	}))
	t.Cleanup(el.Close)
	l2, err := rpc.NewEthClient(t.Context(), el.URL, 0)
	require.NoError(t, err)
	t.Cleanup(l2.Client.Close)
	s.rpc.L2 = l2
}

func seenProposal(lastBlockID uint64, reorged bool) *encoding.LastSeenProposal {
	return &encoding.LastSeenProposal{
		TaikoProposalMetaData: metadata.NewTaikoProposalMetadataShasta(
			&shastaBindings.ShastaInboxClientProposed{Id: big.NewInt(1)}, uint64(time.Now().Unix()),
		),
		PreconfChainReorged: reorged,
		LastBlockID:         lastBlockID,
	}
}

func reportedHead(t *testing.T, s *PreconfBlockAPIServer) uint64 {
	rec := httptest.NewRecorder()
	req := httptest.NewRequest(http.MethodGet, "/status", nil)
	require.NoError(t, s.GetStatus(echo.New().NewContext(req, rec)))
	var status Status
	require.NoError(t, json.Unmarshal(rec.Body.Bytes(), &status))
	return status.HighestUnsafeL2PayloadBlockID
}

func cachePayload(s *PreconfBlockAPIServer, id uint64, hash common.Hash, timestamp uint64) *eth.ExecutionPayload {
	payload := &eth.ExecutionPayload{
		BlockNumber: eth.Uint64Quantity(id),
		BlockHash:   hash,
		Timestamp:   eth.Uint64Quantity(timestamp),
		ExtraData:   []byte{0, 0, 0, 0, 0, 0, 1},
	}
	s.tryPutEnvelopeIntoCache(&eth.ExecutionPayloadEnvelope{ExecutionPayload: payload}, "remote")
	return payload
}

func TestStatusWhileWaitingForParent(t *testing.T) {
	s := newStatusTestServer(100)
	height := func() uint64 { return reportedHead(t, s) }
	now := uint64(time.Now().Unix())
	cache := func(id, timestamp uint64) *eth.ExecutionPayload {
		return cachePayload(s, id, common.Hash{byte(id)}, timestamp)
	}

	tip := cache(460, now)
	s.trackPendingGossip(tip, "")
	require.Equal(t, uint64(100), height())
	s.trackPendingGossip(tip, "remote")
	older := cache(400, now)
	s.trackPendingGossip(older, "remote")
	s.trackPendingGossip(cache(500, now-l1EpochSeconds), "remote")
	s.trackPendingGossip(cache(600, now+2*l1SlotSeconds), "remote")
	cache(700, now)
	require.Equal(t, uint64(460), height())

	s.updateHighestUnsafeL2Payload(350)
	require.Equal(t, uint64(460), height())
	s.reachBlock(older.BlockHash, 400)
	s.reachBlock(tip.BlockHash, 460)
	require.Equal(t, uint64(460), height())
	s.updateHighestUnsafeL2Payload(99)
	require.Equal(t, uint64(99), height())
}

func TestStatusKeepsPendingGossipThroughCacheEvents(t *testing.T) {
	now := uint64(time.Now().Unix())
	for name, dropTip := range map[string]func(*PreconfBlockAPIServer, *eth.ExecutionPayload){
		"evicted by forged responses": func(s *PreconfBlockAPIServer, _ *eth.ExecutionPayload) {
			for i := range uint64(maxTrackedPayloads) {
				cachePayload(s, 10_000+i, common.Hash{0xff}, now)
			}
		},
		"removed on hash mismatch": func(s *PreconfBlockAPIServer, tip *eth.ExecutionPayload) {
			s.envelopesCache.remove(uint64(tip.BlockNumber), tip.BlockHash)
		},
	} {
		t.Run(name, func(t *testing.T) {
			s := newStatusTestServer(100)
			tip := cachePayload(s, 460, common.Hash{1}, now)
			s.trackPendingGossip(tip, "remote")
			require.Equal(t, uint64(460), reportedHead(t, s))

			dropTip(s, tip)
			require.Nil(t, s.envelopesCache.get(460, tip.BlockHash))
			require.Equal(t, uint64(460), reportedHead(t, s))
		})
	}
}

func TestStatusKeepsGossipReceivedBeforeRewind(t *testing.T) {
	s := newStatusTestServer(461)
	s.trackPendingGossip(cachePayload(s, 460, common.Hash{1}, uint64(time.Now().Unix())), "remote")
	require.Equal(t, uint64(461), reportedHead(t, s))

	s.updateHighestUnsafeL2Payload(458)
	require.Equal(t, uint64(460), reportedHead(t, s))
}

func TestStatusKeepsGossipThroughQueuedProposals(t *testing.T) {
	s := newStatusTestServer(459)
	s.trackPendingGossip(cachePayload(s, 460, common.Hash{1}, uint64(time.Now().Unix())), "remote")

	s.recordLatestSeenProposal(seenProposal(461, false))
	s.recordLatestSeenProposal(seenProposal(458, true))
	require.Equal(t, uint64(460), reportedHead(t, s))
}

// This node is on fork A up to 461a while fork B broadcast 460b. Importing 461a, or finding it
// canonical, retires only 461a: fork B may still replace this node's chain, as the rewind to 459
// does here.
func TestStatusRetiresOnlyBroadcastsThisNodeReached(t *testing.T) {
	for _, canonical := range []bool{false, true} {
		s := newStatusTestServer(460)
		now := uint64(time.Now().Unix())
		a460 := &types.Header{Number: big.NewInt(460), Difficulty: big.NewInt(1), Extra: []byte{}}
		a461 := &types.Header{Number: big.NewInt(461), Difficulty: big.NewInt(1), Extra: []byte{}, ParentHash: a460.Hash()}
		if canonical {
			useStatusTestEL(t, s, 458, a460, a461)
		} else {
			useStatusTestEL(t, s, 458, a460)
		}
		s.chainSyncer = &stubPreconfBlockChainSyncer{headers: []*types.Header{a461}}
		s.trackPendingGossip(cachePayload(s, 460, common.Hash{0xb0}, now), "remote")
		reached := cachePayload(s, 461, a461.Hash(), now)
		reached.ParentHash = a460.Hash()
		s.trackPendingGossip(reached, "remote")

		_, err := s.TryImportingPayload(t.Context(), nil, &eth.ExecutionPayloadEnvelope{ExecutionPayload: reached}, "remote")
		require.NoError(t, err)
		s.recordLatestSeenProposal(seenProposal(459, true))
		require.Equal(t, uint64(460), reportedHead(t, s), "canonical=%v", canonical)
	}
}

// A response for 461 pulls its cached parent 460 from the cache. 460 inserts and 461 fails, so
// nothing after the ancestor import publishes the head.
func TestStatusCoversImportedAncestorWhenItsChildFails(t *testing.T) {
	s := newStatusTestServer(459)
	parent := &types.Header{Number: big.NewInt(459), Difficulty: big.NewInt(1), Extra: []byte{}}
	ancestor := &types.Header{
		Number: big.NewInt(460), Difficulty: big.NewInt(1), Extra: []byte{}, ParentHash: parent.Hash(),
	}
	useStatusTestEL(t, s, 459, parent)
	var err error
	s.blockRequestsCache, err = lru.New[common.Hash, struct{}](maxTrackedPayloads)
	require.NoError(t, err)
	broadcast := cachePayload(s, 460, ancestor.Hash(), uint64(time.Now().Unix()))
	broadcast.ParentHash = parent.Hash()
	s.trackPendingGossip(broadcast, "remote")
	failed := errors.New("insert failed")
	s.chainSyncer = insertFunc(func(envelopes []*preconf.Envelope) ([]*types.Header, error) {
		if envelopes[0].Payload.BlockHash == ancestor.Hash() {
			return []*types.Header{ancestor}, nil
		}
		return nil, failed
	})
	child := &eth.ExecutionPayloadEnvelope{ExecutionPayload: &eth.ExecutionPayload{
		BlockNumber: 461, ParentHash: ancestor.Hash(), BlockHash: common.Hash{0x61},
	}}

	_, err = s.TryImportingPayload(
		t.Context(), &rawdb.L1Origin{BlockID: parent.Number, L2BlockHash: parent.Hash()}, child, "remote",
	)
	require.ErrorIs(t, err, failed)
	require.Equal(t, uint64(460), reportedHead(t, s))
}

// A cached ancestor batch inserts 460 and then fails at 461. The broadcast for 460 still retires, so
// a later rewind to 459 shows in /status.
func TestStatusRetiresAncestorsInsertedBeforeTheBatchFails(t *testing.T) {
	s := newStatusTestServer(459)
	parent := &types.Header{Number: big.NewInt(459), Difficulty: big.NewInt(1), Extra: []byte{}}
	inserted := &types.Header{
		Number: big.NewInt(460), Difficulty: big.NewInt(1), Extra: []byte{}, ParentHash: parent.Hash(),
	}
	useStatusTestEL(t, s, 459, parent)
	var err error
	s.blockRequestsCache, err = lru.New[common.Hash, struct{}](maxTrackedPayloads)
	require.NoError(t, err)
	now := uint64(time.Now().Unix())
	broadcast := cachePayload(s, 460, inserted.Hash(), now)
	broadcast.ParentHash = parent.Hash()
	s.trackPendingGossip(broadcast, "remote")
	mismatched := cachePayload(s, 461, common.Hash{0x61}, now)
	mismatched.ParentHash = inserted.Hash()
	s.chainSyncer = insertFunc(func(envelopes []*preconf.Envelope) ([]*types.Header, error) {
		require.Len(t, envelopes, 2)
		return []*types.Header{inserted}, &preconf.BlockHashMismatchError{
			BlockID: 461, Expected: mismatched.BlockHash, Actual: common.Hash{0xfe},
		}
	})
	child := &eth.ExecutionPayloadEnvelope{ExecutionPayload: &eth.ExecutionPayload{
		BlockNumber: 462, ParentHash: mismatched.BlockHash, BlockHash: common.Hash{0x62},
	}}

	_, err = s.TryImportingPayload(
		t.Context(), &rawdb.L1Origin{BlockID: parent.Number, L2BlockHash: parent.Hash()}, child, "remote",
	)
	require.NoError(t, err)
	require.Equal(t, uint64(460), reportedHead(t, s))
	s.recordLatestSeenProposal(seenProposal(459, true))
	require.Equal(t, uint64(459), reportedHead(t, s))
}

// The tracked head can lag blocks in the chain, for example while a proposal notice waits in the
// queue. A late broadcast for 460 then finds it covered by the head L1 origin, or canonical.
func TestStatusCoversRetiredGossipAboveTheTrackedHead(t *testing.T) {
	for _, headL1Origin := range []uint64{460, 458} {
		s := newStatusTestServer(458)
		parent := &types.Header{Number: big.NewInt(459), Difficulty: big.NewInt(1), Extra: []byte{}}
		inChain := &types.Header{
			Number: big.NewInt(460), Difficulty: big.NewInt(1), Extra: []byte{}, ParentHash: parent.Hash(),
		}
		useStatusTestEL(t, s, headL1Origin, parent, inChain)
		late := cachePayload(s, 460, inChain.Hash(), uint64(time.Now().Unix()))
		late.ParentHash = parent.Hash()
		s.trackPendingGossip(late, "remote")
		msg := &eth.ExecutionPayloadEnvelope{ExecutionPayload: late}

		if origin, err := s.checkMessageBlockNumber(t.Context(), msg); err == nil {
			_, err = s.TryImportingPayload(t.Context(), origin, msg, "remote")
			require.NoError(t, err)
		}
		require.Equal(t, uint64(460), reportedHead(t, s), "headL1Origin=%d", headL1Origin)
	}
}

// An L1 reorg replaced the proposal that this node derived up to 460. The sequencer derived the
// new chain first and broadcast 456 on it, while this node's head L1 origin still reads 460.
func TestStatusKeepsGossipFromAnUnderivedL1Chain(t *testing.T) {
	s := newStatusTestServer(465)
	now := uint64(time.Now().Unix())
	confirmed := &types.Header{Number: big.NewInt(458), Difficulty: big.NewInt(1), Extra: []byte{}}
	orphaned := &types.Header{Number: big.NewInt(456), Difficulty: big.NewInt(1), Extra: []byte{}}
	useStatusTestEL(t, s, 460, confirmed, orphaned)
	s.trackPendingGossip(cachePayload(s, 458, confirmed.Hash(), now), "remote")
	fresh := cachePayload(s, 456, common.Hash{0x56}, now)
	s.trackPendingGossip(fresh, "remote")

	_, err := s.checkMessageBlockNumber(t.Context(), &eth.ExecutionPayloadEnvelope{ExecutionPayload: fresh})
	require.Error(t, err)
	s.recordLatestSeenProposal(seenProposal(455, true))
	require.Equal(t, uint64(456), reportedHead(t, s))
}
