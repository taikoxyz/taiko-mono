package repo

import (
	"context"
	"fmt"
	"math"
	"math/big"
	"net/http"
	"net/url"
	"strings"
	"testing"

	"github.com/ethereum/go-ethereum/common"
	"github.com/morkid/paginate"
	"github.com/stretchr/testify/require"
	"gopkg.in/go-playground/assert.v1"
	"gorm.io/datatypes"
	"gorm.io/gorm"

	"github.com/taikoxyz/taiko-mono/packages/relayer"
	"github.com/taikoxyz/taiko-mono/packages/relayer/pkg/db"
)

var testMsgHash = "0x1"
var testSecondMsgHash = "0x2"
var testEventTypeSendETH = relayer.EventTypeSendETH
var testEventTypeSendERC20 = relayer.EventTypeSendERC20
var addr = common.HexToAddress("0x71C7656EC7ab88b098defB751B7401B5f6d8976F")

var testEvents = []relayer.Event{
	{
		ID:   1,
		Name: "name",
		// nolint lll
		Data:                   datatypes.JSON(fmt.Appendf(nil, `{"Message": {"Owner": "%s"}}`, strings.ToLower(addr.Hex()))),
		ChainID:                1,
		DestChainID:            2,
		Status:                 relayer.EventStatusDone,
		EventType:              testEventTypeSendETH,
		CanonicalTokenAddress:  "0x1",
		CanonicalTokenSymbol:   "ETH",
		CanonicalTokenName:     "Ethereum",
		CanonicalTokenDecimals: 18,
		Amount:                 "1",
		MsgHash:                testMsgHash,
		MessageOwner:           addr.Hex(),
		Event:                  relayer.EventNameMessageSent,
		EmittedBlockID:         1,
	},
	{
		ID:   2,
		Name: "name",
		// nolint lll
		Data:                   datatypes.JSON(fmt.Appendf(nil, `{"Message": {"Owner": "%s"}}`, strings.ToLower(addr.Hex()))),
		ChainID:                1,
		DestChainID:            2,
		Status:                 relayer.EventStatusDone,
		EventType:              testEventTypeSendERC20,
		CanonicalTokenAddress:  "0x1",
		CanonicalTokenSymbol:   "FAKE",
		CanonicalTokenName:     "Fake Token",
		CanonicalTokenDecimals: 18,
		Amount:                 "1",
		MsgHash:                testMsgHash,
		MessageOwner:           addr.Hex(),
		Event:                  relayer.EventNameMessageSent,
		EmittedBlockID:         1,
	},
	{
		ID:   3,
		Name: "name",
		// nolint lll
		Data:                   datatypes.JSON(fmt.Appendf(nil, `{"Message": {"Owner": "%s"}}`, strings.ToLower(addr.Hex()))),
		ChainID:                1,
		DestChainID:            2,
		Status:                 relayer.EventStatusDone,
		EventType:              testEventTypeSendERC20,
		CanonicalTokenAddress:  "0x2",
		CanonicalTokenSymbol:   "FAKE",
		CanonicalTokenName:     "Fake Token",
		CanonicalTokenDecimals: 18,
		Amount:                 "1",
		MsgHash:                testSecondMsgHash,
		MessageOwner:           addr.Hex(),
		Event:                  relayer.EventNameMessageStatusChanged,
		EmittedBlockID:         1,
	},
}

func Test_NewEventRepo(t *testing.T) {
	tests := []struct {
		name    string
		db      db.DB
		wantErr error
	}{
		{
			"success",
			&db.Database{},
			nil,
		},
		{
			"noDb",
			nil,
			db.ErrNoDB,
		},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			_, err := NewEventRepository(tt.db)
			assert.Equal(t, tt.wantErr, err)
		})
	}
}

func TestIntegration_Event_Save(t *testing.T) {
	db, close, err := testMysql(t)
	assert.Equal(t, nil, err)

	defer close()

	eventRepo, err := NewEventRepository(db)
	assert.Equal(t, nil, err)
	tests := []struct {
		name    string
		opts    *relayer.SaveEventOpts
		wantErr error
	}{
		{
			"success",
			&relayer.SaveEventOpts{
				Name:                   "test",
				ChainID:                big.NewInt(1),
				DestChainID:            big.NewInt(2),
				Data:                   "{\"data\":\"something\"}",
				EventType:              relayer.EventType(relayer.EventTypeSendETH),
				CanonicalTokenAddress:  "0x1",
				CanonicalTokenSymbol:   "ETH",
				CanonicalTokenName:     "Ethereum",
				CanonicalTokenDecimals: 18,
				Amount:                 "1",
				MsgHash:                "0x1",
				MessageOwner:           "0x1",
				Event:                  relayer.EventNameMessageSent,
				EmittedBlockID:         1,
			},
			nil,
		},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			_, err = eventRepo.Save(context.Background(), tt.opts)
			assert.Equal(t, tt.wantErr, err)
		})
	}
}

func TestIntegration_Event_UpdateStatus(t *testing.T) {
	db, close, err := testMysql(t)
	assert.Equal(t, nil, err)

	defer close()

	eventRepo, err := NewEventRepository(db)
	assert.Equal(t, nil, err)

	tests := []struct {
		name    string
		id      int
		status  relayer.EventStatus
		wantErr bool
	}{
		{
			"success",
			1,
			relayer.EventStatusDone,
			false,
		},
		{
			"errNotFound",
			123,
			relayer.EventStatusDone,
			true,
		},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			if tt.name == "success" {
				_, err := eventRepo.Save(context.Background(),
					&relayer.SaveEventOpts{
						Name:                   "test",
						ChainID:                big.NewInt(1),
						DestChainID:            big.NewInt(2),
						Data:                   "{\"data\":\"something\"}",
						EventType:              relayer.EventTypeSendETH,
						CanonicalTokenAddress:  "0x1",
						CanonicalTokenSymbol:   "ETH",
						CanonicalTokenName:     "Ethereum",
						CanonicalTokenDecimals: 18,
						Amount:                 "1",
						MsgHash:                "0x1",
						MessageOwner:           "0x1",
						Event:                  relayer.EventNameMessageSent,
						EmittedBlockID:         1,
					},
				)
				assert.Equal(t, nil, err)
			}

			err := eventRepo.UpdateStatus(context.Background(), tt.id, tt.status)

			assert.Equal(t, tt.wantErr, err != nil)
		})
	}
}

func TestIntegration_Event_FindAllByAddress(t *testing.T) {
	db, close, err := testMysql(t)
	assert.Equal(t, nil, err)

	defer close()

	eventRepo, err := NewEventRepository(db)

	assert.Equal(t, nil, err)

	addr := common.HexToAddress("0x71C7656EC7ab88b098defB751B7401B5f6d8976F")

	_, err = eventRepo.Save(context.Background(), &relayer.SaveEventOpts{
		Name:                   "name",
		Data:                   fmt.Sprintf(`{"Message": {"Owner": "%s"}}`, strings.ToLower(addr.Hex())),
		ChainID:                big.NewInt(1),
		DestChainID:            big.NewInt(2),
		Status:                 relayer.EventStatusDone,
		EventType:              relayer.EventTypeSendETH,
		CanonicalTokenAddress:  "0x1",
		CanonicalTokenSymbol:   "ETH",
		CanonicalTokenName:     "Ethereum",
		CanonicalTokenDecimals: 18,
		Amount:                 "1",
		MsgHash:                "0x1",
		MessageOwner:           addr.Hex(),
		Event:                  relayer.EventNameMessageSent,
		EmittedBlockID:         1,
	})

	assert.Equal(t, nil, err)

	_, err = eventRepo.Save(context.Background(), &relayer.SaveEventOpts{
		Name:                   "name",
		Data:                   fmt.Sprintf(`{"Message": {"Owner": "%s"}}`, strings.ToLower(addr.Hex())),
		ChainID:                big.NewInt(1),
		DestChainID:            big.NewInt(2),
		Status:                 relayer.EventStatusDone,
		EventType:              relayer.EventTypeSendERC20,
		CanonicalTokenAddress:  "0x1",
		CanonicalTokenSymbol:   "FAKE",
		CanonicalTokenName:     "Fake Token",
		CanonicalTokenDecimals: 18,
		Amount:                 "1",
		MsgHash:                "0x1",
		MessageOwner:           addr.Hex(),
		Event:                  relayer.EventNameMessageSent,
		EmittedBlockID:         1,
	})
	assert.Equal(t, nil, err)

	_, err = eventRepo.Save(context.Background(), &relayer.SaveEventOpts{
		Name:                   "name",
		Data:                   fmt.Sprintf(`{"Message": {"Owner": "%s"}}`, strings.ToLower(addr.Hex())),
		ChainID:                big.NewInt(1),
		DestChainID:            big.NewInt(2),
		Status:                 relayer.EventStatusDone,
		EventType:              relayer.EventTypeSendERC20,
		CanonicalTokenAddress:  "0x2",
		CanonicalTokenSymbol:   "FAKE",
		CanonicalTokenName:     "Fake Token",
		CanonicalTokenDecimals: 18,
		Amount:                 "1",
		MsgHash:                "0x2",
		MessageOwner:           addr.Hex(),
		Event:                  relayer.EventNameMessageStatusChanged,
		EmittedBlockID:         1,
	})
	assert.Equal(t, nil, err)

	tests := []struct {
		name     string
		opts     relayer.FindAllByAddressOpts
		wantResp paginate.Page
		wantErr  error
	}{
		{
			"successJustAddress",
			relayer.FindAllByAddressOpts{
				Address: addr,
			},
			paginate.Page{
				Items:      testEvents,
				Page:       0,
				Size:       100,
				MaxPage:    1,
				TotalPages: 1,
				Total:      1,
				Last:       false,
				First:      true,
				Visible:    1,
			},
			nil,
		},
		{
			"successJustAddressAndEvent",
			relayer.FindAllByAddressOpts{
				Address: addr,
				Event:   &relayer.EventNameMessageSent,
			},
			paginate.Page{
				Items:      testEvents[:2],
				Page:       0,
				Size:       100,
				MaxPage:    1,
				TotalPages: 1,
				Total:      1,
				Last:       false,
				First:      true,
				Visible:    1,
			},
			nil,
		},
		{
			"successAddressAndMsgHash",
			relayer.FindAllByAddressOpts{
				Address: addr,
				MsgHash: &testMsgHash,
			},
			paginate.Page{
				Items:      testEvents[:2],
				Page:       0,
				Size:       100,
				MaxPage:    1,
				TotalPages: 1,
				Total:      1,
				Last:       false,
				First:      true,
				Visible:    1,
			},
			nil,
		},
		{
			"successAddressAndEventType",
			relayer.FindAllByAddressOpts{
				Address:   addr,
				EventType: &testEventTypeSendERC20,
			},
			paginate.Page{
				Items:      testEvents[1:3],
				Page:       0,
				Size:       100,
				MaxPage:    1,
				TotalPages: 1,
				Total:      1,
				Last:       false,
				First:      true,
				Visible:    1,
			},
			nil,
		},
		{
			"successAddressMsgHashAndEventType",
			relayer.FindAllByAddressOpts{
				Address:   addr,
				EventType: &testEventTypeSendERC20,
				MsgHash:   &testSecondMsgHash,
			},
			paginate.Page{
				Items:      testEvents[2:],
				Page:       0,
				Size:       100,
				MaxPage:    1,
				TotalPages: 1,
				Total:      1,
				Last:       false,
				First:      true,
				Visible:    1,
			},
			nil,
		},
		{
			"successAddressMsgHashAndEvent",
			relayer.FindAllByAddressOpts{
				Address: addr,
				MsgHash: &testSecondMsgHash,
				Event:   &relayer.EventNameMessageStatusChanged,
			},
			paginate.Page{
				Items:      testEvents[2:],
				Page:       0,
				Size:       100,
				MaxPage:    1,
				TotalPages: 1,
				Total:      1,
				Last:       false,
				First:      true,
				Visible:    1,
			},
			nil,
		},
		{
			"noneByAddr",
			relayer.FindAllByAddressOpts{
				Address: common.HexToAddress("0x165CD37b4C644C2921454429E7F9358d18A45e14"),
			},
			paginate.Page{
				Items:      []relayer.Event{},
				Page:       0,
				Size:       100,
				MaxPage:    1,
				TotalPages: 1,
				Total:      1,
				Last:       true,
				First:      true,
				Visible:    1,
			},
			nil,
		},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			req, err := http.NewRequest(http.MethodGet, "/events", nil)
			assert.Equal(t, nil, err)

			resp, err := eventRepo.FindAllByAddress(context.Background(), req, tt.opts)
			assert.Equal(t, tt.wantResp.Items, resp.Items)
			assert.Equal(t, tt.wantErr, err)
		})
	}
}

func TestIntegration_Event_FindAllByAddress_QueryParams(t *testing.T) {
	db, close, err := testMysql(t)
	require.NoError(t, err)

	defer close()

	eventRepo, err := NewEventRepository(db)
	require.NoError(t, err)

	addr := common.HexToAddress("0x71C7656EC7ab88b098defB751B7401B5f6d8976F")

	for i := 1; i <= 501; i++ {
		_, err = eventRepo.Save(context.Background(), &relayer.SaveEventOpts{
			Name:           "name",
			Data:           "{}",
			ChainID:        big.NewInt(1),
			DestChainID:    big.NewInt(2),
			EventType:      relayer.EventTypeSendETH,
			Amount:         "1",
			MsgHash:        fmt.Sprintf("0x%x", i),
			MessageOwner:   addr.Hex(),
			Event:          relayer.EventNameMessageSent,
			EmittedBlockID: 1,
		})
		require.NoError(t, err)
	}

	tests := []struct {
		name      string
		query     url.Values
		wantPage  int64
		wantItems int
	}{
		{"page and size", url.Values{"page": {"1"}, "size": {"1"}}, 1, 1},
		{"other parameters", url.Values{"filters": {`["msg_hash","0x1"]`}, "sort": {"no_such_column"}}, 0, 100},
		{"size above the maximum", url.Values{"size": {"501"}}, 0, 500},
		{"negative size", url.Values{"size": {"-1"}}, 0, 100},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			req, err := http.NewRequest(http.MethodGet, "/events?"+tt.query.Encode(), nil)
			require.NoError(t, err)

			page, err := eventRepo.FindAllByAddress(
				context.Background(),
				req,
				relayer.FindAllByAddressOpts{Address: addr},
			)
			require.NoError(t, err)
			require.Equal(t, tt.wantPage, page.Page)
			require.Len(t, *page.Items.(*[]relayer.Event), tt.wantItems)
			require.EqualValues(t, 501, page.Total)
		})
	}

	ctx, cancel := context.WithCancel(context.Background())
	cancel()

	req, err := http.NewRequest(http.MethodGet, "/events", nil)
	require.NoError(t, err)

	_, err = eventRepo.FindAllByAddress(ctx, req, relayer.FindAllByAddressOpts{Address: addr})
	require.ErrorIs(t, err, context.Canceled)
}

func TestIntegration_Event_FirstByMsgHash(t *testing.T) {
	db, close, err := testMysql(t)
	assert.Equal(t, nil, err)

	defer close()

	eventRepo, err := NewEventRepository(db)
	assert.Equal(t, nil, err)

	_, err = eventRepo.Save(context.Background(), &relayer.SaveEventOpts{
		Name:                   "name",
		Data:                   fmt.Sprintf(`{"Message": {"Owner": "%s"}}`, strings.ToLower(addr.Hex())),
		ChainID:                big.NewInt(1),
		DestChainID:            big.NewInt(2),
		Status:                 relayer.EventStatusDone,
		EventType:              relayer.EventTypeSendETH,
		CanonicalTokenAddress:  "0x1",
		CanonicalTokenSymbol:   "ETH",
		CanonicalTokenName:     "Ethereum",
		CanonicalTokenDecimals: 18,
		Amount:                 "1",
		MsgHash:                "0x1",
		MessageOwner:           addr.Hex(),
		EmittedBlockID:         1,
	})
	assert.Equal(t, nil, err)
	tests := []struct {
		name     string
		msgHash  string
		wantResp *relayer.Event
		wantErr  error
	}{
		{
			"success",
			"0x1",
			&relayer.Event{
				ID:   1,
				Name: "name",
				// nolint lll
				Data:                   datatypes.JSON(fmt.Appendf(nil, `{"Message": {"Owner": "%s"}}`, strings.ToLower(addr.Hex()))),
				ChainID:                1,
				DestChainID:            2,
				Status:                 relayer.EventStatusDone,
				EventType:              relayer.EventTypeSendETH,
				CanonicalTokenAddress:  "0x1",
				CanonicalTokenSymbol:   "ETH",
				CanonicalTokenName:     "Ethereum",
				CanonicalTokenDecimals: 18,
				Amount:                 "1",
				MsgHash:                "0x1",
				MessageOwner:           addr.Hex(),
				EmittedBlockID:         1,
			},
			nil,
		},
		{
			"noneByMgHash",
			"0xfake",
			nil,
			nil,
		},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			resp, err := eventRepo.FirstByMsgHash(context.Background(), tt.msgHash)
			assert.Equal(t, tt.wantResp, resp)
			assert.Equal(t, tt.wantErr, err)
		})
	}
}

func TestIntegration_Event_FindAllByEventAndMsgHash(t *testing.T) {
	db, close, err := testMysql(t)
	assert.Equal(t, nil, err)

	defer close()

	eventRepo, err := NewEventRepository(db)
	assert.Equal(t, nil, err)

	save := func(event string, msgHash string, data string) {
		_, err := eventRepo.Save(context.Background(), &relayer.SaveEventOpts{
			Name:           event,
			Event:          event,
			Data:           data,
			ChainID:        big.NewInt(1),
			DestChainID:    big.NewInt(2),
			Status:         relayer.EventStatusDone,
			MsgHash:        msgHash,
			MessageOwner:   addr.Hex(),
			EmittedBlockID: 1,
		})
		assert.Equal(t, nil, err)
	}

	// The message, the processor's record of its own claim, the log the indexer stored later,
	// and another message's row
	save(relayer.EventNameMessageSent, testMsgHash, `{"Message": {"Owner": "0x1"}}`)
	save(relayer.EventNameMessageStatusChanged, testMsgHash, `{"Raw": {"transactionHash": "0xa"}}`)
	save(
		relayer.EventNameMessageStatusChanged,
		testMsgHash,
		`{"Raw": {"transactionHash": "0xa", "transactionIndex": "0x1"}}`,
	)
	save(relayer.EventNameMessageStatusChanged, testSecondMsgHash, `{"Raw": {"transactionHash": "0xb"}}`)

	events, err := eventRepo.FindAllByEventAndMsgHash(
		context.Background(),
		relayer.EventNameMessageStatusChanged,
		testMsgHash,
	)
	assert.Equal(t, nil, err)
	assert.Equal(t, 2, len(events))
	// Oldest first: the processor's record, then the indexed log
	assert.Equal(t, 2, events[0].ID)
	assert.Equal(t, 3, events[1].ID)

	none, err := eventRepo.FindAllByEventAndMsgHash(context.Background(), relayer.EventNameMessageStatusChanged, "0x3")
	assert.Equal(t, nil, err)
	assert.Equal(t, 0, len(none))

	processed := relayer.EventNameMessageProcessed
	save(processed, "0x", "{}")

	rows, err := eventRepo.FindAllByEventAndMsgHash(t.Context(), processed, testMsgHash, "0x")
	require.NoError(t, err)
	require.Len(t, rows, 1)

	id := rows[0].ID
	require.NoError(t, eventRepo.UpdateLegacyProcessedHash(t.Context(), id, testMsgHash))
	require.NoError(t, eventRepo.UpdateLegacyProcessedHash(t.Context(), id, testSecondMsgHash))

	rows, err = eventRepo.FindAllByEventAndMsgHash(t.Context(), processed, testMsgHash, "0x")
	require.NoError(t, err)
	require.Len(t, rows, 1)
	require.Equal(t, id, rows[0].ID)
	require.Equal(t, testMsgHash, rows[0].MsgHash)
}

func TestIntegration_Event_DeleteOrphanedEvents(t *testing.T) {
	db, closeDB, err := testMysql(t)
	require.NoError(t, err)
	defer closeDB()

	r, err := NewEventRepository(db)
	require.NoError(t, err)

	const height = 100

	processed := relayer.EventNameMessageProcessed
	canonical := common.HexToHash("0x01")
	orphan := common.HexToHash("0x02")

	save := func(event string, src, dest int64, emitted, block uint64, hash common.Hash) int {
		t.Helper()

		row, err := r.Save(t.Context(), &relayer.SaveEventOpts{
			Name:           event,
			Event:          event,
			ChainID:        big.NewInt(src),
			DestChainID:    big.NewInt(dest),
			EmittedBlockID: emitted,
			BlockID:        block,
			Data:           fmt.Sprintf(`{"Raw":{"blockHash":"%s"}}`, hash.Hex()),
		})
		require.NoError(t, err)

		return row.ID
	}

	keep := []int{
		save(processed, 1, 2, height, 0, canonical),
		save(relayer.EventNameCheckpointSaved, 1, 2, height, height+1000, orphan),
		save(relayer.EventNameMessageSent, 1, 2, height, 0, orphan),
		save(relayer.EventNameMessageStatusChanged, 1, 2, height, 0, orphan),
		save(processed, 1, 3, height, 0, orphan),
		save(processed, 3, 2, height, 0, orphan),
		save(processed, 1, 2, height-1, 0, orphan),
		save(processed, 1, 2, height+1, 0, orphan),
		save(processed, 1, 2, height, 0, relayer.ZeroHash),
	}

	checkReplay := func() {
		t.Helper()
		require.NoError(t, r.DeleteOrphanedEvents(t.Context(), processed, 1, 2, height, canonical))

		var ids []int

		require.NoError(t, db.GormDB().Table("events").Order("id").Pluck("id", &ids).Error)
		require.Equal(t, keep, ids)
	}

	checkReplay()
	save(processed, 1, 2, height, 0, orphan)
	checkReplay()

	// Another indexer moves the rows between the lookup and the deletion.
	higher, same := save(processed, 1, 2, height, 0, orphan), save(processed, 1, 2, height, 0, orphan)
	keep = append(keep, higher, same)
	data := fmt.Sprintf(`{"Raw":{"blockHash":"%s"}}`, canonical.Hex())

	require.NoError(t, db.GormDB().Callback().Delete().Before("gorm:delete").Register("move", func(tx *gorm.DB) {
		for id, block := range map[int]uint64{higher: height + 10, same: height} {
			found, err := r.UpdateEmittedBlock(t.Context(), id, block, data)
			require.NoError(t, err)
			require.True(t, found)
		}
	}))
	checkReplay()
}

func TestIntegration_Event_EmittedBlock(t *testing.T) {
	db, closeDB, err := testMysql(t)
	require.NoError(t, err)
	defer closeDB()

	r, err := NewEventRepository(db)
	require.NoError(t, err)

	sent := relayer.EventNameMessageSent

	canonical := common.HexToHash("0xab")
	data := func(hash string) string { return fmt.Sprintf(`{"Raw":{"blockHash":"%s"}}`, hash) }
	save := func(dest int64, emitted uint64, data string) int {
		t.Helper()

		row, err := r.Save(t.Context(), &relayer.SaveEventOpts{
			Name: sent, Event: sent, ChainID: big.NewInt(1), DestChainID: big.NewInt(dest), EmittedBlockID: emitted, Data: data,
		})
		require.NoError(t, err)

		return row.ID
	}

	save(2, 90, data(canonical.Hex()))
	save(2, 100, data(relayer.ZeroHash.Hex()))
	save(2, 101, data("nonsense"))
	save(2, 102, `{}`)
	save(2, 103, data(common.HexToHash("0xcd").Hex()))
	moved := save(2, 150, data(common.HexToHash("0xcd").Hex()))
	save(3, 200, data(canonical.Hex()))

	latest := func(upTo uint64) uint64 {
		t.Helper()

		block, err := r.FindLatestBlockIDUpTo(t.Context(), sent, 1, 2, upTo)
		require.NoError(t, err)

		return block
	}

	for upTo, want := range map[uint64]uint64{math.MaxInt64: 150, 150: 150, 149: 103, 90: 90, 89: 0} {
		require.Equal(t, want, latest(upTo), "up to %d", upTo)
	}

	for block, want := range map[uint64]bool{90: true, 100: false, 101: false, 102: false, 103: false, 200: false} {
		has, err := r.HasEventInBlock(t.Context(), sent, 1, 2, block, canonical)
		require.NoError(t, err)
		require.Equal(t, want, has, "block %d", block)
	}

	// The second call changes nothing, but the event is there.
	for range 2 {
		found, err := r.UpdateEmittedBlock(t.Context(), moved, 110, data(canonical.Hex()))
		require.NoError(t, err)
		require.True(t, found)
	}

	found, err := r.UpdateEmittedBlock(t.Context(), moved+1000, 110, data(canonical.Hex()))
	require.NoError(t, err)
	require.False(t, found)

	require.Equal(t, uint64(110), latest(math.MaxInt64))

	has, err := r.HasEventInBlock(t.Context(), sent, 1, 2, 110, canonical)
	require.NoError(t, err)
	require.True(t, has)
}
