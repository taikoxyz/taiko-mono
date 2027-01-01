package blocksinserter

import (
	"context"
	"math/big"
	"sync/atomic"
	"testing"
	"time"

	"github.com/ethereum/go-ethereum/common"
	"github.com/stretchr/testify/require"
)

func TestCheckpointCacheReturnsCachedValueWithoutReload(t *testing.T) {
	cache := &checkpointCache{maxAge: 5 * time.Minute}

	var calls atomic.Int32
	loader := func(context.Context) (*verifiedCheckpoint, error) {
		calls.Add(1)
		return &verifiedCheckpoint{
			BlockID:   big.NewInt(11),
			BlockHash: common.HexToHash("0x11"),
		}, nil
	}

	for range 2 {
		checkpoint, err := cache.getOrFetch(t.Context(), loader)
		require.NoError(t, err)
		require.Equal(t, big.NewInt(11), checkpoint.BlockID)
	}
	require.EqualValues(t, 1, calls.Load())
}

func TestCheckpointCacheRefreshesStaleValueAsynchronously(t *testing.T) {
	cache := &checkpointCache{}
	cache.store(&verifiedCheckpoint{
		BlockID:   big.NewInt(7),
		BlockHash: common.HexToHash("0x07"),
	})

	releaseRefresh := make(chan struct{})
	loader := func(context.Context) (*verifiedCheckpoint, error) {
		<-releaseRefresh
		return &verifiedCheckpoint{
			BlockID:   big.NewInt(8),
			BlockHash: common.HexToHash("0x08"),
		}, nil
	}

	checkpoint, err := cache.getOrFetch(t.Context(), loader)
	require.NoError(t, err)
	require.Equal(t, big.NewInt(7), checkpoint.BlockID)
	close(releaseRefresh)

	require.Eventually(t, func() bool {
		snapshot, _ := cache.load()
		return snapshot.BlockID.Cmp(big.NewInt(8)) == 0
	}, 2*time.Second, 10*time.Millisecond)
}
