package eventiterator

import (
	"context"
	"errors"
	"fmt"
	"math/big"

	"github.com/ethereum/go-ethereum/accounts/abi/bind"
	"github.com/ethereum/go-ethereum/core/types"
	"github.com/ethereum/go-ethereum/log"

	"github.com/taikoxyz/taiko-mono/packages/taiko-client/bindings/metadata"
	chainIterator "github.com/taikoxyz/taiko-mono/packages/taiko-client/pkg/chain_iterator"
	"github.com/taikoxyz/taiko-mono/packages/taiko-client/pkg/rpc"
)

type EndProposalEventIterFunc func()

type OnProposalEvent func(
	context.Context,
	metadata.TaikoProposalMetaData,
	EndProposalEventIterFunc,
) error

type ProposalIteratorConfig struct {
	RpcClient          *rpc.Client
	StartHeight        *big.Int
	EndHeight          *big.Int
	OnProposalEvent    OnProposalEvent
	BlockConfirmations uint64
}

func NewProposalIterator(ctx context.Context, cfg *ProposalIteratorConfig) (*chainIterator.BlockBatchIterator, error) {
	if cfg.RpcClient == nil || cfg.RpcClient.L1 == nil {
		return nil, errors.New("invalid RPC client")
	}

	if cfg.OnProposalEvent == nil {
		return nil, errors.New("invalid callback")
	}

	return chainIterator.NewBlockBatchIterator(ctx, &chainIterator.BlockBatchIteratorConfig{
		Client:             cfg.RpcClient.L1,
		StartHeight:        cfg.StartHeight,
		EndHeight:          cfg.EndHeight,
		BlockConfirmations: cfg.BlockConfirmations,
		OnBlocks:           assembleProposalIteratorCallback(cfg.RpcClient, cfg.OnProposalEvent),
	})
}

func assembleProposalIteratorCallback(
	rpcClient *rpc.Client,
	callback OnProposalEvent,
) chainIterator.OnBlocksFunc {
	return func(
		ctx context.Context,
		start, end *types.Header,
		updateCurrentFunc chainIterator.UpdateCurrentFunc,
		endFunc chainIterator.EndIterFunc,
	) error {
		var (
			endHeight      = end.Number.Uint64()
			lastProposalID uint64
			isEnd          bool
		)

		iter, err := rpcClient.ShastaClients.Inbox.FilterProposed(
			&bind.FilterOpts{Start: start.Number.Uint64(), End: &endHeight, Context: ctx}, nil, nil,
		)
		if err != nil {
			return err
		}
		defer iter.Close()

		for iter.Next() {
			event := iter.Event

			header, err := rpcClient.L1.HeaderByHash(ctx, event.Raw.BlockHash)
			if err != nil {
				return fmt.Errorf("failed to fetch L1 block header: %w", err)
			}

			proposedEventPayload := metadata.NewTaikoProposalMetadataShasta(event, header.Time)
			proposalID := proposedEventPayload.Shasta().GetEventData().Id.Uint64()
			log.Debug("Processing Proposed event", "proposalID", proposalID, "l1BlockHeight", event.Raw.BlockNumber)

			if lastProposalID != 0 && proposalID != lastProposalID+1 {
				log.Warn(
					"Proposed event is not continuous, rescan the L1 chain",
					"fromL1Block", start.Number,
					"toL1Block", endHeight,
					"lastScannedProposalID", lastProposalID,
					"currentScannedProposalID", proposalID,
				)
				return fmt.Errorf(
					"proposed event is not continuous, lastScannedProposalID: %d, currentScannedProposalID: %d",
					lastProposalID, proposalID,
				)
			}

			if err := callback(ctx, proposedEventPayload, func() { isEnd = true }); err != nil {
				log.Warn("Error while processing Proposed events, keep retrying", "error", err)
				return err
			}

			if isEnd {
				log.Debug("ProposedIterator is ended", "start", start.Number, "end", endHeight)
				endFunc()
				return nil
			}

			current, err := rpcClient.L1.HeaderByHash(ctx, event.Raw.BlockHash)
			if err != nil {
				return err
			}

			log.Debug("Updating current block cursor for processing Proposed events", "block", current.Number)

			lastProposalID = proposalID

			updateCurrentFunc(current)
		}

		if iter.Error() != nil {
			return iter.Error()
		}

		return nil
	}
}
