package mock

import (
	"context"
	"encoding/json"
	"errors"
	"math/rand"
	"net/http"
	"slices"
	"time"

	"github.com/ethereum/go-ethereum/common"
	"github.com/morkid/paginate"
	"github.com/taikoxyz/taiko-mono/packages/relayer"
	"gorm.io/datatypes"
)

type EventRepository struct {
	events                                          []*relayer.Event
	CheckpointSyncedEventByBlockNumberOrGreaterFunc func(
		ctx context.Context,
		chainId uint64,
		syncedChainId uint64,
		blockNumber uint64,
	) (*relayer.Event, error)
}

func NewEventRepository() *EventRepository {
	return &EventRepository{
		events: make([]*relayer.Event, 0),
	}
}

func (r *EventRepository) Close() error {
	return nil
}

// SavedCount returns the number of events persisted via Save. For tests.
func (r *EventRepository) SavedCount() int {
	return len(r.events)
}

// SavedEvents returns the events persisted via Save, in order. For tests that need to assert what
// was written rather than only how much: a row count cannot tell a correct block number from a
// zero, and the fields it would miss are the ones every claim is gated on.
func (r *EventRepository) SavedEvents() []*relayer.Event {
	return slices.Clone(r.events)
}

func (r *EventRepository) Save(ctx context.Context, opts *relayer.SaveEventOpts) (*relayer.Event, error) {
	event := &relayer.Event{
		ID:           rand.Int(), // nolint: gosec
		Data:         datatypes.JSON(opts.Data),
		Status:       opts.Status,
		ChainID:      opts.ChainID.Int64(),
		DestChainID:  opts.DestChainID.Int64(),
		Name:         opts.Name,
		Event:        opts.Event,
		MessageOwner: opts.MessageOwner,
		MsgHash:      opts.MsgHash,
		EventType:    opts.EventType,

		SyncedChainID:   opts.SyncedChainID,
		BlockID:         opts.BlockID,
		EmittedBlockID:  opts.EmittedBlockID,
		SyncedInBlockID: opts.SyncedInBlockID,
		SyncData:        opts.SyncData,
		Kind:            opts.Kind,

		CanonicalTokenAddress:  opts.CanonicalTokenAddress,
		CanonicalTokenSymbol:   opts.CanonicalTokenSymbol,
		CanonicalTokenName:     opts.CanonicalTokenName,
		CanonicalTokenDecimals: opts.CanonicalTokenDecimals,
		Amount:                 opts.Amount,
	}

	r.events = append(r.events, event)

	return event, nil
}

func (r *EventRepository) UpdateStatus(ctx context.Context, id int, status relayer.EventStatus) error {
	var event *relayer.Event

	var index int

	for i, e := range r.events {
		if e.ID == id {
			event = e
			index = i

			break
		}
	}

	if event == nil {
		return nil
	}

	event.Status = status

	r.events[index] = event

	return nil
}

func (r *EventRepository) UpdateFeesAndProfitability(
	ctx context.Context,
	id int, opts *relayer.UpdateFeesAndProfitabilityOpts,
) error {
	var event *relayer.Event

	var index int

	// Find the event by ID
	for i, e := range r.events {
		if e.ID == id {
			event = e
			index = i

			break
		}
	}

	if event == nil {
		return nil // Or return an appropriate error if the event is not found
	}

	// Update the event fields
	event.Fee = &opts.Fee
	event.DestChainBaseFee = &opts.DestChainBaseFee
	event.GasTipCap = &opts.GasTipCap
	event.GasLimit = &opts.GasLimit
	event.IsProfitable = &opts.IsProfitable
	event.EstimatedOnchainFee = &opts.EstimatedOnchainFee
	currentTime := time.Now().UTC()
	event.IsProfitableEvaluatedAt = &currentTime

	// Save the updated event back to the slice
	r.events[index] = event

	return nil
}

func (r *EventRepository) FindAllByAddress(
	ctx context.Context,
	req *http.Request,
	opts relayer.FindAllByAddressOpts,
) (*paginate.Page, error) {
	type d struct {
		Owner string `json:"Owner"`
	}

	appendToSlice := func(slice *[]relayer.Event, elements ...relayer.Event) {
		*slice = append(*slice, elements...)
	}

	events := &[]relayer.Event{}

	for _, e := range r.events {
		m, err := e.Data.MarshalJSON()
		if err != nil {
			return nil, err
		}

		data := &d{}
		if err := json.Unmarshal(m, data); err != nil {
			return nil, err
		}

		if data.Owner == opts.Address.Hex() {
			appendToSlice(events, *e)
		}
	}

	return &paginate.Page{
		Items: events,
	}, nil
}

func (r *EventRepository) FirstByMsgHash(
	ctx context.Context,
	msgHash string,
) (*relayer.Event, error) {
	for _, e := range r.events {
		if e.MsgHash == msgHash {
			return e, nil
		}
	}

	return nil, nil
}

func (r *EventRepository) FirstByEventAndMsgHash(
	ctx context.Context,
	event string,
	msgHash string,
) (*relayer.Event, error) {
	for _, e := range r.events {
		if e.MsgHash == msgHash && e.Event == event {
			return e, nil
		}
	}

	return nil, nil
}

func (r *EventRepository) FindAllByEventAndMsgHash(
	ctx context.Context,
	event string,
	msgHashes ...string,
) ([]*relayer.Event, error) {
	events := []*relayer.Event{}

	for _, e := range r.events {
		if e.Event == event && slices.Contains(msgHashes, e.MsgHash) {
			events = append(events, e)
		}
	}

	return events, nil
}

func (r *EventRepository) UpdateLegacyProcessedHash(ctx context.Context, id int, msgHash string) error {
	for _, e := range r.events {
		if e.ID == id && e.Event == relayer.EventNameMessageProcessed && e.MsgHash == "0x" {
			e.MsgHash = msgHash
		}
	}

	return nil
}

func (r *EventRepository) Delete(
	ctx context.Context,
	id int,
) error {
	for i, e := range r.events {
		if e.ID == id {
			r.events = slices.Delete(r.events, i, i+1)
		}
	}

	return nil
}

func (r *EventRepository) CheckpointSyncedEventByBlockNumberOrGreater(
	ctx context.Context,
	chainId uint64,
	syncedChainId uint64,
	blockNumber uint64,
) (*relayer.Event, error) {
	if r.CheckpointSyncedEventByBlockNumberOrGreaterFunc != nil {
		return r.CheckpointSyncedEventByBlockNumberOrGreaterFunc(ctx, chainId, syncedChainId, blockNumber)
	}

	return &relayer.Event{
		ID:      rand.Int(), // nolint: gosec
		ChainID: MockChainID.Int64(),
	}, nil
}

func (r *EventRepository) DeleteOrphanedEvents(
	ctx context.Context,
	event string,
	srcChainID, destChainID, emittedBlockID uint64,
	canonicalHash common.Hash,
) error {
	return nil
}

// FindLatestBlockID get latest block id
func (r *EventRepository) FindLatestBlockID(
	ctx context.Context,
	event string,
	srcChainID uint64,
	destChainID uint64,
) (uint64, error) {
	if srcChainID == MockChainID.Uint64() {
		return LatestBlockNumber.Uint64(), nil
	}

	return 0, errors.New("invalid")
}

func (r *EventRepository) FindLatestBlockIDUpTo(
	ctx context.Context,
	event string,
	srcChainID, destChainID, maxBlockID uint64,
) (uint64, error) {
	latest, err := r.FindLatestBlockID(ctx, event, srcChainID, destChainID)

	return min(latest, maxBlockID), err
}

func (r *EventRepository) HasEventInBlock(
	ctx context.Context,
	event string,
	srcChainID, destChainID, emittedBlockID uint64,
	blockHash common.Hash,
) (bool, error) {
	return true, nil
}

func (r *EventRepository) LowerEmittedBlock(
	ctx context.Context,
	id int,
	emittedBlockID uint64,
	data string,
) (bool, error) {
	for _, e := range r.events {
		if e.ID == id {
			if emittedBlockID < e.EmittedBlockID {
				e.EmittedBlockID = emittedBlockID
				e.Data = datatypes.JSON(data)
			}

			return true, nil
		}
	}

	return false, nil
}
