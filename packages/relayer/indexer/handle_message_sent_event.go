package indexer

import (
	"context"
	"encoding/json"
	"math/big"

	"log/slog"

	"github.com/ethereum/go-ethereum/accounts/abi/bind"
	"github.com/ethereum/go-ethereum/common"
	"github.com/pkg/errors"
	"github.com/taikoxyz/taiko-mono/packages/relayer"
	"github.com/taikoxyz/taiko-mono/packages/relayer/bindings/bridge"
	"github.com/taikoxyz/taiko-mono/packages/relayer/pkg/queue"
)

// handleMessageSentEvent handles an individual MessageSent event
func (i *Indexer) handleMessageSentEvent(
	ctx context.Context,
	chainID *big.Int,
	event *bridge.BridgeMessageSent,
	waitForConfirmations bool,
) error {
	// if the destinatio chain doesn't match, we dont process it in this indexer.
	if new(big.Int).SetUint64(event.Message.DestChainId).Cmp(i.destChainId) != 0 {
		return nil
	}

	slog.Info("MessageSent event found for msgHash",
		"msgHash",
		common.Hash(event.MsgHash).Hex(),
		"txHash",
		event.Raw.TxHash.Hex(),
		"srcChainId", event.Message.SrcChainId,
		"destChainId", event.Message.DestChainId,
	)

	if event.Raw.Removed {
		slog.Info("event is removed")
		return nil
	}

	// we should never see an empty msgHash, but if we do, we dont process.
	if event.MsgHash == relayer.ZeroHash {
		slog.Warn("Zero msgHash found. This is unexpected. Returning early")
		return nil
	}

	if waitForConfirmations {
		// we need to wait for confirmations to confirm this event is not being reverted,
		// removed, or reorged now.
		confCtx, confCtxCancel := context.WithTimeout(ctx, i.cfg.ConfirmationTimeout)

		defer confCtxCancel()

		if err := relayer.WaitConfirmations(
			confCtx,
			i.srcEthClient,
			i.confirmations,
			event.Raw.TxHash,
		); err != nil {
			return err
		}
	}

	// get event status from msgHash on chain
	eventStatus, err := i.eventStatusFromMsgHash(ctx, event)
	if err != nil {
		// A crawl reads its blocks again on the next pass, so there a status that could not be
		// trusted fails the event, and nothing is stored or queued on it.
		if i.watchMode == CrawlPastBlocks || !errors.Is(err, relayer.ErrStaleBridgeRead) {
			return errors.Wrap(err, "svc.eventStatusFromMsgHash")
		}

		// Nothing else comes back to this event: the cursor moves past a batch whose retries are
		// used up, and a restart resumes from the last event that was stored. So a node behind
		// the bridge upgrade must not hold the event back. It is indexed as new, which a message
		// just sent nearly always is, and the processor reads the status itself before it claims.
		slog.Warn("destination status read is stale, indexing the message as new",
			"msgHash", common.Hash(event.MsgHash).Hex(),
			"err", err.Error(),
		)

		eventStatus = relayer.EventStatusNew
	}

	marshaled, err := json.Marshal(event)
	if err != nil {
		return errors.Wrap(err, "json.Marshal(event)")
	}

	id, err := i.saveEventToDB(
		ctx,
		marshaled,
		common.Hash(event.MsgHash).Hex(),
		chainID,
		eventStatus,
		event.Message.SrcOwner.Hex(),
		event.Message.Data,
		event.Message.Value,
		event.Raw.BlockNumber,
	)
	if err != nil {
		return errors.Wrap(err, "i.saveEventToDB")
	}

	// only add messages with new status to queue
	if eventStatus != relayer.EventStatusNew {
		return nil
	}

	// we shouldn't add messages to the queue that will be determined
	// unprocessable.
	if event.Message.GasLimit == 0 {
		slog.Warn("Zero gaslimit message found, will be unprocessable")
		return nil
	}

	if i.minFeeToIndex != 0 && event.Message.Fee < i.minFeeToIndex {
		slog.Warn("Fee is less than minFeeToIndex, not adding to queue",
			"fee", event.Message.Fee,
			"minFeeToIndex", i.minFeeToIndex,
		)

		return nil
	}

	msg := queue.QueueMessageSentBody{
		ID:    id,
		Event: event,
	}

	marshalledMsg, err := json.Marshal(msg)
	if err != nil {
		return errors.Wrap(err, "json.Marshal")
	}

	// we add it to the queue, so the processor can pick up and attempt to process
	// the message onchain.
	if err := i.queue.Publish(ctx, i.queueName(), marshalledMsg, nil, nil); err != nil {
		return errors.Wrap(err, "i.queue.Publish")
	}

	relayer.MessageSentEventsIndexed.Inc()

	return nil
}

// eventStatusFromMsgHash will get the on-chain current status of the event's
// message from the destination bridge.
func (i *Indexer) eventStatusFromMsgHash(
	ctx context.Context,
	event *bridge.BridgeMessageSent,
) (relayer.EventStatus, error) {
	ctx, cancel := context.WithTimeout(ctx, i.ethClientTimeout)

	defer cancel()

	return i.destMessageStatus.Read(&bind.CallOpts{Context: ctx}, i.destBridge, event)
}
