package state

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
	"github.com/taikoxyz/taiko-mono/packages/taiko-client/pkg/rpc"
)

// A driver whose L2 execution engine has a head L1 origin must start from it, without the activation block.
func TestInitWithHeadL1OriginSkipsActivationBlock(t *testing.T) {
	server := gethrpc.NewServer()
	t.Cleanup(server.Stop)
	require.NoError(t, server.RegisterName("eth", &syncedChain{}))
	require.NoError(t, server.RegisterName("taiko", &syncedChain{}))
	endpoint := httptest.NewServer(server)
	t.Cleanup(endpoint.Close)
	client, err := rpc.NewEthClient(t.Context(), endpoint.URL, 0)
	require.NoError(t, err)
	t.Cleanup(client.Client.Close)
	// The server has no `eth_call`, so reading the activation timestamp fails.
	inbox, err := shastaBindings.NewShastaInboxClient(common.Address{1}, client)
	require.NoError(t, err)

	s := &State{rpc: &rpc.Client{L1: client, L2: client, ShastaClients: &rpc.ShastaClients{Inbox: inbox}}}
	require.NoError(t, s.init(t.Context()))
	require.Equal(t, syncedHeader.Hash(), s.GetL1Current().Hash())
}

var syncedHeader = &types.Header{Number: big.NewInt(100), Difficulty: common.Big0}

type syncedChain struct{}

func (*syncedChain) ChainId() hexutil.Uint64 { return 1 }

func (*syncedChain) GetBlockByNumber(gethrpc.BlockNumber, bool) *types.Header { return syncedHeader }

func (*syncedChain) GetBlockByHash(common.Hash, bool) *types.Header { return syncedHeader }

func (*syncedChain) HeadL1Origin() *rawdb.L1Origin {
	return &rawdb.L1Origin{BlockID: syncedHeader.Number, L1BlockHash: syncedHeader.Hash()}
}
