package rpc

import (
	"context"
	"errors"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/ethereum/go-ethereum/common/hexutil"
	gethrpc "github.com/ethereum/go-ethereum/rpc"
	"github.com/stretchr/testify/require"
)

type cleanupTestRPC struct {
	chainID func() (hexutil.Uint64, error)
}

func (s *cleanupTestRPC) ChainId() (hexutil.Uint64, error) {
	return s.chainID()
}

func (*cleanupTestRPC) Call(map[string]any, string) (hexutil.Bytes, error) {
	return nil, errors.New("inbox config unavailable")
}

func serveCleanupTestRPC(t *testing.T, service *cleanupTestRPC) (string, *atomic.Int32) {
	t.Helper()
	server := gethrpc.NewServer()
	require.NoError(t, server.RegisterName("eth", service))
	handler := server.WebsocketHandler(nil)
	var active atomic.Int32
	httpServer := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		active.Add(1)
		defer active.Add(-1)
		handler.ServeHTTP(w, r)
	}))
	t.Cleanup(httpServer.Close)
	t.Cleanup(server.Stop)
	return "ws" + strings.TrimPrefix(httpServer.URL, "http"), &active
}

func TestNewEthClientClosesConnectionWhenChainIDFails(t *testing.T) {
	endpoint, active := serveCleanupTestRPC(t, &cleanupTestRPC{
		chainID: func() (hexutil.Uint64, error) { return 0, errors.New("chain ID unavailable") },
	})
	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()

	client, err := NewEthClient(ctx, endpoint, time.Second)
	require.Nil(t, client)
	require.ErrorContains(t, err, "chain ID unavailable")
	require.Eventually(t, func() bool { return active.Load() == 0 }, time.Second, 10*time.Millisecond)
}

func TestNewClientClosesPartialClientsBetweenRetries(t *testing.T) {
	ctx, cancel := context.WithTimeout(t.Context(), 10*time.Second)
	defer cancel()
	var attempts atomic.Int32
	var l1ActiveAtRetry atomic.Int32
	l1URL, l1Active := serveCleanupTestRPC(t, &cleanupTestRPC{
		chainID: func() (hexutil.Uint64, error) { return 1, nil },
	})
	l2URL, l2Active := serveCleanupTestRPC(t, &cleanupTestRPC{
		chainID: func() (hexutil.Uint64, error) {
			if attempts.Add(1) == 2 {
				l1ActiveAtRetry.Store(l1Active.Load())
				cancel()
			}
			return 0, errors.New("L2 chain ID unavailable")
		},
	})

	client, err := NewClient(ctx, &ClientConfig{L1Endpoint: l1URL, L2Endpoint: l2URL, Timeout: time.Second})
	require.Nil(t, client)
	require.Error(t, err)
	require.EqualValues(t, 2, attempts.Load())
	require.EqualValues(t, 1, l1ActiveAtRetry.Load(), "the previous L1 connection survived into the retry")
	require.Eventually(t, func() bool { return l1Active.Load() == 0 && l2Active.Load() == 0 },
		time.Second, 10*time.Millisecond)
}

func TestNewClientClosesRPCClientsAfterDialing(t *testing.T) {
	for _, tc := range []struct {
		name    string
		engine  bool
		wantErr string
	}{
		{name: "invalid engine", wantErr: "jwt secret is illegal"},
		{name: "Shasta initialization", engine: true, wantErr: "inbox config unavailable"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
			defer cancel()
			service := &cleanupTestRPC{chainID: func() (hexutil.Uint64, error) { return 1, nil }}
			l1URL, l1Active := serveCleanupTestRPC(t, service)
			l2URL, l2Active := serveCleanupTestRPC(t, service)
			checkpointURL, checkpointActive := serveCleanupTestRPC(t, service)
			engineURL, engineActive := serveCleanupTestRPC(t, service)
			cfg := &ClientConfig{
				L1Endpoint:       l1URL,
				L2Endpoint:       l2URL,
				L2CheckPoint:     checkpointURL,
				L2EngineEndpoint: engineURL,
				JwtSecret:        "\x00",
				Timeout:          time.Second,
			}
			if tc.engine {
				cfg.JwtSecret = "test-secret"
			}

			client, err := NewClient(ctx, cfg)
			require.Nil(t, client)
			require.ErrorContains(t, err, tc.wantErr)
			require.Eventually(t, func() bool {
				return l1Active.Load() == 0 && l2Active.Load() == 0 &&
					checkpointActive.Load() == 0 && engineActive.Load() == 0
			}, time.Second, 10*time.Millisecond)
		})
	}
}
