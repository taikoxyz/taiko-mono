package rpc

import (
	"encoding/json"
	"errors"
	"math/big"
	"net/http/httptest"
	"testing"

	"github.com/ethereum/go-ethereum"
	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/common/hexutil"
	"github.com/ethereum/go-ethereum/core/rawdb"
	"github.com/ethereum/go-ethereum/core/types"
	"github.com/ethereum/go-ethereum/eth"
	gethrpc "github.com/ethereum/go-ethereum/rpc"
	"github.com/stretchr/testify/require"

	"github.com/taikoxyz/taiko-mono/packages/taiko-client/bindings/encoding"
	shastaBindings "github.com/taikoxyz/taiko-mono/packages/taiko-client/bindings/shasta"
)

// Proposals 1 and 2 were synced through P2P, so the L2 execution engine has their blocks but no L1Origin.
// Proposal 3 was derived from an L1 block that has been reorged.
func TestCheckL1ReorgMissingL1Origin(t *testing.T) {
	errUnexpected := errors.New("unexpected")

	for _, tt := range []struct {
		name          string
		proposalID    int64
		anchorReorged bool
		noBlockID     bool
		lookupErr     error
		wantReset     *big.Int
		wantErr       error
	}{
		{name: "no reorg, null", proposalID: 2},
		{name: "no reorg, not found", proposalID: 2, lookupErr: ethereum.NotFound},
		{name: "no reorg, uncertain", proposalID: 2, lookupErr: eth.ErrProposalLastBlockUncertain},
		{name: "reorg, anchor is canonical", proposalID: 3, wantReset: big.NewInt(90)},
		{name: "reorg, anchor is reorged", proposalID: 3, anchorReorged: true, wantReset: big.NewInt(80)},
		{name: "reorg, null block ID", proposalID: 3, noBlockID: true, wantReset: big.NewInt(80)},
		{name: "reorg, not found", proposalID: 3, lookupErr: ethereum.NotFound, wantReset: big.NewInt(80)},
		{
			name:       "reorg, uncertain",
			proposalID: 3,
			lookupErr:  eth.ErrProposalLastBlockUncertain,
			wantReset:  big.NewInt(80),
		},
		{name: "reorg, unexpected error", proposalID: 3, lookupErr: errUnexpected, wantErr: errUnexpected},
	} {
		t.Run(tt.name, func(t *testing.T) {
			server := gethrpc.NewServer()
			t.Cleanup(server.Stop)
			chain := &p2pSyncedChain{anchorReorged: tt.anchorReorged, noBlockID: tt.noBlockID, lookupErr: tt.lookupErr}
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
			}).CheckL1Reorg(t.Context(), big.NewInt(tt.proposalID))
			if tt.wantErr != nil {
				require.ErrorContains(t, err, tt.wantErr.Error())
				return
			}
			require.NoError(t, err)
			require.Equal(t, tt.wantReset != nil, result.IsReorged)
			require.Nil(t, result.LastHandledProposalIDToReset)
			if tt.wantReset == nil {
				require.Nil(t, result.L1CurrentToReset)
				return
			}
			require.NotNil(t, result.L1CurrentToReset)
			require.Equal(t, tt.wantReset, result.L1CurrentToReset.Number)
		})
	}
}

// p2pSyncedChain serves both chains. Each proposal has one L2 block with the same number. Proposal 1 is
// anchored to L1 block 80 and proposal 2 to L1 block 90. The other fields only affect proposal 2.
type p2pSyncedChain struct {
	anchorReorged bool
	noBlockID     bool
	lookupErr     error
}

func (*p2pSyncedChain) ChainId() hexutil.Uint64 { return 1 }

func (c *p2pSyncedChain) LastL1OriginByBatchID(batchID *hexutil.Big) (*rawdb.L1Origin, error) {
	if batchID.ToInt().Cmp(common.Big3) == 0 {
		return &rawdb.L1Origin{
			BlockID: common.Big3, L1BlockHeight: big.NewInt(100), L1BlockHash: common.Hash{1},
		}, nil
	}
	_, err := c.LastBlockIDByBatchID(batchID)
	return nil, err
}

func (c *p2pSyncedChain) LastBlockIDByBatchID(batchID *hexutil.Big) (*hexutil.Big, error) {
	if batchID.ToInt().Cmp(common.Big2) == 0 && (c.noBlockID || c.lookupErr != nil) {
		return nil, c.lookupErr
	}
	return batchID, nil
}

func (c *p2pSyncedChain) GetBlockByNumber(number gethrpc.BlockNumber, fullTx bool) (map[string]any, error) {
	header, err := json.Marshal(&types.Header{
		Number:     big.NewInt(number.Int64()),
		Difficulty: common.Big0,
		UncleHash:  types.EmptyUncleHash,
		Root:       common.BigToHash(big.NewInt(number.Int64())),
	})
	if err != nil {
		return nil, err
	}
	block := map[string]any{}
	if err := json.Unmarshal(header, &block); err != nil {
		return nil, err
	}
	if fullTx {
		anchorBlockID := big.NewInt(70 + 10*number.Int64())
		checkpoint := shastaBindings.ICheckpointStoreCheckpoint{
			BlockNumber: anchorBlockID, StateRoot: common.BigToHash(anchorBlockID),
		}
		if c.anchorReorged && number == 2 {
			checkpoint.StateRoot = common.Hash{1}
		}
		input, err := encoding.ShastaAnchorABI.Pack("anchorV4", checkpoint)
		if err != nil {
			return nil, err
		}
		block["transactions"] = types.Transactions{types.NewTx(&types.LegacyTx{Data: input})}
	}
	return block, nil
}

func (c *p2pSyncedChain) GetBlockByHash(common.Hash, bool) (map[string]any, error) {
	return c.GetBlockByNumber(0, true)
}
