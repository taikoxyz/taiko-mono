package rpc

import (
	"encoding/json"
	"math/big"
	"net/http/httptest"
	"testing"

	"github.com/ethereum/go-ethereum"
	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/common/hexutil"
	"github.com/ethereum/go-ethereum/core/rawdb"
	"github.com/ethereum/go-ethereum/core/types"
	gethrpc "github.com/ethereum/go-ethereum/rpc"
	"github.com/stretchr/testify/require"

	"github.com/taikoxyz/taiko-mono/packages/taiko-client/bindings/encoding"
	shastaBindings "github.com/taikoxyz/taiko-mono/packages/taiko-client/bindings/shasta"
)

// Proposal 1 was synced through P2P, so the L2 execution engine has its block but no L1Origin.
func TestCheckL1ReorgMissingL1Origin(t *testing.T) {
	reorged := &rawdb.L1Origin{
		BlockID: common.Big2, L1BlockHeight: big.NewInt(100), L1BlockHash: common.Hash{1},
	}

	for _, tt := range []struct {
		name       string
		proposalID *big.Int
		missingErr error
		isReorged  bool
	}{
		{name: "null", proposalID: common.Big1},
		{name: "not found", proposalID: common.Big1, missingErr: ethereum.NotFound},
		{name: "null after a reorged proposal", proposalID: common.Big2, isReorged: true},
		{
			name:       "not found after a reorged proposal",
			proposalID: common.Big2,
			missingErr: ethereum.NotFound,
			isReorged:  true,
		},
	} {
		t.Run(tt.name, func(t *testing.T) {
			server := gethrpc.NewServer()
			t.Cleanup(server.Stop)
			chain := &p2pSyncedChain{anchorBlockID: big.NewInt(90), secondOrigin: reorged, missingErr: tt.missingErr}
			require.NoError(t, server.RegisterName("eth", chain))
			require.NoError(t, server.RegisterName("taikoAuth", chain))
			endpoint := httptest.NewServer(server)
			t.Cleanup(endpoint.Close)
			client, err := NewEthClient(t.Context(), endpoint.URL, 0)
			require.NoError(t, err)
			t.Cleanup(client.Client.Close)

			result, err := (&Client{
				L1:       client,
				L2:       client,
				L2Engine: &EngineClient{Client: client.Client},
			}).CheckL1Reorg(t.Context(), tt.proposalID)
			require.NoError(t, err)
			require.Equal(t, tt.isReorged, result.IsReorged)
			require.Nil(t, result.LastHandledProposalIDToReset)
			if !tt.isReorged {
				require.Nil(t, result.L1CurrentToReset)
				return
			}
			require.NotNil(t, result.L1CurrentToReset)
			require.Equal(t, chain.anchorBlockID, result.L1CurrentToReset.Number)
		})
	}
}

// p2pSyncedChain serves both chains. Each proposal has one L2 block with the same number, and all
// L2 blocks are anchored to anchorBlockID.
type p2pSyncedChain struct {
	anchorBlockID *big.Int
	secondOrigin  *rawdb.L1Origin
	missingErr    error
}

func (*p2pSyncedChain) ChainId() hexutil.Uint64 { return 1 }

func (c *p2pSyncedChain) LastL1OriginByBatchID(batchID *hexutil.Big) (*rawdb.L1Origin, error) {
	if batchID.ToInt().Cmp(common.Big2) == 0 {
		return c.secondOrigin, nil
	}
	return nil, c.missingErr
}

func (*p2pSyncedChain) LastBlockIDByBatchID(batchID *hexutil.Big) *hexutil.Big { return batchID }

func (c *p2pSyncedChain) GetBlockByNumber(number gethrpc.BlockNumber, fullTx bool) (map[string]any, error) {
	header, err := json.Marshal(&types.Header{
		Number: big.NewInt(number.Int64()), Difficulty: common.Big0, UncleHash: types.EmptyUncleHash,
	})
	if err != nil {
		return nil, err
	}
	block := map[string]any{}
	if err := json.Unmarshal(header, &block); err != nil {
		return nil, err
	}
	if fullTx {
		input, err := encoding.ShastaAnchorABI.Pack(
			"anchorV4", shastaBindings.ICheckpointStoreCheckpoint{BlockNumber: c.anchorBlockID},
		)
		if err != nil {
			return nil, err
		}
		block["transactions"] = types.Transactions{types.NewTx(&types.LegacyTx{Data: input})}
	}
	return block, nil
}
