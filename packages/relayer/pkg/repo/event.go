package repo

import (
	"context"
	"math"
	"net/http"
	"strconv"
	"strings"

	"github.com/ethereum/go-ethereum/common"
	"github.com/morkid/paginate"
	"github.com/pkg/errors"
	"gorm.io/datatypes"
	"gorm.io/gorm"

	"github.com/taikoxyz/taiko-mono/packages/relayer"
	"github.com/taikoxyz/taiko-mono/packages/relayer/pkg/db"
)

type EventRepository struct {
	db db.DB
}

func NewEventRepository(dbHandler db.DB) (*EventRepository, error) {
	if dbHandler == nil {
		return nil, db.ErrNoDB
	}

	return &EventRepository{
		db: dbHandler,
	}, nil
}

// Close closes the database connection.
func (r *EventRepository) Close() error {
	sqlDB, err := r.db.DB()
	if err != nil {
		return err
	}

	return sqlDB.Close()
}

func (r *EventRepository) Save(ctx context.Context, opts *relayer.SaveEventOpts) (*relayer.Event, error) {
	e := &relayer.Event{
		Data:                   datatypes.JSON(opts.Data),
		Status:                 opts.Status,
		ChainID:                opts.ChainID.Int64(),
		DestChainID:            opts.DestChainID.Int64(),
		Name:                   opts.Name,
		EventType:              opts.EventType,
		CanonicalTokenAddress:  opts.CanonicalTokenAddress,
		CanonicalTokenSymbol:   opts.CanonicalTokenSymbol,
		CanonicalTokenName:     opts.CanonicalTokenName,
		CanonicalTokenDecimals: opts.CanonicalTokenDecimals,
		Amount:                 opts.Amount,
		MsgHash:                opts.MsgHash,
		MessageOwner:           opts.MessageOwner,
		Event:                  opts.Event,
		SyncedChainID:          opts.SyncedChainID,
		SyncData:               opts.SyncData,
		Kind:                   opts.Kind,
		SyncedInBlockID:        opts.SyncedInBlockID,
		BlockID:                opts.BlockID,
		EmittedBlockID:         opts.EmittedBlockID,
	}

	if err := r.db.GormDB().WithContext(ctx).Create(e).Error; err != nil {
		return nil, errors.Wrap(err, "r.db.Create")
	}

	return e, nil
}

func (r *EventRepository) UpdateFeesAndProfitability(
	ctx context.Context,
	id int,
	opts *relayer.UpdateFeesAndProfitabilityOpts,
) error {
	tx := r.db.GormDB().WithContext(ctx)
	tx = tx.Model(&relayer.Event{})
	tx = tx.Where("id = ?", id)

	// check if existed.
	var count int64
	if err := tx.Count(&count).Error; err != nil {
		return errors.Wrap(err, "r.db.Count")
	}

	if count == 0 {
		return gorm.ErrRecordNotFound
	}

	err := tx.Updates(map[string]interface{}{
		"fee":                        opts.Fee,
		"dest_chain_base_fee":        opts.DestChainBaseFee,
		"gas_tip_cap":                opts.GasTipCap,
		"gas_limit":                  opts.GasLimit,
		"is_profitable":              opts.IsProfitable,
		"estimated_onchain_fee":      opts.EstimatedOnchainFee,
		"is_profitable_evaluated_at": opts.IsProfitableEvaluatedAt,
	}).Error

	if err != nil {
		return errors.Wrap(err, "tx.Updates")
	}

	return nil
}

func (r *EventRepository) UpdateStatus(ctx context.Context, id int, status relayer.EventStatus) error {
	tx := r.db.GormDB().WithContext(ctx)
	tx = tx.Model(&relayer.Event{})
	tx = tx.Where("id = ?", id)

	// check if existed.
	var count int64
	if err := tx.Count(&count).Error; err != nil {
		return errors.Wrap(err, "r.db.Count")
	}

	if count == 0 {
		return gorm.ErrRecordNotFound
	}

	if err := tx.Update("status", status).Error; err != nil {
		return errors.Wrap(err, "tx.Update")
	}

	return nil
}

func (r *EventRepository) FirstByMsgHash(
	ctx context.Context,
	msgHash string,
) (*relayer.Event, error) {
	e := &relayer.Event{}
	// find all message sent events
	if err := r.db.GormDB().WithContext(ctx).Where("msg_hash = ?", msgHash).
		First(&e).Error; err != nil {
		if err == gorm.ErrRecordNotFound {
			return nil, nil
		}

		return nil, errors.Wrap(err, "r.db.First")
	}

	return e, nil
}

func (r *EventRepository) FirstByEventAndMsgHash(
	ctx context.Context,
	event string,
	msgHash string,
) (*relayer.Event, error) {
	e := &relayer.Event{}
	// find all message sent events
	if err := r.db.GormDB().WithContext(ctx).Where("msg_hash = ?", msgHash).
		Where("event = ?", event).
		First(&e).Error; err != nil {
		if err == gorm.ErrRecordNotFound {
			return nil, nil
		}

		return nil, errors.Wrap(err, "r.db.First")
	}

	return e, nil
}

// FindAllByEventAndMsgHash returns matching rows in ID order, including multiple claims for one message.
func (r *EventRepository) FindAllByEventAndMsgHash(
	ctx context.Context,
	event string,
	msgHashes ...string,
) ([]*relayer.Event, error) {
	events := []*relayer.Event{}

	if err := r.db.GormDB().WithContext(ctx).
		Where("msg_hash IN ?", msgHashes).
		Where("event = ?", event).
		Order("id ASC").
		Find(&events).Error; err != nil {
		return nil, errors.Wrap(err, "r.db.Find")
	}

	return events, nil
}

func (r *EventRepository) UpdateLegacyProcessedHash(ctx context.Context, id int, msgHash string) error {
	return r.db.GormDB().WithContext(ctx).Model(&relayer.Event{}).
		Where("id = ? AND event = ? AND msg_hash = ?", id, relayer.EventNameMessageProcessed, "0x").
		Update("msg_hash", msgHash).Error
}

const maxPageSize = 500

func (r *EventRepository) FindAllByAddress(
	ctx context.Context,
	req *http.Request,
	opts relayer.FindAllByAddressOpts,
) (*paginate.Page, error) {
	pg := paginate.New(&paginate.Config{
		DefaultSize: 100,
	})

	q := r.db.GormDB().WithContext(ctx).
		Model(&relayer.Event{}).
		Where(
			"dest_owner_json = ? OR message_owner = ?",
			strings.ToLower(opts.Address.Hex()),
			strings.ToLower(opts.Address.Hex()),
		)

	if opts.EventType != nil {
		q = q.Where("event_type = ?", *opts.EventType)
	}

	if opts.MsgHash != nil && *opts.MsgHash != "" {
		q = q.Where("msg_hash = ?", *opts.MsgHash)
	}

	if opts.ChainID != nil {
		q = q.Where("chain_id = ?", opts.ChainID.Int64())
	}

	if opts.Event != nil && *opts.Event != "" {
		q = q.Where("event = ?", *opts.Event)
	}

	reqCtx := pg.With(q)

	query := req.URL.Query()
	pageNumber, _ := strconv.ParseInt(query.Get("page"), 10, 64)
	pageSize, _ := strconv.ParseInt(query.Get("size"), 10, 64)

	// Take only the page and size from the request. A size of 0 means the default size.
	page := reqCtx.Request(&paginate.Request{
		Page: pageNumber,
		Size: max(0, min(pageSize, maxPageSize)),
		Sort: "id",
	}).Response(&[]relayer.Event{})
	if page.RawError != nil {
		return nil, page.RawError
	}

	return &page, nil
}

func (r *EventRepository) Delete(
	ctx context.Context,
	id int,
) error {
	return r.db.GormDB().WithContext(ctx).Delete(relayer.Event{}, id).Error
}

func (r *EventRepository) CheckpointSyncedEventByBlockNumberOrGreater(
	ctx context.Context,
	chainId uint64,
	syncedChainId uint64,
	blockNumber uint64,
) (*relayer.Event, error) {
	e := &relayer.Event{}

	if err := r.db.GormDB().WithContext(ctx).Where("name = ?", relayer.EventNameCheckpointSaved).
		Where("chain_id = ?", chainId).
		Where("synced_chain_id = ?", syncedChainId).
		Where("block_id >= ?", blockNumber).
		Order("block_id DESC").
		Limit(1).
		First(&e).Error; err != nil {
		if err == gorm.ErrRecordNotFound {
			return nil, nil
		}

		return nil, errors.Wrap(err, "r.db.First")
	}

	return e, nil
}

func (r *EventRepository) DeleteOrphanedEvents(
	ctx context.Context,
	event string,
	srcChainID, destChainID, emittedBlockID uint64,
	canonicalHash common.Hash,
) error {
	if event != relayer.EventNameMessageSent && event != relayer.EventNameMessageProcessed {
		return errors.Errorf("unexpected message event %q", event)
	}

	// Read candidates first so an ordinary restart takes no write locks.
	var rows []struct {
		ID        int
		BlockHash string
	}

	db := r.db.GormDB().WithContext(ctx)
	if err := db.Table("events").
		Select("id, data->>'$.Raw.blockHash' AS block_hash").
		Where("chain_id = ? AND dest_chain_id = ? AND event = ?", srcChainID, destChainID, event).
		Where("emitted_block_id = ?", emittedBlockID).
		Scan(&rows).Error; err != nil {
		return err
	}

	var ids []int

	for _, row := range rows {
		var hash common.Hash
		if hash.UnmarshalText([]byte(row.BlockHash)) == nil && hash != relayer.ZeroHash && hash != canonicalHash {
			ids = append(ids, row.ID)
		}
	}

	if len(ids) == 0 {
		return nil
	}

	// Another indexer can move a row to its new block meanwhile.
	return db.Where("emitted_block_id = ? AND data->>'$.Raw.blockHash' <> ?", emittedBlockID, canonicalHash.Hex()).
		Delete(&relayer.Event{}, ids).Error
}

// FindLatestBlockID get latest block id
func (r *EventRepository) FindLatestBlockID(
	ctx context.Context,
	event string,
	srcChainID uint64,
	destChainID uint64,
) (uint64, error) {
	return r.FindLatestBlockIDUpTo(ctx, event, srcChainID, destChainID, math.MaxInt64)
}

// FindLatestBlockIDUpTo returns the newest block with such an event that is not above maxBlockID, or 0.
func (r *EventRepository) FindLatestBlockIDUpTo(
	ctx context.Context,
	event string,
	srcChainID, destChainID, maxBlockID uint64,
) (uint64, error) {
	q := `SELECT COALESCE(MAX(emitted_block_id), 0)
	FROM events WHERE chain_id = ? AND dest_chain_id = ? AND event = ? AND emitted_block_id <= ?`

	var b uint64

	if err := r.db.GormDB().WithContext(ctx).Table("events").
		Raw(q, srcChainID, destChainID, event, maxBlockID).Scan(&b).Error; err != nil {
		return 0, err
	}

	return b, nil
}

// HasEventInBlock returns whether an event at this height is stored with the hash of the block.
func (r *EventRepository) HasEventInBlock(
	ctx context.Context,
	event string,
	srcChainID, destChainID, emittedBlockID uint64,
	blockHash common.Hash,
) (bool, error) {
	var count int64

	err := r.db.GormDB().WithContext(ctx).Table("events").
		Where("chain_id = ? AND dest_chain_id = ? AND event = ?", srcChainID, destChainID, event).
		Where("emitted_block_id = ? AND data->>'$.Raw.blockHash' = ?", emittedBlockID, blockHash.Hex()).
		Count(&count).Error

	return count > 0, err
}

// LowerEmittedBlock records that a lower block holds a stored event. It never raises the block, and it returns
// false if the event is gone.
func (r *EventRepository) LowerEmittedBlock(
	ctx context.Context,
	id int,
	emittedBlockID uint64,
	data string,
) (bool, error) {
	db := r.db.GormDB().WithContext(ctx).Model(&relayer.Event{}).Where("id = ?", id).Session(&gorm.Session{})

	res := db.Where("emitted_block_id > ?", emittedBlockID).
		Updates(map[string]any{"emitted_block_id": emittedBlockID, "data": datatypes.JSON(data)})
	if res.Error != nil || res.RowsAffected > 0 {
		return res.RowsAffected > 0, res.Error
	}

	var count int64

	err := db.Count(&count).Error

	return count > 0, err
}
