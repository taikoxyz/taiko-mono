package blocksinserter

import (
	"context"
	"fmt"
	"math/big"
	"sync"

	"github.com/ethereum/go-ethereum/accounts/abi/bind"
	"github.com/ethereum/go-ethereum/beacon/engine"
	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/common/hexutil"
	"github.com/ethereum/go-ethereum/core/types"
	"github.com/ethereum/go-ethereum/log"

	"github.com/taikoxyz/taiko-mono/packages/taiko-client/bindings/encoding"
	"github.com/taikoxyz/taiko-mono/packages/taiko-client/bindings/metadata"
	shastaBindings "github.com/taikoxyz/taiko-mono/packages/taiko-client/bindings/shasta"
	anchorTxConstructor "github.com/taikoxyz/taiko-mono/packages/taiko-client/driver/anchor_tx_constructor"
	derivation "github.com/taikoxyz/taiko-mono/packages/taiko-client/driver/chain_syncer/event/derivation"
	"github.com/taikoxyz/taiko-mono/packages/taiko-client/internal/metrics"
	eventIterator "github.com/taikoxyz/taiko-mono/packages/taiko-client/pkg/chain_iterator/event_iterator"
	"github.com/taikoxyz/taiko-mono/packages/taiko-client/pkg/preconf"
	"github.com/taikoxyz/taiko-mono/packages/taiko-client/pkg/rpc"
	"github.com/taikoxyz/taiko-mono/packages/taiko-client/pkg/utils"
)

// tryLastFinalizedCheckpoint fetches the last finalized checkpoint. It returns nil without an error if the finalized
// proposal is not before proposalID, the core state or block ID cannot be read, or the local block has another hash.
func tryLastFinalizedCheckpoint(
	ctx context.Context,
	proposalID *big.Int,
	getCoreState func(*bind.CallOpts) (*shastaBindings.IInboxCoreState, error),
	lastBlockIDByBatchID func(context.Context, *big.Int) (*hexutil.Big, error),
	headerByNumber func(context.Context, *big.Int) (*types.Header, error),
) (*verifiedCheckpoint, error) {
	coreState, err := getCoreState(&bind.CallOpts{Context: ctx})
	if err != nil {
		log.Warn(
			"Failed to fetch core state for finalized checkpoint, continue inserting blocks",
			"proposalID", proposalID,
			"error", err,
		)
		return nil, nil
	}

	if proposalID != nil && coreState.LastFinalizedProposalId.Cmp(proposalID) >= 0 {
		return nil, nil
	}

	blockID, err := lastBlockIDByBatchID(ctx, coreState.LastFinalizedProposalId)
	if err != nil {
		log.Warn(
			"Fail to fetch last block ID for finalized proposal, but continue inserting blocks",
			"finalizedProposalID", coreState.LastFinalizedProposalId,
			"error", err,
		)
		return nil, nil
	}

	lastFinalizedHeader, err := headerByNumber(ctx, blockID.ToInt())
	if err != nil {
		return nil, fmt.Errorf("failed to fetch last finalized block header (%d): %w", blockID.ToInt(), err)
	}

	// Do not finalize the local block if it is not the one that the protocol finalized.
	if lastFinalizedHeader.Hash() != coreState.LastFinalizedBlockHash {
		log.Error(
			"Verified block mismatch",
			"finalizedProposalID", coreState.LastFinalizedProposalId,
			"blockID", lastFinalizedHeader.Number,
			"chainBlockHash", lastFinalizedHeader.Hash(),
			"transitionBlockHash", common.Hash(coreState.LastFinalizedBlockHash),
		)
		return nil, nil
	}

	return &verifiedCheckpoint{
		BlockID:   lastFinalizedHeader.Number,
		BlockHash: lastFinalizedHeader.Hash(),
	}, nil
}

// Shasta is responsible for inserting Shasta blocks to the L2 execution engine.
type Shasta struct {
	rpc                  *rpc.Client
	latestSeenProposalCh chan *encoding.LastSeenProposal
	anchorConstructor    *anchorTxConstructor.AnchorTxConstructor
	mutex                sync.Mutex
}

func NewBlocksInserter(
	rpc *rpc.Client,
	anchorConstructor *anchorTxConstructor.AnchorTxConstructor,
	latestSeenProposalCh chan *encoding.LastSeenProposal,
) *Shasta {
	return &Shasta{
		rpc:                  rpc,
		anchorConstructor:    anchorConstructor,
		latestSeenProposalCh: latestSeenProposalCh,
	}
}

func (i *Shasta) InsertBlocksWithManifest(
	ctx context.Context,
	meta *metadata.TaikoProposalMetadataShasta,
	sourcePayload *derivation.DerivationSourcePayload,
	endIter eventIterator.EndProposalEventIterFunc,
) (*big.Int, error) {
	i.mutex.Lock()
	defer i.mutex.Unlock()

	var (
		latestSeenProposal = &encoding.LastSeenProposal{TaikoProposalMetadataShasta: meta}
	)

	log.Debug(
		fmt.Sprintf("Inserting %s blocks to L2 execution engine", rpc.ForkLabel(i.rpc.L2.ChainID, meta.GetTimestamp())),
		"proposalID", meta.GetEventData().Id,
		"proposer", meta.GetEventData().Proposer,
		"invalidManifest", sourcePayload.Default,
	)

	batchSafeCheckpoint, err := tryLastFinalizedCheckpoint(
		ctx,
		meta.GetEventData().Id,
		func(opts *bind.CallOpts) (*shastaBindings.IInboxCoreState, error) {
			opts.BlockHash = meta.GetRawBlockHash()
			return i.rpc.GetCoreState(opts)
		},
		i.rpc.L2Engine.LastBlockIDByBatchID,
		i.rpc.L2.HeaderByNumber,
	)
	if err != nil {
		return nil, err
	}

	var (
		parent          = sourcePayload.ParentBlock.Header()
		lastPayloadData *engine.ExecutableData
	)

	for j := range sourcePayload.BlockPayloads {
		// If this is the first block in the proposal, we check if the whole proposal has been inserted by
		// trying to fetch the last block header from L2 EE. If it is known in canonical,
		// we can skip the rest of the blocks, and only update the L1Origin in L2 EE for each block.
		if j == 0 {
			log.Debug(
				"Checking if proposal is in canonical chain",
				"proposalID", meta.GetEventData().Id,
				"timestamp", meta.GetTimestamp(),
				"derivationSources", len(meta.GetEventData().Sources),
				"parentNumber", parent.Number,
				"parentHash", parent.Hash(),
			)

			lastBlockHeader, isKnown, err := isKnownCanonicalProposal(
				ctx,
				i.rpc,
				i.anchorConstructor,
				meta,
				sourcePayload,
				parent,
			)
			if err != nil {
				return nil, fmt.Errorf("failed to check if Shasta / Unzen proposal is known in canonical chain: %w", err)
			}
			if isKnown && lastBlockHeader != nil {
				log.Info(
					fmt.Sprintf(
						"🧬 Known %s proposal in canonical chain",
						rpc.ForkLabel(i.rpc.L2.ChainID, meta.GetTimestamp()),
					),
					"proposalID", meta.GetEventData().Id,
					"timestamp", meta.GetTimestamp(),
					"derivationSources", len(meta.GetEventData().Sources),
					"parentNumber", parent.Number,
					"parentHash", parent.Hash(),
				)

				go i.sendLatestSeenProposal(&encoding.LastSeenProposal{
					TaikoProposalMetadataShasta: meta,
					PreconfChainReorged:         false,
					LastBlockID:                 lastBlockHeader.Number.Uint64(),
				})

				if err := updateL1OriginForProposal(ctx, i.rpc, parent, meta, sourcePayload); err != nil {
					return nil, fmt.Errorf(
						"failed to update L1 origin for Shasta / Unzen proposal (%d): %w",
						meta.GetEventData().Id,
						err,
					)
				}

				return lastBlockHeader.Number, nil
			}
		}

		createExecutionPayloadsMetaData, anchorTx, err := assembleCreateExecutionPayloadMeta(
			ctx,
			i.rpc,
			i.anchorConstructor,
			meta,
			sourcePayload,
			parent,
			j,
		)
		if err != nil {
			return nil, fmt.Errorf("failed to assemble execution payload creation metadata: %w", err)
		}

		if lastPayloadData, err = createPayloadAndSetHead(
			ctx,
			i.rpc,
			createExecutionPayloadsMetaData,
			batchSafeCheckpoint,
			anchorTx,
		); err != nil {
			return nil, fmt.Errorf("failed to insert new head to L2 execution engine: %w", err)
		}

		if parent, err = i.rpc.WaitL2Header(ctx, new(big.Int).SetUint64(lastPayloadData.Number)); err != nil {
			return nil, fmt.Errorf("failed to wait for L2 header (%d): %w", lastPayloadData.Number, err)
		}

		log.Info(
			fmt.Sprintf(
				"🔗 New %s L2 block inserted",
				rpc.ForkLabel(i.rpc.L2.ChainID, lastPayloadData.Timestamp),
			),
			"blockID", lastPayloadData.Number,
			"hash", lastPayloadData.BlockHash,
			"coinbase", lastPayloadData.FeeRecipient.Hex(),
			"transactions", len(lastPayloadData.Transactions),
			"transactionsInManifest", sourcePayload.BlockPayloads[j].Transactions.Len(),
			"timestamp", lastPayloadData.Timestamp,
			"baseFee", utils.WeiToGWei(lastPayloadData.BaseFeePerGas),
			"withdrawals", len(lastPayloadData.Withdrawals),
			"proposalID", meta.GetEventData().Id,
			"gasLimit", lastPayloadData.GasLimit,
			"gasUsed", lastPayloadData.GasUsed,
			"parentHash", lastPayloadData.ParentHash,
			"difficulty", lastPayloadData.HeaderDifficultyOrZero(),
			"indexInProposal", j,
		)

		latestSeenProposal.LastBlockID = lastPayloadData.Number

		metrics.DriverL2HeadHeightGauge.Set(float64(lastPayloadData.Number))
	}

	// Mark the last seen proposal as not preconfirmed and send it to the channel.
	latestSeenProposal.PreconfChainReorged = true
	go i.sendLatestSeenProposal(latestSeenProposal)

	return new(big.Int).SetUint64(latestSeenProposal.LastBlockID), nil
}

// InsertPreconfBlocksFromEnvelopes inserts preconfirmation blocks from the given envelopes, in order.
// When an insertion fails, it returns the headers of the blocks inserted before it with the error.
func (i *Shasta) InsertPreconfBlocksFromEnvelopes(
	ctx context.Context,
	envelopes []*preconf.Envelope,
	fromCache bool,
) ([]*types.Header, error) {
	i.mutex.Lock()
	defer i.mutex.Unlock()

	log.Debug(
		"Insert preconfirmation blocks from envelopes",
		"numBlocks", len(envelopes),
		"fromCache", fromCache,
	)

	headers := make([]*types.Header, len(envelopes))
	for j, envelope := range envelopes {
		header, err := i.insertPreconfBlockFromEnvelope(ctx, envelope)
		if err != nil {
			return headers[:j], fmt.Errorf(
				"failed to insert preconfirmation block %d: %w", envelope.Payload.BlockNumber, err,
			)
		}
		log.Info(
			"⏰ New preconfirmation L2 block inserted",
			"blockID", header.Number,
			"hash", header.Hash(),
			"fork", rpc.ForkLabel(i.rpc.L2.ChainID, header.Time),
			"coinbase", header.Coinbase.Hex(),
			"timestamp", header.Time,
			"baseFee", utils.WeiToGWei(header.BaseFee),
			"withdrawalsHash", header.WithdrawalsHash,
			"gasLimit", header.GasLimit,
			"gasUsed", header.GasUsed,
			"parentHash", header.ParentHash,
			"difficulty", header.Difficulty,
			"fromCache", fromCache,
		)
		headers[j] = header
	}

	return headers, nil
}

// WithoutInsertions runs f while neither an L1 nor a preconfirmation block can be inserted. f must not insert
// blocks itself.
func (i *Shasta) WithoutInsertions(f func() error) error {
	i.mutex.Lock()
	defer i.mutex.Unlock()
	return f()
}

func (i *Shasta) sendLatestSeenProposal(proposal *encoding.LastSeenProposal) {
	if i.latestSeenProposalCh != nil {
		log.Debug(
			"Sending latest seen proposal from blocksInserter",
			"proposalID", proposal.GetEventData().Id,
			"preconfChainReorged", proposal.PreconfChainReorged,
		)

		i.latestSeenProposalCh <- proposal
	}
}

func (i *Shasta) insertPreconfBlockFromEnvelope(
	ctx context.Context,
	envelope *preconf.Envelope,
) (*types.Header, error) {
	return InsertPreconfBlockFromEnvelope(ctx, i.rpc, envelope)
}
