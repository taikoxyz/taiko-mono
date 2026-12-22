package checkpoint

import (
	"context"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"

	cfg "github.com/cometbft/cometbft/config"
	"github.com/cometbft/cometbft/node"
	bs "github.com/cometbft/cometbft/store"
)

// Start is the landed checkpoint the app published for its node to start above, as
// `taiko-client abci` writes it to <app store>/comet/bootstrap.json.
type Start struct {
	// Height is the checkpoint's height s.
	Height int64 `json:"trust_height"`
	// Hash is the Comet block hash that landed at s.
	Hash string `json:"trust_hash"`
	// AppHash is the app hash after s, which header s + 1 carries.
	AppHash string `json:"app_hash"`
}

// Bootstrap gives a stopped home whose block store is empty the CometBFT state after the
// checkpoint in the published start raw, through stock's offline bootstrap: its light client
// verifies s, s + 1 and s + 2 from s's landed hash over config's statesync.rpc_servers. It reports
// false, changing nothing, once the home holds a block. An empty block store means no block was
// ever applied here, so whatever the state store holds is an earlier attempt that did not reach
// block s + 1, or an unused genesis state: both stores are rebuilt, and the supervisor assigns the
// home a fresh store instance ID.
func Bootstrap(ctx context.Context, config *cfg.Config, raw []byte) (bool, error) {
	var start Start
	if err := json.Unmarshal(raw, &start); err != nil {
		return false, fmt.Errorf("the published start: %w", err)
	}
	appHash, err := hex.DecodeString(start.AppHash)
	if err != nil || len(appHash) == 0 || start.Height <= 0 || start.Hash == "" {
		return false, fmt.Errorf("the published start is not a height with its block and app hashes: %s", raw)
	}
	empty, err := blockStoreEmpty(config)
	if err != nil || !empty {
		return false, err
	}
	for _, path := range []string{
		filepath.Join(config.DBDir(), "state.db"),
		filepath.Join(config.DBDir(), "blockstore.db"),
		filepath.Join(config.RootDir, "data", StoreInstanceFile),
	} {
		if err = os.RemoveAll(path); err != nil {
			return false, err
		}
	}
	config.StateSync.TrustHeight, config.StateSync.TrustHash = start.Height, start.Hash
	return true, node.BootstrapState(ctx, config, nil, uint64(start.Height), appHash)
}

// blockStoreEmpty reports whether the home's block store is absent or holds no block. Opening it
// fails while CometBFT holds it.
func blockStoreEmpty(config *cfg.Config) (empty bool, err error) {
	db, err := cfg.DefaultDBProvider(&cfg.DBContext{ID: "blockstore", Config: config})
	if err != nil {
		return false, fmt.Errorf("open the block store (is CometBFT stopped?): %w", err)
	}
	store := bs.NewBlockStore(db)
	return store.IsEmpty(), errors.Join(err, store.Close())
}
