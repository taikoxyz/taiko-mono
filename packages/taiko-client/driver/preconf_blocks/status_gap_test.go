package preconfblocks

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"testing"
	"time"

	"github.com/ethereum-optimism/optimism/op-service/eth"
	"github.com/ethereum/go-ethereum/common"
	"github.com/labstack/echo/v4"
	"github.com/stretchr/testify/require"

	"github.com/taikoxyz/taiko-mono/packages/taiko-client/pkg/rpc"
)

func TestStatusWhileWaitingForParent(t *testing.T) {
	s := &PreconfBlockAPIServer{rpc: new(rpc.Client), envelopesCache: newEnvelopeQueue()}
	s.setUnsafeHead(100)
	height := func() uint64 {
		rec := httptest.NewRecorder()
		req := httptest.NewRequest(http.MethodGet, "/status", nil)
		require.NoError(t, s.GetStatus(echo.New().NewContext(req, rec)))
		var status Status
		require.NoError(t, json.Unmarshal(rec.Body.Bytes(), &status))
		return status.HighestUnsafeL2PayloadBlockID
	}
	now := uint64(time.Now().Unix())
	cache := func(id, timestamp uint64) *eth.ExecutionPayload {
		payload := &eth.ExecutionPayload{
			BlockNumber: eth.Uint64Quantity(id),
			BlockHash:   common.Hash{byte(id)},
			Timestamp:   eth.Uint64Quantity(timestamp),
			ExtraData:   []byte{0, 0, 0, 0, 0, 0, 1},
		}
		s.tryPutEnvelopeIntoCache(&eth.ExecutionPayloadEnvelope{ExecutionPayload: payload}, "remote")
		return payload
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
	s.envelopesCache.remove(460, tip.BlockHash)
	require.Equal(t, uint64(400), height())
	s.updateHighestUnsafeL2Payload(400)
	require.Equal(t, uint64(400), height())
	s.updateHighestUnsafeL2Payload(99)
	require.Equal(t, uint64(99), height())
}
