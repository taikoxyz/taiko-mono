package checkpoint

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
	"time"

	dbm "github.com/cometbft/cometbft-db"
	abci "github.com/cometbft/cometbft/abci/types"
	cfg "github.com/cometbft/cometbft/config"
	"github.com/cometbft/cometbft/crypto/ed25519"
	"github.com/cometbft/cometbft/crypto/secp256k1eth"
	"github.com/cometbft/cometbft/crypto/tmhash"
	"github.com/cometbft/cometbft/libs/log"
	"github.com/cometbft/cometbft/node"
	"github.com/cometbft/cometbft/p2p"
	"github.com/cometbft/cometbft/proxy"
	sm "github.com/cometbft/cometbft/state"
	bs "github.com/cometbft/cometbft/store"
	"github.com/cometbft/cometbft/types"
)

// syncedHeight is the height the fixtures state-sync to.
const syncedHeight = 200

// syncedApp answers Info as an app that restored a snapshot at height with appHash.
type syncedApp struct {
	abci.BaseApplication
	height  int64
	appHash []byte
}

func (a *syncedApp) Info(context.Context, *abci.RequestInfo) (*abci.ResponseInfo, error) {
	return &abci.ResponseInfo{AppVersion: 1, LastBlockHeight: a.height, LastBlockAppHash: a.appHash}, nil
}

// stateSynced writes a home whose stores hold what stock state sync writes before block sync saves
// a block (node/setup.go): the state at syncedHeight through Bootstrap and, with seen, the seen
// commit of syncedHeight through SaveSeenCommit. The state's fields are set as the stock
// light-client state provider sets them.
func (f *firstBlockFixture) stateSynced(t *testing.T, seen bool) (string, sm.State) {
	t.Helper()
	home := filepath.Join(t.TempDir(), "comet")
	if err := os.MkdirAll(filepath.Join(home, "data"), 0o700); err != nil {
		t.Fatal(err)
	}
	state := f.state.Copy()
	at := f.genesis.GenesisTime.Add(time.Hour)
	state.LastBlockHeight, state.LastBlockTime = syncedHeight, at
	state.LastBlockID = types.BlockID{Hash: tmhash.Sum([]byte("block")), PartSetHeader: types.PartSetHeader{Total: 1, Hash: tmhash.Sum([]byte("parts"))}}
	state.AppHash = bytes.Repeat([]byte{0x22}, 32)
	state.LastValidators, state.Validators, state.NextValidators = f.vals.Copy(), f.vals.Copy(), f.vals.Copy()
	state.LastHeightValidatorsChanged, state.LastHeightConsensusParamsChanged = syncedHeight+2, syncedHeight+1
	f.withStores(t, home, func(states sm.Store, blocks *bs.BlockStore) {
		if err := states.Bootstrap(state); err != nil {
			t.Fatal(err)
		}
		if seen {
			if err := blocks.SaveSeenCommit(syncedHeight, f.sign(t, syncedHeight, state.LastBlockID, at, len(f.keys))); err != nil {
				t.Fatal(err)
			}
		}
	})
	return home, state
}

// stockStart runs stock node.NewNode, the startup `cometbft start` makes before it starts the
// node's services, as a nonvalidator full node on home's goleveldb stores, and returns its error
// or panic.
func (f *firstBlockFixture) stockStart(t *testing.T, home string, app abci.Application) (err error) {
	t.Helper()
	config := cfg.TestConfig()
	config.SetRoot(home)
	config.DBBackend = "goleveldb"
	var opened []dbm.DB
	defer func() {
		if r := recover(); r != nil {
			err = fmt.Errorf("stock startup panicked: %v", r)
		}
		for _, db := range opened {
			_ = db.Close()
		}
	}()
	n, err := node.NewNode(config,
		types.NewMockPVWithParams(secp256k1eth.GenPrivKey(), false, false),
		&p2p.NodeKey{PrivKey: ed25519.GenPrivKey()},
		proxy.NewLocalClientCreator(app),
		func() (*types.GenesisDoc, error) { return f.genesis, nil },
		func(ctx *cfg.DBContext) (dbm.DB, error) {
			db, err := cfg.DefaultDBProvider(ctx)
			if err == nil {
				opened = append(opened, db)
			}
			return db, err
		},
		node.DefaultMetricsProvider(config.Instrumentation),
		log.NewNopLogger())
	if err == nil {
		err = errors.Join(n.EventBus().Stop(), n.ProxyApp().Stop())
	}
	return err
}

// offlineStateSyncHeight reads the stores' marker as stock node.go does: 0 when absent.
func (f *firstBlockFixture) offlineStateSyncHeight(t *testing.T, home string) (height int64) {
	t.Helper()
	f.withStores(t, home, func(states sm.Store, _ *bs.BlockStore) {
		var err error
		if height, err = states.GetOfflineStateSyncHeight(); err != nil && err.Error() != "value empty" {
			t.Fatal(err)
		}
	})
	return height
}

func TestStockStartAfterAnInterruptedStateSyncResumesFromTheMarkedHeight(t *testing.T) {
	f := newFirstBlockFixture(t, 4, 3, "certified-envelope")
	home, state := f.stateSynced(t, true)
	data := filepath.Join(home, "data")
	app := &syncedApp{height: syncedHeight, appHash: state.AppHash}
	if err := f.stockStart(t, home, app); err == nil || !strings.Contains(err.Error(), "state (200) and store (0) height mismatch") {
		t.Fatalf("stock startup of the unmarked stores: %v", err)
	}
	if mark, err := MarkStateSyncHeight(data); err != nil || mark != (StateSyncMark{StateHeight: syncedHeight, Marked: true}) {
		t.Fatalf("mark %+v: %v", mark, err)
	}
	before := tree(t, data)
	if mark, err := MarkStateSyncHeight(data); err != nil || mark != (StateSyncMark{StateHeight: syncedHeight}) {
		t.Fatalf("rerun %+v: %v", mark, err)
	}
	if !reflect.DeepEqual(tree(t, data), before) {
		t.Fatal("a rerun on marked stores changed them")
	}
	if err := f.stockStart(t, home, app); err != nil {
		t.Fatalf("stock startup refused the marked stores: %v", err)
	}
	// Stock clears the marker at every start, so after another crash before block 201 the next
	// run marks the stores again.
	if height := f.offlineStateSyncHeight(t, home); height != 0 {
		t.Fatalf("stock left the marker at %d", height)
	}
	if mark, err := MarkStateSyncHeight(data); err != nil || !mark.Marked {
		t.Fatalf("mark after a stock start %+v: %v", mark, err)
	}
	if err := f.stockStart(t, home, app); err != nil {
		t.Fatalf("second stock startup: %v", err)
	}
}

// Without the seen commit the helper reports the stores instead of marking them, and stock cannot
// start on them.
func TestStockCannotStartAfterStateSyncWithoutTheSeenCommit(t *testing.T) {
	f := newFirstBlockFixture(t, 4, 3, "certified-envelope")
	home, state := f.stateSynced(t, false)
	if mark, err := MarkStateSyncHeight(filepath.Join(home, "data")); err != nil || mark != (StateSyncMark{StateHeight: syncedHeight, MissingCommit: true}) {
		t.Fatalf("mark %+v: %v", mark, err)
	}
	if err := f.stockStart(t, home, &syncedApp{height: syncedHeight, appHash: state.AppHash}); err == nil || !strings.Contains(err.Error(), "state (200) and store (0) height mismatch") {
		t.Fatalf("stock startup of stores without the seen commit: %v", err)
	}
}

func TestMarkStateSyncHeightChangesNothingInAnyOtherShape(t *testing.T) {
	f := newFirstBlockFixture(t, 4, 3, "certified-envelope")
	shapes := map[string]struct {
		home    func(t *testing.T) string
		height  int64
		missing bool
	}{
		"no data directory": {func(t *testing.T) string { return t.TempDir() }, 0, false},
		"state.db without blockstore.db": {func(t *testing.T) string {
			home := filepath.Join(t.TempDir(), "comet")
			if err := os.MkdirAll(filepath.Join(home, "data", "state.db"), 0o700); err != nil {
				t.Fatal(err)
			}
			return home
		}, 0, false},
		"genesis state":                    {func(t *testing.T) string { return f.home(t, false) }, 0, false},
		"first block saved, state at 0":    {func(t *testing.T) string { return f.home(t, true) }, 0, false},
		"state sync without a seen commit": {func(t *testing.T) string { home, _ := f.stateSynced(t, false); return home }, syncedHeight, true},
		"block above the synced height saved": {func(t *testing.T) string {
			home, state := f.stateSynced(t, true)
			block, err := state.MakeBlock(syncedHeight+1, nil, f.sign(t, syncedHeight, state.LastBlockID, state.LastBlockTime, len(f.keys)), nil, f.vals.GetProposer().Address)
			if err != nil {
				t.Fatal(err)
			}
			parts, err := block.MakePartSet(types.BlockPartSizeBytes)
			if err != nil {
				t.Fatal(err)
			}
			id := types.BlockID{Hash: block.Hash(), PartSetHeader: parts.Header()}
			f.withStores(t, home, func(_ sm.Store, blocks *bs.BlockStore) {
				blocks.SaveBlock(block, parts, f.sign(t, syncedHeight+1, id, block.Time, len(f.keys)))
			})
			return home
		}, syncedHeight, false},
		"marker at another height": {func(t *testing.T) string {
			home, _ := f.stateSynced(t, true)
			f.withStores(t, home, func(states sm.Store, _ *bs.BlockStore) {
				if err := states.SetOfflineStateSyncHeight(syncedHeight - 50); err != nil {
					t.Fatal(err)
				}
			})
			return home
		}, syncedHeight, false},
	}
	for name, shape := range shapes {
		t.Run(name, func(t *testing.T) {
			data := filepath.Join(shape.home(t), "data")
			_, statErr := os.Lstat(data)
			before := tree(t, filepath.Dir(data))
			mark, err := MarkStateSyncHeight(data)
			if err != nil || mark != (StateSyncMark{StateHeight: shape.height, MissingCommit: shape.missing}) {
				t.Fatalf("mark %+v: %v", mark, err)
			}
			if !reflect.DeepEqual(tree(t, filepath.Dir(data)), before) {
				t.Fatal("changed the stores")
			}
			if _, e := os.Lstat(data); errors.Is(statErr, os.ErrNotExist) != errors.Is(e, os.ErrNotExist) {
				t.Fatalf("created %s", data)
			}
		})
	}
}

func TestMarkStateSyncHeightRefusesStoresCometHolds(t *testing.T) {
	f := newFirstBlockFixture(t, 4, 3, "certified-envelope")
	home, _ := f.stateSynced(t, true)
	data := filepath.Join(home, "data")
	for _, store := range []string{"state", "blockstore"} {
		db, err := dbm.NewGoLevelDB(store, data)
		if err != nil {
			t.Fatal(err)
		}
		if _, err = MarkStateSyncHeight(data); err == nil || !strings.Contains(err.Error(), "is CometBFT stopped?") {
			t.Fatalf("marked stores whose %s.db Comet holds: %v", store, err)
		}
		if err = db.Close(); err != nil {
			t.Fatal(err)
		}
	}
	if height := f.offlineStateSyncHeight(t, home); height != 0 {
		t.Fatalf("a refused run set the marker to %d", height)
	}
}
