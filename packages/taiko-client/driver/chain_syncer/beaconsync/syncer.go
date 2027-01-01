package beaconsync

import (
	"context"
	"fmt"
	"math/big"

	"github.com/ethereum/go-ethereum/beacon/engine"
	"github.com/ethereum/go-ethereum/log"

	"github.com/taikoxyz/taiko-mono/packages/taiko-client/driver/state"
	"github.com/taikoxyz/taiko-mono/packages/taiko-client/pkg/rpc"
)

// Syncer responsible for letting the L2 execution engine catching up with protocol's latest
// verified block through P2P beacon sync.
type Syncer struct {
	ctx             context.Context
	rpc             *rpc.Client
	state           *state.State
	progressTracker *SyncProgressTracker
}

func NewSyncer(
	ctx context.Context,
	rpc *rpc.Client,
	state *state.State,
	progressTracker *SyncProgressTracker,
) *Syncer {
	return &Syncer{ctx, rpc, state, progressTracker}
}

// TriggerBeaconSync triggers the L2 execution engine to start performing a beacon sync, if the
// latest verified block has changed.
func (s *Syncer) TriggerBeaconSync(blockID uint64) error {
	needResync, err := s.progressTracker.NeedReSync(new(big.Int).SetUint64(blockID))
	if err != nil {
		return fmt.Errorf("failed to check if resync is needed: %w", err)
	}
	if !needResync {
		return nil
	}

	if s.progressTracker.Triggered() && s.progressTracker.LastSyncProgress() == nil {
		log.Info(
			"Syncing beacon headers, please check L2 execution engine logs for progress",
			"currentSyncHead", s.progressTracker.LastSyncedBlockID(),
			"newBlockID", blockID,
		)
	}

	block, err := s.rpc.L2CheckPoint.BlockByNumber(s.ctx, new(big.Int).SetUint64(blockID))
	if err != nil {
		return fmt.Errorf("failed to get block %d: %w", blockID, err)
	}

	log.Info("Block to sync retrieved", "number", block.Number(), "hash", block.Hash())

	envelope := engine.BlockToExecutableData(block, nil, nil, nil)
	headPayload, err := rpc.NormalizeExecutableData(s.rpc.L2.ChainID, envelope.ExecutionPayload, envelope.BlockValue)
	if err != nil {
		return fmt.Errorf("failed to get block payload: %w", err)
	}

	status, err := s.rpc.L2Engine.NewPayload(s.ctx, headPayload)
	if err != nil {
		return fmt.Errorf("failed to call NewPayload: %w", err)
	}

	if status.Status != engine.SYNCING && status.Status != engine.VALID {
		return fmt.Errorf("unexpected NewPayload response status: %s", status.Status)
	}

	fcRes, err := s.rpc.L2Engine.ForkchoiceUpdate(s.ctx, &engine.ForkchoiceStateV1{
		HeadBlockHash: headPayload.BlockHash,
	}, nil)
	if err != nil {
		return fmt.Errorf("failed to call ForkchoiceUpdate: %w", err)
	}
	if fcRes.PayloadStatus.Status != engine.SYNCING {
		return fmt.Errorf("unexpected ForkchoiceUpdate response status: %s", fcRes.PayloadStatus.Status)
	}

	s.progressTracker.UpdateMeta(new(big.Int).SetUint64(blockID))

	log.Info(
		"⛓️ Beacon sync triggered",
		"newHeadID", blockID,
		"newHeadHash", headPayload.BlockHash,
	)

	return nil
}
