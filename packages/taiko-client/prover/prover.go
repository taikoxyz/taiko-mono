package prover

import (
	"context"
	"fmt"
	"math/big"
	"strings"
	"sync"
	"time"

	"github.com/cenkalti/backoff/v4"
	"github.com/ethereum-optimism/optimism/op-service/txmgr"
	"github.com/ethereum/go-ethereum/accounts/abi/bind"
	"github.com/ethereum/go-ethereum/core/types"
	"github.com/ethereum/go-ethereum/core/vm"
	"github.com/ethereum/go-ethereum/log"
	"github.com/urfave/cli/v2"

	"github.com/taikoxyz/taiko-mono/packages/taiko-client/bindings/metadata"
	shastaBindings "github.com/taikoxyz/taiko-mono/packages/taiko-client/bindings/shasta"
	"github.com/taikoxyz/taiko-mono/packages/taiko-client/internal/metrics"
	eventIterator "github.com/taikoxyz/taiko-mono/packages/taiko-client/pkg/chain_iterator/event_iterator"
	"github.com/taikoxyz/taiko-mono/packages/taiko-client/pkg/config"
	"github.com/taikoxyz/taiko-mono/packages/taiko-client/pkg/remotesigner"
	"github.com/taikoxyz/taiko-mono/packages/taiko-client/pkg/rpc"
	handler "github.com/taikoxyz/taiko-mono/packages/taiko-client/prover/event_handler"
	proofProducer "github.com/taikoxyz/taiko-mono/packages/taiko-client/prover/proof_producer"
	proofSubmitter "github.com/taikoxyz/taiko-mono/packages/taiko-client/prover/proof_submitter"
	"github.com/taikoxyz/taiko-mono/packages/taiko-client/prover/proof_submitter/transaction"
	state "github.com/taikoxyz/taiko-mono/packages/taiko-client/prover/shared_state"
)

type eventHandlers struct {
	proposalHandler          *handler.ProposalEventHandler
	proofsReceivedHandler    *handler.ProofsReceivedEventHandler
	assignmentExpiredHandler *handler.AssignmentExpiredEventHandler
}

// Prover keeps trying to prove newly proposed inbox proposals.
type Prover struct {
	cfg             *Config
	rpc             *rpc.Client
	protocolConfigs *shastaBindings.IInboxConfig
	sharedState     *state.SharedState
	eventHandlers   *eventHandlers
	proofSubmitter  *proofSubmitter.ProofSubmitter

	assignmentExpiredCh      chan *metadata.TaikoProposalMetadataShasta
	proveNotify              chan struct{}
	batchesAggregationNotify chan proofProducer.ProofType
	flushCacheNotify         chan proofProducer.ProofType

	proofSubmissionCh      chan *metadata.TaikoProposalMetadataShasta
	batchProofGenerationCh chan *proofProducer.BatchProofs

	txmgr        txmgr.TxManager
	privateTxmgr txmgr.TxManager

	ctx context.Context
	wg  sync.WaitGroup
}

func (p *Prover) InitFromCli(ctx context.Context, c *cli.Context) error {
	cfg, err := NewConfigFromCliContext(c)
	if err != nil {
		return err
	}

	return InitFromConfig(ctx, p, cfg)
}

func InitFromConfig(ctx context.Context, p *Prover, cfg *Config) (err error) {
	p.cfg = cfg
	p.ctx = ctx
	p.sharedState = state.New()

	if p.rpc, err = rpc.NewClient(p.ctx, cfg.ClientConfig); err != nil {
		return err
	}

	p.protocolConfigs, err = p.rpc.GetProtocolConfigs(&bind.CallOpts{Context: p.ctx})
	if err != nil {
		return fmt.Errorf("failed to get protocol configs: %w", err)
	}
	config.ReportProtocolConfigs(p.protocolConfigs)

	chBufferSize := p.protocolConfigs.RingBufferSize.Uint64() - 1
	p.batchProofGenerationCh = make(chan *proofProducer.BatchProofs, chBufferSize)
	p.assignmentExpiredCh = make(chan *metadata.TaikoProposalMetadataShasta, chBufferSize)
	p.proofSubmissionCh = make(chan *metadata.TaikoProposalMetadataShasta, chBufferSize)
	p.proveNotify = make(chan struct{}, 1)
	p.batchesAggregationNotify = make(chan proofProducer.ProofType, proofSubmitter.MaxNumSupportedProofTypes)
	p.flushCacheNotify = make(chan proofProducer.ProofType, proofSubmitter.MaxNumSupportedProofTypes)

	if err := p.initL1Current(cfg.StartingProposalID); err != nil {
		return fmt.Errorf("initialize L1 current cursor error: %w", err)
	}

	if p.txmgr, err = remotesigner.NewTxManager(
		"prover",
		log.Root(),
		&metrics.TxMgrMetrics,
		*cfg.TxmgrConfigs,
	); err != nil {
		return err
	}

	if cfg.PrivateTxmgrConfigs != nil && len(cfg.PrivateTxmgrConfigs.L1RPCURL) > 0 {
		if p.privateTxmgr, err = remotesigner.NewTxManager(
			"privateMempoolProver",
			log.Root(),
			&metrics.TxMgrMetrics,
			*cfg.PrivateTxmgrConfigs,
		); err != nil {
			return err
		}
	}

	p.initProofSubmitter()
	p.initEventHandlers()

	return nil
}

func (p *Prover) Start() {
	// Keep proposal iteration separate from the main event loop so a stuck
	// iterator does not block proof request processing.
	p.wg.Add(2)
	go p.proveLoop()
	go p.eventLoop()
}

func (p *Prover) proveLoop() {
	defer p.wg.Done()

	for {
		select {
		case <-p.ctx.Done():
			return
		case <-p.proveNotify:
			if err := p.proveOp(); err != nil {
				log.Error("Prove new proposals error", "error", err)
			}
		}
	}
}

func (p *Prover) eventLoop() {
	defer p.wg.Done()

	// reqProving requests performing a proving operation, won't block
	// if we are already proving.
	reqProving := func() {
		select {
		case p.proveNotify <- struct{}{}:
		default:
		}
	}

	// Call reqProving() right away to catch up with the latest state.
	reqProving()

	// If there are too many pending proposals in the Inbox contract, there will be no new proposal event temporarily, so
	// except the proposal-event subscription, we need another trigger to start fetching the proposed proposals.
	forceProvingTicker := time.NewTicker(15 * time.Second)
	defer forceProvingTicker.Stop()

	chBufferSize := p.protocolConfigs.RingBufferSize.Uint64() - 1
	proposedCh := make(chan *shastaBindings.ShastaInboxClientProposed, chBufferSize)
	provedCh := make(chan *shastaBindings.ShastaInboxClientProved, chBufferSize)

	// Subscriptions. Prover requires --l1.ws (validated separately), so the WS
	// path is always taken; SubscribeProved still takes an L1 client because
	// the driver may consume it over HTTP.
	proposedSub := rpc.SubscribeProposed(p.rpc.ShastaClients.Inbox, proposedCh)
	provedSub := rpc.SubscribeProved(p.rpc.L1, p.rpc.ShastaClients.Inbox, provedCh)
	defer func() {
		proposedSub.Unsubscribe()
		provedSub.Unsubscribe()
	}()

	for {
		select {
		case <-p.ctx.Done():
			return
		case batchProof := <-p.batchProofGenerationCh:
			p.withRetry(
				func() error { return p.submitProofAggregationOp(batchProof) },
				func() error { return p.proofSubmitter.ClearProofBuffers(batchProof, true) },
			)
		case meta := <-p.proofSubmissionCh:
			p.withRetry(
				func() error { return p.proofSubmitter.RequestProof(p.ctx, meta) },
				p.rollbackProposalCursorOnRetryExhaustion(meta),
			)
		case proofType := <-p.batchesAggregationNotify:
			p.withRetry(func() error { return p.aggregateOp(proofType) }, nil)
		case proofType := <-p.flushCacheNotify:
			p.withRetry(func() error { return p.proofSubmitter.FlushCache(p.ctx, proofType) }, nil)
		case m := <-p.assignmentExpiredCh:
			p.withRetry(
				func() error { return p.eventHandlers.assignmentExpiredHandler.Handle(p.ctx, m) },
				p.rollbackProposalCursorOnRetryExhaustion(m),
			)
		case <-proposedCh:
			reqProving()
		case e := <-provedCh:
			p.withRetry(func() error { return p.eventHandlers.proofsReceivedHandler.Handle(p.ctx, e) }, nil)
		case <-forceProvingTicker.C:
			reqProving()
		}
	}
}

func (p *Prover) Close(_ context.Context) {
	p.wg.Wait()
}

func (p *Prover) proveOp() error {
	return p.sharedState.WithProposalCursor(func() error {
		iter, err := eventIterator.NewProposalIterator(p.ctx, &eventIterator.ProposalIteratorConfig{
			RpcClient:          p.rpc,
			StartHeight:        new(big.Int).SetUint64(p.sharedState.GetL1Current().Number.Uint64()),
			OnProposalEvent:    p.eventHandlers.proposalHandler.Handle,
			BlockConfirmations: p.cfg.BlockConfirmations,
		})
		if err != nil {
			log.Error("Failed to start proposal iterator", "error", err)
			return err
		}

		return iter.Iter()
	})
}

func (p *Prover) aggregateOp(proofType proofProducer.ProofType) error {
	err := p.proofSubmitter.AggregateProofsByType(p.ctx, proofType)
	if err != nil {
		log.Error("Failed to aggregate proofs", "error", err, "proofType", proofType)
		return err
	}
	return nil
}

func (p *Prover) submitProofAggregationOp(batchProof *proofProducer.BatchProofs) error {
	if err := p.proofSubmitter.BatchSubmitProofs(p.ctx, batchProof); err != nil {
		if strings.Contains(err.Error(), proofSubmitter.ErrInvalidProof.Error()) {
			return nil
		} else if strings.Contains(err.Error(), vm.ErrExecutionReverted.Error()) ||
			strings.Contains(err.Error(), transaction.ErrUnretryableSubmission.Error()) {
			log.Error(
				"Proof submission reverted or unretryable",
				"proposalIDs", batchProof.BatchIDs,
				"proofType", batchProof.ProofType,
				"error", err,
			)
			return p.proofSubmitter.ClearProofBuffers(batchProof, true)
		}
		log.Error(
			"Submit proof error",
			"proposalIDs", batchProof.BatchIDs,
			"proofType", batchProof.ProofType,
			"error", err,
		)
		return err
	}
	return p.proofSubmitter.ClearProofBuffers(batchProof, false)
}

// withRetry retries the given function with prover backoff policy and runs callback if retries are exhausted.
func (p *Prover) withRetry(f func() error, callback func() error) {
	p.wg.Add(1)
	go func() {
		defer p.wg.Done()
		// Create a fresh, per-call backoff policy to avoid shared state across goroutines.
		bo := backoff.WithContext(
			backoff.WithMaxRetries(
				backoff.NewConstantBackOff(p.cfg.BackOffRetryInterval),
				p.cfg.BackOffMaxRetries,
			),
			p.ctx,
		)
		if err := backoff.Retry(f, bo); err != nil {
			if callback != nil {
				callbackErr := callback()
				if callbackErr != nil {
					log.Error("Callback failed", "error", callbackErr)
				}
			}
			log.Error("Operation failed", "error", err)
		}
	}()
}

func (p *Prover) rollbackProposalCursorOnRetryExhaustion(
	meta *metadata.TaikoProposalMetadataShasta,
) func() error {
	return func() error {
		if p.ctx.Err() != nil {
			return nil
		}

		proposalID, l1Height := meta.GetProposalID(), meta.GetRawBlockHeight()
		if proposalID == nil || proposalID.Sign() <= 0 || !proposalID.IsUint64() {
			return fmt.Errorf("invalid proposal ID")
		}
		if l1Height.Sign() <= 0 {
			return fmt.Errorf("invalid proposal L1 block height")
		}

		if !p.sharedState.RollbackProposalCursor(
			p.ctx,
			proposalID.Uint64()-1,
			&types.Header{Number: l1Height},
		) {
			return nil
		}
		log.Warn(
			"Rolled back proposal cursor after retry exhaustion",
			"proposalID", proposalID,
			"l1Height", l1Height,
		)
		return nil
	}
}
