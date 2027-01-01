package blocksinserter

import (
	"context"
	"sync"
	"sync/atomic"
	"time"

	"github.com/taikoxyz/taiko-mono/packages/taiko-client/pkg/rpc"
)

const checkpointCacheTTL = 3 * time.Minute // Approximate half an epoch based on one proposal per epoch.

type checkpointLoader func(context.Context) (*verifiedCheckpoint, error)

type checkpointCache struct {
	maxAge         time.Duration
	mu             sync.RWMutex
	checkpoint     *verifiedCheckpoint
	updatedAt      time.Time
	refreshPending atomic.Bool
}

// Keep one process-wide cache. We only need the latest checkpoint snapshot.
var checkpointCacheSingleton = &checkpointCache{maxAge: checkpointCacheTTL}

func (c *checkpointCache) getOrFetch(ctx context.Context, loader checkpointLoader) (*verifiedCheckpoint, error) {
	snapshot, stale := c.load()
	if snapshot != nil {
		if stale {
			// Serve the current snapshot immediately and refresh it in the background.
			c.refreshAsync(loader)
		}
		return snapshot, nil
	}

	return c.refreshSync(ctx, loader)
}

// load returns the cached checkpoint together with whether the snapshot is stale.
func (c *checkpointCache) load() (*verifiedCheckpoint, bool) {
	c.mu.RLock()
	defer c.mu.RUnlock()

	if c.checkpoint == nil {
		return nil, false
	}

	return c.checkpoint, time.Since(c.updatedAt) >= c.maxAge
}

// store updates the cache when the new checkpoint does not move backwards.
func (c *checkpointCache) store(checkpoint *verifiedCheckpoint) {
	if checkpoint == nil {
		return
	}

	c.mu.Lock()
	defer c.mu.Unlock()

	if c.checkpoint != nil && checkpoint.BlockID.Cmp(c.checkpoint.BlockID) < 0 {
		return
	}

	c.checkpoint = checkpoint
	c.updatedAt = time.Now()
}

func (c *checkpointCache) refreshAsync(loader checkpointLoader) {
	if !c.refreshPending.CompareAndSwap(false, true) {
		return
	}

	go func() {
		defer c.refreshPending.Store(false)

		ctx, cancel := context.WithTimeout(context.Background(), rpc.DefaultRpcTimeout)
		defer cancel()

		_, _ = c.refreshSync(ctx, loader)
	}()
}

func (c *checkpointCache) refreshSync(ctx context.Context, loader checkpointLoader) (*verifiedCheckpoint, error) {
	checkpoint, err := loader(ctx)
	if err != nil {
		return nil, err
	}
	c.store(checkpoint)

	return checkpoint, nil
}

// The cache is process-wide, so cli must always point at the same L1 and L2 chains.
func getCheckpoint(ctx context.Context, cli *rpc.Client) (*verifiedCheckpoint, error) {
	return checkpointCacheSingleton.getOrFetch(ctx, func(ctx context.Context) (*verifiedCheckpoint, error) {
		return tryLastFinalizedCheckpoint(
			ctx,
			nil,
			cli.GetCoreState,
			cli.L2Engine.LastBlockIDByBatchID,
			cli.L2.HeaderByNumber,
		)
	})
}
