package processor

import (
	"context"
	"log/slog"
	"time"

	"github.com/ethereum/go-ethereum/common"

	"github.com/taikoxyz/taiko-mono/packages/relayer"
)

// proofTarget is what a signal proof is built against. Exactly one field is set.
type proofTarget struct {
	// checkpoint is the indexed CheckpointSaved covering the message, before the Etna fork.
	checkpoint *relayer.Event
	// etna is the L1 anchor of an Etna L2 block, from the fork on.
	etna *etnaAnchor
}

// waitProofTarget waits until a proof for a message sent in source block blockNum can be built
// and verified on the destination chain.
//
// On a destination SignalService that uses EIP-4788, once the L2 head is an Etna block, it waits
// for an Etna L2 block whose L1 anchor covers blockNum (see etnaAnchorFor). Otherwise it waits for
// an indexed CheckpointSaved event at or above blockNum that the destination SignalService can
// read. A checkpoint proof stays valid across the fork, and each round decides afresh, so a wait
// that spans the fork switches paths.
//
// It returns an error only when the context ends, the chain ID or the database fails. Errors from
// the destination reads are logged and retried at the next round.
func (p *Processor) waitProofTarget(
	ctx context.Context,
	ethClient ethClient,
	hopChainId uint64,
	blockNum uint64,
) (*proofTarget, error) {
	chainId, err := ethClient.ChainID(ctx)
	if err != nil {
		return nil, err
	}

	target, err := p.proofTargetRound(ctx, ethClient, hopChainId, chainId.Uint64(), blockNum)
	if err != nil || target != nil {
		return target, err
	}

	ticker := time.NewTicker(time.Duration(p.headerSyncIntervalSeconds) * time.Second)
	defer ticker.Stop()

	for {
		select {
		case <-ctx.Done():
			return nil, ctx.Err()
		case <-ticker.C:
			target, err := p.proofTargetRound(ctx, ethClient, hopChainId, chainId.Uint64(), blockNum)
			if err != nil || target != nil {
				return target, err
			}
		}
	}
}

// proofTargetRound runs one round of waitProofTarget. It returns nil and no error while the proof
// has to wait.
func (p *Processor) proofTargetRound(
	ctx context.Context,
	ethClient ethClient,
	hopChainId uint64,
	chainId uint64,
	blockNum uint64,
) (*proofTarget, error) {
	signalService, err := p.destSignalService(ctx)
	if err != nil {
		warnUnlessDone(ctx, "Failed to read the destination SignalService", "error", err)

		return nil, nil
	}

	if signalService.usesBeaconRoots {
		head, err := p.destEthClient.HeaderByNumber(ctx, nil)
		if err != nil {
			warnUnlessDone(ctx, "Failed to read the destination head", "error", err)

			return nil, nil
		}

		// From the fork on, no checkpoint is saved, so only an Etna proof can cover a new message.
		if isEtnaBlock(head) {
			anchor, err := p.etnaAnchorFor(ctx, ethClient, head, blockNum)
			if err != nil {
				warnUnlessDone(ctx, "Cannot build an Etna signal proof yet",
					"blockIDWaitingFor", blockNum,
					"error", err,
				)

				return nil, nil
			}

			if anchor == nil {
				return nil, nil
			}

			slog.Info("etna anchor found",
				"l2Timestamp", anchor.l2Timestamp,
				"anchorBlockID", anchor.l1Block,
				"blockIDWaitingFor", blockNum,
			)

			return &proofTarget{etna: anchor}, nil
		}
	}

	event, err := p.eventRepo.CheckpointSyncedEventByBlockNumberOrGreater(ctx, hopChainId, chainId, blockNum)
	if err != nil {
		return nil, err
	}

	if event == nil {
		return nil, nil
	}

	if signalService.address != (common.Address{}) {
		found, err := p.hasCheckpoint(ctx, signalService.address, event.BlockID)
		if err != nil {
			warnUnlessDone(ctx, "Failed to read the destination checkpoint", "error", err)

			return nil, nil
		}

		// Indexed before the destination SignalService's upgrade: wait for a newer checkpoint.
		if !found {
			slog.Info("checkpoint not readable on the destination",
				"syncedBlockID", event.BlockID,
				"blockIDWaitingFor", blockNum,
			)

			return nil, nil
		}
	}

	slog.Info("checkpointSynced done",
		"syncedBlockID", event.BlockID,
		"blockIDWaitingFor", blockNum,
	)

	return &proofTarget{checkpoint: event}, nil
}

// warnUnlessDone logs a warning, except while the processor is shutting down: a read that fails
// because the context ended is not worth reporting, and the wait ends at the next select.
func warnUnlessDone(ctx context.Context, msg string, args ...any) {
	if ctx.Err() == nil {
		slog.Warn(msg, args...)
	}
}
