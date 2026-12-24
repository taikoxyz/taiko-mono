// Package checkpoint writes the CometBFT stores that a node joining at a landed checkpoint starts
// from.
package checkpoint

import (
	"context"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"math"
	"os"
	"path/filepath"
	"reflect"
	"syscall"

	cfg "github.com/cometbft/cometbft/config"
	"github.com/cometbft/cometbft/libs/tempfile"
	"github.com/cometbft/cometbft/node"
	sm "github.com/cometbft/cometbft/state"
	bs "github.com/cometbft/cometbft/store"
	"github.com/cometbft/cometbft/types"
)

// Start is where the app published that its node starts, two blocks below a landed checkpoint s, as
// `taiko-client abci` writes it to <app store>/comet/bootstrap.json.
type Start struct {
	// Height is the height the node starts at, s - 2.
	Height int64 `json:"height"`
	// AppHash is the app hash after Height, which the next header carries.
	AppHash string `json:"app_hash"`
	// TrustHeight is the checkpoint's height s.
	TrustHeight int64 `json:"trust_height"`
	// TrustHash is the Comet block hash that landed at s.
	TrustHash string `json:"trust_hash"`
}

// Bootstrap gives a stopped home whose block store is empty the CometBFT state after the height in
// the published start raw, through stock's offline bootstrap: its light client verifies s from its
// landed hash, s - 2 back from it and s - 1 forward from s - 2, over config's statesync.rpc_servers.
// So a chain that halted at s can be joined, however long ago. It reports false, changing nothing,
// once the home holds a block. An empty block store means no block was ever applied here, so
// whatever the state store holds is an earlier attempt that did not reach its first block, or an
// unused genesis state: both stores are rebuilt.
func Bootstrap(ctx context.Context, config *cfg.Config, raw []byte) (bool, error) {
	var start Start
	if err := json.Unmarshal(raw, &start); err != nil {
		return false, fmt.Errorf("the published start: %w", err)
	}
	appHash, err := hex.DecodeString(start.AppHash)
	if err != nil || len(appHash) == 0 || start.Height <= 0 || start.TrustHeight <= 0 || start.TrustHash == "" {
		return false, fmt.Errorf("the published start lacks a height or a hash: %s", raw)
	}
	empty, err := blockStoreEmpty(config)
	if err != nil || !empty {
		return false, err
	}
	if err = os.MkdirAll(config.DBDir(), 0o700); err != nil {
		return false, err
	}
	if err = tempfile.WriteFileAtomic(marker(config), nil, 0o600); err != nil {
		return false, err
	}
	for _, path := range []string{
		filepath.Join(config.DBDir(), "state.db"),
		filepath.Join(config.DBDir(), "blockstore.db"),
	} {
		if err = os.RemoveAll(path); err != nil {
			return false, err
		}
	}
	config.StateSync.TrustHeight, config.StateSync.TrustHash = start.TrustHeight, start.TrustHash
	// Finalized L1 vouches for s, so the headers' age says nothing about it.
	config.StateSync.TrustPeriod = math.MaxInt64
	if err = node.BootstrapState(ctx, config, nil, uint64(start.Height), appHash); err != nil {
		return true, err
	}
	if err = checkParams(config); err != nil {
		return true, err
	}
	return true, os.Remove(marker(config))
}

// marker names the file that exists while Bootstrap rebuilds stores that it found without a block.
func marker(config *cfg.Config) string {
	return filepath.Join(config.DBDir(), "bootstrapping")
}

// checkParams fails unless the bootstrapped state has the genesis document's consensus params. Stock
// takes them from the first RPC server, and a header commits only block.max_bytes and block.max_gas.
func checkParams(config *cfg.Config) error {
	genesis, err := types.GenesisDocFromFile(config.GenesisFile())
	if err != nil {
		return err
	}
	db, err := cfg.DefaultDBProvider(&cfg.DBContext{ID: "state", Config: config})
	if err != nil {
		return err
	}
	defer db.Close()
	state, err := sm.NewStore(db, sm.StoreOptions{}).Load()
	if err == nil && !reflect.DeepEqual(state.ConsensusParams, *genesis.ConsensusParams) {
		err = fmt.Errorf("the consensus params from %s are not the genesis document's: %+v",
			config.StateSync.RPCServers[0], state.ConsensusParams)
	}
	return err
}

// blockStoreEmpty reports whether the home's block store is absent or holds no block. Opening it
// fails while CometBFT holds its lock, when it is damaged, and when a Bootstrap that died left it
// incomplete; only the last leaves the marker.
func blockStoreEmpty(config *cfg.Config) (empty bool, err error) {
	if _, err = os.Stat(filepath.Join(config.DBDir(), "blockstore.db")); errors.Is(err, os.ErrNotExist) {
		return true, nil
	}
	db, err := cfg.DefaultDBProvider(&cfg.DBContext{ID: "blockstore", Config: config})
	if err != nil {
		if _, missing := os.Stat(marker(config)); missing == nil && !errors.Is(err, syscall.EWOULDBLOCK) {
			return true, nil
		}
		return false, fmt.Errorf("open the block store (is CometBFT stopped?): %w", err)
	}
	store := bs.NewBlockStore(db)
	return store.IsEmpty(), errors.Join(err, store.Close())
}
