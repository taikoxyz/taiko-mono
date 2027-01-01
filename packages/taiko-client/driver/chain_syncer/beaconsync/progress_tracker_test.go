package beaconsync

import (
	"math/big"
	"testing"

	"github.com/ethereum/go-ethereum"
	"github.com/ethereum/go-ethereum/common"
	"github.com/stretchr/testify/require"
)

func TestSyncProgressTracker(t *testing.T) {
	tracker := NewSyncProgressTracker(nil)
	needResync, err := tracker.NeedReSync(common.Big1)
	require.NoError(t, err)
	require.True(t, needResync)

	// A gap of 64 blocks needs a new sync. The nil client proves that no RPC call is made.
	tracker.UpdateMeta(common.Big1)
	require.True(t, tracker.Triggered())
	require.Equal(t, common.Big1, tracker.LastSyncedBlockID())
	needResync, err = tracker.NeedReSync(big.NewInt(65))
	require.NoError(t, err)
	require.True(t, needResync)

	tracker.ClearMeta()
	require.False(t, tracker.Triggered())
	require.Nil(t, tracker.LastSyncedBlockID())
}

func TestLastSyncProgress(t *testing.T) {
	tracker := NewSyncProgressTracker(nil)
	require.Nil(t, tracker.LastSyncProgress())

	progress := &ethereum.SyncProgress{CurrentBlock: 1, HighestBlock: 2}
	tracker.mutex.Lock()
	tracker.lastSyncProgress = progress
	tracker.mutex.Unlock()

	require.Equal(t, progress, tracker.LastSyncProgress())
}
