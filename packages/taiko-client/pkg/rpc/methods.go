package rpc

import (
	"context"
	"errors"
	"fmt"
	"math/big"
	"time"

	"github.com/cenkalti/backoff/v4"
	"github.com/ethereum/go-ethereum"
	"github.com/ethereum/go-ethereum/accounts/abi/bind"
	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/common/hexutil"
	"github.com/ethereum/go-ethereum/consensus/misc"
	"github.com/ethereum/go-ethereum/core"
	"github.com/ethereum/go-ethereum/core/rawdb"
	"github.com/ethereum/go-ethereum/core/types"
	"github.com/ethereum/go-ethereum/eth"
	"github.com/ethereum/go-ethereum/log"
	"github.com/ethereum/go-ethereum/miner"
	"github.com/ethereum/go-ethereum/params"
	"github.com/ethereum/go-ethereum/rpc"
	"golang.org/x/sync/errgroup"

	"github.com/taikoxyz/taiko-mono/packages/taiko-client/bindings/encoding"
	shastaBindings "github.com/taikoxyz/taiko-mono/packages/taiko-client/bindings/shasta"
)

var (
	errSyncing         = errors.New("syncing")
	rpcPollingInterval = 3 * time.Second
	defaultWaitTimeout = 3 * time.Minute
)

// prepCallOpts ensures opts is non-nil and applies the default RPC timeout to its context.
// Callers must defer the returned cancel func.
func prepCallOpts(opts *bind.CallOpts) (*bind.CallOpts, context.CancelFunc) {
	if opts == nil {
		opts = &bind.CallOpts{Context: context.Background()}
	}
	var cancel context.CancelFunc
	opts.Context, cancel = CtxWithTimeoutOrDefault(opts.Context, DefaultRpcTimeout)
	return opts, cancel
}

func (c *Client) GetProtocolConfigs(opts *bind.CallOpts) (*shastaBindings.IInboxConfig, error) {
	opts, cancel := prepCallOpts(opts)
	defer cancel()

	configs, err := c.ShastaClients.Inbox.GetConfig(opts)
	if err != nil {
		return nil, err
	}

	return &configs, nil
}

// WaitTillL2ExecutionEngineSynced waits until the L2 execution engine is synced, and gives up after 15 minutes.
func (c *Client) WaitTillL2ExecutionEngineSynced(ctx context.Context) error {
	start := time.Now()

	return backoff.Retry(
		func() error {
			progress, err := c.L2ExecutionEngineSyncProgress(ctx)
			if err != nil {
				log.Error("Fetch L2 execution engine sync progress error", "error", encoding.TryParsingCustomError(err))
				return err
			}

			if progress.IsSyncing() {
				log.Info(
					"L2 execution engine is syncing",
					"currentBlockID", progress.CurrentBlockID,
					"highestOriginBlockID", progress.HighestOriginBlockID,
					"progress", progress.SyncProgress,
					"time", time.Since(start),
				)
				return errSyncing
			}

			return nil
		},
		backoff.WithContext(backoff.NewExponentialBackOff(), ctx),
	)
}

// LatestL2KnownL1Header fetches the L2 execution engine's latest known L1 header. If there is no L1Origin data, it
// returns the header of the inbox activation block instead.
func (c *Client) LatestL2KnownL1Header(ctx context.Context) (*types.Header, error) {
	ctxWithTimeout, cancel := CtxWithTimeoutOrDefault(ctx, DefaultRpcTimeout)
	defer cancel()

	// Try to fetch the latest known L1 header from the L2 execution engine.
	headL1Origin, err := c.L2.HeadL1Origin(ctxWithTimeout)
	if err != nil {
		switch err.Error() {
		case ethereum.NotFound.Error():
			return c.GetGenesisL1Header(ctxWithTimeout)
		default:
			return nil, err
		}
	}

	if headL1Origin == nil {
		return c.GetGenesisL1Header(ctxWithTimeout)
	}

	// Fetch the L1 header from the L1 chain.
	header, err := c.L1.HeaderByHash(ctxWithTimeout, headL1Origin.L1BlockHash)
	if err != nil {
		switch err.Error() {
		case ethereum.NotFound.Error():
			log.Warn("Latest L2 known L1 header not found, use genesis instead", "hash", headL1Origin.L1BlockHash)
			return c.GetGenesisL1Header(ctxWithTimeout)
		default:
			return nil, err
		}
	}

	log.Info("Latest L2 known L1 header", "height", header.Number, "hash", header.Hash())

	return header, nil
}

// GetGenesisL1Header fetches the L1 header of the inbox activation block.
func (c *Client) GetGenesisL1Header(ctx context.Context) (*types.Header, error) {
	ctxWithTimeout, cancel := CtxWithTimeoutOrDefault(ctx, DefaultRpcTimeout)
	defer cancel()

	genesisHeight, err := c.GetActivationBlockNumber(ctxWithTimeout)
	if err != nil {
		return nil, err
	}

	return c.L1.HeaderByNumber(ctxWithTimeout, genesisHeight)
}

func (c *Client) WaitL1Header(ctx context.Context, blockID *big.Int) (*types.Header, error) {
	return waitForFetchResult(ctx, blockID, c.L1.HeaderByNumber)
}

func (c *Client) WaitL2Header(ctx context.Context, blockID *big.Int) (*types.Header, error) {
	return waitForFetchResult(ctx, blockID, c.L2.HeaderByNumber)
}

func (c *Client) WaitL2Block(ctx context.Context, blockID *big.Int) (*types.Block, error) {
	return waitForFetchResult(ctx, blockID, c.L2.BlockByNumber)
}

// waitForFetchResult polls the provided fetch function until it succeeds or the context times out.
func waitForFetchResult[T any](
	ctx context.Context,
	blockID *big.Int,
	fetchFn func(context.Context, *big.Int) (T, error),
) (T, error) {
	ticker := time.NewTicker(rpcPollingInterval)
	defer ticker.Stop()

	ctx, cancel := CtxWithTimeoutOrDefault(ctx, defaultWaitTimeout)
	defer cancel()

	log.Debug("Start fetching result from execution engine", "blockID", blockID)

	for ; ; <-ticker.C {
		if err := ctx.Err(); err != nil {
			return *new(T), err
		}

		response, err := fetchFn(ctx, blockID)
		if err != nil {
			log.Debug(
				"Fetch result from execution engine not found, keep retrying",
				"blockID", blockID,
				"error", err,
			)
			continue
		}

		return response, nil
	}
}

// evaluateProposalSeal reports whether proposalID's last block is sealed (the whole
// proposal has been landed by the driver). candidateL1Origin is the candidate last block's
// L1Origin, or nil when the block was beacon-synced and has no L1Origin row. nextHeader is
// the header of the block right after the candidate, or nil when it does not exist yet.
func evaluateProposalSeal(
	proposalID *big.Int,
	candidateL1Origin *rawdb.L1Origin,
	nextHeader *types.Header,
) (bool, error) {
	// A preconfirmation candidate (L1Origin present with zero/empty L1 block height) means
	// the driver has not landed the proposal yet; preconfirmation blocks must never be proven.
	if candidateL1Origin != nil && candidateL1Origin.IsPreconfBlock() {
		return false, nil
	}

	// The boundary is sealed only once the next block exists and belongs to a newer proposal.
	if nextHeader == nil {
		return false, nil
	}

	nextProposalID, err := core.DecodeShastaProposalID(nextHeader.Extra)
	if err != nil {
		return false, err
	}
	return nextProposalID.Cmp(proposalID) > 0, nil
}

func (c *Client) WaitProposalHeader(ctx context.Context, proposalID *big.Int) (*types.Header, error) {
	var (
		ctxWithTimeout = ctx
		cancel         context.CancelFunc
	)

	ticker := time.NewTicker(rpcPollingInterval)
	defer ticker.Stop()

	if _, ok := ctx.Deadline(); !ok {
		ctxWithTimeout, cancel = context.WithTimeout(ctx, defaultWaitTimeout)
		defer cancel()
	}

	log.Debug("Start fetching block header from L2 execution engine", "proposalID", proposalID)

	for ; true; <-ticker.C {
		if ctxWithTimeout.Err() != nil {
			return nil, ctxWithTimeout.Err()
		}

		// Resolve the candidate last block of the proposal from block extraData. This works for
		// both event-synced and beacon-synced blocks and never returns a preconfirmation block.
		candidateID, err := c.ProposalLastBlockID(ctxWithTimeout, proposalID)
		if err != nil {
			log.Debug(
				"Resolve proposal last block ID not ready, keep retrying",
				"proposalID", proposalID,
				"error", err,
			)
			continue
		}

		// Fetch the candidate's L1Origin: absent (NotFound) for beacon-synced blocks, present
		// with zero L1 height for preconfirmation blocks.
		candidateL1Origin, err := c.L2.L1OriginByID(ctxWithTimeout, candidateID)
		if err != nil && err.Error() != ethereum.NotFound.Error() {
			log.Debug(
				"Fetch candidate L1Origin failed, keep retrying",
				"proposalID", proposalID,
				"blockID", candidateID,
				"error", err,
			)
			continue
		}

		// Fetch the header right after the candidate to confirm the proposal boundary.
		nextHeader, err := c.L2.HeaderByNumber(ctxWithTimeout, new(big.Int).Add(candidateID, common.Big1))
		if err != nil && err.Error() != ethereum.NotFound.Error() {
			log.Debug(
				"Fetch boundary header failed, keep retrying",
				"proposalID", proposalID,
				"blockID", candidateID,
				"error", err,
			)
			continue
		}

		sealed, err := evaluateProposalSeal(proposalID, candidateL1Origin, nextHeader)
		if err != nil {
			return nil, err
		}
		if !sealed {
			continue
		}

		return c.L2.HeaderByNumber(ctxWithTimeout, candidateID)
	}

	return nil, fmt.Errorf("failed to fetch block header from L2 execution engine, proposalID: %d", proposalID)
}

func (c *Client) GetPoolContent(
	ctx context.Context,
	beneficiary common.Address,
	blockMaxGasLimit uint32,
	maxTransactionsLists uint64,
	minTip uint64,
) ([]*miner.PreBuiltTxList, error) {
	ctxWithTimeout, cancel := CtxWithTimeoutOrDefault(ctx, DefaultRpcTimeout)
	defer cancel()

	l2Head, err := c.L2.HeaderByNumber(ctx, nil)
	if err != nil {
		return nil, err
	}

	baseFee, err := c.CalculateBaseFee(ctx, l2Head)
	if err != nil {
		return nil, err
	}

	return c.L2Engine.TxPoolContentWithMinTip(
		ctxWithTimeout,
		beneficiary,
		baseFee,
		uint64(blockMaxGasLimit),
		BlockMaxTxListBytes,
		maxTransactionsLists,
		minTip,
	)
}

// L2AccountNonce fetches the nonce of the given L2 account at the given block hash.
func (c *Client) L2AccountNonce(
	ctx context.Context,
	account common.Address,
	blockHash common.Hash,
) (uint64, error) {
	ctxWithTimeout, cancel := CtxWithTimeoutOrDefault(ctx, DefaultRpcTimeout)
	defer cancel()

	var result hexutil.Uint64
	return uint64(result), c.L2.CallContext(
		ctxWithTimeout,
		&result,
		"eth_getTransactionCount",
		account,
		rpc.BlockNumberOrHashWithHash(blockHash, false),
	)
}

// L2SyncProgress represents the sync progress of a L2 execution engine. `ethereum.SyncProgress` is the engine's own P2P
// sync state, and the block IDs compare the head L1Origin with the last block of the latest proposal.
type L2SyncProgress struct {
	*ethereum.SyncProgress
	CurrentBlockID       *big.Int
	HighestOriginBlockID *big.Int
}

func (p *L2SyncProgress) IsSyncing() bool {
	if p.SyncProgress == nil {
		return false
	}

	if p.CurrentBlockID == nil || p.HighestOriginBlockID == nil {
		return true
	}

	return p.CurrentBlockID.Cmp(p.HighestOriginBlockID) < 0
}

func (c *Client) L2ExecutionEngineSyncProgress(ctx context.Context) (*L2SyncProgress, error) {
	ctxWithTimeout, cancel := CtxWithTimeoutOrDefault(ctx, DefaultRpcTimeout)
	defer cancel()

	var (
		progress = new(L2SyncProgress)
		err      error
	)
	g, ctx := errgroup.WithContext(ctxWithTimeout)

	g.Go(func() error {
		progress.SyncProgress, err = c.L2.SyncProgress(ctx)
		return err
	})
	g.Go(func() error {
		coreState, err := c.GetCoreState(&bind.CallOpts{Context: ctx})
		if err != nil {
			return err
		}

		// If the next proposal ID is 1, it means there is no proposal on L2 yet.
		if coreState.NextProposalId.Cmp(common.Big1) <= 0 {
			progress.HighestOriginBlockID = common.Big0
			return nil
		}

		l1Origin, err := c.L2Engine.LastL1OriginByBatchID(
			ctx,
			new(big.Int).Sub(coreState.NextProposalId, common.Big1),
		)
		if err != nil &&
			err.Error() != ethereum.NotFound.Error() &&
			err.Error() != eth.ErrProposalLastBlockUncertain.Error() {
			return err
		}
		// If the L1Origin is not found, it means the L2 execution engine has not synced yet,
		// we set the highest origin block ID to max uint64.
		if l1Origin == nil {
			progress.HighestOriginBlockID = new(big.Int).SetUint64(^uint64(0))
			return nil
		}
		progress.HighestOriginBlockID = l1Origin.BlockID

		return nil
	})
	g.Go(func() error {
		headL1Origin, err := c.L2.HeadL1Origin(ctx)
		if err != nil {
			switch err.Error() {
			case ethereum.NotFound.Error():
				// There is only genesis block in the L2 execution engine, or it has not started
				// syncing pending proposals yet.
				progress.CurrentBlockID = common.Big0
				return nil
			default:
				return err
			}
		}
		progress.CurrentBlockID = headL1Origin.BlockID
		return nil
	})

	if err := g.Wait(); err != nil {
		return nil, err
	}

	return progress, nil
}

type ReorgCheckResult struct {
	IsReorged                    bool
	L1CurrentToReset             *types.Header
	LastHandledProposalIDToReset *big.Int
}

// CheckL1Reorg checks whether the L1 origin block of the given proposal, or the L1 block that it is anchored to, was
// reorged. On a reorg it walks back to earlier proposals until it finds one whose L1 block is still canonical, and
// returns the L1 block that the L1 cursor must be reset to.
// If the L2 execution engine has no L1Origin for the given proposal, because it has just finished a P2P sync, no reorg
// is reported: we assume that the proposal is old enough for its L1 block to be finalized.
func (c *Client) CheckL1Reorg(ctx context.Context, proposalID *big.Int) (*ReorgCheckResult, error) {
	var (
		result                 = new(ReorgCheckResult)
		ctxWithTimeout, cancel = CtxWithTimeoutOrDefault(ctx, DefaultRpcTimeout)
		err                    error
	)
	defer cancel()

	for {
		// Proposal zero has no L1Origin in the L2 execution engine, so reset the L1 cursor to the inbox activation block.
		if proposalID.Cmp(common.Big0) == 0 {
			result.IsReorged = true
			if result.L1CurrentToReset, err = c.GetGenesisL1Header(ctxWithTimeout); err != nil {
				return nil, err
			}

			return result, nil
		}

		l1Origin, err := c.L2Engine.LastL1OriginByBatchID(ctxWithTimeout, proposalID)
		if err != nil &&
			err.Error() != ethereum.NotFound.Error() &&
			err.Error() != eth.ErrProposalLastBlockUncertain.Error() {
			return nil, err
		}
		if l1Origin == nil && !result.IsReorged {
			log.Info("L1Origin not found, the L2 execution engine has just synced from P2P network", "proposalID", proposalID)
			return result, nil
		}
		// If a later proposal has been reorged, we derive again from the L1 block that this proposal is anchored to.
		// If that L1 block has been reorged too, or the L2 EE can not locate the proposal, we check the previous one.
		if l1Origin == nil {
			var blockID *hexutil.Big
			if err == nil {
				if blockID, err = c.L2Engine.LastBlockIDByBatchID(ctxWithTimeout, proposalID); err != nil {
					return nil, fmt.Errorf("failed to get last block ID for proposal %d: %w", proposalID, err)
				}
			}
			if blockID != nil {
				if result.L1CurrentToReset, err = c.canonicalAnchorHeader(ctxWithTimeout, blockID.ToInt()); err != nil {
					return nil, fmt.Errorf("failed to check L1 reorg from anchor transaction: %w", err)
				}
				if result.L1CurrentToReset != nil {
					return result, nil
				}
			}
			proposalID = new(big.Int).Sub(proposalID, common.Big1)
			continue
		}

		l1Header, err := c.L1.HeaderByNumber(ctxWithTimeout, l1Origin.L1BlockHeight)
		if err != nil {
			// We can not find the L1 header which in the L1Origin, which means that L1 block has been reorged.
			if err.Error() == ethereum.NotFound.Error() {
				result.IsReorged = true
				proposalID = new(big.Int).Sub(proposalID, common.Big1)
				continue
			}
			return nil, fmt.Errorf("failed to fetch L1 header (%d): %w", l1Origin.L1BlockHeight, err)
		}

		if l1Header.Hash() != l1Origin.L1BlockHash {
			log.Info(
				"Reorg detected",
				"proposalID", proposalID,
				"l1Height", l1Origin.L1BlockHeight,
				"l1HashOld", l1Origin.L1BlockHash,
				"l1HashNew", l1Header.Hash(),
			)
			proposalID = new(big.Int).Sub(proposalID, common.Big1)
			result.IsReorged = true
			continue
		}

		anchorHeader, err := c.canonicalAnchorHeader(ctxWithTimeout, l1Origin.BlockID)
		if err != nil {
			return nil, fmt.Errorf("failed to check L1 reorg from anchor transaction: %w", err)
		}
		if anchorHeader == nil {
			proposalID = new(big.Int).Sub(proposalID, common.Big1)
			result.IsReorged = true
			continue
		}

		result.L1CurrentToReset = l1Header
		result.LastHandledProposalIDToReset = proposalID
		break
	}

	log.Debug(
		"Check L1 reorg",
		"isReorged", result.IsReorged,
		"l1CurrentToResetNumber", result.L1CurrentToReset.Number,
		"l1CurrentToResetHash", result.L1CurrentToReset.Hash(),
		"proposalIDToReset", result.LastHandledProposalIDToReset,
	)

	return result, nil
}

// canonicalAnchorHeader returns the L1 header that the given L2 block is anchored to, or nil if it has been reorged.
func (c *Client) canonicalAnchorHeader(ctx context.Context, blockID *big.Int) (*types.Header, error) {
	log.Debug("Check synced L1 snippet from anchor", "blockID", blockID)
	block, err := c.L2.BlockByNumber(ctx, blockID)
	if err != nil {
		log.Error("Failed to fetch L2 block", "blockID", blockID, "error", err)
		return nil, err
	}
	l1StateRoot, l1HeightInAnchor, err := c.GetSyncedL1SnippetFromAnchor(block.Transactions()[0])
	if err != nil {
		log.Error("Failed to parse L1 snippet from anchor transaction", "blockID", blockID, "error", err)
		return nil, err
	}

	l1Header, err := c.L1.HeaderByNumber(ctx, new(big.Int).SetUint64(l1HeightInAnchor))
	if err != nil {
		log.Error("Failed to fetch L1 header", "blockID", blockID, "error", err)
		return nil, err
	}

	if l1StateRoot != (common.Hash{}) && l1Header.Root != l1StateRoot {
		log.Info(
			"Reorg detected due to L1 state root mismatch",
			"blockID", blockID,
			"l1StateRootInAnchor", l1StateRoot,
			"l1StateRoot", l1Header.Root,
		)
		return nil, nil
	}

	return l1Header, nil
}

// ProposalLastBlockID returns the last L2 block number of the given proposal, resolved from
// block extraData so it works for both event-synced and beacon-synced proposals. Proposal 0
// (the genesis parent) resolves to block 0.
func (c *Client) ProposalLastBlockID(ctx context.Context, proposalID *big.Int) (*big.Int, error) {
	if proposalID.Cmp(common.Big0) == 0 {
		return common.Big0, nil
	}

	ctxWithTimeout, cancel := CtxWithTimeoutOrDefault(ctx, DefaultRpcTimeout)
	defer cancel()

	blockID, err := c.L2Engine.LastBlockIDByBatchID(ctxWithTimeout, proposalID)
	if err != nil {
		return nil, err
	}
	if blockID == nil {
		return nil, fmt.Errorf("last block ID not found for proposal ID %d", proposalID)
	}

	return blockID.ToInt(), nil
}

// GetSyncedL1SnippetFromAnchor returns the L1 state root and the L1 height in the calldata of an anchorV4 transaction.
func (c *Client) GetSyncedL1SnippetFromAnchor(tx *types.Transaction) (common.Hash, uint64, error) {
	method, err := encoding.ShastaAnchorABI.MethodById(tx.Data())
	if err != nil {
		return common.Hash{}, 0, fmt.Errorf("failed to get anchor method by ID: %w", err)
	}
	if method.Name != "anchorV4" {
		return common.Hash{}, 0, fmt.Errorf("invalid anchor transaction method: %s", method.Name)
	}
	args, err := method.Inputs.Unpack(tx.Data()[4:])
	if err != nil {
		return common.Hash{}, 0, err
	}
	var anchor struct {
		Checkpoint shastaBindings.ICheckpointStoreCheckpoint
	}
	if err := method.Inputs.Copy(&anchor, args); err != nil {
		return common.Hash{}, 0, err
	}
	return anchor.Checkpoint.StateRoot, anchor.Checkpoint.BlockNumber.Uint64(), nil
}

// CalculateBaseFee calculates the EIP-4396 base fee of the block after l2Head.
func (c *Client) CalculateBaseFee(ctx context.Context, l2Head *types.Header) (*big.Int, error) {
	if l2Head.Number.Cmp(common.Big0) == 0 {
		return new(big.Int).SetUint64(params.ShastaInitialBaseFee), nil
	}

	// Calculate base fee according to EIP-4396.
	parentBlock, err := c.L2.HeaderByHash(ctx, l2Head.ParentHash)
	if err != nil {
		return nil, fmt.Errorf("failed to fetch parent block: %w", err)
	}
	shastaTime := uint64(0)
	config := &params.ChainConfig{ShastaTime: &shastaTime, ChainID: c.L2.ChainID}
	log.Info(
		"Params for base fee calculation",
		"parentBlockNumber", l2Head.Number,
		"parentGasLimit", l2Head.GasLimit,
		"parentGasUsed", l2Head.GasUsed,
		"parentBaseFee", l2Head.BaseFee,
		"parentTime", l2Head.Time-parentBlock.Time,
		"elasticityMultiplier", config.ElasticityMultiplier(),
		"baseFeeMaxChangeDenominator", config.BaseFeeChangeDenominator(),
		"chainID", config.ChainID,
	)
	return misc.CalcEIP4396BaseFee(config, l2Head, l2Head.Time-parentBlock.Time), nil
}

func (c *Client) GetActivationBlockNumber(ctx context.Context) (*big.Int, error) {
	ctxWithTimeout, cancel := CtxWithTimeoutOrDefault(ctx, DefaultRpcTimeout)
	defer cancel()

	activationTimestamp, err := c.ShastaClients.Inbox.ActivationTimestamp(&bind.CallOpts{Context: ctxWithTimeout})
	if err != nil {
		return nil, fmt.Errorf("failed to fetch activation timestamp: %w", err)
	}

	if activationTimestamp.Cmp(common.Big0) == 0 {
		return common.Big0, nil
	}

	return c.findExecutionBlockNumberByTimestamp(ctxWithTimeout, activationTimestamp.Uint64())
}

// findExecutionBlockNumberByTimestamp finds the first L1 block whose timestamp is greater than or equal to the given
// timestamp. L1 timestamps strictly increase, so the search ends at a block that has exactly the given timestamp. The
// L1 node may lack older blocks, but then the block must have exactly the given timestamp.
func (c *Client) findExecutionBlockNumberByTimestamp(ctx context.Context, timestamp uint64) (*big.Int, error) {
	found, err := c.L1.HeaderByNumber(ctx, nil)
	if err != nil {
		return nil, fmt.Errorf("failed to fetch latest L1 header: %w", err)
	}
	if found.Time < timestamp {
		return nil, fmt.Errorf(
			"activation timestamp %d is greater than latest L1 timestamp %d",
			timestamp,
			found.Time,
		)
	}

	var lookupErr error
	low, high := uint64(0), found.Number.Uint64()
	for low < high && found.Time != timestamp {
		mid := low + (high-low)/2

		header, err := c.L1.HeaderByNumber(ctx, new(big.Int).SetUint64(mid))
		if err != nil {
			lookupErr = fmt.Errorf("failed to fetch L1 header %d: %w", mid, err)
			low = mid + 1
			continue
		}

		if header.Time >= timestamp {
			found, high = header, mid
		} else {
			low = mid + 1
		}
	}
	if lookupErr != nil && found.Time != timestamp {
		return nil, lookupErr
	}

	return found.Number, nil
}

func (c *Client) GetPreconfWhiteListOperator(opts *bind.CallOpts) (common.Address, error) {
	return c.preconfOperator(opts, (*shastaBindings.PreconfWhitelist).GetOperatorForCurrentEpoch)
}

func (c *Client) GetNextPreconfWhiteListOperator(opts *bind.CallOpts) (common.Address, error) {
	return c.preconfOperator(opts, (*shastaBindings.PreconfWhitelist).GetOperatorForNextEpoch)
}

// preconfOperator resolves the sequencer address of the whitelist operator that getOperator returns.
func (c *Client) preconfOperator(
	opts *bind.CallOpts,
	getOperator func(*shastaBindings.PreconfWhitelist, *bind.CallOpts) (common.Address, error),
) (common.Address, error) {
	opts, cancel := prepCallOpts(opts)
	defer cancel()

	proposer, err := getOperator(c.ShastaClients.PreconfWhitelist, opts)
	if err != nil {
		return common.Address{}, fmt.Errorf("failed to get preconfirmation whitelist operator: %w", err)
	}

	opInfo, err := c.ShastaClients.PreconfWhitelist.Operators(opts, proposer)
	if err != nil {
		return common.Address{}, fmt.Errorf("failed to get preconfirmation whitelist operator info: %w", err)
	}

	return opInfo.SequencerAddress, nil
}

func (c *Client) GetProposalHash(opts *bind.CallOpts, proposalID *big.Int) (common.Hash, error) {
	opts, cancel := prepCallOpts(opts)
	defer cancel()

	return c.ShastaClients.Inbox.GetProposalHash(opts, proposalID)
}

func (c *Client) GetAnchorState(opts *bind.CallOpts) (
	*shastaBindings.AnchorBlockState,
	error,
) {
	opts, cancel := prepCallOpts(opts)
	defer cancel()

	blockState, err := c.ShastaClients.Anchor.GetBlockState(opts)
	if err != nil {
		return nil, fmt.Errorf("failed to get anchor block state: %w", err)
	}

	return &blockState, nil
}

func (c *Client) GetCoreState(opts *bind.CallOpts) (*shastaBindings.IInboxCoreState, error) {
	opts, cancel := prepCallOpts(opts)
	defer cancel()

	state, err := c.ShastaClients.Inbox.GetCoreState(opts)
	if err != nil {
		return nil, fmt.Errorf("failed to get the inbox core state: %w", err)
	}

	return &state, nil
}

func (c *Client) GetProposalByID(
	ctx context.Context,
	proposalID *big.Int,
) (*shastaBindings.ShastaInboxClientProposed, error) {
	ctxWithTimeout, cancel := CtxWithTimeoutOrDefault(ctx, DefaultRpcTimeout)
	defer cancel()

	blockID, err := c.L2Engine.LastBlockIDByBatchID(ctxWithTimeout, proposalID)
	if err != nil {
		return nil, fmt.Errorf("failed to get last block ID for proposal %d: %w", proposalID, err)
	}

	block, err := c.L2.BlockByNumber(ctxWithTimeout, blockID.ToInt())
	if err != nil {
		return nil, fmt.Errorf("failed to get L2 block by ID %d: %w", blockID.ToInt(), err)
	}

	_, anchorNumber, err := c.GetSyncedL1SnippetFromAnchor(block.Transactions()[0])
	if err != nil {
		return nil, fmt.Errorf("failed to get synced L1 snippet from anchor transaction: %w", err)
	}

	head, err := c.L1.BlockNumber(ctxWithTimeout)
	if err != nil {
		return nil, fmt.Errorf("failed to get L1 head: %w", err)
	}

	// geth with `--rpc.rangelimit` refuses every range that ends at `latest`, so each query names its end block.
	for start := anchorNumber; start <= head; start += maxPollRange {
		end := min(start+maxPollRange-1, head)
		iter, err := c.ShastaClients.Inbox.FilterProposed(&bind.FilterOpts{
			Start:   start,
			End:     &end,
			Context: ctxWithTimeout,
		}, []*big.Int{proposalID}, nil)
		if err != nil {
			return nil, fmt.Errorf("failed to filter proposed events from the inbox: %w", err)
		}
		found := iter.Next()
		if err := errors.Join(iter.Error(), iter.Close()); err != nil {
			return nil, fmt.Errorf("failed to read proposed events from the inbox: %w", err)
		}
		if found {
			return iter.Event, nil
		}
	}

	return nil, fmt.Errorf("proposal event not found for ID %d", proposalID)
}

func (c *Client) EncodeProveInput(opts *bind.CallOpts, input *shastaBindings.IInboxProveInput) ([]byte, error) {
	opts, cancel := prepCallOpts(opts)
	defer cancel()

	return c.ShastaClients.Inbox.EncodeProveInput(opts, *input)
}

func (c *Client) EncodeProposeInput(opts *bind.CallOpts, input *shastaBindings.IInboxProposeInput) ([]byte, error) {
	opts, cancel := prepCallOpts(opts)
	defer cancel()

	return c.ShastaClients.Inbox.EncodeProposeInput(opts, *input)
}
