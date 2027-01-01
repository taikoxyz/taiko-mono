package indexer

import (
	"context"
	"encoding/json"
	"fmt"
	"log/slog"
	"math/big"

	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/common/hexutil"
	"github.com/ethereum/go-ethereum/core/types"
	"github.com/pkg/errors"
	"github.com/taikoxyz/taiko-mono/packages/relayer"
)

// saveEventToDB is used to save any type of event to the database
func (i *Indexer) saveEventToDB(
	ctx context.Context,
	marshalledEvent []byte,
	msgHash string,
	chainID *big.Int,
	eventStatus relayer.EventStatus,
	msgOwner string,
	eventData []byte,
	eventValue *big.Int,
	raw *types.Log,
) (int, error) {
	eventType, canonicalToken, amount, err := relayer.DecodeMessageData(eventData, eventValue)
	if err != nil {
		slog.Error("error decoding message data", "error", err.Error())

		return 0, errors.Wrap(err, "relayer.DecodeMessageData")
	}

	if eventType == relayer.EventTypeSendETH {
		canonicalToken = nil
		amount = eventValue
	}

	existingEvent, err := i.findMessageEvent(ctx, msgHash, raw)
	if err != nil {
		return 0, errors.Wrap(err, "i.findMessageEvent")
	}

	var id int

	// if we dont have an existing event, we want to create a database entry
	// for the processor to be able to fetch it.
	if existingEvent == nil {
		opts := relayer.SaveEventOpts{
			Name:           i.eventName,
			Data:           string(marshalledEvent),
			ChainID:        chainID,
			DestChainID:    i.destChainId,
			Status:         eventStatus,
			EventType:      eventType,
			Amount:         amount.String(),
			MsgHash:        msgHash,
			MessageOwner:   msgOwner,
			Event:          i.eventName,
			EmittedBlockID: raw.BlockNumber,
		}

		if canonicalToken != nil {
			opts.CanonicalTokenAddress = canonicalToken.Address().Hex()
			opts.CanonicalTokenSymbol = canonicalToken.ContractSymbol()
			opts.CanonicalTokenName = canonicalToken.ContractName()
			opts.CanonicalTokenDecimals = canonicalToken.TokenDecimals()
		}

		e, err := i.eventRepo.Save(ctx, &opts)
		if err != nil {
			return 0, errors.Wrap(err, "svc.eventRepo.Save")
		}

		id = e.ID
	} else {
		// otherwise, we can use the existing event ID for the body.
		id = existingEvent.ID

		// The crawler and the indexer can both have stored the message.
		stored, err := i.eventRepo.FindAllByEventAndMsgHash(ctx, i.eventName, msgHash)
		if err != nil {
			return 0, errors.Wrap(err, "i.eventRepo.FindAllByEventAndMsgHash")
		}

		for _, event := range stored {
			if err := i.replaceTransaction(ctx, event, marshalledEvent, raw); err != nil {
				return 0, errors.Wrap(err, "i.replaceTransaction")
			}
		}

		// if indexing message sent event, we want to check if we need to
		// update status.
		if i.eventName == relayer.EventNameMessageSent {
			if i.watchMode == CrawlPastBlocks && eventStatus == existingEvent.Status {
				// If the status from contract matches the existing event status,
				// we can return early as this message has been processed as expected.
				return id, nil
			}

			// If the status from contract is done, update the database
			if i.watchMode == CrawlPastBlocks && eventStatus == relayer.EventStatusDone {
				if err := i.eventRepo.UpdateStatus(ctx, id, relayer.EventStatusDone); err != nil {
					return 0, errors.Wrap(err, fmt.Sprintf("i.eventRepo.UpdateStatus, id: %v", id))
				}

				return id, nil
			}
		}
	}

	return id, nil
}

// replaceTransaction stores the transaction of a log that has the message of a stored event. After a
// reorg, another transaction can hold the message, and the bridge UI needs its hash to claim.
func (i *Indexer) replaceTransaction(
	ctx context.Context,
	event *relayer.Event,
	marshalledEvent []byte,
	raw *types.Log,
) error {
	var stored struct {
		Raw struct {
			TxHash string `json:"transactionHash"`
		}
	}

	if err := json.Unmarshal(event.Data, &stored); err != nil {
		return errors.Wrap(err, "json.Unmarshal(event.Data)")
	}

	if stored.Raw.TxHash == raw.TxHash.Hex() {
		return nil
	}

	ctx, cancel := context.WithTimeout(ctx, i.ethClientTimeout)
	defer cancel()

	// The chain may have replaced the log since the handler waited for its confirmations.
	receipt, err := i.srcEthClient.TransactionReceipt(ctx, raw.TxHash)
	if err != nil {
		return errors.Wrap(err, "i.srcEthClient.TransactionReceipt")
	}

	if receipt.BlockHash != raw.BlockHash {
		return nil
	}

	return i.eventRepo.ReplaceTransaction(ctx, event.ID, stored.Raw.TxHash, raw.BlockNumber, string(marshalledEvent))
}

func (i *Indexer) findMessageEvent(ctx context.Context, msgHash string, raw *types.Log) (*relayer.Event, error) {
	if i.eventName != relayer.EventNameMessageProcessed {
		return i.eventRepo.FirstByEventAndMsgHash(ctx, i.eventName, msgHash)
	}

	// Fetch the legacy placeholder alongside the real hash in one indexed lookup.
	rows, err := i.eventRepo.FindAllByEventAndMsgHash(ctx, i.eventName, msgHash, "0x")
	if err != nil {
		return nil, err
	}

	var legacy *relayer.Event

	for _, row := range rows {
		if row.MsgHash != "0x" {
			return row, nil
		}

		if row.ChainID != i.srcChainId.Int64() || row.DestChainID != i.destChainId.Int64() ||
			row.EmittedBlockID != raw.BlockNumber {
			continue
		}

		var saved struct {
			MsgHash [32]byte
			Raw     struct {
				BlockHash common.Hash
				TxHash    common.Hash   `json:"transactionHash"`
				Index     *hexutil.Uint `json:"logIndex"`
			}
		}

		if json.Unmarshal(row.Data, &saved) == nil && common.Hash(saved.MsgHash).Hex() == msgHash &&
			saved.Raw.BlockHash == raw.BlockHash && saved.Raw.TxHash == raw.TxHash &&
			saved.Raw.Index != nil && uint(*saved.Raw.Index) == raw.Index {
			legacy = row
		}
	}

	if legacy == nil {
		return nil, nil
	}

	if err := i.eventRepo.UpdateLegacyProcessedHash(ctx, legacy.ID, msgHash); err != nil {
		return nil, err
	}

	legacy.MsgHash = msgHash

	return legacy, nil
}
