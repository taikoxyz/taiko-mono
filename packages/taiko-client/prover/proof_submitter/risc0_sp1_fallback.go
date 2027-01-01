package submitter

import (
	"context"
	"math/big"
	"sync"

	"github.com/cenkalti/backoff/v4"
	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/log"

	"github.com/taikoxyz/taiko-mono/packages/taiko-client/internal/metrics"
	proofProducer "github.com/taikoxyz/taiko-mono/packages/taiko-client/prover/proof_producer"
)

// clearBackoffMaxRetries bounds the best-effort retries of POST /v4/prover/clear
// when entering SP1 fallback mode.
const clearBackoffMaxRetries uint64 = 5

// sp1Fallback tracks whether the submitter is draining the RISC0 backlog via SP1.
// It is shared across the concurrent RequestProof goroutines, so all access is
// guarded by mu.
type sp1Fallback struct {
	mu sync.Mutex
	// maxSP1ProposalID is the highest proposal that has required SP1 in the active
	// fallback cycle, nil while RISC0 is in use.
	maxSP1ProposalID *big.Int
}

// trackSP1FallbackProposal records a proposal beyond the RISC0 distance. It returns true
// only for the first one of a fallback cycle; that caller is responsible for clearing the
// RISC0 backlog exactly once.
func (s *ProofSubmitter) trackSP1FallbackProposal(proposalID *big.Int) bool {
	s.sp1Fallback.mu.Lock()
	defer s.sp1Fallback.mu.Unlock()
	if s.sp1Fallback.maxSP1ProposalID == nil {
		s.sp1Fallback.maxSP1ProposalID = proposalID
		metrics.ProverRisc0BacklogSP1ModeGauge.Set(1)
		return true
	}
	if proposalID.Cmp(s.sp1Fallback.maxSP1ProposalID) > 0 {
		s.sp1Fallback.maxSP1ProposalID = proposalID
	}
	return false
}

func (s *ProofSubmitter) maxSP1FallbackProposalID() *big.Int {
	s.sp1Fallback.mu.Lock()
	defer s.sp1Fallback.mu.Unlock()
	return s.sp1Fallback.maxSP1ProposalID
}

// resumeRisc0 unlatches SP1 fallback mode so subsequent proposals use RISC0 again.
// It returns true only for the caller that performed the transition.
func (s *ProofSubmitter) resumeRisc0() bool {
	s.sp1Fallback.mu.Lock()
	defer s.sp1Fallback.mu.Unlock()
	if s.sp1Fallback.maxSP1ProposalID == nil {
		return false
	}
	s.sp1Fallback.maxSP1ProposalID = nil
	metrics.ProverRisc0BacklogSP1ModeGauge.Set(0)
	return true
}

// aggregateSP1FallbackTail requests aggregation of the partial SP1 batch left by the
// fallback cycle that just ended. The RISC0 proofs that follow cannot enter their buffer
// until that batch is finalized, so it must not wait for forceBatchProvingInterval.
func (s *ProofSubmitter) aggregateSP1FallbackTail() {
	if s.proofBuffers[proofProducer.ProofTypeZKSP1].MarkAggregatingIfNot() {
		s.batchAggregationNotify <- proofProducer.ProofTypeZKSP1
	}
}

// decideZKProofType applies the RISC0 backlog drain/resume state machine and
// reports whether this proposal should be proven via RISC0 or SP1. It has side
// effects: it latches into SP1 fallback mode (and fires a one-off backlog clear)
// on the first distance breach, and unlatches when the backlog is drained.
// Proposals in the fixed SP1 share (see sp1_proof_share.go) always use SP1 and
// never resume RISC0; they only count as a distance breach while a RISC0-share
// proposal blocks finalization.
func (s *ProofSubmitter) decideZKProofType(
	ctx context.Context,
	proposalID *big.Int,
	lastFinalizedProposalID *big.Int,
) proofProducer.ProofType {
	if s.forceSP1Proof || s.maxRisc0ProofProposalDistance.Sign() == 0 {
		return proofProducer.ProofTypeZKSP1
	}

	if s.inSP1ProofShare(proposalID) {
		// A breach in the SP1 share still latches fallback while a RISC0-share proposal
		// blocks finalization: the proving window can leave every breaching proposal in the
		// SP1 share, and a stuck RISC0 proof would otherwise never fall back. It does not
		// latch while an SP1-share proposal blocks, since falling back cannot unblock that.
		if !s.inSP1ProofShare(new(big.Int).Add(lastFinalizedProposalID, common.Big1)) &&
			!s.shouldUseRisc0Proof(proposalID, lastFinalizedProposalID) {
			s.latchSP1Fallback(proposalID, lastFinalizedProposalID)
		}
		return proofProducer.ProofTypeZKSP1
	}

	if !s.shouldUseRisc0Proof(proposalID, lastFinalizedProposalID) {
		s.latchSP1Fallback(proposalID, lastFinalizedProposalID)
		return proofProducer.ProofTypeZKSP1
	}

	maxSP1ProposalID := s.maxSP1FallbackProposalID()
	if maxSP1ProposalID == nil {
		return proofProducer.ProofTypeZKR0
	}
	if !s.canResumeRisc0(ctx, maxSP1ProposalID, lastFinalizedProposalID) {
		return proofProducer.ProofTypeZKSP1
	}
	if s.resumeRisc0() {
		log.Info(
			"RISC0 backlog drained, resuming RISC0 proofs",
			"proposalID", proposalID,
			"maxSP1ProposalID", maxSP1ProposalID,
			"lastFinalizedProposalID", lastFinalizedProposalID,
		)
		s.aggregateSP1FallbackTail()
	}
	return proofProducer.ProofTypeZKR0
}

// latchSP1Fallback records a distance breach. The first caller to latch SP1 fallback
// mode also flushes the local RISC0 proofs and clears the RISC0 backlog.
func (s *ProofSubmitter) latchSP1Fallback(proposalID *big.Int, lastFinalizedProposalID *big.Int) {
	if s.trackSP1FallbackProposal(proposalID) {
		log.Warn(
			"RISC0 proof backlog detected, clearing RISC0 backlog and falling back to SP1",
			"proposalID", proposalID,
			"lastFinalizedProposalID", lastFinalizedProposalID,
			"maxRisc0ProofProposalDistance", s.maxRisc0ProofProposalDistance,
		)
		s.clearRisc0ProofBuffersAndResend()
		s.fireClearAsync()
	}
}

// canResumeRisc0 reports whether SP1 fallback mode can switch back to RISC0. It checks
// the cheap local "backlog drained" condition first and only queries the RISC0
// backend status when that holds. A status error (e.g. the endpoint is absent)
// degrades to resuming on the backlog-drained condition alone.
func (s *ProofSubmitter) canResumeRisc0(
	ctx context.Context,
	proposalID *big.Int,
	lastFinalizedProposalID *big.Int,
) bool {
	// (A) backlog drained: proposalID <= lastFinalizedProposalID + 1.
	if proposalID.Cmp(new(big.Int).Add(lastFinalizedProposalID, common.Big1)) > 0 {
		return false
	}
	// (B) RISC0 backend idle.
	clean, err := s.risc0Backlog.StatusClean(ctx)
	if err != nil {
		log.Warn(
			"RISC0 prover status unavailable, resuming RISC0 on backlog-drained condition alone",
			"proposalID", proposalID,
			"error", err,
		)
		return true
	}
	return clean
}

// fireClearAsync clears the RISC0 backlog in the background with bounded retries.
// It is best-effort: clearing only accelerates the drain, so a final failure is
// logged and otherwise ignored. It uses the submitter's long-lived context
// (s.ctx), so the goroutine outlives the triggering proposal's RequestProof call.
func (s *ProofSubmitter) fireClearAsync() {
	metrics.ProverRisc0BacklogClearCounter.Add(1)
	go func() {
		bo := backoff.WithContext(
			backoff.WithMaxRetries(
				backoff.NewConstantBackOff(s.proofPollingInterval),
				clearBackoffMaxRetries,
			),
			s.ctx,
		)
		if err := backoff.Retry(func() error { return s.risc0Backlog.ClearBacklog(s.ctx) }, bo); err != nil {
			log.Warn("Failed to clear RISC0 backlog after retries", "error", err)
			return
		}
		log.Info("Cleared RISC0 backlog after entering SP1 fallback mode")
	}()
}

// clearRisc0ProofBuffersAndResend discards any buffered or cached RISC0 proofs
// and re-enqueues their proposals so they are re-proven via SP1 while draining.
// This prevents a partially-filled RISC0 proof batch from stranding once new
// RISC0 requests stop.
func (s *ProofSubmitter) clearRisc0ProofBuffersAndResend() {
	proofBuffer := s.proofBuffers[proofProducer.ProofTypeZKR0]
	cacheMap := s.proofCacheMaps[proofProducer.ProofTypeZKR0]

	resend := proofBuffer.ReadAll()
	batchIDs := make([]uint64, 0, len(resend))
	for _, proof := range resend {
		batchIDs = append(batchIDs, proof.BatchID.Uint64())
	}
	proofBuffer.ClearItems(batchIDs...)

	for item := range cacheMap.IterBuffered() {
		resend = append(resend, item.Val)
		cacheMap.Remove(item.Key)
	}

	for _, proof := range resend {
		s.proofSubmissionCh <- &proofProducer.ProofRequestBody{Meta: proof.Meta}
	}
	if len(resend) > 0 {
		log.Info("Cleared RISC0 proof buffer and resent proposals for SP1 fallback", "count", len(resend))
	}
}
