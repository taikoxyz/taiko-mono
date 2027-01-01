package prover

import (
	"fmt"
	"math/big"

	"github.com/ethereum/go-ethereum/accounts/abi/bind"
	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/log"
	cmap "github.com/orcaman/concurrent-map/v2"

	handler "github.com/taikoxyz/taiko-mono/packages/taiko-client/prover/event_handler"
	producer "github.com/taikoxyz/taiko-mono/packages/taiko-client/prover/proof_producer"
	proofSubmitter "github.com/taikoxyz/taiko-mono/packages/taiko-client/prover/proof_submitter"
	"github.com/taikoxyz/taiko-mono/packages/taiko-client/prover/proof_submitter/transaction"
)

const (
	sgxGethVerifierID   uint8 = 1
	sgxRethVerifierID   uint8 = 4
	risc0RethVerifierID uint8 = 5
	sp1RethVerifierID   uint8 = 6
)

func verifierIDsByProofType() map[producer.ProofType]uint8 {
	return map[producer.ProofType]uint8{
		producer.ProofTypeSgxGeth: sgxGethVerifierID,
		producer.ProofTypeSgx:     sgxRethVerifierID,
		producer.ProofTypeZKR0:    risc0RethVerifierID,
		producer.ProofTypeZKSP1:   sp1RethVerifierID,
	}
}

func enabledProofTypes(forceSGXProof bool) []producer.ProofType {
	if forceSGXProof {
		return []producer.ProofType{producer.ProofTypeSgx}
	}
	return []producer.ProofType{producer.ProofTypeZKR0, producer.ProofTypeZKSP1}
}

// initProofSubmitter initializes the proof submitter, with a proof buffer and a cache for each enabled proof type.
func (p *Prover) initProofSubmitter() {
	if p.cfg.ForceSGXProof || p.cfg.SGXRethCompanionProof {
		mode, subProofPairs := "Force SGX proof mode is enabled", "[SGX_GETH, SGX_RETH] sub-proof pair"
		if p.cfg.SGXRethCompanionProof {
			mode = "SGX_RETH companion proofs are enabled"
			subProofPairs = "[SGX_RETH, RISC0] and [SGX_RETH, SP1] sub-proof pairs"
		}
		if inboxConfig, err := p.rpc.ShastaClients.Inbox.GetConfig(&bind.CallOpts{Context: p.ctx}); err != nil {
			log.Warn(mode+", but fetching the inbox's proof verifier failed", "error", err)
		} else {
			log.Warn(
				mode+": the inbox's proof verifier must accept the "+subProofPairs+
					", otherwise every proof submission will revert",
				"proofVerifier", inboxConfig.ProofVerifier,
			)
		}
	}

	if p.cfg.SP1ProofPercentage > 0 && !p.cfg.ForceSP1Proof && !p.cfg.ForceSGXProof {
		if p.cfg.MaxRisc0ProofProposalDistance > 0 {
			log.Info(
				"SP1 proof share enabled",
				"sp1ProofPercentage", p.cfg.SP1ProofPercentage,
				"cycle", proofSubmitter.SP1ProofShareCycle,
			)
		} else {
			log.Warn(
				"SP1 proof share has no effect because --prover.maxRisc0ProofProposalDistance is 0, "+
					"so every proposal uses SP1",
				"sp1ProofPercentage", p.cfg.SP1ProofPercentage,
			)
		}
	}

	zkvmProducer := &producer.ComposeProofProducer{
		VerifierIDs:         verifierIDsByProofType(),
		RaikoHostEndpoint:   p.cfg.RaikoHostEndpoint,
		ApiKey:              p.cfg.RaikoApiKey,
		RaikoRequestTimeout: p.cfg.RaikoRequestTimeout,
		Dummy:               p.cfg.Dummy,
	}
	var (
		proofBuffers = make(map[producer.ProofType]*producer.ProofBuffer, proofSubmitter.MaxNumSupportedProofTypes)
		cacheMaps    = make(
			map[producer.ProofType]cmap.ConcurrentMap[string, *producer.ProofResponse],
			proofSubmitter.MaxNumSupportedProofTypes,
		)
	)
	for _, proofType := range enabledProofTypes(p.cfg.ForceSGXProof) {
		cacheMaps[proofType] = cmap.New[*producer.ProofResponse]()
		proofBuffers[proofType] = producer.NewProofBuffer(p.cfg.ZKVMProofBufferSize)
	}

	p.proofSubmitter = proofSubmitter.NewProofSubmitter(
		p.ctx,
		zkvmProducer,
		p.batchProofGenerationCh,
		p.batchesAggregationNotify,
		p.proofSubmissionCh,
		p.rpc,
		transaction.NewSender(p.rpc, p.txmgr, p.privateTxmgr, p.cfg.ProveBatchesGasLimit),
		p.txmgr.From(),
		transaction.NewProveBatchesTxBuilder(p.rpc, p.cfg.InboxAddress),
		p.cfg.ProofPollingInterval,
		proofBuffers,
		p.cfg.ForceBatchProvingInterval,
		cacheMaps,
		p.flushCacheNotify,
		new(big.Int).SetUint64(p.cfg.ProposalWindowSize),
		new(big.Int).SetUint64(p.cfg.MaxRisc0ProofProposalDistance),
		p.cfg.ForceSP1Proof,
		p.cfg.SP1ProofPercentage,
		p.cfg.ForceSGXProof,
		p.cfg.SGXRethCompanionProof,
	)
}

func (p *Prover) initL1Current(startingProposalID *big.Int) error {
	if err := p.rpc.WaitTillL2ExecutionEngineSynced(p.ctx); err != nil {
		return err
	}

	coreState, err := p.rpc.GetCoreState(&bind.CallOpts{Context: p.ctx})
	if err != nil {
		return fmt.Errorf("failed to get core state: %w", err)
	}
	if startingProposalID == nil {
		startingProposalID = coreState.LastFinalizedProposalId
	}

	if startingProposalID.Cmp(coreState.NextProposalId) >= 0 {
		log.Warn(
			"Provided startingProposalID is greater than the last proposal ID, using last finalized proposal ID instead",
			"providedStartingProposalID", startingProposalID,
			"nextProposalId", coreState.NextProposalId,
		)
		startingProposalID = coreState.LastFinalizedProposalId
	}
	if startingProposalID.Cmp(coreState.LastFinalizedProposalId) < 0 {
		log.Warn(
			"Provided startingProposalID is less than the last finalized proposal ID, using last finalized proposal ID instead",
			"providedStartingProposalID", startingProposalID,
			"lastFinalizedProposalID", coreState.LastFinalizedProposalId,
		)
		startingProposalID = coreState.LastFinalizedProposalId
	}

	log.Info("Init L1Current cursor", "startingProposalID", startingProposalID)

	if startingProposalID.Cmp(common.Big0) == 0 {
		l1Current, err := p.rpc.GetGenesisL1Header(p.ctx)
		if err != nil {
			return fmt.Errorf("failed to get activation header: %w", err)
		}
		p.sharedState.SetL1Current(l1Current)
		return nil
	}

	_, eventLog, err := p.rpc.GetProposalByID(p.ctx, startingProposalID)
	if err != nil {
		return fmt.Errorf("failed to get proposal by ID %d: %w", startingProposalID, err)
	}
	l1Current, err := p.rpc.L1.HeaderByHash(p.ctx, eventLog.BlockHash)
	if err != nil {
		return err
	}
	p.sharedState.SetL1Current(l1Current)
	return nil
}

func (p *Prover) initEventHandlers() {
	p.eventHandlers = &eventHandlers{
		proposalHandler: &handler.ProposalEventHandler{
			SharedState:              p.sharedState,
			ProverAddress:            p.txmgr.From(),
			RPC:                      p.rpc,
			LocalProposerAddresses:   p.cfg.LocalProposerAddresses,
			AssignmentExpiredCh:      p.assignmentExpiredCh,
			ProofSubmissionCh:        p.proofSubmissionCh,
			BackOffRetryInterval:     p.cfg.BackOffRetryInterval,
			BackOffMaxRetries:        p.cfg.BackOffMaxRetries,
			ProveUnassignedProposals: p.cfg.ProveUnassignedProposals,
		},
		proofsReceivedHandler:    handler.NewProofsReceivedEventHandler(p.rpc),
		assignmentExpiredHandler: handler.NewAssignmentExpiredEventHandler(p.rpc, p.proofSubmissionCh),
	}
}
