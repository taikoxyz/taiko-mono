package rpc

import (
	"context"
	"testing"

	"github.com/ethereum/go-ethereum"
	"github.com/ethereum/go-ethereum/common"
	"github.com/stretchr/testify/require"
)

func TestBlockByHash(t *testing.T) {
	client := newTestClient(t)

	head, err := client.L1.HeaderByNumber(context.Background(), nil)
	require.Nil(t, err)

	block, err := client.L1.BlockByHash(context.Background(), head.Hash())

	require.Nil(t, err)
	require.Equal(t, head.Hash(), block.Hash())
}

func TestPeerCount(t *testing.T) {
	client := newTestClient(t)

	_, err := client.L1.PeerCount(context.Background())
	require.NotNil(t, err)
}

func TestTransactionByHash(t *testing.T) {
	client := newTestClient(t)

	_, _, err := client.L1.TransactionByHash(context.Background(), common.Hash{})
	require.NotNil(t, err)
}

func TestCodeAt(t *testing.T) {
	client := newTestClient(t)

	_, err := client.L1.CodeAt(context.Background(), common.Address{}, nil)
	require.Nil(t, err)
}

func TestCallContractAtHash(t *testing.T) {
	client := newTestClient(t)

	_, err := client.L1.CallContractAtHash(context.Background(), ethereum.CallMsg{}, common.Hash{})
	require.NotNil(t, err)
}

func TestIsHTTPEndpoint(t *testing.T) {
	cases := []struct {
		url      string
		wantHTTP bool
	}{
		{"http://localhost:8545", true},
		{"https://rpc.example.com", true},
		{"HTTP://localhost:8545", true},
		{"ws://localhost:8546", false},
		{"wss://rpc.example.com", false},
		{"WS://localhost:8546", false},
		{"localhost:8545", true},
		{"", true},
	}
	for _, tc := range cases {
		t.Run(tc.url, func(t *testing.T) {
			require.Equal(t, tc.wantHTTP, isHTTPEndpoint(tc.url))
		})
	}
}
