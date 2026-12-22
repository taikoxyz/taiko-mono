package rpc

import (
	"math/big"
	"net/http/httptest"
	"testing"

	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/common/hexutil"
	"github.com/ethereum/go-ethereum/core/rawdb"
	"github.com/ethereum/go-ethereum/core/types"
	gethrpc "github.com/ethereum/go-ethereum/rpc"
	"github.com/stretchr/testify/require"

	shastaBindings "github.com/taikoxyz/taiko-mono/packages/taiko-client/bindings/shasta"
)

// The inbox was activated in L1 block 2.
func TestLatestL2KnownL1HeaderFallback(t *testing.T) {
	l1Origin := func(height *big.Int, hash common.Hash) *rawdb.L1Origin {
		return &rawdb.L1Origin{BlockID: common.Big1, L1BlockHeight: height, L1BlockHash: hash}
	}
	for _, tt := range []struct {
		name       string
		l1Head     int64
		catchingUp bool
		origin     *rawdb.L1Origin
		want       int64
	}{
		{name: "known", l1Head: 8, origin: l1Origin(big.NewInt(5), l1Header(5).Hash()), want: 5},
		{name: "L1 node is behind", l1Head: 4, origin: l1Origin(big.NewInt(5), l1Header(5).Hash()), want: 4},
		{
			name:       "L1 node is catching up",
			l1Head:     4,
			catchingUp: true,
			origin:     l1Origin(big.NewInt(5), l1Header(5).Hash()),
			want:       5,
		},
		{name: "reorged", l1Head: 8, origin: l1Origin(big.NewInt(5), common.Hash{1}), want: 2},
		{name: "reorged at the L1 head", l1Head: 5, origin: l1Origin(big.NewInt(5), common.Hash{1}), want: 2},
		{name: "preconfirmation block", l1Head: 8, origin: l1Origin(nil, common.Hash{}), want: 2},
	} {
		t.Run(tt.name, func(t *testing.T) {
			server := gethrpc.NewServer()
			t.Cleanup(server.Stop)
			chain := &l1HeadersChain{head: tt.l1Head, catchingUp: tt.catchingUp, origin: tt.origin}
			require.NoError(t, server.RegisterName("eth", chain))
			require.NoError(t, server.RegisterName("taiko", chain))
			endpoint := httptest.NewServer(server)
			t.Cleanup(endpoint.Close)
			client, err := NewEthClient(t.Context(), endpoint.URL, 0)
			require.NoError(t, err)
			t.Cleanup(client.Client.Close)
			inbox, err := shastaBindings.NewShastaInboxClient(common.Address{}, client.EthClient())
			require.NoError(t, err)

			header, err := (&Client{
				L1:            client,
				L2:            client,
				ShastaClients: &ShastaClients{Inbox: inbox},
			}).LatestL2KnownL1Header(t.Context())
			require.NoError(t, err)
			require.Equal(t, big.NewInt(tt.want), header.Number)
		})
	}
}

func l1Header(number int64) *types.Header {
	return &types.Header{Number: big.NewInt(number), Difficulty: common.Big0, Time: uint64(number)}
}

// l1HeadersChain serves the L1 headers up to head, and the L2 head L1Origin. A node that is catching up
// gets one more header after every header request.
type l1HeadersChain struct {
	head       int64
	catchingUp bool
	origin     *rawdb.L1Origin
}

func (c *l1HeadersChain) advance() {
	if c.catchingUp {
		c.head++
	}
}

func (*l1HeadersChain) ChainId() hexutil.Uint64 { return 1 }

// Call answers `activationTimestamp()`, the only contract method these tests reach.
func (*l1HeadersChain) Call(map[string]any, gethrpc.BlockNumberOrHash) hexutil.Bytes {
	return common.BigToHash(common.Big2).Bytes()
}

func (c *l1HeadersChain) HeadL1Origin() *rawdb.L1Origin { return c.origin }

func (c *l1HeadersChain) GetBlockByNumber(number gethrpc.BlockNumber, _ bool) *types.Header {
	defer c.advance()
	if number == gethrpc.LatestBlockNumber {
		return l1Header(c.head)
	}
	if number.Int64() > c.head {
		return nil
	}
	return l1Header(number.Int64())
}

func (c *l1HeadersChain) GetBlockByHash(hash common.Hash, _ bool) *types.Header {
	defer c.advance()
	for number := range c.head + 1 {
		if header := l1Header(number); header.Hash() == hash {
			return header
		}
	}
	return nil
}
