package processor

import (
	"context"
	"encoding/hex"
	"encoding/json"
	"log/slog"
	"math"
	"math/big"
	"strings"
	"time"

	"github.com/ethereum-optimism/optimism/op-service/txmgr"
	"github.com/ethereum/go-ethereum"
	"github.com/ethereum/go-ethereum/accounts/abi"
	"github.com/ethereum/go-ethereum/accounts/abi/bind"
	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/consensus/misc/eip1559"
	"github.com/ethereum/go-ethereum/core/types"
	"github.com/ethereum/go-ethereum/params"
	"github.com/pkg/errors"
	"github.com/taikoxyz/taiko-mono/packages/relayer"
	"github.com/taikoxyz/taiko-mono/packages/relayer/bindings/bridge"
	"github.com/taikoxyz/taiko-mono/packages/relayer/pkg/encoding"
	"github.com/taikoxyz/taiko-mono/packages/relayer/pkg/proof"
	"github.com/taikoxyz/taiko-mono/packages/relayer/pkg/queue"
)

var (
	errUnprocessable                = errors.New("message is unprocessable")
	errAlreadyProcessing            = errors.New("already processing txHash")
	errEstimateExceedsBlockGasLimit = errors.New("processMessage estimate exceeds latest block gas limit")
)

const gasRefundPerCacheOperation uint64 = 20_000

// eventStatusFromMsgHash will check the event's msgHash/signal, and
// get its on-chain current status.
func (p *Processor) eventStatusFromMsgHash(
	ctx context.Context,
	signal [32]byte,
) (relayer.EventStatus, error) {
	var eventStatus relayer.EventStatus

	ctx, cancel := context.WithTimeout(ctx, p.ethClientTimeout)

	defer cancel()

	messageStatus, err := p.destBridge.MessageStatus(&bind.CallOpts{
		Context: ctx,
	}, signal)
	if err != nil {
		return 0, errors.Wrap(err, "svc.destBridge.MessageStatus")
	}

	eventStatus = relayer.EventStatus(messageStatus)

	return eventStatus, nil
}

// processMessage prepares and calls `processMessage` on the bridge, given a
// message from the queue (from the indexer). It will
// generate a source-chain proof.
// it returns a boolean of whether we should requeue the message or not.
func (p *Processor) processMessage(
	ctx context.Context,
	msg queue.Message,
) (bool, uint64, error) {
	msgBody := &queue.QueueMessageSentBody{}
	if err := json.Unmarshal(msg.Body, msgBody); err != nil {
		return false, 0, errors.Wrap(err, "json.Unmarshal")
	}

	if msgBody.Event == nil {
		slog.Warn("empty msgBody", "id", msgBody.ID)

		return false, 0, errors.New("empty message body")
	}

	slog.Info("message received", "srcTxHash", msgBody.Event.Raw.TxHash.Hex())

	// check if we already processing this hash
	checkHash := func(hash common.Hash) error {
		p.processingTxHashMu.Lock()
		defer p.processingTxHashMu.Unlock()

		if _, ok := p.processingTxHashes[hash]; ok {
			slog.Warn("already processing txHash", "txhash", hash.Hex())
			return errAlreadyProcessing
		}

		p.processingTxHashes[hash] = true

		return nil
	}

	// if we are, we don't need to continue
	if err := checkHash(msgBody.Event.Raw.TxHash); err != nil {
		return false, 0, err
	}

	// otherwise, make sure when we exit, we remove this hash from being checked
	defer func(hash common.Hash) {
		p.processingTxHashMu.Lock()
		defer p.processingTxHashMu.Unlock()
		delete(p.processingTxHashes, hash)
	}(msgBody.Event.Raw.TxHash)

	if msgBody.TimesRetried >= p.maxMessageRetries {
		slog.Warn("max retries reached", "timesRetried", msgBody.TimesRetried)

		return false, msgBody.TimesRetried, nil
	}

	// we never want to process messages below a certain fee, if set.
	// return a nil error, and we will successfully acknowledge this.
	if p.minFeeToProcess != 0 && msgBody.Event.Message.Fee < p.minFeeToProcess {
		slog.Warn("minFeeToProcess not met",
			"minFeeToProcess", p.minFeeToProcess,
			"fee", msgBody.Event.Message.Fee,
			"srcTxHash", msgBody.Event.Raw.TxHash.Hex(),
		)

		return false, msgBody.TimesRetried, nil
	}

	// check message process eligibility before waiting for confirmations to process
	eventStatus, err := p.eventStatusFromMsgHash(ctx, msgBody.Event.MsgHash)
	if err != nil {
		return false, msgBody.TimesRetried, errors.Wrap(err, "p.eventStatusFromMsgHash")
	}

	if !canProcessMessage(
		ctx,
		eventStatus,
		msgBody.Event.Message.SrcOwner,
		p.relayerAddr,
		uint64(msgBody.Event.Message.GasLimit),
	) {
		return false, msgBody.TimesRetried, nil
	}

	if err := p.waitForConfirmations(ctx, msgBody.Event.Raw.TxHash); err != nil {
		return false, msgBody.TimesRetried, err
	}

	// check paused status
	paused, err := p.destBridge.Paused(&bind.CallOpts{
		Context: ctx,
	})
	if err != nil {
		return false, msgBody.TimesRetried, err
	}

	// if paused, let's requeue
	if paused {
		return true, msgBody.TimesRetried, nil
	}

	// destQuotaManager is optional, it will not be set for L1-L2 bridging
	// but will be set for L2-L1 bridging.
	if p.destQuotaManager != nil {
		eventType, canonicalToken, amount, err := relayer.DecodeMessageData(
			msgBody.Event.Message.Data,
			msgBody.Event.Message.Value,
		)
		if err != nil {
			return false, msgBody.TimesRetried, err
		}

		// don't check quota for NFTs
		if eventType == relayer.EventTypeSendERC20 || eventType == relayer.EventTypeSendETH {
			// default to ETH (zero address) and msg value, overwrite if ERC20
			var tokenAddress = relayer.ZeroAddress

			var value = msgBody.Event.Message.Value

			if eventType == relayer.EventTypeSendERC20 {
				tokenAddress = canonicalToken.Address()
				value = amount
			}

			hasQuota, waitUntil, err := p.hasQuotaAvailable(ctx, tokenAddress, value)
			if err != nil {
				return false, msgBody.TimesRetried, err
			}

			if !hasQuota {
				// wait until quota available
				slog.Info("quota not available for token", "waitUntil", waitUntil)

				select {
				case <-ctx.Done():
					return false, msgBody.TimesRetried, ctx.Err()
				case <-time.After(time.Duration(int64(waitUntil)) * time.Second):
				}
			}
		}
	}

	encodedSignalProof, etnaProof, err := p.generateEncodedSignalProof(ctx, msgBody.Event)
	if err != nil {
		return false, msgBody.TimesRetried, err
	}

	_, err = p.sendProcessMessageCall(ctx, msgBody.ID, msgBody.Event, encodedSignalProof)
	if err != nil {
		return false, msgBody.TimesRetried, p.claimError(ctx, etnaProof, err)
	}

	messageStatus, err := p.destBridge.MessageStatus(&bind.CallOpts{
		Context: ctx,
	}, msgBody.Event.MsgHash)
	if err != nil {
		return false, msgBody.TimesRetried, errors.Wrap(err, "p.destBridge.GetMessageStatus")
	}

	// internal will only be set if it's an actual queue message, not a targeted
	// transaction hash set via config flag.
	if msg.Internal != nil {
		// update message status
		if err := p.eventRepo.UpdateStatus(ctx, msgBody.ID, relayer.EventStatus(messageStatus)); err != nil {
			return false, msgBody.TimesRetried, err
		}
	}

	slog.Info(
		"message status updated",
		"status", relayer.EventStatus(messageStatus).String(),
		"occurredTxHash", msgBody.Event.Raw.TxHash.Hex(),
	)

	if messageStatus == uint8(relayer.EventStatusRetriable) {
		relayer.RetriableEvents.Inc()
	} else if messageStatus == uint8(relayer.EventStatusDone) {
		relayer.DoneEvents.Inc()
	}

	return false, msgBody.TimesRetried, nil
}

// generateEncodedSignalProof takes a MessageSent event and calls a
// proof generation service to generate the source-chain proof. etnaProof reports whether the
// proof is an Etna proof rather than a legacy checkpoint proof.
func (p *Processor) generateEncodedSignalProof(ctx context.Context,
	event *bridge.BridgeMessageSent) (encodedSignalProof []byte, etnaProof bool, err error) {
	target, err := p.waitProofTarget(ctx, p.srcEthClient, p.destChainId.Uint64(), event.Raw.BlockNumber)
	if err != nil {
		return nil, false, err
	}

	key, err := p.srcSignalService.GetSignalSlot(&bind.CallOpts{
		Context: ctx,
	},
		event.Message.SrcChainId,
		event.Raw.Address,
		event.MsgHash,
	)

	if err != nil {
		return nil, false, err
	}

	params := proof.SignalProofParams{
		ChainID:              p.destChainId,
		SignalServiceAddress: p.srcSignalServiceAddress,
		Blocker:              p.srcEthClient,
		Caller:               p.srcCaller,
		Key:                  key,
	}

	if target.etna != nil {
		params.BlockNumber = target.etna.l1Block
		params.BlockID = target.etna.l2Timestamp
		params.StateRoot = target.etna.stateRoot
	} else {
		latestBlockID, err := p.eventRepo.LatestCheckpointSyncedEvent(ctx, p.destChainId.Uint64(), p.srcChainId.Uint64())
		if err != nil {
			return nil, false, err
		}

		if latestBlockID == 0 {
			latestBlockID = event.Raw.BlockNumber
			slog.Warn("no synced header found; using message block number",
				"fallbackBlockNum", latestBlockID,
				"srcChainId", p.srcChainId.Uint64(),
				"destChainId", p.destChainId.Uint64(),
			)
		}

		params.BlockNumber = latestBlockID
	}

	encodedSignalProof, err = p.prover.EncodedSignalProof(ctx, params)

	if err != nil {
		slog.Error("error encoding signal proof",
			"srcChainID", event.Message.SrcChainId,
			"destChainID", event.Message.DestChainId,
			"txHash", event.Raw.TxHash.Hex(),
			"msgHash", common.Hash(event.MsgHash).Hex(),
			"from", event.Message.From.Hex(),
			"srcOwner", event.Message.SrcOwner.Hex(),
			"destOwner", event.Message.DestOwner.Hex(),
			"error", err,
			"blockNumber", params.BlockNumber,
			"blockID", params.BlockID,
		)

		return nil, false, err
	}

	return encodedSignalProof, target.etna != nil, nil
}

// sendProcessMessageCall calls `bridge.processMessage` with latest nonce
// after estimating gas, and checking profitability.
func (p *Processor) sendProcessMessageCall(
	ctx context.Context,
	id int,
	event *bridge.BridgeMessageSent,
	proof []byte,
) (*types.Receipt, error) {
	defer p.logRelayerBalance(ctx)

	received, err := p.destBridge.IsMessageReceived(&bind.CallOpts{Context: ctx}, event.Message, proof)
	if err != nil {
		return nil, err
	}

	// message will fail when we try to process it
	if !received {
		slog.Warn("Message not received on dest chain",
			"msgHash", common.Hash(event.MsgHash).Hex(),
			"srcChainId", event.Message.SrcChainId,
		)

		relayer.MessagesNotReceivedOnDestChain.Inc()

		return nil, errors.New("message not received")
	}

	baseFee, blockGasLimit, err := p.getBaseFeeAndBlockGasLimit(ctx)
	if err != nil {
		return nil, err
	}

	gasTipCap, err := p.destEthClient.SuggestGasTipCap(ctx)
	if err != nil {
		return nil, err
	}

	// The tx manager floors the tip at its configured MinTipCap before sending,
	// so use that same effective tip in the profitability estimate below.
	// Otherwise the estimate under-counts the tip whenever the suggested tip is
	// below MinTipCap, producing false "unprofitable after transacting" events.
	gasTipCap = relayer.EffectiveGasTipCap(gasTipCap, p.minTipCap)

	data, err := encoding.BridgeABI.Pack("processMessage", event.Message, proof)
	if err != nil {
		return nil, err
	}

	// if destination address is a contract, add padding. check message.to
	// to see if it is a contract address.
	code, err := p.destEthClient.CodeAt(ctx, event.Message.To, nil)
	if err != nil {
		return nil, err
	}

	paddedGasLimit := min(blockGasLimit, relayer.PaddedMessageGasLimit(uint64(event.Message.GasLimit), len(code) != 0))
	gasLimit := paddedGasLimit

	var estimatedMaxCost uint64

	if bool(p.profitableOnly) {
		profitable, err := p.isProfitable(
			ctx,
			id,
			event.Message.Fee,
			paddedGasLimit,
			baseFee.Uint64(),
			gasTipCap.Uint64(),
		)
		if err != nil || !profitable {
			if err == errImpossible {
				return nil, errImpossible
			}

			return nil, relayer.ErrUnprofitable
		}
	}

	// we should check event status one more time, after we have waited for
	// confirmations, and after we have generated proof. it's possible another relayer
	// or the user themself has claimed this in the time it took
	// for us to do this work. Check before estimating: the estimate of a claimed
	// message reverts, and that error would dead-letter it instead of acking it.
	eventStatus, err := p.eventStatusFromMsgHash(ctx, event.MsgHash)
	if err != nil {
		return nil, errors.Wrap(err, "p.eventStatusFromMsgHash")
	}

	if !canProcessMessage(
		ctx,
		eventStatus,
		event.Message.SrcOwner,
		p.relayerAddr,
		uint64(event.Message.GasLimit),
	) {
		slog.Error("can not process message after waiting for confirmations", "err", errUnprocessable)
		return nil, errUnprocessable
	}

	// Estimate the complete destination transaction since a fork can reprice the proof,
	// state writes, or payouts independently of the message gas limit.
	auth, err := bind.NewKeyedTransactorWithChainID(p.ecdsaKey, p.destChainId)
	if err != nil {
		return nil, err
	}

	gasUsed, err := p.destEthClient.EstimateGas(ctx, ethereum.CallMsg{
		From: auth.From,
		To:   &p.cfg.DestBridgeAddress,
		Data: data,
	})
	if err != nil {
		return nil, err
	}

	// The RPC may have estimated against a newer block with a different gas limit.
	if gasUsed > blockGasLimit {
		return nil, errors.Wrapf(
			errEstimateExceedsBlockGasLimit, "estimated %d, latest block limit %d", gasUsed, blockGasLimit,
		)
	}

	// Keep the limit that passed the profitability check if it already covers the estimate.
	if !bool(p.profitableOnly) || gasUsed > paddedGasLimit {
		gasLimit = min(blockGasLimit, relayer.ProcessMessageGasLimit(paddedGasLimit, gasUsed))
	}

	slog.Info("estimatedGasUsed",
		"gasUsed", gasUsed,
		"messageGasLimit", event.Message.GasLimit,
		"paddedGasLimit", paddedGasLimit,
		"gasLimit", gasLimit,
		"srcTxHash", event.Raw.TxHash.Hex(),
	)

	if bool(p.profitableOnly) {
		// The check above used the padded limit. Re-check against the raised limit.
		if gasLimit > paddedGasLimit {
			profitable, err := p.isProfitable(
				ctx,
				id,
				event.Message.Fee,
				gasLimit,
				baseFee.Uint64(),
				gasTipCap.Uint64(),
			)
			if err != nil || !profitable {
				return nil, relayer.ErrUnprofitable
			}
		}

		estimatedMaxCost = gasUsed * ((baseFee.Uint64() * 2) + gasTipCap.Uint64())
	}

	candidate := txmgr.TxCandidate{
		TxData:   data,
		Blobs:    nil,
		To:       &p.cfg.DestBridgeAddress,
		GasLimit: gasLimit,
	}

	receipt, err := p.txmgr.Send(ctx, candidate)
	if err != nil {
		slog.Warn("Failed to send ProcessMessage transaction", "error", err.Error())

		return nil, err
	}

	slog.Info("Mined tx",
		"txHash", hex.EncodeToString(receipt.TxHash.Bytes()),
		"srcTxHash", event.Raw.TxHash.Hex(),
	)

	if receipt.Status != types.ReceiptStatusSuccessful {
		relayer.MessageSentEventsProcessedReverted.Inc()
		slog.Warn("Transaction reverted", "txHash", hex.EncodeToString(receipt.TxHash.Bytes()),
			"srcTxHash", event.Raw.TxHash.Hex(),
			"status", receipt.Status)

		return nil, errTxReverted
	}

	relayer.MessageSentEventsProcessed.Inc()

	if p.profitableOnly {
		if receipt.EffectiveGasPrice == nil {
			relayer.AfterTransactingProfitabilityEvaluationErrors.Inc()
			slog.Warn("missing effective gas price; skipping after-transacting profitability",
				"txHash", hex.EncodeToString(receipt.TxHash.Bytes()),
				"srcTxHash", event.Raw.TxHash.Hex(),
			)
		} else {
			cost := new(big.Int).Mul(new(big.Int).SetUint64(receipt.GasUsed), receipt.EffectiveGasPrice)

			relayerFee, err := p.relayerFeeFromReceipt(ctx, receipt, event)
			if err != nil {
				relayer.AfterTransactingProfitabilityEvaluationErrors.Inc()
				slog.Warn("failed to determine relayer fee; skipping after-transacting profitability",
					"txHash", hex.EncodeToString(receipt.TxHash.Bytes()),
					"srcTxHash", event.Raw.TxHash.Hex(),
					"actualCost", cost,
					"estimatedMaxCost", estimatedMaxCost,
					"processingFee", event.Message.Fee,
					"error", err,
				)
			} else {
				slog.Info("tx cost", "txHash", hex.EncodeToString(receipt.TxHash.Bytes()),
					"srcTxHash", event.Raw.TxHash.Hex(),
					"actualCost", cost,
					"estimatedMaxCost", estimatedMaxCost,
					"processingFee", event.Message.Fee,
					"relayerFee", relayerFee,
				)

				if cost.Cmp(relayerFee) > 0 {
					relayer.UnprofitableMessageAfterTransacting.Inc()
				} else {
					relayer.ProfitableMessageAfterTransacting.Inc()
				}
			}
		}
	}

	if err := p.saveMessageStatusChangedEvent(ctx, receipt, event); err != nil {
		return nil, err
	}

	return receipt, nil
}

func (p *Processor) relayerFeeFromReceipt(
	ctx context.Context,
	receipt *types.Receipt,
	event *bridge.BridgeMessageSent,
) (*big.Int, error) {
	messageProcessed, ok := encoding.BridgeABI.Events[relayer.EventNameMessageProcessed]
	if !ok {
		return nil, errors.New("MessageProcessed ABI event not found")
	}

	var stats *bridge.BridgeProcessingStats

	for _, receiptLog := range receipt.Logs {
		if receiptLog == nil || receiptLog.Address != p.cfg.DestBridgeAddress || len(receiptLog.Topics) < 2 ||
			receiptLog.Topics[0] != messageProcessed.ID || receiptLog.Topics[1] != common.Hash(event.MsgHash) {
			continue
		}

		decoded := struct {
			Message bridge.IBridgeMessage
			Stats   bridge.BridgeProcessingStats
		}{}
		if err := encoding.BridgeABI.UnpackIntoInterface(
			&decoded,
			relayer.EventNameMessageProcessed,
			receiptLog.Data,
		); err != nil {
			return nil, errors.Wrap(err, "unpack MessageProcessed event")
		}

		stats = &decoded.Stats

		break
	}

	if stats == nil {
		return nil, errors.New("MessageProcessed event not found in receipt")
	}

	if event.Message.GasLimit == 0 {
		return nil, errors.New("message gas limit is zero")
	}

	if !stats.ProcessedByRelayer {
		return new(big.Int).SetUint64(event.Message.Fee), nil
	}

	ctx, cancel := context.WithTimeout(ctx, p.ethClientTimeout)
	defer cancel()

	minedHeader, err := p.destEthClient.HeaderByHash(ctx, receipt.BlockHash)
	if err != nil {
		return nil, errors.Wrap(err, "get mined block header")
	}

	if minedHeader == nil || minedHeader.BaseFee == nil {
		return nil, errors.New("mined block base fee is missing")
	}

	refund := new(big.Int).Mul(
		new(big.Int).SetUint64(uint64(stats.NumCacheOps)),
		new(big.Int).SetUint64(gasRefundPerCacheOperation),
	)
	gasUsedInFeeCalc := new(big.Int).SetUint64(uint64(stats.GasUsedInFeeCalc))
	gasCharged := new(big.Int)

	if gasUsedInFeeCalc.Cmp(refund) > 0 {
		gasCharged.Sub(gasUsedInFeeCalc, refund)
	}

	maxFee := new(big.Int).Mul(gasCharged, new(big.Int).SetUint64(event.Message.Fee))
	maxFee.Div(maxFee, new(big.Int).SetUint64(uint64(event.Message.GasLimit)))
	baseFee := new(big.Int).Mul(gasCharged, minedHeader.BaseFee)

	var paidFee *big.Int
	if baseFee.Cmp(maxFee) >= 0 {
		paidFee = maxFee
	} else {
		paidFee = new(big.Int).Rsh(new(big.Int).Add(maxFee, baseFee), 1)
	}

	feeCap := new(big.Int).SetUint64(event.Message.Fee)
	if paidFee.Cmp(feeCap) > 0 {
		return feeCap, nil
	}

	return paidFee, nil
}

// retrieve the balance of the relayer and set Prometheus
func (p *Processor) logRelayerBalance(ctx context.Context) {
	balance, err := p.destEthClient.BalanceAt(ctx, p.relayerAddr, nil)
	if err != nil {
		slog.Warn("Failed to retrieve relayer balance", "error", err)
		return
	}

	balanceFloat := new(big.Float).SetInt(balance)
	balanceEth := new(big.Float).Quo(
		balanceFloat,
		big.NewFloat(math.Pow10(18)),
	)

	slog.Info("Relayer balance",
		"relayerAddress", p.relayerAddr,
		"balance", balanceEth.Text('f', 18),
	)

	balanceEthFloat, _ := balanceEth.Float64()
	relayer.RelayerKeyBalanceGauge.Set(balanceEthFloat)
}

// saveMessageStatusChangedEvent writes the MessageStatusChanged event to the
// database after a message is processed
func (p *Processor) saveMessageStatusChangedEvent(
	ctx context.Context,
	receipt *types.Receipt,
	event *bridge.BridgeMessageSent,
) error {
	bridgeAbi, err := abi.JSON(strings.NewReader(bridge.BridgeABI))
	if err != nil {
		return err
	}

	m := make(map[string]interface{})

	var statusLog *types.Log

	for _, log := range receipt.Logs {
		// Calls made during processing can emit the same signature and message hash.
		// Require the destination bridge's address to identify its status transition.
		if log == nil || log.Address != p.cfg.DestBridgeAddress || len(log.Topics) < 2 ||
			log.Topics[0] != bridgeAbi.Events["MessageStatusChanged"].ID ||
			log.Topics[1] != common.Hash(event.MsgHash) {
			continue
		}

		err = bridgeAbi.UnpackIntoMap(m, "MessageStatusChanged", log.Data)
		if err != nil {
			return err
		}

		statusLog = log

		break
	}

	if statusLog != nil && m["status"] != nil {
		status := m["status"].(uint8)

		// The whole log, in the shape the indexer stores it and keyed the way the indexer
		// keys it - the chain the status was emitted on, the other chain, the block it was
		// emitted in - so the API can read the claim transaction's block and index off this
		// row as well, and the two writers' rows for a message form one series. This row
		// lands before the indexer sees the log, and it used to carry nothing but the
		// transaction hash: a reader taking the first row per message found this one, and no
		// message the relayer claimed itself could name its claimer.
		data, err := json.Marshal(&bridge.BridgeMessageStatusChanged{
			MsgHash: event.MsgHash,
			Status:  status,
			Raw:     *statusLog,
		})
		if err != nil {
			return errors.Wrap(err, "json.Marshal")
		}

		_, err = p.eventRepo.Save(ctx, &relayer.SaveEventOpts{
			Name:           relayer.EventNameMessageStatusChanged,
			Data:           string(data),
			EmittedBlockID: statusLog.BlockNumber,
			ChainID:        new(big.Int).SetUint64(event.Message.DestChainId),
			DestChainID:    new(big.Int).SetUint64(event.Message.SrcChainId),
			Status:         relayer.EventStatus(status),
			MsgHash:        common.Hash(event.MsgHash).Hex(),
			MessageOwner:   event.Message.SrcOwner.Hex(),
			Event:          relayer.EventNameMessageStatusChanged,
		})
		if err != nil {
			return errors.Wrap(err, "svc.eventRepo.Save")
		}
	}

	return nil
}

// getBaseFeeAndBlockGasLimit uses the same destination block for fee pricing and the gas cap.
func (p *Processor) getBaseFeeAndBlockGasLimit(ctx context.Context) (*big.Int, uint64, error) {
	destBlock, err := p.destEthClient.BlockByNumber(ctx, nil)
	if err != nil {
		return nil, 0, err
	}

	if p.taikoL2 != nil {
		if destBlock.BaseFee() != nil {
			return destBlock.BaseFee(), destBlock.GasLimit(), nil
		}

		return nil, 0, relayer.ErrMissingDestBaseFee
	}

	cfg := params.NetworkIDToChainConfigOrDefault(p.destChainId)

	return eip1559.CalcBaseFee(cfg, destBlock.Header()), destBlock.GasLimit(), nil
}
