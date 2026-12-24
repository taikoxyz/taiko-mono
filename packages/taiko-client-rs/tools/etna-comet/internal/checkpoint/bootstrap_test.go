package checkpoint

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"net/http"
	"net/http/httptest"
	"net/http/httputil"
	"net/url"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
	"time"

	dbm "github.com/cometbft/cometbft-db"
	"github.com/cometbft/cometbft/abci/example/kvstore"
	abci "github.com/cometbft/cometbft/abci/types"
	cfg "github.com/cometbft/cometbft/config"
	"github.com/cometbft/cometbft/crypto/ed25519"
	"github.com/cometbft/cometbft/libs/log"
	"github.com/cometbft/cometbft/node"
	"github.com/cometbft/cometbft/p2p"
	"github.com/cometbft/cometbft/proxy"
	rpctest "github.com/cometbft/cometbft/rpc/test"
	sm "github.com/cometbft/cometbft/state"
	bs "github.com/cometbft/cometbft/store"
	"github.com/cometbft/cometbft/types"
)

// joinedApp answers Info as an app that installed its state after height with appHash.
type joinedApp struct {
	abci.BaseApplication
	height  int64
	appHash []byte
}

func (a *joinedApp) Info(context.Context, *abci.RequestInfo) (*abci.ResponseInfo, error) {
	return &abci.ResponseInfo{AppVersion: 1, LastBlockHeight: a.height, LastBlockAppHash: a.appHash}, nil
}

// joining is a fresh home beside a halted stock chain whose RPC serves it.
type joining struct {
	chain  *node.Node
	config *cfg.Config
	start  Start
	app    *joinedApp
}

// newJoining halts a one-validator stock chain at its landed checkpoint and prepares a home with its
// genesis document and RPC address.
func newJoining(t *testing.T) *joining {
	t.Helper()
	chain := rpctest.StartTendermint(kvstore.NewInMemoryApplication(), rpctest.SuppressStdout, rpctest.RecreateConfig)
	t.Cleanup(func() { rpctest.StopTendermint(chain) })
	for deadline := time.Now().Add(30 * time.Second); chain.BlockStore().Height() < 5; time.Sleep(20 * time.Millisecond) {
		if time.Now().After(deadline) {
			t.Fatalf("the chain stopped at %d", chain.BlockStore().Height())
		}
	}
	if err := chain.ConsensusReactor().Stop(); err != nil {
		t.Fatal(err)
	}
	config := cfg.DefaultConfig()
	config.SetRoot(filepath.Join(t.TempDir(), "comet"))
	cfg.EnsureRoot(config.RootDir)
	if err := chain.GenesisDoc().SaveAs(config.GenesisFile()); err != nil {
		t.Fatal(err)
	}
	config.StateSync.RPCServers = []string{chain.Config().RPC.ListenAddress, chain.Config().RPC.ListenAddress}
	j := &joining{chain: chain, config: config}
	j.land(chain.BlockStore().Height())
	return j
}

// land makes s the landed checkpoint that the home joins at.
func (j *joining) land(s int64) {
	height, appHash := s-2, j.chain.BlockStore().LoadBlockMeta(s-1).Header.AppHash
	j.app = &joinedApp{height: height, appHash: appHash}
	j.start = Start{
		Height: height, AppHash: fmt.Sprintf("%X", []byte(appHash)),
		TrustHeight: s, TrustHash: j.chain.BlockStore().LoadBlockMeta(s).BlockID.Hash.String(),
	}
}

func (j *joining) bootstrap(t *testing.T, start Start) (bool, error) {
	t.Helper()
	raw, err := json.Marshal(start)
	if err != nil {
		t.Fatal(err)
	}
	return Bootstrap(context.Background(), j.config, raw)
}

// stockStart runs stock node.NewNode, the startup `cometbft start` makes before it starts the
// node's services, on the home, and returns its error or panic.
func (j *joining) stockStart(t *testing.T) (err error) {
	t.Helper()
	var opened []dbm.DB
	defer func() {
		if r := recover(); r != nil {
			err = fmt.Errorf("stock startup panicked: %v", r)
		}
		for _, db := range opened {
			_ = db.Close()
		}
	}()
	n, err := node.NewNode(j.config, types.NewMockPV(), &p2p.NodeKey{PrivKey: ed25519.GenPrivKey()},
		proxy.NewLocalClientCreator(j.app), node.DefaultGenesisDocProviderFunc(j.config),
		func(ctx *cfg.DBContext) (dbm.DB, error) {
			db, err := cfg.DefaultDBProvider(ctx)
			if err == nil {
				opened = append(opened, db)
			}
			return db, err
		},
		node.DefaultMetricsProvider(j.config.Instrumentation), log.NewNopLogger())
	if err == nil {
		err = errors.Join(n.EventBus().Stop(), n.ProxyApp().Stop())
	}
	return err
}

// withStores opens home's stock state and block stores read-write for visit.
func withStores(t *testing.T, home string, visit func(sm.Store, *bs.BlockStore)) {
	t.Helper()
	data := filepath.Join(home, "data")
	stateDB, err := dbm.NewGoLevelDB("state", data)
	if err != nil {
		t.Fatal(err)
	}
	defer stateDB.Close()
	blockDB, err := dbm.NewGoLevelDB("blockstore", data)
	if err != nil {
		t.Fatal(err)
	}
	defer blockDB.Close()
	visit(sm.NewStore(stateDB, sm.StoreOptions{}), bs.NewBlockStore(blockDB))
}

// damage leaves a home without state.db and with a block store that does not open.
func damage(t *testing.T, config *cfg.Config) {
	t.Helper()
	for _, name := range []string{"state.db", "blockstore.db/CURRENT"} {
		if err := os.RemoveAll(filepath.Join(config.DBDir(), name)); err != nil {
			t.Fatal(err)
		}
	}
}

func tree(t *testing.T, root string) map[string]string {
	t.Helper()
	files := map[string]string{}
	err := filepath.WalkDir(root, func(path string, entry fs.DirEntry, err error) error {
		if err != nil || entry.IsDir() {
			return err
		}
		raw, err := os.ReadFile(path)
		rel, _ := filepath.Rel(root, path)
		files[rel] = string(raw)
		return err
	})
	if err != nil {
		t.Fatal(err)
	}
	return files
}

func TestStockStartsFromTheBootstrappedState(t *testing.T) {
	j := newJoining(t)
	want := j.chain.BlockStore().LoadBlockMeta(j.start.Height).BlockID
	if done, err := j.bootstrap(t, j.start); err != nil || !done {
		t.Fatalf("bootstrap %v: %v", done, err)
	}
	withStores(t, j.config.RootDir, func(states sm.Store, blocks *bs.BlockStore) {
		state, err := states.Load()
		if err != nil || state.LastBlockHeight != j.start.Height || !state.LastBlockID.Equals(want) {
			t.Fatalf("state %d %v: %v", state.LastBlockHeight, state.LastBlockID, err)
		}
		if height, err := states.GetOfflineStateSyncHeight(); err != nil || height != j.start.Height || !blocks.IsEmpty() {
			t.Fatalf("offline height %d with %d blocks: %v", height, blocks.Size(), err)
		}
	})
	if err := j.stockStart(t); err != nil {
		t.Fatalf("stock startup: %v", err)
	}
}

// Stock's test genesis dates block 1 to 2018, and a join at 3 verifies block 2 forward from it.
func TestBootstrapJoinsAtACheckpointOlderThanTheTrustPeriod(t *testing.T) {
	j := newJoining(t)
	j.land(3)
	if age := time.Since(j.chain.BlockStore().LoadBlockMeta(j.start.Height).Header.Time); age <= j.config.StateSync.TrustPeriod {
		t.Fatalf("block %d is only %v old", j.start.Height, age)
	}
	if done, err := j.bootstrap(t, j.start); err != nil || !done {
		t.Fatalf("bootstrap %v: %v", done, err)
	}
	if err := j.stockStart(t); err != nil {
		t.Fatalf("stock startup: %v", err)
	}
}

// A crash before the first block is saved leaves stores stock cannot start on; the next run rebuilds
// them.
func TestBootstrapRebuildsAnEarlierAttempt(t *testing.T) {
	j := newJoining(t)
	for name, interrupt := range map[string]func(){
		// Stock clears the offline height at every start.
		"stock started": func() {
			if err := j.stockStart(t); err != nil {
				t.Fatal(err)
			}
		},
		"no seen commit": func() {
			if err := os.RemoveAll(filepath.Join(j.config.DBDir(), "blockstore.db")); err != nil {
				t.Fatal(err)
			}
			withStores(t, j.config.RootDir, func(states sm.Store, _ *bs.BlockStore) {
				if err := states.SetOfflineStateSyncHeight(0); err != nil {
					t.Fatal(err)
				}
			})
		},
		"block store cut short": func() {
			damage(t, j.config)
			if err := os.WriteFile(marker(j.config), nil, 0o600); err != nil {
				t.Fatal(err)
			}
		},
		"genesis state only": func() {
			wrong := j.start
			wrong.AppHash = strings.Repeat("00", 32)
			if done, err := j.bootstrap(t, wrong); !done || err == nil {
				t.Fatalf("bootstrap to another app hash %v: %v", done, err)
			}
		},
	} {
		if done, err := j.bootstrap(t, j.start); err != nil || !done {
			t.Fatalf("%s: bootstrap %v: %v", name, done, err)
		}
		interrupt()
		if err := j.stockStart(t); err == nil {
			t.Fatalf("%s: stock started on the interrupted stores", name)
		}
		if done, err := j.bootstrap(t, j.start); err != nil || !done {
			t.Fatalf("%s: second bootstrap %v: %v", name, done, err)
		}
		if err := j.stockStart(t); err != nil {
			t.Fatalf("%s: stock startup: %v", name, err)
		}
	}
}

// No header commits the height that enables vote extensions, and stock asks only the first server.
func TestBootstrapRefusesConsensusParamsOtherThanTheGenesis(t *testing.T) {
	j := newJoining(t)
	honest := j.config.StateSync.RPCServers
	target, err := url.Parse(strings.Replace(honest[0], "tcp://", "http://", 1))
	if err != nil {
		t.Fatal(err)
	}
	proxy := httputil.NewSingleHostReverseProxy(target)
	proxy.ModifyResponse = func(response *http.Response) error {
		raw, err := io.ReadAll(response.Body)
		field := `"vote_extensions_enable_height":`
		raw = bytes.Replace(raw, []byte(field+`"0"`), []byte(field+`"9"`), 1)
		response.Body = io.NopCloser(bytes.NewReader(raw))
		return err
	}
	server := httptest.NewServer(proxy)
	defer server.Close()
	j.config.StateSync.RPCServers = []string{server.URL, honest[0]}
	if _, err := j.bootstrap(t, j.start); err == nil || !strings.Contains(err.Error(), "consensus params from "+server.URL) {
		t.Fatalf("bootstrapped with another server's consensus params: %v", err)
	}
	j.config.StateSync.RPCServers = honest
	if done, err := j.bootstrap(t, j.start); err != nil || !done {
		t.Fatalf("bootstrap from honest servers %v: %v", done, err)
	}
}

func TestBootstrapChangesNothingAboveTheFirstBlock(t *testing.T) {
	j := newJoining(t)
	if done, err := j.bootstrap(t, j.start); err != nil || !done {
		t.Fatalf("bootstrap %v: %v", done, err)
	}
	store := j.chain.BlockStore()
	block := store.LoadBlock(j.start.Height + 1)
	parts, err := block.MakePartSet(types.BlockPartSizeBytes)
	if err != nil {
		t.Fatal(err)
	}
	withStores(t, j.config.RootDir, func(_ sm.Store, blocks *bs.BlockStore) {
		blocks.SaveBlock(block, parts, store.LoadBlockCommit(j.start.Height+1))
	})
	state := filepath.Join(j.config.DBDir(), "state.db")
	before := tree(t, state)
	if done, err := j.bootstrap(t, j.start); err != nil || done {
		t.Fatalf("bootstrap over a block %v: %v", done, err)
	}
	if !reflect.DeepEqual(tree(t, state), before) {
		t.Fatal("changed the state store")
	}
	// The block may still be in a store that does not open.
	damage(t, j.config)
	blocks := filepath.Join(j.config.DBDir(), "blockstore.db")
	before = tree(t, blocks)
	if done, err := j.bootstrap(t, j.start); err == nil || done {
		t.Fatalf("bootstrap over a damaged block store %v: %v", done, err)
	}
	after := tree(t, blocks)
	// Every attempt to open the store writes its log file.
	delete(before, "LOG")
	delete(after, "LOG")
	if !reflect.DeepEqual(after, before) {
		t.Fatal("changed the damaged block store")
	}
}

func TestBootstrapRefusesAMalformedStartAndARunningComet(t *testing.T) {
	config := cfg.DefaultConfig()
	config.SetRoot(t.TempDir())
	for _, raw := range []string{"", "[]", "{}", `{"height":3,"app_hash":"0x11","trust_height":5,"trust_hash":"AB"}`, `{"height":3,"app_hash":"11","trust_height":0,"trust_hash":"AB"}`, `{"height":0,"app_hash":"11","trust_height":2,"trust_hash":"AB"}`} {
		if done, err := Bootstrap(context.Background(), config, []byte(raw)); err == nil || done || !strings.Contains(err.Error(), "the published start") {
			t.Fatalf("accepted %q: %v %v", raw, done, err)
		}
	}
	if _, err := os.Lstat(config.DBDir()); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("a refused start touched the stores: %v", err)
	}
	for _, name := range []string{"blockstore", "state"} {
		db, err := dbm.NewGoLevelDB(name, config.DBDir())
		if err != nil {
			t.Fatal(err)
		}
		defer db.Close()
	}
	// Neither without nor with the marker of an earlier attempt.
	for range 2 {
		if done, err := Bootstrap(context.Background(), config, []byte(`{"height":3,"app_hash":"11","trust_height":5,"trust_hash":"AB"}`)); err == nil || done || !strings.Contains(err.Error(), "is CometBFT stopped?") {
			t.Fatalf("bootstrapped stores Comet holds: %v %v", done, err)
		}
		if err := os.WriteFile(marker(config), nil, 0o600); err != nil {
			t.Fatal(err)
		}
	}
}
