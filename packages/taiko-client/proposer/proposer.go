package proposer

import (
	"context"
	"errors"
	"fmt"
	"math/big"
	"math/rand"
	"sync"
	"time"

	"github.com/ethereum-optimism/optimism/op-service/txmgr"
	"github.com/ethereum/go-ethereum/accounts/abi/bind"
	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/core/types"
	"github.com/ethereum/go-ethereum/log"
	"github.com/urfave/cli/v2"

	"github.com/taikoxyz/taiko-mono/packages/taiko-client/bindings/encoding"
	"github.com/taikoxyz/taiko-mono/packages/taiko-client/bindings/manifest"
	"github.com/taikoxyz/taiko-mono/packages/taiko-client/internal/metrics"
	"github.com/taikoxyz/taiko-mono/packages/taiko-client/pkg/config"
	"github.com/taikoxyz/taiko-mono/packages/taiko-client/pkg/remotesigner"
	"github.com/taikoxyz/taiko-mono/packages/taiko-client/pkg/rpc"
	"github.com/taikoxyz/taiko-mono/packages/taiko-client/pkg/utils"
	builder "github.com/taikoxyz/taiko-mono/packages/taiko-client/proposer/transaction_builder"
)

// Proposer keep proposing new transactions from L2 execution engine's tx pool at a fixed interval.
type Proposer struct {
	*Config

	rpc *rpc.Client

	proposerAddress common.Address

	txBuilder *builder.BlobTransactionBuilder

	lastProposedAt time.Time
	totalEpochs    uint64

	txmgrSelector *utils.TxMgrSelector

	ctx context.Context
	wg  sync.WaitGroup
}

func (p *Proposer) InitFromCli(ctx context.Context, c *cli.Context) error {
	cfg, err := NewConfigFromCliContext(c)
	if err != nil {
		return err
	}

	return p.InitFromConfig(ctx, cfg)
}

func (p *Proposer) InitFromConfig(ctx context.Context, cfg *Config) (err error) {
	p.ctx = ctx
	p.Config = cfg
	p.lastProposedAt = time.Now()

	if p.rpc, err = rpc.NewClient(p.ctx, cfg.ClientConfig); err != nil {
		return fmt.Errorf("initialize rpc clients error: %w", err)
	}

	configs, err := p.rpc.GetProtocolConfigs(&bind.CallOpts{Context: p.ctx})
	if err != nil {
		return fmt.Errorf("failed to get protocol configs: %w", err)
	}
	config.ReportProtocolConfigs(configs)

	txMgr, err := remotesigner.NewTxManager("proposer", log.Root(), &metrics.TxMgrMetrics, *cfg.TxmgrConfigs)
	if err != nil {
		return err
	}
	p.proposerAddress = txMgr.From()
	log.Info("Proposer address", "address", p.proposerAddress.Hex())

	var privateTxMgr *txmgr.SimpleTxManager
	if cfg.PrivateTxmgrConfigs != nil && len(cfg.PrivateTxmgrConfigs.L1RPCURL) > 0 {
		if privateTxMgr, err = remotesigner.NewTxManager(
			"privateMempoolProposer",
			log.Root(),
			&metrics.TxMgrMetrics,
			*cfg.PrivateTxmgrConfigs,
		); err != nil {
			return err
		}
	}

	p.txmgrSelector = utils.NewTxMgrSelector(txMgr, privateTxMgr)
	p.txBuilder = builder.NewBlobTransactionBuilder(
		p.rpc,
		cfg.InboxAddress,
		cfg.L2SuggestedFeeRecipient,
		cfg.ProposeBatchTxGasLimit,
	)

	return nil
}

func (p *Proposer) Start() {
	p.wg.Add(1)
	go p.eventLoop()
}

func (p *Proposer) eventLoop() {
	defer p.wg.Done()

	for {
		select {
		case <-p.ctx.Done():
			return
		case <-time.After(p.nextProposingDelay()):
			metrics.ProposerProposeEpochCounter.Add(1)
			p.totalEpochs++

			if err := p.ProposeOp(p.ctx); err != nil {
				log.Error("Proposing operation error", "error", err)
			}
		}
	}
}

func (p *Proposer) Close(_ context.Context) {
	p.wg.Wait()
}

func (p *Proposer) fetchPoolContent(allowEmptyPoolContent bool) ([]types.Transactions, error) {
	var (
		minTip  = p.MinTip
		startAt = time.Now()
	)
	// If `--epoch.allowZeroTipInterval` flag is set, allow proposing zero tip transactions once when
	// the total epochs number is divisible by the flag value.
	if p.AllowZeroTipInterval > 0 && p.totalEpochs%p.AllowZeroTipInterval == 0 {
		minTip = 0
	}

	// For proposals submission in current implementation, we always use the parent block's gas limit.
	l2Head, err := p.rpc.L2.HeaderByNumber(p.ctx, nil)
	if err != nil {
		return nil, fmt.Errorf("failed to get L2 head: %w", err)
	}

	preBuiltTxList, err := p.rpc.GetPoolContent(
		p.ctx,
		p.proposerAddress,
		uint32(l2Head.GasLimit),
		p.MaxTxListsPerEpoch,
		minTip,
	)
	if err != nil {
		return nil, fmt.Errorf("failed to fetch transaction pool content: %w", err)
	}

	poolContentFetchTime := time.Since(startAt)
	metrics.ProposerPoolContentFetchTime.Set(poolContentFetchTime.Seconds())

	txLists := make([]types.Transactions, 0, len(preBuiltTxList))
	for _, txs := range preBuiltTxList {
		txLists = append(txLists, txs.TxList)
	}
	if allowEmptyPoolContent && len(txLists) == 0 {
		log.Info(
			"Pool content is empty, proposing an empty block",
			"lastProposedAt", p.lastProposedAt,
			"minProposingInternal", p.MinProposingInternal,
		)
		txLists = append(txLists, types.Transactions{})
	}

	log.Info(
		"Transactions lists count",
		"proposer", p.proposerAddress.Hex(),
		"count", len(txLists),
		"minTip", utils.WeiToEther(new(big.Int).SetUint64(minTip)),
		"poolContentFetchTime", poolContentFetchTime,
	)

	return txLists, nil
}

// ProposeOp performs a proposing operation, fetching transactions
// from L2 execution engine's tx pool, splitting them by proposing constraints,
// and then proposing them to the inbox contract.
func (p *Proposer) ProposeOp(ctx context.Context) error {
	if err := p.rpc.WaitTillL2ExecutionEngineSynced(ctx); err != nil {
		return fmt.Errorf("failed to wait until L2 execution engine synced: %w", err)
	}

	ok, err := p.shouldPropose(ctx)
	if err != nil {
		return fmt.Errorf("failed to check if proposer should propose: %w", err)
	} else if !ok {
		return nil
	}

	// Allow an empty block once MinProposingInternal has passed since the last proposal (0: always).
	allowEmptyPoolContent := time.Now().After(p.lastProposedAt.Add(p.MinProposingInternal))

	log.Info(
		"Start fetching L2 execution engine's transaction pool content",
		"proposer", p.proposerAddress.Hex(),
		"minProposingInternal", p.MinProposingInternal,
		"allowEmpty", allowEmptyPoolContent,
		"lastProposedAt", p.lastProposedAt,
	)

	txLists, err := p.fetchPoolContent(allowEmptyPoolContent)
	if err != nil {
		return err
	}

	if len(txLists) == 0 {
		return nil
	}

	return p.ProposeTxLists(ctx, txLists)
}

func (p *Proposer) ProposeTxLists(ctx context.Context, txLists []types.Transactions) error {
	var txs uint64
	for _, txList := range txLists {
		txs += uint64(len(txList))
	}

	state, err := p.rpc.GetCoreState(&bind.CallOpts{Context: ctx})
	if err != nil {
		return fmt.Errorf("failed to get inbox core state: %w", err)
	}

	l1Head, err := p.rpc.L1.HeaderByNumber(ctx, nil)
	if err != nil {
		return fmt.Errorf("failed to get L1 head: %w", err)
	}

	log.Info(
		"Last proposal",
		"id", state.LastProposalBlockId,
		"nextProposalId", state.NextProposalId,
		"l1Head", l1Head.Number,
	)

	// The inbox rejects a second proposal in one L1 block, so wait until the L1 head is past LastProposalBlockId.
	if state.LastProposalBlockId.Cmp(l1Head.Number) >= 0 {
		if l1Head, err = p.rpc.WaitL1Header(ctx, new(big.Int).Add(l1Head.Number, common.Big1)); err != nil {
			return fmt.Errorf("failed to wait for next L1 block: %w", err)
		}
	}

	// Proposer intentionally keeps the stricter Shasta cap. It is below the
	// Unzen derivation-source cap, so proposals that pass here are safe there.
	if len(txLists) > manifest.ProposalMaxBlocks {
		return fmt.Errorf(
			"proposal exceeds proposalMaxBlocks: blocks=%d max=%d",
			len(txLists),
			manifest.ProposalMaxBlocks,
		)
	}

	txCandidate, err := p.txBuilder.Build(ctx, txLists)
	if err != nil {
		log.Warn("Failed to build Inbox.propose transaction", "error", encoding.TryParsingCustomError(err))
		return err
	}

	if err := p.SendTx(ctx, txCandidate); err != nil {
		return err
	}

	log.Info("📝 Propose inbox proposal succeeded", "blocksInProposal", len(txLists), "txs", txs)

	metrics.ProposerProposedTxListsCounter.Add(float64(len(txLists)))
	metrics.ProposerProposedTxsCounter.Add(float64(txs))

	p.lastProposedAt = time.Now()
	return nil
}

// nextProposingDelay returns ProposeInterval, or a random delay of 12 to 120 seconds when it is zero.
func (p *Proposer) nextProposingDelay() time.Duration {
	if p.ProposeInterval != 0 {
		return p.ProposeInterval
	}
	return time.Duration(rand.Intn(120-11)+12) * time.Second // nolint: gosec
}

func (p *Proposer) SendTx(ctx context.Context, txCandidate *txmgr.TxCandidate) error {
	txMgr, isPrivate := p.txmgrSelector.Select()
	receipt, err := txMgr.Send(ctx, *txCandidate)
	if err != nil {
		log.Warn(
			"Failed to send proposing batch transaction by tx manager",
			"isPrivateMempool", isPrivate,
			"error", encoding.TryParsingCustomError(err),
		)
		if isPrivate && !errors.Is(err, context.DeadlineExceeded) {
			p.txmgrSelector.RecordPrivateTxMgrFailed()
		}
		return err
	}

	if receipt.Status != types.ReceiptStatusSuccessful {
		return fmt.Errorf("failed to propose batch: %s", receipt.TxHash.Hex())
	}
	return nil
}

func (p *Proposer) shouldPropose(ctx context.Context) (bool, error) {
	if p.rpc.ShastaClients.PreconfWhitelist == nil {
		return true, nil
	}
	operator, err := p.rpc.GetPreconfWhiteListOperator(&bind.CallOpts{
		Context: ctx,
	})
	if err != nil {
		return false, fmt.Errorf("failed to get current epoch preconfer address: %w", err)
	}

	if operator != p.proposerAddress {
		log.Info(
			"Preconfirmation is activated and proposer isn't the current epoch preconfer, skip proposing",
			"time", time.Now(),
			"currentEpochOperator", operator.Hex(),
			"proposer", p.proposerAddress.Hex(),
		)
		return false, nil
	}

	return true, nil
}
