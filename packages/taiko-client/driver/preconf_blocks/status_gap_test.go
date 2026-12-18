package preconfblocks

import (
	"encoding/json"
	"math/big"
	"net/http"
	"net/http/httptest"
	"testing"
	"time"

	"github.com/ethereum-optimism/optimism/op-service/eth"
	"github.com/ethereum/go-ethereum/common"
	"github.com/labstack/echo/v4"
	"github.com/stretchr/testify/require"

	"github.com/taikoxyz/taiko-mono/packages/taiko-client/bindings/encoding"
	"github.com/taikoxyz/taiko-mono/packages/taiko-client/bindings/metadata"
	shastaBindings "github.com/taikoxyz/taiko-mono/packages/taiko-client/bindings/shasta"
	"github.com/taikoxyz/taiko-mono/packages/taiko-client/pkg/rpc"
)

func newStatusTestServer(head uint64) *PreconfBlockAPIServer {
	s := &PreconfBlockAPIServer{
		rpc:            new(rpc.Client),
		envelopesCache: newEnvelopeQueue(),
		pendingGossip:  make(map[common.Hash]pendingGossip),
	}
	s.setUnsafeHead(head)
	return s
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
	s.trackPendingGossip(cache(400, now), "remote")
	s.trackPendingGossip(cache(500, now-l1EpochSeconds), "remote")
	s.trackPendingGossip(cache(600, now+2*l1SlotSeconds), "remote")
	cache(700, now)
	require.Equal(t, uint64(460), height())

	s.updateHighestUnsafeL2Payload(350)
	require.Equal(t, uint64(460), height())
	s.updateHighestUnsafeL2Payload(460)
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
	proposal := func(lastBlockID uint64, reorged bool) *encoding.LastSeenProposal {
		return &encoding.LastSeenProposal{
			TaikoProposalMetaData: metadata.NewTaikoProposalMetadataShasta(
				&shastaBindings.ShastaInboxClientProposed{Id: big.NewInt(1)}, uint64(time.Now().Unix()),
			),
			PreconfChainReorged: reorged,
			LastBlockID:         lastBlockID,
		}
	}

	s.recordLatestSeenProposal(proposal(461, false))
	s.recordLatestSeenProposal(proposal(458, true))
	require.Equal(t, uint64(460), reportedHead(t, s))
}
