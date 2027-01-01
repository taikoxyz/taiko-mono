package handler

import (
	"context"
	"fmt"
	"time"

	"github.com/cenkalti/backoff/v4"
	"github.com/ethereum/go-ethereum/accounts/abi/bind"
	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/log"

	"github.com/taikoxyz/taiko-mono/packages/taiko-client/bindings/metadata"
	"github.com/taikoxyz/taiko-mono/packages/taiko-client/internal/metrics"
	eventIterator "github.com/taikoxyz/taiko-mono/packages/taiko-client/pkg/chain_iterator/event_iterator"
)

func (h *ProposalEventHandler) Handle(
	ctx context.Context,
	meta *metadata.TaikoProposalMetadataShasta,
	end eventIterator.EndProposalEventIterFunc,
) error {
	event := meta.GetEventData()
	proposalID := event.Id

	if proposalID.Cmp(common.Big0) == 0 {
		return nil
	}

	header, err := h.RPC.WaitProposalHeader(ctx, proposalID)
	if err != nil {
		return fmt.Errorf("failed to wait L2 header (proposalID %d): %w", proposalID, err)
	}

	l1Header, err := h.RPC.L1.HeaderByNumber(ctx, meta.GetRawBlockHeight())
	if err != nil {
		return fmt.Errorf("failed to get L1 header for proposal %s: %w", proposalID, err)
	}
	if l1Header.Hash() != meta.GetRawBlockHash() {
		log.Warn(
			"Detected L1 reorg for proposed proposal",
			"proposalID", proposalID,
			"l1Height", meta.GetRawBlockHeight(),
			"l1HashOld", meta.GetRawBlockHash(),
			"l1HashNew", l1Header.Hash(),
		)
		end()
		return nil
	}

	if proposalID.Uint64() <= h.SharedState.GetLastHandledProposalID() {
		return nil
	}

	log.Info(
		"New Proposed event",
		"l1Height", meta.GetRawBlockHeight(),
		"l1Hash", meta.GetRawBlockHash(),
		"proposalID", proposalID,
		"lastBlockID", header.Number,
		"proposer", meta.GetProposer(),
		"proposalTimestamp", meta.GetTimestamp(),
		"derivationSources", len(event.Sources),
	)

	metrics.ProverReceivedProposedBlockGauge.Set(float64(proposalID.Uint64()))

	// If a reorg has dropped the block since the check above, the cursors must not move past this proposal ID.
	newL1Current, err := h.RPC.L1.HeaderByHash(ctx, meta.GetRawBlockHash())
	if err != nil {
		return err
	}
	h.SharedState.SetL1Current(newL1Current)
	h.SharedState.SetLastHandledProposalID(proposalID.Uint64())

	go func() {
		if err := backoff.Retry(
			func() error {
				if err := h.checkExpirationAndSubmitProof(ctx, meta); err != nil {
					log.Error(
						"Failed to check proof status and submit proof",
						"proposalID", proposalID,
						"derivationSources", len(event.Sources),
						"maxRetries", h.BackOffMaxRetries,
						"error", err,
					)
					return err
				}

				return nil
			},
			backoff.WithContext(
				backoff.WithMaxRetries(backoff.NewConstantBackOff(h.BackOffRetryInterval), h.BackOffMaxRetries),
				ctx,
			),
		); err != nil {
			if ctx.Err() != nil {
				return
			}
			// Roll the cursors back, so that the periodic proposal re-scan can pick this
			// proposal up again, otherwise it would be skipped forever.
			if !h.SharedState.RollbackProposalCursor(ctx, proposalID.Uint64()-1, newL1Current) {
				return
			}
			log.Error(
				"Handle proposed event error, rolled back the proposal cursor for a re-scan",
				"proposalID", proposalID,
				"l1Height", newL1Current.Number,
				"error", err,
			)
		}
	}()

	return nil
}

// checkExpirationAndSubmitProof checks whether the proposed proposal's proving window is expired,
// and submits a new proof if necessary.
func (h *ProposalEventHandler) checkExpirationAndSubmitProof(
	ctx context.Context,
	meta *metadata.TaikoProposalMetadataShasta,
) error {
	proposalID, designatedProver := meta.GetProposalID(), meta.GetProposer()
	coreState, err := h.RPC.GetCoreState(&bind.CallOpts{Context: ctx})
	if err != nil {
		return fmt.Errorf("failed to get core state: %w", err)
	}

	if proposalID.Cmp(coreState.LastFinalizedProposalId) <= 0 {
		log.Info(
			"📋 Proposal has been verified",
			"proposalID", proposalID,
			"lastFinalizedProposalId", coreState.LastFinalizedProposalId,
		)
		return nil
	}

	timeToExpire, err := provingWindowRemaining(h.RPC, meta)
	if err != nil {
		return fmt.Errorf("failed to check if the proving window is expired: %w", err)
	}

	// A proposal of another prover is skipped, unless `--prover.proveUnassignedProposals` is set: then it is proven
	// once its proving window has expired.
	if !h.shouldProve(designatedProver) {
		if timeToExpire >= 0 {
			log.Info(
				"Proposed proposal is not provable by current prover at the moment",
				"proposalID", proposalID,
				"designatedProver", designatedProver,
				"timeToExpire", timeToExpire,
				"localProposerAddresses", h.LocalProposerAddresses,
			)
			if h.ProveUnassignedProposals {
				log.Info("Add proposed proposal to wait for proof window expiration", "proposalID", proposalID)
				time.AfterFunc(
					// Add another 72 seconds, to ensure one more L1 block will be mined before the proof submission
					timeToExpire+proofExpirationDelay,
					func() { h.AssignmentExpiredCh <- meta },
				)
			}
			return nil
		}
		if !h.ProveUnassignedProposals {
			log.Info(
				"Expired proposal is not provable by current prover",
				"proposalID", proposalID,
				"currentProver", h.ProverAddress,
				"designatedProver", designatedProver,
				"localProposerAddresses", h.LocalProposerAddresses,
			)
			return nil
		}
	}

	log.Info(
		"Proposed proposal is provable",
		"proposalID", proposalID,
		"designatedProver", designatedProver,
		"localProposerAddresses", h.LocalProposerAddresses,
	)

	metrics.ProverProofsAssigned.Add(1)

	h.ProofSubmissionCh <- meta

	return nil
}
