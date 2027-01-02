package main

import (
	"bytes"
	"encoding/json"
	"fmt"
	"math"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"reflect"
	"testing"
	"time"

	dbm "github.com/cometbft/cometbft-db"
	abcicli "github.com/cometbft/cometbft/abci/client"
	abci "github.com/cometbft/cometbft/abci/types"
	cfg "github.com/cometbft/cometbft/config"
	"github.com/cometbft/cometbft/crypto/ed25519"
	"github.com/cometbft/cometbft/libs/log"
	"github.com/cometbft/cometbft/mempool"
	"github.com/cometbft/cometbft/node"
	"github.com/cometbft/cometbft/p2p"
	"github.com/cometbft/cometbft/proxy"
	"github.com/cometbft/cometbft/rpc/core"
	rpc "github.com/cometbft/cometbft/rpc/jsonrpc/server"
	sm "github.com/cometbft/cometbft/state"
	"github.com/cometbft/cometbft/store"
	"github.com/cometbft/cometbft/types"

	"github.com/taikoxyz/taiko-mono/packages/taiko-client-rs/tools/etna-comet/internal/checkpoint"
)

type syncCase struct {
	Mode                   int
	BasePin                uint64
	Steps                  []int
	Socket, Store, Genesis string
	ParentHash             []byte
	Proposals              []replayBlock
}

const baseHeight int64 = 8
const tipHeight = baseHeight + 2

type stoppedPeer struct {
	states sm.Store
	blocks *store.BlockStore
	hashes map[int64][]byte
}

func (p stoppedPeer) WaitSync() bool { return false }

// The single-validator chain stops at s. Only the parent Comet ID at b-1
// is symbolic. Build and sign b..s using the Rust producer's actual payloads.
func (c syncCase) peer(t *testing.T, base int64) stoppedPeer {
	t.Helper()
	p := stoppedPeer{
		states: sm.NewStore(dbm.NewMemDB(), sm.StoreOptions{}),
		blocks: store.NewBlockStore(dbm.NewMemDB()),
		hashes: map[int64][]byte{},
	}
	t.Cleanup(func() { check(t, p.blocks.Close()); check(t, p.states.Close()) })
	doc, err := types.GenesisDocFromJSON([]byte(c.Genesis))
	check(t, err)
	st, err := sm.MakeGenesisState(doc)
	check(t, err)
	st.Version.Consensus.App = st.ConsensusParams.Version.App
	st.LastValidators = st.Validators
	st.LastBlockID = types.BlockID{
		Hash:          bytes.Repeat([]byte{1}, 32),
		PartSetHeader: types.PartSetHeader{Total: 1, Hash: make([]byte, 32)},
	}
	st.AppHash = c.ParentHash
	st.LastResultsHash = sm.TxResultsHash([]*abci.ExecTxResult{{}})
	v := st.Validators.Validators[0]
	for i, proposal := range c.Proposals {
		h := proposal.Height
		if h != base+int64(i) || !bytes.Equal(st.NextValidators.Hash(), proposal.Next) {
			t.Fatalf("unexpected peer proposal %d", h)
		}
		when := time.Unix(proposal.Time, 0).UTC()
		commit := fixtureCommit(t, st.ChainID, h-1, st.LastBlockID, when, v)
		block, err := st.MakeBlock(h, []types.Tx{proposal.Tx}, commit, nil, proposal.Proposer)
		check(t, err)
		check(t, block.ValidateBasic())
		parts, err := block.MakePartSet(types.BlockPartSizeBytes)
		check(t, err)
		id := types.BlockID{Hash: block.Hash(), PartSetHeader: parts.Header()}
		seenAt := when.Add(time.Second)
		if i+1 < len(c.Proposals) {
			seenAt = time.Unix(c.Proposals[i+1].Time, 0).UTC()
		}
		p.blocks.SaveBlock(block, parts, fixtureCommit(t, st.ChainID, h, id, seenAt, v))
		p.hashes[h] = proposal.AppHash
		st.LastBlockHeight, st.LastBlockTime, st.LastBlockID, st.AppHash = h, when, id, proposal.AppHash
		if h == base {
			st.LastHeightConsensusParamsChanged = h + 1
			check(t, p.states.Bootstrap(st))
		}
	}
	if p.blocks.Height() != tipHeight {
		t.Fatalf("expected peer blocks %d..%d", base, tipHeight)
	}
	return p
}

func (p stoppedPeer) rpc(t *testing.T) string {
	env := core.Environment{StateStore: p.states, BlockStore: p.blocks, ConsensusReactor: p}
	mux := http.NewServeMux()
	routes := env.GetRoutes()
	rpc.RegisterRPCFuncs(mux, core.RoutesMap{
		"commit": routes["commit"], "validators": routes["validators"],
		"consensus_params": routes["consensus_params"],
	}, log.NewNopLogger())
	srv := httptest.NewServer(mux)
	t.Cleanup(srv.Close)
	return srv.URL
}

// Keep the certified headers and commits unchanged but vary a consensus
// parameter outside the block limits they commit to. Check the live home
// before retrying against the original RPC servers on the same directory.
func (p stoppedPeer) checkParamMismatch(t *testing.T, config *cfg.Config, root []byte) {
	t.Helper()
	state, err := p.states.Load()
	check(t, err)
	state.ConsensusParams.Evidence.MaxAgeNumBlocks++
	p.states = sm.NewStore(dbm.NewMemDB(), sm.StoreOptions{})
	t.Cleanup(func() { check(t, p.states.Close()) })
	check(t, p.states.Bootstrap(state))
	probe := *config
	settings := *config.StateSync
	probe.StateSync = &settings
	primary := p.rpc(t)
	probe.StateSync.RPCServers = []string{primary, config.StateSync.RPCServers[1]}
	_, err = checkpoint.Bootstrap(t.Context(), &probe, root)
	refused(t, err, "consensus params from "+primary+" are not the genesis document's")
	checkEmptyHome(t, config)
}

func checkEmptyHome(t *testing.T, config *cfg.Config) {
	t.Helper()
	for _, name := range []string{"state.db", "blockstore.db"} {
		if _, err := os.Lstat(filepath.Join(config.DBDir(), name)); !os.IsNotExist(err) {
			t.Fatalf("expected no live %s, got %v", name, err)
		}
	}
}

// Run the actual startup handshake and consume the offline marker without
// starting P2P. Release all databases before reopening the stopped home.
func syncStartup(t *testing.T, config *cfg.Config) {
	t.Helper()
	var opened []dbm.DB
	provider := func(ctx *cfg.DBContext) (dbm.DB, error) {
		db, err := cfg.DefaultDBProvider(ctx)
		if err == nil {
			opened = append(opened, db)
		}
		return db, err
	}
	defer func() {
		for _, db := range opened {
			check(t, db.Close())
		}
	}()
	n, err := node.NewNode(config, types.NewMockPV(), &p2p.NodeKey{PrivKey: ed25519.GenPrivKey()},
		proxy.DefaultClientCreator(config.ProxyApp, config.ABCI, config.DBDir()),
		node.DefaultGenesisDocProviderFunc(config), provider,
		node.DefaultMetricsProvider(config.Instrumentation), log.NewNopLogger())
	check(t, err)
	check(t, n.EventBus().Stop())
	check(t, n.ProxyApp().Stop())
}

func syncStores(t *testing.T, config, blockConfig *cfg.Config) (sm.Store, *store.BlockStore, func()) {
	t.Helper()
	states, err := cfg.DefaultDBProvider(&cfg.DBContext{ID: "state", Config: config})
	check(t, err)
	blocks, err := cfg.DefaultDBProvider(&cfg.DBContext{ID: "blockstore", Config: blockConfig})
	check(t, err)
	return sm.NewStore(states, sm.StoreOptions{}), store.NewBlockStore(blocks), func() {
		check(t, blocks.Close())
		check(t, states.Close())
	}
}

// With no client, interrupt after saving the block. Only the stock handshake
// may apply that block. Otherwise use the regular stock block executor.
func (p stoppedPeer) deliver(t *testing.T, config *cfg.Config, app abcicli.Client, h int64) {
	t.Helper()
	st, blocks, closeStores := syncStores(t, config, config)
	defer closeStores()
	block := p.blocks.LoadBlock(h)
	parts, err := block.MakePartSet(types.BlockPartSizeBytes)
	check(t, err)
	commit := p.blocks.LoadSeenCommit(h)
	blocks.SaveBlock(block, parts, commit)
	if app == nil {
		return
	}
	conn := proxy.NewAppConnConsensus(app, proxy.NopMetrics())
	check(t, applyStored(t, st, blocks, conn, h))
}

func applyStored(t *testing.T, st sm.Store, blocks *store.BlockStore, conn proxy.AppConnConsensus, h int64) error {
	t.Helper()
	state, err := st.Load()
	check(t, err)
	exec := sm.NewBlockExecutor(st, log.NewNopLogger(), conn, &mempool.NopMempool{}, sm.EmptyEvidencePool{}, blocks)
	_, err = exec.ApplyBlock(state, blocks.LoadSeenCommit(h).BlockID, blocks.LoadBlock(h))
	return err
}

// Compare the persisted fields. Commit.Hash covers the signatures alone.
func sameSeenCommit(got, want *types.Commit) bool {
	return got != nil && want != nil && reflect.DeepEqual(got.ToProto(), want.ToProto())
}

// Inspect the live paths before opening either database. Opening an absent
// block store with the default provider would create it and change the retry.
func (p stoppedPeer) readBack(t *testing.T, config *cfg.Config, head int64, pending bool) (int64, int64) {
	t.Helper()
	blocksAt := *config
	installed := int64(2)
	if _, err := os.Stat(filepath.Join(config.DBDir(), "blockstore.db")); os.IsNotExist(err) {
		blocksAt.DBPath = filepath.Join(config.DBPath, "bootstrap")
		installed = 1
	} else {
		check(t, err)
	}
	_, err := os.Stat(filepath.Join(config.DBDir(), "state.db"))
	check(t, err)
	_, err = os.Stat(filepath.Join(blocksAt.DBDir(), "blockstore.db"))
	check(t, err)
	st, blocks, closeStores := syncStores(t, config, &blocksAt)
	defer closeStores()
	_, offline := p.checkStores(t, st, blocks, head, pending)
	return offline, installed
}

// ApplyBlock already holds both databases when it calls Commit.
func (p stoppedPeer) checkStores(t *testing.T, st sm.Store, blocks *store.BlockStore, head int64, pending bool) (sm.State, int64) {
	t.Helper()
	state, err := st.Load()
	check(t, err)
	seen := blocks.LoadSeenCommit(head)
	if state.LastBlockHeight != head || !bytes.Equal(state.AppHash, p.hashes[head]) ||
		!sameSeenCommit(seen, p.blocks.LoadSeenCommit(head)) || !seen.BlockID.Equals(state.LastBlockID) {
		t.Fatalf("stored Comet state or seen commit disagrees with the peer at %d", head)
	}
	wantBlock := head
	if pending {
		wantBlock++
		block := blocks.LoadBlock(wantBlock)
		commit := blocks.LoadSeenCommit(wantBlock)
		want := p.blocks.LoadSeenCommit(wantBlock)
		if block == nil || !block.LastBlockID.Equals(state.LastBlockID) ||
			!sameSeenCommit(commit, want) || !bytes.Equal(block.Hash(), want.BlockID.Hash) {
			t.Fatalf("pending block or seen commit changed at %d", wantBlock)
		}
	} else if head == p.blocks.Base() {
		wantBlock = 0
	}
	if blocks.Height() != wantBlock {
		t.Fatalf("block store height %d, want %d", blocks.Height(), wantBlock)
	}
	offline, err := st.GetOfflineStateSyncHeight()
	check(t, err)
	return state, offline
}

func readSyncCase(t *testing.T) syncCase {
	t.Helper()
	path := os.Getenv("ETNA_SYNC_INPUT")
	if path == "" {
		t.Skip("no sync fixture")
	}
	data, err := os.ReadFile(path)
	check(t, err)
	var c syncCase
	check(t, json.Unmarshal(data, &c))
	return c
}

func (c syncCase) connect(t *testing.T, peer stoppedPeer) (*cfg.Config, abcicli.Client, func(string)) {
	t.Helper()
	config := cfg.DefaultConfig().SetRoot(t.TempDir())
	cfg.EnsureRoot(config.RootDir)
	config.ProxyApp = c.Socket
	if time.Since(peer.blocks.LoadBlock(tipHeight).Time) <= config.StateSync.TrustPeriod {
		t.Fatal("fixture must exceed the stock trust period")
	}
	config.StateSync.RPCServers = []string{peer.rpc(t), peer.rpc(t)}
	app := abcicli.NewSocketClient(c.Socket, true)
	check(t, app.Start())
	t.Cleanup(func() { app.Stop() })
	// A transport flush must leave the initial Echo responsible for opening the app.
	check(t, app.Flush(t.Context()))
	echo := func(message string) {
		reply, err := app.Echo(t.Context(), message)
		check(t, err)
		if reply.Message != message {
			t.Fatal("missed ABCI barrier")
		}
	}
	return config, app, echo
}

func (p stoppedPeer) observe(t *testing.T, app abcicli.Client) (int64, observedStatus, []byte) {
	t.Helper()
	info, err := app.Info(t.Context(), proxy.RequestInfo)
	check(t, err)
	head := info.LastBlockHeight
	if len(p.hashes[head]) != 32 || !bytes.Equal(info.LastBlockAppHash, p.hashes[head]) {
		t.Fatalf("unexpected Info at %d", head)
	}
	status, err := app.Query(t.Context(), &abci.RequestQuery{Path: "/status"})
	check(t, err)
	// decodeStatus offsets both heights for the restart fixture.
	got := decodeStatus(t, status.Value)
	if status.Code != 0 || status.Height != head || got.head != int(head)+39 {
		t.Fatal("status disagrees with Info")
	}
	return head, got, status.Value
}

func TestEtnaSync(t *testing.T) {
	c := readSyncCase(t)
	peer := c.peer(t, baseHeight)
	config, app, echo := c.connect(t, peer)
	tip := peer.blocks.LoadSeenCommit(tipHeight).BlockID.Hash.String()
	var rows [][]int64
	var partialState os.FileInfo
	var firstPin uint64
	for _, step := range c.Steps {
		poll := "refresh"
		switch step {
		case 1:
			echo(tip)
		case 2, 6:
			genesis, root, err := publishedStart(c.Store)
			check(t, err)
			_, err = installGenesis(config, genesis)
			check(t, err)
			if c.Mode == 1 {
				peer.checkParamMismatch(t, config, root)
			}
			done, err := checkpoint.Bootstrap(t.Context(), config, root)
			check(t, err)
			if !done || config.StateSync.TrustPeriod != math.MaxInt64 ||
				config.StateSync.TrustHeight != tipHeight || config.StateSync.TrustHash != tip {
				t.Fatal("failed to bootstrap from the published root")
			}
			statePath := filepath.Join(config.DBDir(), "state.db")
			if step == 6 {
				// Reconstruct the layout between the two renames using the
				// real, closed databases. No hook changes the launcher.
				staged := filepath.Join(config.DBDir(), "bootstrap")
				check(t, os.Mkdir(staged, 0700))
				check(t, os.Rename(filepath.Join(config.DBDir(), "blockstore.db"), filepath.Join(staged, "blockstore.db")))
				partialState, err = os.Stat(statePath)
				check(t, err)
			} else if partialState != nil {
				replacement, err := os.Stat(statePath)
				check(t, err)
				if os.SameFile(partialState, replacement) {
					t.Fatal("retry kept the partially installed state database")
				}
			}
		case 3:
			syncStartup(t, config)
			if c.Mode != 3 {
				peer.deliver(t, config, app, baseHeight+1)
			}
		case 4:
			peer.deliver(t, config, app, tipHeight)
		case 5:
			if c.Mode == 3 {
				syncStartup(t, config)
				peer.deliver(t, config, nil, baseHeight+1)
			}
			// A new launcher has no in-memory trust settings from its predecessor.
			servers := config.StateSync.RPCServers
			config.StateSync = cfg.DefaultStateSyncConfig()
			config.StateSync.RPCServers = servers
			if c.Mode == 6 || c.Mode == 7 {
				echo("reopen_tip")
				poll = "" // Sample status before this process has looked at L1 for trust.
			} else {
				echo("reopen")
			}
			genesis, root, err := publishedStart(c.Store)
			check(t, err)
			_, err = installGenesis(config, genesis)
			check(t, err)
			if c.Mode == 3 {
				done, err := checkpoint.Bootstrap(t.Context(), config, root)
				check(t, err)
				if done {
					t.Fatal("overwrote the first saved block")
				}
			}
			if c.Mode == 4 || c.Mode == 6 || c.Mode == 7 {
				syncStartup(t, config)
			}
		case 7:
			poll = "missing_record"
		case 8:
			poll = "retry_record"
		default:
			t.Fatalf("bad step %d", step)
		}
		if poll != "" {
			echo(poll)
		}
		head, got, _ := peer.observe(t, app)
		var target, pin, offline, installed int64
		if got.target != 0 {
			if step == 1 {
				firstPin = got.pin
			}
			if got.target != int(tipHeight)+39 || firstPin == 0 || got.pin < firstPin ||
				got.pin-firstPin >= math.MaxInt64 {
				t.Fatal("unexpected trust target or finalized L1 block")
			}
			target = int64(got.target - 39)
			pin = 1 + int64(got.pin-firstPin) // Reserve zero for no observed target.
		}
		if step == 1 {
			checkEmptyHome(t, config)
		} else {
			offline, installed = peer.readBack(t, config, head, step == 5 && c.Mode == 3)
		}
		_, raw, err := publishedStart(c.Store)
		check(t, err)
		var root checkpoint.Start
		if raw != nil {
			check(t, json.Unmarshal(raw, &root))
			if root.Height != baseHeight || root.AppHash != fmt.Sprintf("%X", peer.hashes[baseHeight]) || root.TrustHash != tip {
				t.Fatal("wrong published root")
			}
		}
		rows = append(rows, []int64{int64(c.Mode), int64(step), head, root.TrustHeight,
			offline, int64(got.phase), target, pin, installed})
	}
	result, err := json.Marshal(rows)
	check(t, err)
	fmt.Println("ETNA " + string(result))
}
