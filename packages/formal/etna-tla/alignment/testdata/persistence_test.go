package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"testing"
	"time"

	dbm "github.com/cometbft/cometbft-db"
	abcicli "github.com/cometbft/cometbft/abci/client"
	"github.com/cometbft/cometbft/abci/example/kvstore"
	abci "github.com/cometbft/cometbft/abci/types"
	"github.com/cometbft/cometbft/consensus"
	"github.com/cometbft/cometbft/libs/log"
	"github.com/cometbft/cometbft/mempool"
	cmtproto "github.com/cometbft/cometbft/proto/tendermint/types"
	"github.com/cometbft/cometbft/proxy"
	sm "github.com/cometbft/cometbft/state"
	"github.com/cometbft/cometbft/store"
	"github.com/cometbft/cometbft/types"
	"github.com/stretchr/testify/require"
)

// Count calls reaching the real application. The handshaker can also apply a
// saved response with its own mock connection, which only increments NBlocks.
type diskApp struct {
	proxy.AppConns
	proxy.AppConnConsensus
	query                           proxy.AppConnQuery
	finalized, commits, initialized int64
	interrupt                       func(int64) bool
}

func (a *diskApp) Query() proxy.AppConnQuery         { return a.query }
func (a *diskApp) Consensus() proxy.AppConnConsensus { return a }

func (a *diskApp) InitChain(ctx context.Context, req *abci.RequestInitChain) (*abci.ResponseInitChain, error) {
	a.initialized++
	return a.AppConnConsensus.InitChain(ctx, req)
}

func (a *diskApp) FinalizeBlock(ctx context.Context, req *abci.RequestFinalizeBlock) (*abci.ResponseFinalizeBlock, error) {
	a.finalized++
	return a.AppConnConsensus.FinalizeBlock(ctx, req)
}

var stopAtCommit = errors.New("fixture stopped at Commit")

func (a *diskApp) Commit(ctx context.Context) (*abci.ResponseCommit, error) {
	if a.interrupt != nil && a.interrupt(3) {
		return nil, stopAtCommit
	}
	a.commits++
	resp, err := a.AppConnConsensus.Commit(ctx)
	if err == nil && a.interrupt != nil && a.interrupt(4) {
		return nil, stopAtCommit
	}
	return resp, err
}

type diskStores struct {
	app    *diskApp
	db     dbm.DB
	states sm.Store
	blocks *store.BlockStore
}

func withDiskStores(t *testing.T, dir string, run func(d diskStores)) {
	open := func(name string) dbm.DB {
		db, err := dbm.NewGoLevelDB(name, dir)
		require.NoError(t, err)
		return db
	}
	db := open("app")
	defer func() { require.NoError(t, db.Close()) }()
	states := sm.NewStore(open("state"), sm.StoreOptions{})
	defer func() { require.NoError(t, states.Close()) }()
	blocks := store.NewBlockStore(open("blockstore"))
	defer func() { require.NoError(t, blocks.Close()) }()
	client := abcicli.NewLocalClient(nil, kvstore.NewApplication(db))
	app := &diskApp{
		AppConnConsensus: proxy.NewAppConnConsensus(client, proxy.NopMetrics()),
		query:            proxy.NewAppConnQuery(client, proxy.NopMetrics()),
	}
	run(diskStores{app, db, states, blocks})
}

func (d diskStores) state(t *testing.T) sm.State {
	state, err := d.states.Load()
	require.NoError(t, err)
	require.False(t, state.IsEmpty())
	return state
}

// Recognize only the v0.40.1 first-block invariant in #22547. Keep the
// recovery scope confined to the stock handshaker and rethrow other panics.
func (d diskStores) restart(t *testing.T, gen *types.GenesisDoc) (result, replayed int64) {
	state := d.state(t)
	height := d.blocks.Height()
	hs := consensus.NewHandshaker(d.states, state, d.blocks, gen)
	defer func() {
		if p := recover(); p != nil {
			if height != gen.InitialHeight || height != state.InitialHeight || height <= 1 || state.LastBlockHeight != 0 ||
				p != fmt.Sprintf("StoreBlockHeight (%d) > StateBlockHeight + 1 (1)", height) {
				panic(p)
			}
			result, replayed = 2, int64(hs.NBlocks())
		}
	}()
	require.NoError(t, hs.HandshakeWithContext(t.Context(), d.app))
	return 1, int64(hs.NBlocks())
}

// Keep the payloads observed at each height across cold opens. A height
// alone cannot distinguish a correct replay from a changed response or block.
type diskHistory struct {
	initial, target int64
	seen            map[int64]*types.Commit
	states          map[int64]sm.State
	responses       map[int64]*abci.ResponseFinalizeBlock
}

func (history diskHistory) read(t *testing.T, d diskStores) []int64 {
	initial, target := history.initial, history.target
	// One transaction per block makes the stock KVStore hash change on every Commit.
	hash := func(h int64) []byte {
		if h == 0 {
			return (kvstore.State{}).Hash()
		}
		require.True(t, h >= initial && h <= target)
		return (kvstore.State{Size: h - initial + 1}).Hash()
	}

	// KVStore mutates its in-memory height during FinalizeBlock. Borrow
	// the DB to read only the committed state, including inside Commit.
	reader := kvstore.NewApplication(d.db)
	info, err := reader.Info(t.Context(), proxy.RequestInfo)
	require.NoError(t, err)
	app := info.LastBlockHeight
	require.Equal(t, hash(app), info.LastBlockAppHash)
	tip, err := reader.Query(t.Context(), &abci.RequestQuery{Data: []byte("tip")})
	require.NoError(t, err)
	if app == 0 {
		require.Nil(t, tip.Value)
	} else {
		require.Equal(t, fmt.Sprint(app), string(tip.Value))
	}

	state := d.state(t)
	h := state.LastBlockHeight
	require.Equal(t, hash(h), state.AppHash)
	if previous, ok := history.states[h]; ok {
		require.True(t, previous.Equals(state), "state changed at %d", h)
	}
	history.states[h] = state
	if h > 0 {
		require.NotNil(t, history.seen[h])
		require.Equal(t, history.seen[h].BlockID, state.LastBlockID)
	}
	for height, commit := range history.seen {
		block := d.blocks.LoadBlock(height)
		require.NotNil(t, block)
		require.Equal(t, commit.BlockID.Hash, block.Hash())
		require.Equal(t, commit.BlockID, d.blocks.LoadBlockMeta(height).BlockID)
		saved := d.blocks.LoadSeenCommit(height)
		require.NotNil(t, saved)
		require.Equal(t, commit.ToProto(), saved.ToProto())
	}

	var persisted, last int64
	for height := initial; height <= target; height++ {
		resp, err := d.states.LoadFinalizeBlockResponse(height)
		if errors.Is(err, sm.ErrNoABCIResponsesForHeight{Height: height}) {
			require.Nil(t, history.responses[height])
			require.Greater(t, height, h)
			continue
		}
		require.NoError(t, err)
		require.Equal(t, hash(height), resp.AppHash)
		require.Len(t, resp.TxResults, 1)
		require.Zero(t, resp.TxResults[0].Code)
		if previous := history.responses[height]; previous != nil {
			require.Equal(t, previous, resp)
		}
		history.responses[height] = resp
		last = height
		if height == h {
			require.Equal(t, sm.TxResultsHash(resp.TxResults), state.LastResultsHash)
		}
		if height == target {
			persisted = 1
		}
	}
	if last != 0 {
		resp, err := d.states.LoadLastFinalizeBlockResponse(last)
		require.NoError(t, err)
		require.Equal(t, history.responses[last], resp)
	}

	return []int64{app, d.blocks.Height(), h, persisted}
}

const persistenceChain = "persistence"

func persistenceTrace(t *testing.T, initial, target, cut int64, observe func([]int64),
	snapshot func(*testing.T, string, diskHistory, *types.GenesisDoc),
) [][]int64 {
	dir := t.TempDir()
	validator := types.NewMockPV()
	pub, err := validator.GetPubKey()
	require.NoError(t, err)
	gen := &types.GenesisDoc{
		ChainID: persistenceChain, GenesisTime: time.Unix(1600000000, 0).UTC(), InitialHeight: initial,
		Validators: []types.GenesisValidator{{PubKey: pub, Power: 1}},
	}

	history := diskHistory{
		initial: initial, target: target,
		seen:      map[int64]*types.Commit{},
		states:    map[int64]sm.State{},
		responses: map[int64]*abci.ResponseFinalizeBlock{},
	}
	var rows [][]int64
	record := func(d diskStores, event, result, replayed int64) {
		row := append([]int64{initial, target, cut, event}, history.read(t, d)...)
		var finalized, commits, initialized int64
		if result != 0 {
			finalized, commits, initialized = d.app.finalized, d.app.commits, d.app.initialized
		}
		row = append(row, result, replayed, finalized, commits, initialized)
		rows = append(rows, row)
		if observe != nil {
			observe(row)
		}
	}

	withDiskStores(t, dir, func(d diskStores) {
		genesis, err := sm.MakeGenesisState(gen)
		require.NoError(t, err)
		require.NoError(t, d.states.Save(genesis))
		hs := consensus.NewHandshaker(d.states, genesis, d.blocks, gen)
		require.NoError(t, hs.HandshakeWithContext(t.Context(), d.app))
		require.Equal(t, int64(1), d.app.initialized)
		exec := sm.NewBlockExecutor(d.states, log.NewNopLogger(), d.app, &mempool.NopMempool{}, sm.EmptyEvidencePool{}, d.blocks)
		parent := &types.Commit{}
		for h := initial; h <= target; h++ {
			if h == target {
				record(d, 1, 0, 0)
				if cut == 1 {
					return
				}
			}
			state := d.state(t)
			block, err := state.MakeBlock(h, []types.Tx{[]byte(fmt.Sprintf("tip=%d", h))}, parent, nil, pub.Address())
			require.NoError(t, err)
			parts, err := block.MakePartSet(types.BlockPartSizeBytes)
			require.NoError(t, err)
			id := types.BlockID{Hash: block.Hash(), PartSetHeader: parts.Header()}
			vote := types.MakeVoteNoError(t, validator, gen.ChainID, 0, h, 0, cmtproto.PrecommitType, id, block.Time.Add(time.Second))
			parent = &types.Commit{Height: h, BlockID: id, Signatures: []types.CommitSig{vote.CommitSig()}}
			require.NoError(t, state.Validators.VerifyCommit(gen.ChainID, id, h, parent))
			d.blocks.SaveBlock(block, parts, parent)
			history.seen[h] = parent
			if h == target {
				record(d, 2, 0, 0)
				if cut == 2 {
					return
				}
				d.app.interrupt = func(event int64) bool {
					record(d, event, 0, 0)
					return cut == event
				}
			}
			applied, err := exec.ApplyBlock(state, id, block)
			if h == target && cut < 5 {
				// BlockExecutor formats the Commit error without wrapping it.
				require.EqualError(t, err, "commit failed for application: "+stopAtCommit.Error())
				return
			}
			require.NoError(t, err)
			require.True(t, applied.Equals(d.state(t)))
		}
		record(d, 5, 0, 0)
	})
	// Give the launcher a copy before either direct restart reopens the stores.
	if snapshot != nil {
		snapshot(t, dir, history, gen)
	}
	for event := int64(7); event <= 8; event++ {
		withDiskStores(t, dir, func(d diskStores) {
			if event == 7 {
				record(d, 6, 0, 0)
			} else {
				require.Equal(t, rows[len(rows)-1][4:8], history.read(t, d), "second cold open changed stores")
			}
			result, replayed := d.restart(t, gen)
			record(d, event, result, replayed)
		})
	}
	// The promotion projection stops at the first handshake. Check the
	// second cold restart for every schedule even when it is not exported.
	n := int(cut)
	require.Len(t, rows, n+3)
	require.Equal(t, rows[n-1][4:8], rows[n][4:8], "cold open changed stores")
	require.Equal(t, rows[n+1][4:9], rows[n+2][4:9], "second restart changed recovery")
	require.Equal(t, []int64{0, 0, 0}, rows[n+2][9:12], "second restart re-executed a block")
	if rows[n+1][4] > 0 {
		require.Zero(t, rows[n+2][12], "second restart initialized a committed app")
	}
	return rows
}

func TestEtnaPersistence(t *testing.T) {
	pairs := [][2]int64{{1, 1}, {2, 2}, {7, 7}, {7, 8}, {1001, 1001}, {1001, 1002}}
	var cases [][]int64
	if raw := os.Getenv("ETNA_PERSISTENCE"); raw != "" {
		require.NoError(t, json.Unmarshal([]byte(raw), &cases))
		require.NotEmpty(t, cases)
	} else {
		for _, pair := range pairs {
			for cut := int64(1); cut <= 5; cut++ {
				cases = append(cases, []int64{pair[0], pair[1], cut})
			}
		}
	}
	for _, c := range cases {
		require.Len(t, c, 3)
		require.Contains(t, pairs, [2]int64{c[0], c[1]})
		require.True(t, c[2] >= 1 && c[2] <= 5, "invalid cut %d", c[2])
		t.Run(fmt.Sprint(c), func(t *testing.T) {
			rows := persistenceTrace(t, c[0], c[1], c[2], nil, nil)
			data, err := json.Marshal(rows)
			require.NoError(t, err)
			fmt.Println("ETNA " + string(data))
		})
	}
}
