package processor

import (
	"context"
	"errors"
	"fmt"
	"log/slog"
	"math/big"
	"time"

	"github.com/ethereum/go-ethereum/common"
	"github.com/taikoxyz/taiko-mono/packages/relayer/pkg/proof"
)

const (
	// etnaRootWait bounds how long the wait holds an Etna timestamp whose root the destination
	// cannot read yet. Past it, the claim goes to the delayed retry and frees its consumer.
	etnaRootWait = 30 * time.Second
	// etnaRootPoll caps the poll during a hold, so the hold reads the root several times even
	// when HEADER_SYNC_INTERVAL_IN_SECONDS is longer than etnaRootWait.
	etnaRootPoll = 5 * time.Second
)

// Recheck the destination each round so a pending claim can cross the Etna fork.
func (p *Processor) waitHeaderSynced(ctx context.Context, blockNum uint64) (*proof.Target, error) {
	for {
		service, beaconRoots, err := p.destSignalService(ctx)

		var (
			target *proof.Target
			etna   bool
		)

		if err == nil && beaconRoots {
			target, etna, err = p.etnaTarget(ctx, blockNum)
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

		switch {
		case target == nil || !beaconRoots:
		case etna:
			if err = p.waitEtnaRoot(ctx, service, target); errors.Is(err, proof.ErrProofUnavailable) {
				return nil, err
			}
		default:
			// The L2 upgrade also invalidates checkpoints indexed under the old namespace.
			target.StateRoot, err = p.stateRoot(ctx, service, target.BlockID)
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

// waitEtnaRoot waits until SignalService returns the header's root for the target's timestamp. A
// backend behind the newest head has no root for it yet, and newer heads can stay ahead of that
// backend for as long as it lags, so the wait holds this timestamp. The deadline covers every read
// and every poll.
func (p *Processor) waitEtnaRoot(ctx context.Context, service common.Address, target *proof.Target) error {
	ctx, cancel := context.WithTimeoutCause(ctx, etnaRootWait, proof.ErrProofUnavailable)
	defer cancel()

	for {
		root, err := p.stateRoot(ctx, service, target.BlockID)

		switch {
		case err == nil && root == target.StateRoot:
			return nil
		case err == nil:
			return fmt.Errorf("root mismatch at Etna timestamp %d", target.BlockID)
		case ctx.Err() == nil:
			slog.Warn("waiting for Etna root", "timestamp", target.BlockID, "error", err)
		}

		select {
		case <-ctx.Done():
			return fmt.Errorf("root at Etna timestamp %d: %w", target.BlockID, context.Cause(ctx))
		case <-time.After(min(time.Duration(p.headerSyncIntervalSeconds)*time.Second, etnaRootPoll)):
		}
	}
}

// The boolean reports whether checkpoints have closed, even when the anchor is still behind.
func (p *Processor) etnaTarget(ctx context.Context, blockNum uint64) (*proof.Target, bool, error) {
	ctx, cancel := context.WithTimeout(ctx, p.ethClientTimeout)
	defer cancel()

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
