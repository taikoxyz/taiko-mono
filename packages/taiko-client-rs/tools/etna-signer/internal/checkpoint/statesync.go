package checkpoint

// Offline state-sync height. Stock state sync bootstraps the state store at height H, saves the
// seen commit of H and then block-syncs from H + 1, keeping that height only in memory. A crash
// before block H + 1 is saved leaves the state at H and the block store empty, and every later
// start panics in the block-sync reactor ("state (H) and store (0) height mismatch"). Stock's own
// offline bootstrap (`cometbft bootstrap-state`) records H for exactly that shape in the state
// store, and stock reads and then clears that marker at every start; setting it lets stock resume
// block sync from H + 1. A crash between bootstrapping the state and saving the seen commit
// leaves no commit to sync above, so stock cannot start on those stores and nothing here repairs
// them: the node joins again on fresh chain stores.

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"

	dbm "github.com/cometbft/cometbft-db"
	sm "github.com/cometbft/cometbft/state"
	bs "github.com/cometbft/cometbft/store"
	"github.com/syndtr/goleveldb/leveldb/opt"
)

// StateSyncMark is mark-state-sync-height's one JSON line.
type StateSyncMark struct {
	// StateHeight is the stock state's last block height, 0 without stores.
	StateHeight int64 `json:"state_height"`
	// Marked is true when this run set the offline state-sync height to StateHeight.
	Marked bool `json:"marked"`
	// MissingCommit is true when state sync left the state at StateHeight with an empty block
	// store and no seen commit of StateHeight: stock cannot start on these stores.
	MissingCommit bool `json:"missing_commit"`
}

// MarkStateSyncHeight sets stock's offline state-sync height to the state height H of the stopped
// goleveldb stores in dbDir only when state sync left them at H > 0 with an empty block store, the
// seen commit of H and no marker (absent, or the 0 stock leaves at every start). It changes nothing
// in any other shape, absent stores included, and reports MissingCommit for the shape without the
// seen commit. Opening the stores fails while CometBFT holds them.
func MarkStateSyncHeight(dbDir string) (mark StateSyncMark, err error) {
	defer func() {
		if r := recover(); r != nil {
			mark, err = StateSyncMark{}, fmt.Errorf("state-sync height check failed: %v", r)
		}
	}()
	// goleveldb creates a store it opens writable, so absent stores are never opened.
	for _, name := range []string{"state.db", "blockstore.db"} {
		if _, err = os.Lstat(filepath.Join(dbDir, name)); errors.Is(err, os.ErrNotExist) {
			return StateSyncMark{}, nil
		} else if err != nil {
			return StateSyncMark{}, err
		}
	}
	// Decide on read-only stores, so every other shape leaves their files as they were, then
	// decide again and write under the writable stores' exclusive locks.
	height, matched, missing, err := stateSyncShape(dbDir, false)
	if err != nil || !matched {
		return StateSyncMark{StateHeight: height, MissingCommit: missing}, err
	}
	if height, matched, _, err = stateSyncShape(dbDir, true); err != nil {
		return StateSyncMark{}, err
	}
	// Stock writes the marker with a synced log; sync the store's directory entries too.
	if matched {
		err = syncDir(filepath.Join(dbDir, "state.db"))
	}
	return StateSyncMark{StateHeight: height, Marked: matched}, err
}

// stateSyncShape opens the stores, read-only unless write is true, and reports the state height
// and whether they have the shape MarkStateSyncHeight marks or lack only its seen commit; with
// write, it sets the marker on the shape it marks.
func stateSyncShape(dbDir string, write bool) (height int64, matched, missing bool, err error) {
	options := &opt.Options{ReadOnly: !write, ErrorIfMissing: true}
	stateDB, err := dbm.NewGoLevelDBWithOpts("state", dbDir, options)
	if err != nil {
		return 0, false, false, fmt.Errorf("open the state store (is CometBFT stopped?): %w", err)
	}
	defer func() { err = errors.Join(err, stateDB.Close()) }()
	blockDB, err := dbm.NewGoLevelDBWithOpts("blockstore", dbDir, options)
	if err != nil {
		return 0, false, false, fmt.Errorf("open the block store (is CometBFT stopped?): %w", err)
	}
	defer func() { err = errors.Join(err, blockDB.Close()) }()
	stateStore, blocks := sm.NewStore(stateDB, sm.StoreOptions{}), bs.NewBlockStore(blockDB)
	state, err := stateStore.Load()
	if err != nil {
		return 0, false, false, err
	}
	height = state.LastBlockHeight
	if height <= 0 || blocks.Height() != 0 {
		return height, false, false, nil
	}
	if blocks.LoadSeenCommit(height) == nil {
		return height, false, true, nil
	}
	// Stock node.go reads an absent marker as this error.
	switch marker, e := stateStore.GetOfflineStateSyncHeight(); {
	case e != nil && e.Error() != "value empty":
		return height, false, false, fmt.Errorf("the offline state-sync height: %w", e)
	case e == nil && marker != 0:
		return height, false, false, nil
	}
	if write {
		err = stateStore.SetOfflineStateSyncHeight(height)
	}
	return height, err == nil, false, err
}
