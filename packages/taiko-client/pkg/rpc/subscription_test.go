package rpc

import (
	"context"
	"math/big"
	"net/http/httptest"
	"sync/atomic"
	"testing"
	"time"

	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/common/hexutil"
	"github.com/ethereum/go-ethereum/core/types"
	gethrpc "github.com/ethereum/go-ethereum/rpc"
	"github.com/stretchr/testify/require"
)

// advancingL1 reports a head that is one block higher on each call.
type advancingL1 struct{ head atomic.Int64 }

func (*advancingL1) ChainId() hexutil.Uint64 { return 1 }

func (l1 *advancingL1) GetBlockByNumber(gethrpc.BlockNumber, bool) *types.Header {
	return &types.Header{Number: big.NewInt(l1.head.Add(1)), Difficulty: common.Big0}
}

func TestPollChainHead_DeliversAndStops(t *testing.T) {
	l1 := new(advancingL1)
	l1.head.Store(100)
	server := gethrpc.NewServer()
	t.Cleanup(server.Stop)
	require.NoError(t, server.RegisterName("eth", l1))
	srv := httptest.NewServer(server)
	t.Cleanup(srv.Close)

	c, err := NewEthClient(context.Background(), srv.URL, time.Second)
	require.NoError(t, err)
	require.True(t, c.IsHTTP())

	ch := make(chan *types.Header, 4)
	sub := pollChainHead(c, ch, 20*time.Millisecond)

	select {
	case h := <-ch:
		require.NotNil(t, h)
		require.Greater(t, h.Number.Uint64(), uint64(99))
	case <-time.After(2 * time.Second):
		t.Fatal("no header delivered")
	}

	sub.Unsubscribe()
	select {
	case _, ok := <-sub.Err():
		require.False(t, ok, "Err channel must close on Unsubscribe")
	case <-time.After(2 * time.Second):
		t.Fatal("Unsubscribe did not close Err channel")
	}
}

func TestNextFilterRange(t *testing.T) {
	cases := []struct {
		name         string
		head, cursor uint64
		wantStart    uint64
		wantEnd      uint64
		wantOK       bool
	}{
		{name: "no advance", head: 100, cursor: 100, wantOK: false},
		{name: "head < cursor (reorg)", head: 50, cursor: 100, wantOK: false},
		{name: "small range", head: 100, cursor: 50, wantStart: 51, wantEnd: 100, wantOK: true},
		{name: "capped range", head: 5000, cursor: 100, wantStart: 101, wantEnd: 1100, wantOK: true},
		{name: "exactly at cap", head: 1100, cursor: 100, wantStart: 101, wantEnd: 1100, wantOK: true},
		{name: "one block advance", head: 101, cursor: 100, wantStart: 101, wantEnd: 101, wantOK: true},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			start, end, ok := nextFilterRange(tc.head, tc.cursor, maxPollRange)
			require.Equal(t, tc.wantOK, ok)
			if !ok {
				return
			}
			require.Equal(t, tc.wantStart, start)
			require.Equal(t, tc.wantEnd, end)
		})
	}
}
