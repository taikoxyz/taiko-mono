package processor

import (
	"context"
	"fmt"
	"log/slog"
	"math/big"
	"time"

	"github.com/ethereum/go-ethereum/common"
	"github.com/taikoxyz/taiko-mono/packages/relayer/pkg/proof"
)

// etnaRootWait bounds how long the wait holds an Etna timestamp whose root the destination cannot
// read yet. Past it, the claim goes to the delayed retry and frees its consumer.
var etnaRootWait = 30 * time.Second

// Recheck the destination each round so a pending claim can cross the Etna fork.
func (p *Processor) waitHeaderSynced(ctx context.Context, blockNum uint64) (*proof.Target, error) {
	// A backend behind the newest head has no root for it yet, and newer heads can stay ahead of
	// that backend for as long as it lags. Hold the timestamp until its root can be read.
	var (
		held  *proof.Target
		until time.Time
	)

	for {
		service, beaconRoots, err := p.destSignalService(ctx)

		var (
			target *proof.Target
			etna   bool
		)

		if err == nil && beaconRoots {
			target, etna = held, held != nil

			if target == nil {
				target, etna, err = p.etnaTarget(ctx, blockNum)
			}
		}

		if err == nil && !etna {
			event, dbErr := p.eventRepo.CheckpointSyncedEventByBlockNumberOrGreater(
				ctx, p.destChainId.Uint64(), p.srcChainId.Uint64(), blockNum,
			)
			if dbErr != nil {
				return nil, dbErr
			}

			if event != nil {
				target = &proof.Target{BlockNumber: event.BlockID, BlockID: event.BlockID}
			}
		}

		if target != nil && beaconRoots {
			// The L2 upgrade also invalidates checkpoints indexed under the old namespace.
			root, rootErr := p.stateRoot(ctx, service, target.BlockID)
			missing := etna && revertData(rootErr) == checkpointNotFound

			switch {
			case missing && held == nil:
				held, until, err = target, time.Now().Add(etnaRootWait), rootErr
			case missing && time.Now().After(until):
				return nil, fmt.Errorf("%w: %w", proof.ErrProofUnavailable, rootErr)
			case rootErr != nil:
				err = rootErr
			case etna && root != target.StateRoot:
				held, err = nil, fmt.Errorf("root mismatch at Etna timestamp %d", target.BlockID)
			default:
				target.StateRoot = root
			}
		}

		if err == nil && target != nil {
			return target, nil
		}

		if err != nil && ctx.Err() == nil {
			slog.Warn("waiting for signal proof root", "sourceBlock", blockNum, "error", err)
		}

		select {
		case <-ctx.Done():
			return nil, ctx.Err()
		case <-time.After(time.Duration(p.headerSyncIntervalSeconds) * time.Second):
		}
	}
}

// The boolean reports whether checkpoints have closed, even when the anchor is still behind.
func (p *Processor) etnaTarget(ctx context.Context, blockNum uint64) (*proof.Target, bool, error) {
	head, err := p.destEthClient.HeaderByNumber(ctx, nil)
	if err != nil {
		return nil, false, err
	}

	if head.ParentBeaconRoot == nil || *head.ParentBeaconRoot == (common.Hash{}) {
		return nil, false, nil
	}

	// 100 | generation (6) | anchor number (6) | miss bitmap (16).
	if len(head.Extra) != 29 || head.Extra[0] != 100 {
		return nil, true, fmt.Errorf("invalid Etna extraData at block %v", head.Number)
	}

	anchor := new(big.Int).SetBytes(head.Extra[7:13]).Uint64()
	if anchor < blockNum {
		return nil, true, nil
	}

	// Etna timestamps strictly increase. The head already has its own EIP-4788 entry.
	return &proof.Target{BlockNumber: anchor, BlockID: head.Time, StateRoot: *head.ParentBeaconRoot}, true, nil
}
