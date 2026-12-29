package consensus_test

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"testing"
	"time"

	"github.com/stretchr/testify/require"

	abcicli "github.com/cometbft/cometbft/abci/client"
	abci "github.com/cometbft/cometbft/abci/types"
	cfg "github.com/cometbft/cometbft/config"
	"github.com/cometbft/cometbft/consensus"
	"github.com/cometbft/cometbft/crypto/secp256k1eth"
	"github.com/cometbft/cometbft/libs/log"
	"github.com/cometbft/cometbft/mempool"
	"github.com/cometbft/cometbft/node"
	cmtproto "github.com/cometbft/cometbft/proto/tendermint/types"
	"github.com/cometbft/cometbft/proxy"
	"github.com/cometbft/cometbft/rpc/core"
	rpc "github.com/cometbft/cometbft/rpc/jsonrpc/server"
	sm "github.com/cometbft/cometbft/state"
	"github.com/cometbft/cometbft/store"
	"github.com/cometbft/cometbft/types"
)

// Synthetic ABCI updates activate two heights later. Four equal-power
// validators replace the fallback at 129. At 130 a smaller member replaces
// the fourth. This fixture supplies the updates directly, without staking or EL.
type committeeApp struct {
	abci.BaseApplication
	keys map[string]types.PrivValidator
}

func (a committeeApp) validator(index byte, power int64) *types.Validator {
	sk := make(secp256k1eth.PrivKey, 32)
	sk[31] = index
	v := types.NewValidator(sk.PubKey(), power)
	a.keys[v.Address.String()] = types.NewMockPVWithParams(sk, false, false)
	return v
}

func (a committeeApp) FinalizeBlock(_ context.Context, req *abci.RequestFinalizeBlock) (*abci.ResponseFinalizeBlock, error) {
	var updates []abci.ValidatorUpdate
	for _, change := range map[int64][][2]byte{
		127: {{99, 0}, {1, 10}, {2, 10}, {3, 10}, {4, 10}},
		128: {{4, 0}, {5, 3}},
	}[req.Height] {
		power := int64(change[1]) * 1_000_000_000_000_000
		updates = append(updates, types.TM2PB.ValidatorUpdate(a.validator(change[0], power)))
	}
	return &abci.ResponseFinalizeBlock{ValidatorUpdates: updates, AppHash: bytes.Repeat([]byte{byte(req.Height)}, 32)}, nil
}

type history struct {
	db     sm.Store
	blocks *store.BlockStore
	exec   *sm.BlockExecutor
}

func newConfig(t *testing.T) *cfg.Config {
	c := cfg.DefaultConfig().SetRoot(t.TempDir())
	cfg.EnsureRoot(c.RootDir)
	return c
}

func newHistory(t *testing.T, app abci.Application, c *cfg.Config) history {
	stateDB, err := cfg.DefaultDBProvider(&cfg.DBContext{ID: "state", Config: c})
	require.NoError(t, err)
	db := sm.NewStore(stateDB, sm.StoreOptions{})
	t.Cleanup(func() { require.NoError(t, db.Close()) })
	blockDB, err := cfg.DefaultDBProvider(&cfg.DBContext{ID: "blockstore", Config: c})
	require.NoError(t, err)
	blocks := store.NewBlockStore(blockDB)
	t.Cleanup(func() { require.NoError(t, blocks.Close()) })
	conn := proxy.NewAppConnConsensus(abcicli.NewLocalClient(nil, app), proxy.NopMetrics())
	exec := sm.NewBlockExecutor(db, log.NewNopLogger(), conn, &mempool.NopMempool{}, sm.EmptyEvidencePool{}, blocks)
	return history{db, blocks, exec}
}

func (h history) WaitSync() bool { return false }

func (h history) serve(t *testing.T) string {
	env := core.Environment{StateStore: h.db, BlockStore: h.blocks, ConsensusReactor: h}
	mux := http.NewServeMux()
	routes := env.GetRoutes()
	rpc.RegisterRPCFuncs(mux, core.RoutesMap{
		"commit": routes["commit"], "validators": routes["validators"],
		"consensus_params": routes["consensus_params"],
	}, log.NewNopLogger())
	server := httptest.NewServer(mux)
	t.Cleanup(server.Close)
	return server.URL
}

func (h history) apply(t *testing.T, st sm.State, block *types.Block, commit *types.Commit) sm.State {
	parts, err := block.MakePartSet(types.BlockPartSizeBytes)
	require.NoError(t, err)
	h.blocks.SaveBlock(block, parts, commit)
	next, err := h.exec.ApplyBlock(st, commit.BlockID, block)
	require.NoError(t, err)
	return next
}

const rootHeight = 141

func (h history) replay(t *testing.T, app committeeApp) (*types.GenesisDoc, map[int64]sm.State) {
	start := time.Now().UTC().Add(-time.Minute)
	params := types.DefaultConsensusParams()
	params.Validator.PubKeyTypes = []string{secp256k1eth.KeyType}
	genesis := &types.GenesisDoc{
		ChainID: "etna-test", InitialHeight: 127, GenesisTime: start, ConsensusParams: params,
		Validators: []types.GenesisValidator{{PubKey: app.validator(99, 1).PubKey, Power: 1}},
	}
	st, err := sm.MakeGenesisState(genesis)
	require.NoError(t, err)
	require.NoError(t, h.db.Save(st))
	states := make(map[int64]sm.State)
	prev := &types.Commit{}
	for height := st.InitialHeight; height <= rootHeight; height++ {
		block, err := st.MakeBlock(height, nil, prev, nil, st.Validators.GetProposer().Address)
		require.NoError(t, err)
		parts, err := block.MakePartSet(types.BlockPartSizeBytes)
		require.NoError(t, err)
		id := types.BlockID{Hash: block.Hash(), PartSetHeader: parts.Header()}
		votes := types.NewVoteSet(st.ChainID, height, 0, cmtproto.PrecommitType, st.Validators)
		var signers []types.PrivValidator
		for _, v := range st.Validators.Validators {
			signers = append(signers, app.keys[v.Address.String()])
		}
		commit, err := types.MakeExtCommit(id, height, 0, votes, signers, block.Time.Add(time.Second), false)
		require.NoError(t, err)
		prev = commit.ToCommit()
		st = h.apply(t, st, block, prev)
		states[height] = st
	}
	return genesis, states
}

func TestEtnaWAL(t *testing.T) {
	runWAL(t, nil)
}

func runWAL(t *testing.T, service consensus.WALSigner) {
	t.Helper()
	app := committeeApp{keys: make(map[string]types.PrivValidator)}
	full := newHistory(t, app, newConfig(t))
	_, states := full.replay(t, app)
	for _, mode := range []string{"retained", "missing"} {
		t.Run(mode, func(t *testing.T) {
			consensus.CheckWAL(t, states[rootHeight], full.exec, full.blocks, app.keys, mode == "retained", service)
		})
	}
}

func TestEtnaCheckpointPrevote(t *testing.T) {
	mode := os.Getenv("ETNA_LOAD_VALIDATORS")
	require.Contains(t, []string{"stock", "6227"}, mode)
	app := committeeApp{keys: make(map[string]types.PrivValidator)}
	full := newHistory(t, app, newConfig(t))
	genesis, states := full.replay(t, app)
	servers := []string{full.serve(t), full.serve(t)}
	for _, s := range []int64{130, 136} {
		b := s - 2
		t.Run(fmt.Sprintf("%s_%d", mode, s), func(t *testing.T) {
			c := newConfig(t)
			require.NoError(t, genesis.SaveAs(c.GenesisFile()))
			c.StateSync.RPCServers = servers
			c.StateSync.TrustHeight = s
			c.StateSync.TrustHash = states[s].LastBlockID.Hash.String()
			ctx, cancel := context.WithTimeout(t.Context(), 15*time.Second)
			defer cancel()
			require.NoError(t, node.BootstrapState(ctx, c, nil, uint64(b), states[b].AppHash))

			join := newHistory(t, app, c)
			offlineHeight, err := join.db.GetOfflineStateSyncHeight()
			require.NoError(t, err)
			require.Equal(t, b, offlineHeight)
			require.True(t, join.blocks.IsEmpty())
			commit := join.blocks.LoadSeenCommit(b)
			require.NotNil(t, commit)
			require.Equal(t, states[b].LastBlockID, commit.BlockID)
			st, err := join.db.Load()
			require.NoError(t, err)
			require.Equal(t, b, st.LastBlockHeight)

			// Only stock at s=136 reconstructs different priorities in this trace.
			aligned := mode == "6227" || s == 130
			for h := b; h <= rootHeight; h++ {
				if h > b {
					st = join.apply(t, st, full.blocks.LoadBlock(h), full.blocks.LoadSeenCommit(h))
				}
				ref := states[h]
				require.Equal(t, ref.LastBlockID, st.LastBlockID)
				require.Equal(t, ref.AppHash, st.AppHash)
				require.Equal(t, ref.LastValidators.Hash(), st.LastValidators.Hash())
				require.Equal(t, ref.Validators.Hash(), st.Validators.Hash())
				require.Equal(t, ref.NextValidators.Hash(), st.NextValidators.Hash())
				require.Equal(t, aligned, bytes.Equal(ref.Validators.ProposerPriorityHash(),
					st.Validators.ProposerPriorityHash()), "priorities at %d", h+1)
				require.Equal(t, aligned, bytes.Equal(ref.NextValidators.ProposerPriorityHash(),
					st.NextValidators.ProposerPriorityHash()), "priorities at %d", h+2)

				// RPC reconstructs the cached proposers for s-1 and s. The
				// first locally incremented set proposes at s+1.
				want, got := ref.Validators.GetProposer().Address, st.Validators.GetProposer().Address
				agree := aligned || h+1 != 142
				if h+1 >= s+1 {
					require.Equal(t, agree, bytes.Equal(want, got), "proposer at %d", h+1)
				}
				if h+1 == 141 || h+1 == 142 {
					t.Run(fmt.Sprintf("vote_%d", h+1), func(t *testing.T) {
						seen := full.blocks.LoadSeenCommit(h)
						proposal, err := ref.MakeBlock(h+1, nil, seen, nil, want)
						require.NoError(t, err)
						t.Logf("height %d replay proposer %s, joining proposer %s", h+1, want, got)
						consensus.CheckPrevote(t, ref, full.db, seen, proposal, app.keys, true)
						joining := consensus.CheckPrevote(t, st, join.db, seen, proposal, app.keys, agree)
						if s == 136 && proposal.Height == 142 {
							source := map[string]int64{"stock": 1, "6227": 2}[mode]
							var rows [][]int64
							for _, sample := range joining {
								rows = append(rows, append([]int64{source}, sample[:]...))
							}
							out, err := json.Marshal(rows)
							require.NoError(t, err)
							fmt.Println("ETNA", string(out))
						}
					})
				}
			}
		})
	}
}
