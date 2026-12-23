package preconfblocks

import (
	"encoding/json"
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
	shastaBindings "github.com/taikoxyz/taiko-mono/packages/taiko-client/bindings/shasta"
	"github.com/taikoxyz/taiko-mono/packages/taiko-client/pkg/rpc"
)

// The driver restarts and derives no proposal, so the server has no latest seen proposal.
func TestMonitorHeadL1OriginAfterRestart(t *testing.T) {
	for _, tt := range []struct {
		name      string
		l1Height  *big.Int
		l1Hash    common.Hash
		syncReady bool
		want      []int64
	}{
		{"L1 block has been reorged", big.NewInt(5), common.Hash{1}, true, []int64{2}},
		{"L1 block has not been reorged", big.NewInt(5), monitoredL1Header(5).Hash(), true, nil},
		{"L1 node has not reached the L1 block", big.NewInt(6), common.Hash{1}, true, nil},
		{"preconfirmation block without an L1 height", nil, common.Hash{}, true, nil},
		{"first sync has not finished", big.NewInt(5), common.Hash{1}, false, nil},
	} {
		t.Run(tt.name, func(t *testing.T) {
			chain := &monitoredChain{headL1Origin: &rawdb.L1Origin{
				BlockID: common.Big3, L1BlockHeight: tt.l1Height, L1BlockHash: tt.l1Hash,
			}}
			s := newMonitorTestServer(t, chain)
			s.SetSyncReady(tt.syncReady)

			s.monitorLatestProposalOnChain(t.Context())
			require.Equal(t, tt.want, chain.resetTo)
		})
	}
}

func newMonitorTestServer(t *testing.T, chain *monitoredChain) *PreconfBlockAPIServer {
	server := gethrpc.NewServer()
	t.Cleanup(server.Stop)
	for _, namespace := range []string{"eth", "taiko", "taikoAuth"} {
		require.NoError(t, server.RegisterName(namespace, chain))
	}
	endpoint := httptest.NewServer(server)
	t.Cleanup(endpoint.Close)

	client, err := rpc.NewEthClient(t.Context(), endpoint.URL, 0)
	require.NoError(t, err)
	t.Cleanup(client.Client.Close)
	inbox, err := shastaBindings.NewShastaInboxClient(common.Address{}, client.EthClient())
	require.NoError(t, err)
	return &PreconfBlockAPIServer{rpc: &rpc.Client{
		L1:            client,
		L2:            client,
		L2Engine:      &rpc.EngineClient{Client: client.Client},
		ShastaClients: &rpc.ShastaClients{Inbox: inbox},
	}}
}

func monitoredL1Header(number int64) *types.Header {
	return &types.Header{Number: big.NewInt(number), Difficulty: common.Big0}
}

// monitoredChain serves an L1 chain with five blocks, whose last proposal is proposal 2 in block 3, and an L2
// execution engine in which each proposal has one block.
type monitoredChain struct {
	headL1Origin *rawdb.L1Origin
	resetTo      []int64
}

func (*monitoredChain) ChainId() hexutil.Uint64 { return 1 }

func (*monitoredChain) Call(map[string]any, gethrpc.BlockNumberOrHash) (hexutil.Bytes, error) {
	return encoding.ShastaInboxABI.Methods["getCoreState"].Outputs.Pack(shastaBindings.IInboxCoreState{
		NextProposalId:          common.Big3,
		LastProposalBlockId:     common.Big3,
		LastFinalizedProposalId: common.Big0,
		LastFinalizedTimestamp:  common.Big0,
		LastCheckpointTimestamp: common.Big0,
	})
}

func (*monitoredChain) GetLogs(map[string]any) ([]types.Log, error) {
	event := encoding.ShastaInboxABI.Events["Proposed"]
	data, err := event.Inputs.NonIndexed().Pack(
		common.Hash{}, common.Big0, uint8(0), []shastaBindings.IInboxDerivationSource{},
	)
	return []types.Log{{
		Topics:      []common.Hash{event.ID, common.BigToHash(common.Big2), {}},
		Data:        data,
		BlockNumber: 3,
		BlockHash:   monitoredL1Header(3).Hash(),
	}}, err
}

func (*monitoredChain) GetBlockByNumber(number gethrpc.BlockNumber, full bool) (any, error) {
	if full {
		return monitoredL2Block(number.Int64())
	}
	if number.Int64() > 5 {
		return nil, nil
	}
	return monitoredL1Header(max(number.Int64(), 0)), nil
}

func (*monitoredChain) GetBlockByHash(common.Hash, bool) *types.Header { return monitoredL1Header(3) }

func (c *monitoredChain) HeadL1Origin() *rawdb.L1Origin { return c.headL1Origin }

func (*monitoredChain) LastBlockIDByBatchID(id string) string { return id }

func (c *monitoredChain) SetHeadL1Origin(blockID *big.Int) *hexutil.Big {
	c.resetTo = append(c.resetTo, blockID.Int64())
	return (*hexutil.Big)(blockID)
}

// monitoredL2Block returns the JSON-RPC form of an L2 block that only contains an anchor transaction.
func monitoredL2Block(number int64) (map[string]any, error) {
	input, err := encoding.ShastaAnchorABI.Pack(
		"anchorV4", shastaBindings.ICheckpointStoreCheckpoint{BlockNumber: common.Big0},
	)
	if err != nil {
		return nil, err
	}
	header, err := json.Marshal(&types.Header{
		Number: big.NewInt(number), Difficulty: common.Big0, UncleHash: types.EmptyUncleHash,
	})
	if err != nil {
		return nil, err
	}
	block := map[string]any{}
	if err := json.Unmarshal(header, &block); err != nil {
		return nil, err
	}
	block["transactions"] = types.Transactions{types.NewTx(&types.LegacyTx{Data: input})}
	return block, nil
}
