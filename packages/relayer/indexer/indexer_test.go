package indexer

import (
	"context"
	"encoding/json"
	"log"
	"math/big"
	"testing"
	"time"

	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/core/types"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
	"github.com/taikoxyz/taiko-mono/packages/relayer"
	"github.com/taikoxyz/taiko-mono/packages/relayer/bindings/bridge"
	signalservice "github.com/taikoxyz/taiko-mono/packages/relayer/bindings/v4/signalservice"
	"github.com/taikoxyz/taiko-mono/packages/relayer/pkg/db"
	"github.com/taikoxyz/taiko-mono/packages/relayer/pkg/mock"
)

func newTestService(syncMode SyncMode, watchMode WatchMode) (*Indexer, relayer.Bridge) {
	b := &mock.Bridge{}

	ethClient := &mock.EthClient{}

	ss, err := signalservice.NewSignalService(common.Address{}, ethClient)
	if err != nil {
		log.Fatal(err)
	}

	return &Indexer{
		eventRepo:     &mock.EventRepository{},
		bridge:        b,
		destBridge:    b,
		srcEthClient:  ethClient,
		signalService: ss,
		numGoroutines: 10,

		latestIndexedBlockNumber: 0,
		blockBatchSize:           100,

		queue: &mock.Queue{},

		syncMode:  syncMode,
		watchMode: watchMode,

		ctx: context.Background(),

		srcChainId:  mock.MockChainID,
		destChainId: mock.MockChainID,

		ethClientTimeout: 10 * time.Second,
		eventName:        relayer.EventNameMessageSent,
	}, b
}

// filter dispatches on eventName, and this sentinel matches no case, which keeps
// the test on the block-range arithmetic. The real event names cannot be used
// here: newTestService leaves cfg nil and withRetry dereferences it.
const noIndexedEventName = "no-event"

func TestFilterCrawlPastBlocksClampsCrawlWindowsToAvailableHistory(t *testing.T) {
	// mock.LatestBlockNumber is the source-chain head seen by filter.
	head := mock.LatestBlockNumber.Uint64()

	tests := []struct {
		name       string
		start      uint64
		end        uint64
		wantCursor uint64
	}{
		{
			// the reported bug: the subtraction wrapped to ~2^64 and the crawler
			// silently indexed nothing.
			"start window longer than the chain",
			50_400,
			3,
			head - 3,
		},
		{
			"start window exactly the chain height",
			head,
			3,
			head - 3,
		},
		{
			"mature chain, both windows inside the history",
			4,
			1,
			head - 1,
		},
		{
			// production defaults on a chain shorter than the end window: every
			// block is still unripe, so the crawler must index nothing rather
			// than run past its own exclusion window.
			"end window longer than the chain",
			50_400,
			300,
			0,
		},
		{
			"end window exactly the chain height",
			50_400,
			head,
			0,
		},
		{
			"no windows configured",
			0,
			0,
			head,
		},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			i, _ := newTestService(Resync, CrawlPastBlocks)
			i.eventName = noIndexedEventName
			i.numLatestBlocksStartWhenCrawling = tt.start
			i.numLatestBlocksEndWhenCrawling = tt.end

			err := i.filter(context.Background())

			require.NoError(t, err)
			assert.Equal(t, tt.wantCursor, i.latestIndexedBlockNumber)
		})
	}
}

func TestHandleMessageProcessedEventDeduplicatesByMessageHash(t *testing.T) {
	svc, b := newTestService(Sync, Filter)
	svc.eventName = relayer.EventNameMessageProcessed
	b.(*mock.Bridge).IsMessageSentResult = true

	first, second := common.HexToHash("0x01"), common.HexToHash("0x02")
	for _, hash := range []common.Hash{first, second, first} {
		event := &bridge.BridgeMessageProcessed{
			MsgHash: hash,
			Message: bridge.IBridgeMessage{DestChainId: svc.srcChainId.Uint64(), Value: new(big.Int)},
		}
		require.NoError(t, svc.handleMessageProcessedEvent(t.Context(), svc.srcChainId, event, false))
	}

	events := svc.eventRepo.(*mock.EventRepository).SavedEvents()
	require.Len(t, events, 2)
	assert.Equal(t, first.Hex(), events[0].MsgHash)
	assert.Equal(t, second.Hex(), events[1].MsgHash)
}

func TestHandleMessageProcessedEventRekeysLegacyLog(t *testing.T) {
	svc, b := newTestService(Sync, Filter)
	svc.eventName = relayer.EventNameMessageProcessed
	svc.destChainId = big.NewInt(1)
	b.(*mock.Bridge).IsMessageSentResult = true
	repo := svc.eventRepo.(*mock.EventRepository)

	first := bridge.BridgeMessageProcessed{
		MsgHash: common.HexToHash("0x01"),
		Message: bridge.IBridgeMessage{DestChainId: svc.srcChainId.Uint64(), Value: new(big.Int)},
		Raw:     types.Log{BlockNumber: 100, BlockHash: common.HexToHash("0xaa"), TxHash: common.HexToHash("0xbb")},
	}
	second := first
	second.MsgHash = common.HexToHash("0x02")
	second.Raw.Index++

	data, err := json.Marshal(first)
	require.NoError(t, err)

	legacy, err := repo.Save(t.Context(), &relayer.SaveEventOpts{
		Name:           svc.eventName,
		Event:          svc.eventName,
		ChainID:        svc.srcChainId,
		DestChainID:    svc.destChainId,
		MsgHash:        "0x",
		EmittedBlockID: first.Raw.BlockNumber,
		Data:           string(data),
	})
	require.NoError(t, err)

	legacyID := legacy.ID

	// Neither the same hash on a different chain pair nor a different log can claim the row.
	hash := common.Hash(first.MsgHash).Hex()
	otherPair, _ := newTestService(Sync, Filter)
	otherPair.eventName, otherPair.eventRepo = svc.eventName, repo

	match, err := otherPair.findMessageEvent(t.Context(), hash, &first.Raw)
	require.NoError(t, err)
	require.Nil(t, match)

	match, err = svc.findMessageEvent(t.Context(), hash, &second.Raw)
	require.NoError(t, err)
	require.Nil(t, match)

	// Replay the other log in the same transaction first.
	for range 2 {
		for _, event := range []*bridge.BridgeMessageProcessed{&second, &first} {
			require.NoError(t, svc.handleMessageProcessedEvent(t.Context(), svc.srcChainId, event, false))
		}

		rows := repo.SavedEvents()
		require.Len(t, rows, 2)
		assert.Equal(t, legacyID, rows[0].ID)
		assert.Equal(t, hash, rows[0].MsgHash)
		assert.Equal(t, common.Hash(second.MsgHash).Hex(), rows[1].MsgHash)
	}
}

func TestHandleMessageProcessedEventSkipsIgnoredMessageHash(t *testing.T) {
	ignoredHash := common.HexToHash("0x0000000000000000000000000000000000000000000000000000000000000001")
	i, b := newTestService(Sync, Filter)
	mockBridge := b.(*mock.Bridge)
	eventRepo := i.eventRepo.(*mock.EventRepository)
	i.eventName = relayer.EventNameMessageProcessed
	i.srcChainId = big.NewInt(1)
	i.ignoredMsgHashes = map[common.Hash]struct{}{
		ignoredHash: {},
	}

	err := i.handleMessageProcessedEvent(
		context.Background(),
		i.srcChainId,
		&bridge.BridgeMessageProcessed{
			MsgHash: ignoredHash,
			Message: bridge.IBridgeMessage{
				DestChainId: 1,
				Value:       big.NewInt(0),
			},
		},
		false,
	)

	assert.NoError(t, err)
	assert.Equal(t, 0, mockBridge.IsMessageSentCalls)
	assert.Equal(t, 0, eventRepo.SavedCount())
}

// A zero goroutine limit makes every errgroup.Group.Go call in the indexing
// paths block forever, so InitFromConfig must reject it before it opens a
// database connection or dials RPC.
func TestInitFromConfigRejectsZeroNumGoroutines(t *testing.T) {
	err := InitFromConfig(context.Background(), new(Indexer), &Config{
		BlockBatchSize: 10,
		NumGoroutines:  0,
		OpenDBFunc: func() (db.DB, error) {
			t.Fatal("InitFromConfig opened the database despite the invalid config")

			return nil, nil
		},
	})

	require.Error(t, err)
	assert.Contains(t, err.Error(), "maxNumGoroutines must be greater than zero")
}

func TestInitFromConfigRejectsZeroBlockBatchSize(t *testing.T) {
	err := InitFromConfig(context.Background(), new(Indexer), &Config{
		BlockBatchSize: 0,
		NumGoroutines:  1,
		OpenDBFunc: func() (db.DB, error) {
			t.Fatal("InitFromConfig opened the database despite the invalid config")

			return nil, nil
		},
	})

	require.EqualError(t, err, "blockBatchSize must be greater than zero")
}
