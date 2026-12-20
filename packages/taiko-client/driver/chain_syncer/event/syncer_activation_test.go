package event

import (
	"context"
	"math/big"
	"net/http/httptest"
	"testing"

	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/common/hexutil"
	"github.com/ethereum/go-ethereum/core/rawdb"
	"github.com/ethereum/go-ethereum/core/types"
	gethrpc "github.com/ethereum/go-ethereum/rpc"
	"github.com/stretchr/testify/require"

	"github.com/taikoxyz/taiko-mono/packages/taiko-client/bindings/encoding"
	"github.com/taikoxyz/taiko-mono/packages/taiko-client/bindings/metadata"
	shastaBindings "github.com/taikoxyz/taiko-mono/packages/taiko-client/bindings/shasta"
	"github.com/taikoxyz/taiko-mono/packages/taiko-client/driver/state"
	"github.com/taikoxyz/taiko-mono/packages/taiko-client/pkg/rpc"
)

// Removing the proposal-zero skip must touch a nil runtime dependency and fail this unit test.
func TestProcessProposalSkipsActivationProposal(t *testing.T) {
	meta := metadata.NewTaikoProposalMetadataShasta(&shastaBindings.ShastaInboxClientProposed{
		Id: new(big.Int),
	}, 0)
	syncer := &Syncer{lastInsertedProposalID: big.NewInt(99)}
	// RPC, state, progress tracker, fetcher and inserter deliberately remain nil:
	// activation must return before any of those live dependencies are used.
	require.NoError(t, syncer.processProposal(context.Background(), meta, func() {
		t.Fatal("activation proposal must not end the proposal iterator")
	}))
	require.Zero(t, syncer.lastInsertedProposalID.Sign())
}

func TestVerifiedBlockMismatchResetsToActivation(t *testing.T) {
	server := gethrpc.NewServer()
	t.Cleanup(server.Stop)
	service := &mismatchRPC{}
	require.NoError(t, server.RegisterName("eth", service))
	require.NoError(t, server.RegisterName("taikoAuth", service))
	endpoint := httptest.NewServer(server)
	t.Cleanup(endpoint.Close)

	l1, err := rpc.NewEthClient(t.Context(), endpoint.URL, 0)
	require.NoError(t, err)
	t.Cleanup(l1.Client.Close)
	inbox, err := shastaBindings.NewShastaInboxClient(common.Address{}, l1.EthClient())
	require.NoError(t, err)
	activation := big.NewInt(1234)
	syncer := &Syncer{
		state: &state.State{GenesisL1Height: activation},
		rpc: &rpc.Client{
			L1:            l1,
			L2Engine:      &rpc.EngineClient{Client: l1.Client},
			ShastaClients: &rpc.ShastaClients{Inbox: inbox},
		},
	}

	result, err := syncer.checkLastVerifiedBlockMismatch(t.Context())
	require.NoError(t, err)
	require.True(t, result.IsReorged)
	require.Equal(t, activation, result.L1CurrentToReset.Number)
	require.Equal(t, common.Big0, result.LastHandledProposalIDToReset)
}

type mismatchRPC struct{}

func (*mismatchRPC) ChainId() hexutil.Uint64 { return 1 }

func (*mismatchRPC) Call(map[string]any, string) (hexutil.Bytes, error) {
	return encoding.ShastaInboxABI.Methods["getCoreState"].Outputs.Pack(shastaBindings.IInboxCoreState{
		NextProposalId:          common.Big2,
		LastProposalBlockId:     big.NewInt(1235),
		LastFinalizedProposalId: common.Big1,
		LastFinalizedTimestamp:  common.Big1,
		LastCheckpointTimestamp: common.Big1,
		LastFinalizedBlockHash:  common.Hash{1},
	})
}

func (*mismatchRPC) LastL1OriginByBatchID(string) *rawdb.L1Origin {
	return &rawdb.L1Origin{BlockID: common.Big1, L2BlockHash: common.Hash{2}}
}

func (*mismatchRPC) GetBlockByNumber(height gethrpc.BlockNumber, _ bool) *types.Header {
	return &types.Header{Number: big.NewInt(int64(height)), Difficulty: common.Big0}
}
