package submitter

import (
	"context"
	"errors"
	"fmt"
	"math/big"
	"strconv"
	"time"

	"github.com/cenkalti/backoff/v4"
	"github.com/ethereum/go-ethereum/accounts/abi/bind"
	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/log"
	cmap "github.com/orcaman/concurrent-map/v2"

	"github.com/taikoxyz/taiko-mono/packages/taiko-client/bindings/metadata"
	"github.com/taikoxyz/taiko-mono/packages/taiko-client/internal/metrics"
	chainiterator "github.com/taikoxyz/taiko-mono/packages/taiko-client/pkg/chain_iterator"
	"github.com/taikoxyz/taiko-mono/packages/taiko-client/pkg/rpc"
	proofProducer "github.com/taikoxyz/taiko-mono/packages/taiko-client/prover/proof_producer"
	"github.com/taikoxyz/taiko-mono/packages/taiko-client/prover/proof_submitter/transaction"
)

// ProofSubmitter requests proofs for proposals and submits the aggregated proofs to the inbox contract.
type ProofSubmitter struct {
	rpc                           *rpc.Client
	zkvmProofProducer             proofProducer.ProofProducer
	batchResultCh                 chan *proofProducer.BatchProofs
	batchAggregationNotify        chan proofProducer.ProofType
	proofSubmissionCh             chan *metadata.TaikoProposalMetadataShasta
	flushCacheNotify              chan proofProducer.ProofType
	txBuilder                     *transaction.ProveBatchesTxBuilder
	sender                        *transaction.Sender
	proverAddress                 common.Address
	proofBuffers                  map[proofProducer.ProofType]*proofProducer.ProofBuffer
	proofCacheMaps                map[proofProducer.ProofType]cmap.ConcurrentMap[string, *proofProducer.ProofResponse]
	forceBatchProvingInterval     time.Duration
	proofPollingInterval          time.Duration
	proposalWindowSize            *big.Int
	maxRisc0ProofProposalDistance *big.Int
	forceSP1Proof                 bool
	sp1ProofPercentage            uint64
	forceSGXProof                 bool
	sgxRethCompanionProof         bool
	// RISC0-to-SP1 fallback state machine (see risc0_sp1_fallback.go).
	risc0Backlog proofProducer.Risc0BacklogController
	sp1Fallback  sp1Fallback
	// ctx is the prover's long-lived context, used by background goroutines
	// (e.g. the RISC0 backlog clear) that must outlive a single RequestProof call.
	ctx context.Context
}

func NewProofSubmitter(
	ctx context.Context,
	zkvmProofProducer *proofProducer.ComposeProofProducer,
	batchResultCh chan *proofProducer.BatchProofs,
	batchAggregationNotify chan proofProducer.ProofType,
	proofSubmissionCh chan *metadata.TaikoProposalMetadataShasta,
	rpc *rpc.Client,
	sender *transaction.Sender,
	proverAddress common.Address,
	builder *transaction.ProveBatchesTxBuilder,
	proofPollingInterval time.Duration,
	proofBuffers map[proofProducer.ProofType]*proofProducer.ProofBuffer,
	forceBatchProvingInterval time.Duration,
	proofCacheMaps map[proofProducer.ProofType]cmap.ConcurrentMap[string, *proofProducer.ProofResponse],
	flushCacheNotify chan proofProducer.ProofType,
	proposalWindowSize *big.Int,
	maxRisc0ProofProposalDistance *big.Int,
	forceSP1Proof bool,
	sp1ProofPercentage uint64,
	forceSGXProof bool,
	sgxRethCompanionProof bool,
) *ProofSubmitter {
	proofSubmitter := &ProofSubmitter{
		rpc:                           rpc,
		zkvmProofProducer:             zkvmProofProducer,
		batchResultCh:                 batchResultCh,
		batchAggregationNotify:        batchAggregationNotify,
		proofSubmissionCh:             proofSubmissionCh,
		txBuilder:                     builder,
		sender:                        sender,
		proverAddress:                 proverAddress,
		proofPollingInterval:          proofPollingInterval,
		proofBuffers:                  proofBuffers,
		forceBatchProvingInterval:     forceBatchProvingInterval,
		proofCacheMaps:                proofCacheMaps,
		flushCacheNotify:              flushCacheNotify,
		proposalWindowSize:            proposalWindowSize,
		maxRisc0ProofProposalDistance: maxRisc0ProofProposalDistance,
		forceSP1Proof:                 forceSP1Proof,
		sp1ProofPercentage:            sp1ProofPercentage,
		forceSGXProof:                 forceSGXProof,
		sgxRethCompanionProof:         sgxRethCompanionProof,
		risc0Backlog:                  zkvmProofProducer,
		ctx:                           ctx,
	}

	proofSubmitter.startBackgroundWorkers(ctx)
	return proofSubmitter
}

// startBackgroundWorkers launches goroutines that monitor proof buffers and
// prune cached proofs; should only run once during initialization.
func (s *ProofSubmitter) startBackgroundWorkers(ctx context.Context) {
	log.Info("Starting proof submitter background workers", "interval", monitorInterval)
	for proofType, buffer := range s.proofBuffers {
		go monitorProofBuffer(ctx, proofType, buffer, monitorInterval, s.TryAggregate)
	}
	for proofType, cacheMap := range s.proofCacheMaps {
		go cleanUpStaleCacheAndFlush(ctx, s.rpc, cacheMap, proofType, s.flushCacheNotify)
	}
}

// RequestProof requests a proof for the given proposal.
func (s *ProofSubmitter) RequestProof(ctx context.Context, meta *metadata.TaikoProposalMetadataShasta) error {
	proposalID := meta.GetProposalID()

	// Wait for the last block to be inserted at first.
	header, err := s.rpc.WaitProposalHeader(ctx, proposalID)
	if err != nil {
		return fmt.Errorf("failed to wait for L2 header, blockID: %d, error: %w", proposalID, err)
	}

	prevProposalLastBlockID, err := s.rpc.ProposalLastBlockID(
		ctx,
		new(big.Int).Sub(proposalID, common.Big1),
	)
	if err != nil {
		return err
	}
	// The range is empty only after an L1 reorg that replaced the previous proposal as well. If the event of this
	// proposal is gone, stop: a restart scans L1 again from the last finalized proposal. If not, L2 is not in step
	// with L1 yet, and the caller's retry reads both ends again.
	if prevProposalLastBlockID.Cmp(header.Number) >= 0 {
		l1Header, err := s.rpc.L1.HeaderByNumber(ctx, meta.GetRawBlockHeight())
		if err != nil {
			return err
		}
		if l1Header.Hash() != meta.GetRawBlockHash() {
			log.Crit(
				"L1 reorg replaced a proposal before its proof request, restart the prover to scan L1 again",
				"proposalID", proposalID,
				"l1Height", meta.GetRawBlockHeight(),
				"l1HashOld", meta.GetRawBlockHash(),
				"l1HashNew", l1Header.Hash(),
			)
		}
		return fmt.Errorf(
			"proposal %d has no blocks: it ends at %d, the proposal before it at %d",
			proposalID, header.Number, prevProposalLastBlockID,
		)
	}
	blockStateOpts := &bind.CallOpts{Context: ctx}
	if prevProposalLastBlockID.Cmp(common.Big0) == 0 {
		blockStateOpts.BlockNumber = common.Big0
	} else {
		// Pin GetBlockState to the previous proposal's last block. We read the header by number
		// (works for beacon-synced blocks, which carry no L1Origin) to recover its hash.
		prevProposalLastHeader, err := s.rpc.L2.HeaderByNumber(ctx, prevProposalLastBlockID)
		if err != nil {
			return err
		}
		blockStateOpts.BlockHash = prevProposalLastHeader.Hash()
	}
	lastBlockState, err := s.rpc.ShastaClients.Anchor.GetBlockState(blockStateOpts)
	if err != nil {
		return err
	}
	var (
		opts = &proofProducer.ProposalProofRequestOptions{
			ProverAddress:         s.proverAddress,
			EventL1Hash:           meta.GetRawBlockHash(),
			LastHeader:            header,
			FirstBlockNumber:      new(big.Int).Add(prevProposalLastBlockID, common.Big1),
			LastAnchorBlockNumber: lastBlockState.AnchorBlockNumber,
		}
		startAt       = time.Now()
		proofResponse *proofProducer.ProofResponse
	)

	if err := backoff.Retry(func() error {
		coreState, err := s.rpc.GetCoreState(&bind.CallOpts{Context: ctx})
		if err != nil {
			return fmt.Errorf("failed to get core state: %w", err)
		}
		lastFinalizedProposalID := coreState.LastFinalizedProposalId
		fromID := new(big.Int).Add(lastFinalizedProposalID, common.Big1)
		if fromID.Cmp(proposalID) > 0 {
			log.Info(
				"Proposal already finalized, skip requesting proof",
				"proposalID", proposalID,
				"lastFinalizedProposalID", lastFinalizedProposalID,
			)
			return nil
		}
		if s.isProposalOutOfRange(proposalID, lastFinalizedProposalID) {
			log.Info(
				"Proof request deferred: ErrProposalOutOfAllowedRange",
				"proposalID", proposalID,
				"lastFinalizedProposalID", lastFinalizedProposalID,
				"proposalWindowSize", s.proposalWindowSize,
			)
			return errors.New("proposalID out of allowed proving range")
		}
		if proofResponse, err = s.requestProposalProof(
			ctx,
			opts,
			meta,
			startAt,
			lastFinalizedProposalID,
		); err != nil {
			if errors.Is(err, proofProducer.ErrProofFailed) {
				log.Error("Raiko proof task failed, retrying", "proposalID", proposalID, "error", err)
			} else {
				log.Debug("Got error, retrying", "err", err)
			}
			return err
		}
		return s.handleProofResponse(fromID, proofResponse)
	}, backoff.WithContext(backoff.NewConstantBackOff(s.proofPollingInterval), ctx)); err != nil {
		log.Error("Failed to request a proof", "proposalID", proposalID, "error", err)
		return err
	}
	return nil
}

// isProposalOutOfRange checks whether proposalID is outside the configured proving window.
// Valid range is [lastFinalizedProposalID + 1, lastFinalizedProposalID + proposalWindowSize].
func (s *ProofSubmitter) isProposalOutOfRange(
	proposalID *big.Int,
	lastFinalizedProposalID *big.Int,
) bool {
	if s.proposalWindowSize.Cmp(common.Big1) < 0 {
		return false
	}

	maxAllowedProposalID := new(big.Int).Add(lastFinalizedProposalID, s.proposalWindowSize)
	return proposalID.Cmp(maxAllowedProposalID) > 0 || proposalID.Cmp(lastFinalizedProposalID) <= 0
}

func (s *ProofSubmitter) requestProposalProof(
	ctx context.Context,
	opts *proofProducer.ProposalProofRequestOptions,
	meta *metadata.TaikoProposalMetadataShasta,
	startAt time.Time,
	lastFinalizedProposalID *big.Int,
) (*proofProducer.ProofResponse, error) {
	proofType := proofProducer.ProofTypeSgx
	if !s.forceSGXProof {
		proofType = s.decideZKProofType(ctx, meta.GetProposalID(), lastFinalizedProposalID)
	}
	companionProofType := proofProducer.ProofTypeSgxGeth
	if s.sgxRethCompanionProof {
		companionProofType = proofProducer.ProofTypeSgx
	}

	opts.ProofType = proofType
	opts.CompanionProofType = companionProofType

	proofResponse, err := s.zkvmProofProducer.RequestProof(ctx, opts, meta.GetProposalID(), meta, startAt)
	if err != nil {
		return nil, fmt.Errorf("failed to request %s proof, error: %w", proofType, err)
	}
	return proofResponse, nil
}

func (s *ProofSubmitter) shouldUseRisc0Proof(proposalID *big.Int, lastFinalizedProposalID *big.Int) bool {
	maxRisc0ProofProposalID := new(big.Int).Add(lastFinalizedProposalID, s.maxRisc0ProofProposalDistance)
	return proposalID.Cmp(maxRisc0ProofProposalID) <= 0
}

// handleProofResponse routes a new proof into either the sequential buffer or cache.
func (s *ProofSubmitter) handleProofResponse(
	fromID *big.Int,
	proofResponse *proofProducer.ProofResponse,
) error {
	proofBuffer, exist := s.proofBuffers[proofResponse.ProofType]
	if !exist {
		return fmt.Errorf("get unexpected proof type from raiko %s", proofResponse.ProofType)
	}
	cacheMap := s.proofCacheMaps[proofResponse.ProofType]

	toBeInsertedID := fromID
	if proofBuffer.LastInsertID() > 0 {
		toBeInsertedID = new(big.Int).SetUint64(proofBuffer.LastInsertID() + 1)
	}
	proposalID := proofResponse.BatchID
	if proposalID.Cmp(toBeInsertedID) == 0 {
		bufferSize, err := proofBuffer.Write(proofResponse)
		if err != nil {
			return fmt.Errorf(
				"failed to add proof into buffer (id: %d) (current buffer size: %d): %w",
				proposalID,
				bufferSize,
				err,
			)
		}
		flushContiguousProofCache(proposalID, proofBuffer, cacheMap)
		s.TryAggregate(proofBuffer, proofResponse.ProofType)
	} else {
		cacheMap.Set(proposalID.String(), proofResponse)
		tryFlushCache(s.flushCacheNotify, proofResponse.ProofType)
	}
	log.Info(
		"Proof generated successfully for proposal",
		"proposalID", proposalID,
		"bufferSize", proofBuffer.Len(),
		"maxBufferSize", proofBuffer.MaxLength,
		"proofType", proofResponse.ProofType,
		"bufferIsAggregating", proofBuffer.IsAggregating(),
		"bufferLastInsertID", proofBuffer.LastInsertID(),
		"bufferLastItemAt", proofBuffer.LastItemAt(),
	)
	return nil
}

func (s *ProofSubmitter) BatchSubmitProofs(ctx context.Context, batchProof *proofProducer.BatchProofs) error {
	log.Info(
		"Submit aggregated proposal proofs",
		"proof", common.Bytes2Hex(batchProof.BatchProof),
		"size", len(batchProof.ProofResponses),
		"firstID", batchProof.BatchIDs[0],
		"lastID", batchProof.BatchIDs[len(batchProof.BatchIDs)-1],
		"proofType", batchProof.ProofType,
	)
	invalidProposalIDs, err := s.validateBatchProofs(ctx, batchProof)
	if err != nil {
		return fmt.Errorf("failed to validate proposal proofs: %w", err)
	}
	if len(invalidProposalIDs) > 0 {
		log.Warn("Invalid proposals in an aggregation, ignore these proposals", "proposalIDs", invalidProposalIDs)
		s.proofBuffers[batchProof.ProofType].ClearItems(invalidProposalIDs...)
		return ErrInvalidProof
	}
	var (
		latestProvenBlockID = common.Big0
		lowestProposalID    uint64
	)
	// Extract all proposal IDs and the highest proven block ID in the aggregation.
	for _, proof := range batchProof.ProofResponses {
		currentLastBlockID := proof.Opts.LastHeader.Number
		if currentLastBlockID.Cmp(latestProvenBlockID) > 0 {
			latestProvenBlockID = currentLastBlockID
		}
		if lowestProposalID == 0 || proof.BatchID.Uint64() < lowestProposalID {
			lowestProposalID = proof.BatchID.Uint64()
		}
	}
	// Wait for the parent transition to be proven before the submission.
	if err := s.WaitTransitionVerified(
		ctx,
		new(big.Int).Sub(new(big.Int).SetUint64(lowestProposalID), common.Big1),
	); err != nil {
		return fmt.Errorf("failed to wait parent transition verified: %w", err)
	}

	if err := s.sender.SendBatchProof(
		ctx,
		s.txBuilder.BuildProveBatchesShasta(ctx, batchProof),
		batchProof,
	); err != nil {
		metrics.ProverAggregationSubmissionErrorCounter.Add(1)
		return err
	}

	metrics.ProverSentProofCounter.Add(float64(len(batchProof.BatchIDs)))
	metrics.ProverLatestProvenBlockIDGauge.Set(float64(latestProvenBlockID.Uint64()))

	return nil
}

// ClearProofBuffers removes the submitted proof items from the proof buffer.
func (s *ProofSubmitter) ClearProofBuffers(batchProof *proofProducer.BatchProofs, resend bool) error {
	log.Info(
		"Clear proof buffers",
		"size", len(batchProof.ProofResponses),
		"firstID", batchProof.ProofResponses[0].BatchID,
		"lastID", batchProof.ProofResponses[len(batchProof.BatchIDs)-1].BatchID,
		"proofType", batchProof.ProofType,
	)
	batchIDs := make([]uint64, 0, len(batchProof.ProofResponses))
	for _, proof := range batchProof.ProofResponses {
		batchIDs = append(batchIDs, proof.BatchID.Uint64())
	}
	s.proofBuffers[batchProof.ProofType].ClearItems(batchIDs...)
	if resend {
		for _, proofResp := range batchProof.ProofResponses {
			s.proofSubmissionCh <- proofResp.Meta
		}
	}
	return nil
}

// TryAggregate tries to aggregate the proofs in the buffer, if the buffer is full, the forced
// aggregation interval has passed, or its last proposal ends a run of proofType: a fixed
// SP1-share or RISC0 run (see sp1_proof_share.go), or a run whose next proposal is already
// proven with another proof type. The last two cases keep a partial batch at a run end from
// waiting for the forced aggregation interval.
func (s *ProofSubmitter) TryAggregate(buffer *proofProducer.ProofBuffer, proofType proofProducer.ProofType) bool {
	// Check the conditions first; MarkAggregatingIfNot below settles concurrent callers.
	if uint64(buffer.Len()) < buffer.MaxLength &&
		(buffer.Len() == 0 ||
			(time.Since(buffer.LastItemAt()) <= s.forceBatchProvingInterval &&
				!s.endsProofShareRun(buffer.LastInsertID(), proofType) &&
				!s.nextProposalCachedAsOtherType(buffer.LastInsertID(), proofType))) {
		return false
	}

	if buffer.MarkAggregatingIfNot() { // Returns true if successfully marked
		s.batchAggregationNotify <- proofType
		return true
	}
	return false
}

// nextProposalCachedAsOtherType reports whether the proposal after lastProposalID already has a
// cached proof of another proof type. That proposal gets no proof of proofType, so the buffer
// cannot grow until its batch is finalized. This happens when the RISC0-to-SP1 fallback resumes
// RISC0 after SP1 proved a proposal out of order: the in-flight proposals before it switch to
// RISC0.
func (s *ProofSubmitter) nextProposalCachedAsOtherType(
	lastProposalID uint64,
	proofType proofProducer.ProofType,
) bool {
	nextProposalID := strconv.FormatUint(lastProposalID+1, 10)
	for cachedProofType, cacheMap := range s.proofCacheMaps {
		if cachedProofType != proofType && cacheMap.Has(nextProposalID) {
			return true
		}
	}
	return false
}

// AggregateProofsByType aggregates the buffered proofs of the given type and sends the result to batchResultCh.
func (s *ProofSubmitter) AggregateProofsByType(ctx context.Context, proofType proofProducer.ProofType) error {
	startAt := time.Now()
	proofBuffer := s.proofBuffers[proofType]
	buffer := proofBuffer.ReadAll()
	if len(buffer) == 0 {
		log.Debug("Buffer is empty now, skip aggregating")
		return nil
	}
	if err := backoff.Retry(
		func() error {
			result, err := s.zkvmProofProducer.Aggregate(ctx, buffer, startAt)
			if err != nil {
				if errors.Is(err, proofProducer.ErrProofInProgress) || errors.Is(err, proofProducer.ErrRetry) {
					log.Debug(
						"Aggregating proofs",
						"status", err,
						"batchSize", len(buffer),
						"firstID", buffer[0].BatchID,
						"lastID", buffer[len(buffer)-1].BatchID,
						"proofType", proofType,
					)
				} else {
					log.Error("Failed to request proof aggregation", "err", err)
				}
				return err
			}
			s.batchResultCh <- result
			return nil
		},
		backoff.WithContext(backoff.NewConstantBackOff(s.proofPollingInterval), ctx),
	); err != nil {
		// Besides a canceled context, only an interval of -1ns (backoff.Stop) gets here: it gives up after one error.
		batchIDs := make([]uint64, 0, len(buffer))
		for _, proof := range buffer {
			batchIDs = append(batchIDs, proof.BatchID.Uint64())
		}
		proofBuffer.ClearItems(batchIDs...)
		return err
	}
	return nil
}

// validateBatchProofs validates the batch proofs before submitting them to the L1 chain,
// returns the invalid proposal IDs.
func (s *ProofSubmitter) validateBatchProofs(
	ctx context.Context,
	batchProof *proofProducer.BatchProofs,
) ([]uint64, error) {
	var invalidProposalIDs []uint64

	coreState, err := s.rpc.GetCoreState(&bind.CallOpts{Context: ctx})
	if err != nil {
		return nil, fmt.Errorf("failed to get core state: %w", err)
	}

	for _, proof := range batchProof.ProofResponses {
		ok, err := s.ValidateProof(ctx, proof, coreState.LastFinalizedProposalId)
		if err != nil {
			return nil, err
		}
		if !ok {
			log.Error("A valid proof for this proposal has already been submitted", "proposalID", proof.BatchID)
			invalidProposalIDs = append(invalidProposalIDs, proof.BatchID.Uint64())
		}
	}
	return invalidProposalIDs, nil
}

// ValidateProof checks if the proof's corresponding L1 block is still in the canonical chain and if the
// latest verified head is not ahead of this block proof.
func (s *ProofSubmitter) ValidateProof(
	ctx context.Context,
	proofResponse *proofProducer.ProofResponse,
	latestVerifiedID *big.Int,
) (bool, error) {
	l1Header, err := s.rpc.L1.HeaderByNumber(ctx, proofResponse.Meta.GetRawBlockHeight())
	if err != nil {
		log.Warn(
			"Failed to fetch L1 block",
			"proposalID", proofResponse.BatchID,
			"l1Height", proofResponse.Meta.GetRawBlockHeight(),
			"error", err,
		)
		return false, err
	}
	if l1Header.Hash() != proofResponse.Opts.EventL1Hash {
		log.Warn(
			"Reorg detected, skip the current proof submission",
			"proposalID", proofResponse.BatchID,
			"l1Height", proofResponse.Meta.GetRawBlockHeight(),
			"l1HashOld", proofResponse.Opts.EventL1Hash,
			"l1HashNew", l1Header.Hash(),
		)
		return false, nil
	}

	if latestVerifiedID.Cmp(proofResponse.BatchID) >= 0 {
		log.Info(
			"Proposal is already finalized, skip current proof submission",
			"proposalID", proofResponse.BatchID,
			"latestVerifiedID", latestVerifiedID,
		)
		return false, nil
	}

	return true, nil
}

// WaitTransitionVerified waits until the given transition ID is verified on L1.
func (s *ProofSubmitter) WaitTransitionVerified(ctx context.Context, transitionID *big.Int) error {
	ctx, cancel := rpc.CtxWithTimeoutOrDefault(ctx, rpc.DefaultRpcTimeout)
	defer cancel()

	return backoff.Retry(func() error {
		coreState, err := s.rpc.GetCoreState(&bind.CallOpts{Context: ctx})
		if err != nil {
			log.Error("Failed to get core state", "error", err)
			return fmt.Errorf("failed to get core state: %w", err)
		}
		if coreState.LastFinalizedProposalId.Cmp(transitionID) >= 0 {
			log.Info(
				"Transition verified",
				"lastFinalizedProposalID", coreState.LastFinalizedProposalId,
				"transitionID", transitionID,
			)
			return nil
		}
		log.Info(
			"Waiting for transition to be verified",
			"transitionID", transitionID,
			"lastFinalizedProposalID", coreState.LastFinalizedProposalId,
		)
		return fmt.Errorf("transition %d not verified yet", transitionID.Uint64())
	}, backoff.WithContext(backoff.NewConstantBackOff(chainiterator.DefaultRetryInterval), ctx))
}

func (s *ProofSubmitter) FlushCache(ctx context.Context, proofType proofProducer.ProofType) error {
	buffer, cacheMap := s.proofBuffers[proofType], s.proofCacheMaps[proofType]
	if cacheMap.IsEmpty() {
		return nil
	}
	coreState, err := s.rpc.GetCoreState(&bind.CallOpts{Context: ctx})
	if err != nil {
		return fmt.Errorf("failed to get core state: %w", err)
	}
	lastID := coreState.LastFinalizedProposalId
	if buffer.LastInsertID() > 0 {
		lastID = new(big.Int).SetUint64(buffer.LastInsertID())
	}
	flushContiguousProofCache(lastID, buffer, cacheMap)
	s.TryAggregate(buffer, proofType)
	return nil
}
