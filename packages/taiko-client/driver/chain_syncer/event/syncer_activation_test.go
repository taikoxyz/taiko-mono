package event

import (
	"cmp"
	"context"
	"encoding/json"
	"math/big"
	"net/http/httptest"
	"slices"
	"testing"
	"time"

	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/common/hexutil"
	"github.com/ethereum/go-ethereum/core/rawdb"
	"github.com/ethereum/go-ethereum/core/types"
	gethrpc "github.com/ethereum/go-ethereum/rpc"
	"github.com/stretchr/testify/require"

	"github.com/taikoxyz/taiko-mono/packages/taiko-client/bindings/encoding"
	"github.com/taikoxyz/taiko-mono/packages/taiko-client/bindings/metadata"
	shastaBindings "github.com/taikoxyz/taiko-mono/packages/taiko-client/bindings/shasta"
	"github.com/taikoxyz/taiko-mono/packages/taiko-client/driver/chain_syncer/beaconsync"
	derivation "github.com/taikoxyz/taiko-mono/packages/taiko-client/driver/chain_syncer/event/derivation"
	"github.com/taikoxyz/taiko-mono/packages/taiko-client/driver/state"
	eventIterator "github.com/taikoxyz/taiko-mono/packages/taiko-client/pkg/chain_iterator/event_iterator"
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

// Proposal 1 was synced through P2P and has no L1Origin. The driver derived proposal 2 from an orphaned
// L1 block, and the canonical proposal 2 is already finalized when proposal 3 arrives. The driver must
// derive all three canonical proposals and stop.
func TestProcessL1BlocksReplacesOrphanedFinalizedProposal(t *testing.T) {
	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()

	orphaned := &types.Header{Number: common.Big3, Difficulty: common.Big0, Extra: []byte("orphaned")}
	chain := &reorgedChain{origins: map[string]*rawdb.L1Origin{
		"0x2": {BlockID: common.Big2, L2BlockHash: common.Hash{1}, L1BlockHeight: common.Big3, L1BlockHash: common.Hash{1}},
	}}
	for number := range int64(7) {
		chain.l1 = append(chain.l1, &types.Header{Number: big.NewInt(number), Difficulty: common.Big0})
	}

	server := gethrpc.NewServer()
	t.Cleanup(server.Stop)
	for _, namespace := range []string{"eth", "taiko", "taikoAuth"} {
		require.NoError(t, server.RegisterName(namespace, chain))
	}
	endpoint := httptest.NewServer(server)
	t.Cleanup(endpoint.Close)

	client, err := rpc.NewEthClient(ctx, endpoint.URL, 0)
	require.NoError(t, err)
	t.Cleanup(client.Client.Close)
	inbox, err := shastaBindings.NewShastaInboxClient(common.Address{}, client.EthClient())
	require.NoError(t, err)
	anchor, err := shastaBindings.NewShastaAnchor(common.Address{}, client.EthClient())
	require.NoError(t, err)
	cli := &rpc.Client{
		L1:            client,
		L2:            client,
		L2Engine:      &rpc.EngineClient{Client: client.Client},
		ShastaClients: &rpc.ShastaClients{Inbox: inbox, Anchor: anchor},
	}
	driverState, err := state.New(ctx, cli)
	require.NoError(t, err)
	driverState.SetL1Current(orphaned)
	syncer := &Syncer{
		rpc:                     cli,
		state:                   driverState,
		progressTracker:         beaconsync.NewSyncProgressTracker(client),
		blocksInserter:          chain,
		derivationSourceFetcher: derivation.NewDerivationSourceFetcher(cli, nil),
		lastInsertedProposalID:  common.Big2,
	}

	require.NoError(t, syncer.ProcessL1Blocks(ctx))
	require.Equal(t, []string{"0x1", "0x2", "0x3"}, chain.inserted)
	require.Equal(t, chain.l1[6].Hash(), driverState.GetL1Current().Hash())
}

// reorgedChain serves the canonical L1 chain, with proposals 1, 2, and 3 in blocks 1, 3, and 5, and an
// L2 execution engine in which each proposal has one block.
type reorgedChain struct {
	l1       []*types.Header
	origins  map[string]*rawdb.L1Origin
	inserted []string
}

func (*reorgedChain) ChainId() hexutil.Uint64 { return 1 }

func (c *reorgedChain) Call(args map[string]any, _ gethrpc.BlockNumberOrHash) (hexutil.Bytes, error) {
	switch input := args["input"].(string); input[:10] {
	case hexutil.Encode(encoding.ShastaInboxABI.Methods["getCoreState"].ID):
		return encoding.ShastaInboxABI.Methods["getCoreState"].Outputs.Pack(shastaBindings.IInboxCoreState{
			NextProposalId:          big.NewInt(4),
			LastProposalBlockId:     big.NewInt(5),
			LastFinalizedProposalId: common.Big2,
			LastFinalizedTimestamp:  common.Big1,
			LastCheckpointTimestamp: common.Big1,
			LastFinalizedBlockHash:  common.Hash{2},
		})
	case hexutil.Encode(encoding.ShastaAnchorABI.Methods["getBlockState"].ID):
		return encoding.ShastaAnchorABI.Methods["getBlockState"].Outputs.Pack(
			shastaBindings.AnchorBlockState{AnchorBlockNumber: common.Big0},
		)
	default:
		return common.Big0.FillBytes(make([]byte, 32)), nil
	}
}

func (c *reorgedChain) GetLogs(query struct{ FromBlock, ToBlock gethrpc.BlockNumber }) ([]types.Log, error) {
	event := encoding.ShastaInboxABI.Events["Proposed"]
	logs := []types.Log{}
	for id, height := range map[int64]int64{1: 1, 2: 3, 3: 5} {
		if height < query.FromBlock.Int64() || height > query.ToBlock.Int64() {
			continue
		}
		data, err := event.Inputs.NonIndexed().Pack(
			common.Hash{}, common.Big0, uint8(0), []shastaBindings.IInboxDerivationSource{
				{BlobSlice: shastaBindings.LibBlobsBlobSlice{Offset: common.Big0, Timestamp: common.Big0}},
			},
		)
		if err != nil {
			return nil, err
		}
		logs = append(logs, types.Log{
			Topics:      []common.Hash{event.ID, common.BigToHash(big.NewInt(id)), {}},
			Data:        data,
			BlockNumber: uint64(height),
			BlockHash:   c.l1[height].Hash(),
		})
	}
	slices.SortFunc(logs, func(a, b types.Log) int { return cmp.Compare(a.BlockNumber, b.BlockNumber) })
	return logs, nil
}

func (c *reorgedChain) GetBlockByNumber(number gethrpc.BlockNumber, full bool) (any, error) {
	if full {
		return l2Block(number.Int64())
	}
	if number < 0 {
		return c.l1[len(c.l1)-1], nil
	}
	return c.l1[number], nil
}

func (c *reorgedChain) GetBlockByHash(hash common.Hash, full bool) (any, error) {
	if full {
		return l2Block(0)
	}
	for _, header := range c.l1 {
		if header.Hash() == hash {
			return header, nil
		}
	}
	return nil, nil
}

func (c *reorgedChain) HeadL1Origin() *rawdb.L1Origin { return c.origins["0x2"] }

func (c *reorgedChain) LastL1OriginByBatchID(id string) *rawdb.L1Origin { return c.origins[id] }

func (c *reorgedChain) LastBlockIDByBatchID(id string) string { return id }

func (c *reorgedChain) InsertBlocksWithManifest(
	_ context.Context,
	meta metadata.TaikoProposalMetaData,
	_ *derivation.DerivationSourcePayload,
	_ eventIterator.EndProposalEventIterFunc,
) (*big.Int, error) {
	id := hexutil.EncodeBig(meta.GetProposalID())
	c.inserted = append(c.inserted, id)
	c.origins[id] = &rawdb.L1Origin{
		BlockID:       meta.GetProposalID(),
		L2BlockHash:   common.Hash{2},
		L1BlockHeight: meta.GetRawBlockHeight(),
		L1BlockHash:   meta.GetRawBlockHash(),
	}
	return meta.GetProposalID(), nil
}

// l2Block returns the JSON-RPC form of an L2 block that only contains an anchor transaction.
func l2Block(number int64) (map[string]any, error) {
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
