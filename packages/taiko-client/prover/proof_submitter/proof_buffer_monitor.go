package submitter

import (
	"context"
	"math/big"
	"time"

	"github.com/ethereum/go-ethereum/accounts/abi/bind"
	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/log"
	cmap "github.com/orcaman/concurrent-map/v2"

	"github.com/taikoxyz/taiko-mono/packages/taiko-client/pkg/rpc"
	proofProducer "github.com/taikoxyz/taiko-mono/packages/taiko-client/prover/proof_producer"
)

const monitorInterval = time.Minute

func monitorProofBuffer(
	ctx context.Context,
	proofType proofProducer.ProofType,
	buffer *proofProducer.ProofBuffer,
	monitorInterval time.Duration,
	tryAggregate func(*proofProducer.ProofBuffer, proofProducer.ProofType) bool,
) {
	ticker := time.NewTicker(monitorInterval)
	defer ticker.Stop()

	for {
		select {
		case <-ctx.Done():
			log.Debug("context of proof buffer monitor is done")
			return
		case <-ticker.C:
			tryAggregate(buffer, proofType)
		}
	}
}

func cleanUpStaleCacheAndFlush(
	ctx context.Context,
	rpc *rpc.Client,
	cacheMap cmap.ConcurrentMap[string, *proofProducer.ProofResponse],
	proofType proofProducer.ProofType,
	flushCacheNotify chan proofProducer.ProofType,
) {
	ticker := time.NewTicker(monitorInterval)
	defer ticker.Stop()

	for {
		select {
		case <-ctx.Done():
			log.Debug("context of proof cache cleanup monitor is done")
			return
		case <-ticker.C:
			coreState, err := rpc.GetCoreState(&bind.CallOpts{Context: ctx})
			if err != nil {
				log.Error("Failed to get core state", "error", err)
				continue // Skip this iteration, retry on next tick
			}
			removeFinalizedProofsFromCache(cacheMap, coreState.LastFinalizedProposalId)
			tryFlushCache(flushCacheNotify, proofType)
		}
	}
}

func tryFlushCache(flushCacheNotify chan proofProducer.ProofType, proofType proofProducer.ProofType) {
	select {
	case flushCacheNotify <- proofType:
	default:
	}
}

func removeFinalizedProofsFromCache(
	cacheMap cmap.ConcurrentMap[string, *proofProducer.ProofResponse],
	lastFinalizedProposalID *big.Int,
) {
	for item := range cacheMap.IterBuffered() {
		if item.Val.BatchID.Cmp(lastFinalizedProposalID) <= 0 {
			log.Info("Removing finalized proof from cache", "proposalID", item.Key)
			cacheMap.Remove(item.Key)
		}
	}
}

// flushContiguousProofCache moves the cached proofs that follow insertedID into the buffer,
// until the next one is missing or the buffer is full.
func flushContiguousProofCache(
	insertedID *big.Int,
	proofBuffer *proofProducer.ProofBuffer,
	cacheMap cmap.ConcurrentMap[string, *proofProducer.ProofResponse],
) {
	proposalID := insertedID
	for range proofBuffer.AvailableCapacity() {
		proposalID = new(big.Int).Add(proposalID, common.Big1)
		cachedProof, ok := cacheMap.Get(proposalID.String())
		if !ok {
			log.Debug("Cached proof not found for proposal", "proposalID", proposalID)
			return
		}
		if _, err := proofBuffer.Write(cachedProof); err != nil {
			log.Info(
				"Buffer overflow during cache flush, stop flushing",
				"proposalID", proposalID,
				"proofType", cachedProof.ProofType,
			)
			return
		}
		cacheMap.Remove(proposalID.String())
	}
}
