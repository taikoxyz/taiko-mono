// Test-only helper for copied LevelDB directories in a stopped ContractConsensus fixture.
package main

import (
	"encoding/hex"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"testing"

	dbm "github.com/cometbft/cometbft-db"
	sm "github.com/cometbft/cometbft/state"
	"github.com/cometbft/cometbft/store"
	"github.com/stretchr/testify/require"
)

type joinCopy struct {
	Owner, Chain, Hash string
	Base, Tip          int64
}

// Accept no path arguments. The caller creates a new scratch directory
// under the disposable fourth peer, with deliberately non-live DB names.
func TestPrunedJoinCopy(t *testing.T) {
	cwd, err := os.Getwd()
	require.NoError(t, err)
	real, err := filepath.EvalSymlinks(cwd)
	require.NoError(t, err)
	require.Equal(t, real, cwd)
	require.Regexp(t, regexp.MustCompile(`/real-consensus-[[:alnum:]]+/comet-3/data/pruned-join-[[:alnum:]]+$`), cwd)
	owner := os.Getenv("TAIKO_CLIENT_RS_TEST_RUN")
	require.Regexp(t, `^formal-[0-9a-f]{32}$`, owner)
	raw, err := os.ReadFile("fixture.json")
	require.NoError(t, err)
	var cfg joinCopy
	require.NoError(t, json.Unmarshal(raw, &cfg))
	require.Equal(t, owner, cfg.Owner)
	require.Contains(t, []int64{7, 8}, cfg.Tip)
	require.Contains(t, []int64{cfg.Tip - 3, cfg.Tip - 2}, cfg.Base)
	for _, name := range []string{"copy-state.db", "copy-blocks.db"} {
		info, err := os.Lstat(name)
		require.NoError(t, err)
		require.True(t, info.IsDir())
		files, err := os.ReadDir(name)
		require.NoError(t, err)
		for _, file := range files {
			require.True(t, file.Type().IsRegular())
		}
	}
	open := func(name string) dbm.DB {
		db, err := dbm.NewGoLevelDB(name, ".")
		require.NoError(t, err)
		return db
	}
	states := sm.NewStore(open("copy-state"), sm.StoreOptions{})
	state, err := states.Load()
	require.NoError(t, err)
	require.NoError(t, states.Close())
	require.Equal(t, cfg.Chain, state.ChainID)
	require.Equal(t, cfg.Tip, state.LastBlockHeight)
	require.Equal(t, cfg.Hash, hex.EncodeToString(state.LastBlockID.Hash))

	bs := store.NewBlockStore(open("copy-blocks"))
	require.Equal(t, int64(1), bs.Base())
	require.Equal(t, cfg.Tip, bs.Height())
	require.True(t, bs.LoadBlockMeta(cfg.Tip).BlockID.Equals(state.LastBlockID))
	h := cfg.Base - 1
	body := bs.LoadBlock(h)
	require.NotNil(t, body)
	id := bs.LoadBlockMeta(h).BlockID
	commit := bs.LoadBlock(cfg.Base).LastCommit
	require.True(t, commit.BlockID.Equals(id))
	count, _, err := bs.PruneBlocks(cfg.Base, state)
	require.NoError(t, err)
	require.Equal(t, uint64(h), count)
	require.NoError(t, bs.Close())

	bs = store.NewBlockStore(open("copy-blocks"))
	require.Equal(t, cfg.Base, bs.Base())
	require.Nil(t, bs.LoadBlock(h))
	require.Nil(t, bs.LoadSeenCommit(h))
	require.True(t, bs.LoadBlockMeta(h).BlockID.Equals(id))
	require.Equal(t, commit.ToProto(), bs.LoadBlockCommit(h).ToProto())
	require.NotNil(t, bs.LoadBlock(cfg.Base))
	report := []int64{bs.Base(), bs.LoadBlockMeta(h).Header.Height, bs.LoadBlockCommit(h).Height}
	require.NoError(t, bs.Close())
	data, err := json.Marshal(report)
	require.NoError(t, err)
	require.NoError(t, os.WriteFile("observed.json", data, 0600))
	fmt.Println("reopened pruned copy", report)
}
