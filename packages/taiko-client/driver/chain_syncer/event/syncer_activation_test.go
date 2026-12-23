package event

import (
	"cmp"
	"context"
	"encoding/json"
	"maps"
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
	syncer := newReorgedChainSyncer(ctx, t, chain, 6)
	syncer.state.SetL1Current(orphaned)
	syncer.lastInsertedProposalID = common.Big2

	require.NoError(t, syncer.ProcessL1Blocks(ctx))
	require.Equal(t, []string{"0x1", "0x2", "0x3"}, chain.inserted)
	require.Equal(t, chain.l1[6].Hash(), syncer.state.GetL1Current().Hash())
}

// The driver restarts, and its L1 node does not have the L1 block of the head L1Origin.
func TestProcessL1BlocksAfterRestart(t *testing.T) {
	l1Origin := func(id, height int64, l1Hash common.Hash) *rawdb.L1Origin {
		return &rawdb.L1Origin{
			BlockID: big.NewInt(id), L2BlockHash: common.Hash{1}, L1BlockHeight: big.NewInt(height), L1BlockHash: l1Hash,
		}
	}
	proposal3In := func(height int64, l1Hash common.Hash) map[string]*rawdb.L1Origin {
		return map[string]*rawdb.L1Origin{
			"0x1": l1Origin(1, 1, l1Header(1).Hash()),
			"0x2": l1Origin(2, 3, l1Header(3).Hash()),
			"0x3": l1Origin(3, height, l1Hash),
		}
	}
	derived := proposal3In(5, l1Header(5).Hash())
	for _, tt := range []struct {
		name        string
		l1Head      int64
		newL1Block  bool
		dropL1Head  bool
		origins     map[string]*rawdb.L1Origin
		lostL2Block int64
		want        []string
	}{
		{
			name:    "L1 node is behind",
			l1Head:  4,
			origins: derived,
			want:    []string{"0x2"},
		},
		{
			name:    "L1 node is behind, proposal 2 is in its head block",
			l1Head:  3,
			origins: derived,
			want:    []string{"0x2"},
		},
		{
			name:   "L1 node is behind on another fork",
			l1Head: 4,
			origins: map[string]*rawdb.L1Origin{
				"0x1": l1Origin(1, 1, l1Header(1).Hash()),
				"0x2": l1Origin(2, 5, common.Hash{1}),
			},
			want: []string{"0x1", "0x2"},
		},
		{
			name:       "L1 node is behind on another fork, block of proposal 2 arrives after the driver read the head",
			l1Head:     2,
			newL1Block: true,
			origins:    proposal3In(6, common.Hash{1}),
			want:       []string{"0x1"},
		},
		{
			name:       "L1 node is behind, its head block with proposal 2 is reorged before the first sync",
			l1Head:     3,
			dropL1Head: true,
			origins:    derived,
			want:       []string{"0x1"},
		},
		{
			name:    "L1 node is behind on another fork that has proposal 3 in another block",
			l1Head:  6,
			origins: proposal3In(7, common.Hash{1}),
			want:    []string{"0x1", "0x2", "0x3"},
		},
		{
			name:    "L1 node is not behind, block of proposal 3 has been reorged",
			l1Head:  4,
			origins: proposal3In(4, common.Hash{1}),
			want:    []string{"0x1", "0x2"},
		},
		{
			name:    "L1 node is behind on another fork with more proposals",
			l1Head:  4,
			origins: map[string]*rawdb.L1Origin{"0x1": l1Origin(1, 5, common.Hash{1})},
			want:    []string{"0x1", "0x2"},
		},
		{
			// L2 derived proposal 3 from an old fork, and then proposal 1 took over its last block.
			name:   "L1 node is behind on another fork, block of proposal 3 belongs to proposal 1",
			l1Head: 6,
			origins: map[string]*rawdb.L1Origin{
				"0x1": l1Origin(3, 1, l1Header(1).Hash()),
				"0x2": l1Origin(4, 7, common.Hash{1}),
				"0x3": l1Origin(3, 1, l1Header(1).Hash()),
			},
			want: []string{"0x1", "0x2", "0x3"},
		},
		{
			name:        "L1 node is behind, L2 lost the block of proposal 2 in a crash",
			l1Head:      4,
			origins:     derived,
			lostL2Block: 2,
			want:        []string{"0x1", "0x2"},
		},
		{
			name:    "preconfirmation block without an L1 height",
			l1Head:  4,
			origins: map[string]*rawdb.L1Origin{"0x1": {BlockID: common.Big1, L2BlockHash: common.Hash{1}}},
			want:    []string{"0x1", "0x2"},
		},
	} {
		t.Run(tt.name, func(t *testing.T) {
			ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
			defer cancel()
			chain := &reorgedChain{origins: maps.Clone(tt.origins), newL1Block: tt.newL1Block, lostL2Block: tt.lostL2Block}
			syncer := newReorgedChainSyncer(ctx, t, chain, tt.l1Head)
			if tt.dropL1Head {
				chain.l1[tt.l1Head] = &types.Header{Number: big.NewInt(tt.l1Head), Difficulty: common.Big1}
			}

			require.NoError(t, syncer.ProcessL1Blocks(ctx))
			require.Equal(t, tt.want, chain.inserted)
			require.Equal(t, syncer.state.GetL1Head().Hash(), syncer.state.GetL1Current().Hash())
		})
	}
}

// newReorgedChainSyncer starts a syncer like a driver process does, with the L1 node at the given head.
func newReorgedChainSyncer(ctx context.Context, t *testing.T, chain *reorgedChain, l1Head int64) *Syncer {
	for number := range l1Head + 1 {
		chain.l1 = append(chain.l1, l1Header(number))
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
	return &Syncer{
		rpc:                     cli,
		state:                   driverState,
		progressTracker:         beaconsync.NewSyncProgressTracker(client),
		blocksInserter:          chain,
		derivationSourceFetcher: derivation.NewDerivationSourceFetcher(cli, nil),
	}
}

func l1Header(number int64) *types.Header {
	return &types.Header{Number: big.NewInt(number), Difficulty: common.Big0}
}

// proposalL1Blocks maps the proposals on the canonical L1 chain to their L1 blocks. If a block is reorged, its
// proposal is gone.
var proposalL1Blocks = map[int64]int64{1: 1, 2: 3, 3: 5}

// reorgedChain serves the canonical L1 chain up to the head of the L1 node, and an L2 execution engine in
// which each proposal has one block.
type reorgedChain struct {
	l1          []*types.Header
	newL1Block  bool // arrives after the first read of the L1 head
	origins     map[string]*rawdb.L1Origin
	lostL2Block int64 // has an L1Origin, but the block is missing until it is inserted again
	inserted    []string
}

func (*reorgedChain) ChainId() hexutil.Uint64 { return 1 }

func (c *reorgedChain) Call(args map[string]any, at gethrpc.BlockNumberOrHash) (hexutil.Bytes, error) {
	switch input := args["input"].(string); input[:10] {
	case hexutil.Encode(encoding.ShastaInboxABI.Methods["getCoreState"].ID):
		l1Block := int64(len(c.l1) - 1)
		if number, ok := at.Number(); ok && number >= 0 {
			l1Block = number.Int64()
		}
		nextProposalID, lastProposalBlock := int64(1), int64(1)
		for _, height := range proposalL1Blocks {
			if height <= l1Block && c.hasProposal(height) {
				nextProposalID++
				lastProposalBlock = max(lastProposalBlock, height)
			}
		}
		return encoding.ShastaInboxABI.Methods["getCoreState"].Outputs.Pack(shastaBindings.IInboxCoreState{
			NextProposalId:          big.NewInt(nextProposalID),
			LastProposalBlockId:     big.NewInt(lastProposalBlock),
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

func (c *reorgedChain) hasProposal(height int64) bool {
	return c.l1[height].Hash() == l1Header(height).Hash()
}

func (c *reorgedChain) GetLogs(query struct{ FromBlock, ToBlock gethrpc.BlockNumber }) ([]types.Log, error) {
	event := encoding.ShastaInboxABI.Events["Proposed"]
	logs := []types.Log{}
	for id, height := range proposalL1Blocks {
		if height < query.FromBlock.Int64() || height > query.ToBlock.Int64() || !c.hasProposal(height) {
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
		if c.lostL2Block != 0 && number.Int64() == c.lostL2Block {
			return nil, nil
		}
		return l2Block(number.Int64())
	}
	if number < 0 {
		head := c.l1[len(c.l1)-1]
		if c.newL1Block {
			c.newL1Block = false
			c.l1 = append(c.l1, l1Header(int64(len(c.l1))))
		}
		return head, nil
	}
	if number.Int64() >= int64(len(c.l1)) {
		return nil, nil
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

func (c *reorgedChain) HeadL1Origin() (head *rawdb.L1Origin) {
	for _, origin := range c.origins {
		if head == nil || origin.BlockID.Cmp(head.BlockID) > 0 {
			head = origin
		}
	}
	return head
}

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
	if meta.GetProposalID().Int64() == c.lostL2Block {
		c.lostL2Block = 0
	}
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
