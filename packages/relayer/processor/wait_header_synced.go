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

// Recheck the destination each round so a pending claim can cross the Etna fork.
func (p *Processor) waitHeaderSynced(ctx context.Context, blockNum uint64) (*proof.Target, error) {
	// A backend behind the newest head has no root for it yet, and the next head can stay ahead of
	// that backend. Ask once more for the same timestamp before selecting another.
	var held *proof.Target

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

		recheck := held != nil
		held = nil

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

			switch {
			case etna && !recheck && revertData(rootErr) == checkpointNotFound:
				held, err = target, rootErr
			case rootErr != nil:
				err = rootErr
			case etna && root != target.StateRoot:
				err = fmt.Errorf("root mismatch at Etna timestamp %d", target.BlockID)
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
