package indexer

import (
	"context"
	"encoding/json"
	"errors"
	"log"
	"math/big"
	"testing"
	"time"

	"github.com/ethereum/go-ethereum"
	"github.com/ethereum/go-ethereum/accounts/abi/bind"
	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/core/types"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
	"github.com/taikoxyz/taiko-mono/packages/relayer"
	"github.com/taikoxyz/taiko-mono/packages/relayer/bindings/bridge"
	signalservice "github.com/taikoxyz/taiko-mono/packages/relayer/bindings/v4/signalservice"
	"github.com/taikoxyz/taiko-mono/packages/relayer/pkg/db"
	"github.com/taikoxyz/taiko-mono/packages/relayer/pkg/mock"
	"github.com/taikoxyz/taiko-mono/packages/relayer/pkg/queue"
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

// sentLogs is a source chain's MessageSent logs, served to the bridge binding's filter.
type sentLogs struct {
	logs []types.Log
}

func (s *sentLogs) FilterLogs(_ context.Context, query ethereum.FilterQuery) ([]types.Log, error) {
	var matched []types.Log

	for _, sent := range s.logs {
		if sent.BlockNumber >= query.FromBlock.Uint64() && sent.BlockNumber <= query.ToBlock.Uint64() {
			matched = append(matched, sent)
		}
	}

	return matched, nil
}

func (s *sentLogs) SubscribeFilterLogs(
	context.Context,
	ethereum.FilterQuery,
	chan<- types.Log,
) (ethereum.Subscription, error) {
	return nil, errors.New("sentLogs serves past logs only")
}

// sourceBridge is the mock bridge with the binding's own MessageSent filter over sentLogs, so
// that the indexer reads an event from a block range the way it does from a chain.
type sourceBridge struct {
	mock.Bridge
	filterer *bridge.BridgeFilterer
}

func (b *sourceBridge) FilterMessageSent(
	opts *bind.FilterOpts,
	msgHash [][32]byte,
) (*bridge.BridgeMessageSentIterator, error) {
	return b.filterer.FilterMessageSent(opts, msgHash)
}

func messageSentLog(t *testing.T, msgHash [32]byte, message bridge.IBridgeMessage, blockNumber uint64) types.Log {
	t.Helper()

	bridgeABI, err := bridge.BridgeMetaData.GetAbi()
	require.NoError(t, err)

	messageSent := bridgeABI.Events[relayer.EventNameMessageSent]

	data, err := messageSent.Inputs.NonIndexed().Pack(message)
	require.NoError(t, err)

	return types.Log{
		Topics:      []common.Hash{messageSent.ID, msgHash},
		Data:        data,
		BlockNumber: blockNumber,
		TxHash:      mock.SucceedTxHash,
	}
}

// A forged message can take the ID of a genuine one on the destination bridge. The genuine
// MessageSent is then stored as done and kept off the queue, and the source chain does not emit
// it again when clearProcessedIds releases the ID. What brings it back is a crawl over its source
// block: the message goes on the queue under the row it already has, and the row says new again.
func TestCrawlRequeuesAStoredMessageWhoseProcessedIDWasCleared(t *testing.T) {
	const sentInBlock = uint64(7)

	msgHash := [32]byte{0xab}
	owner := common.HexToAddress("0xC4279588B8dA563D264e286E2ee7CE8c244444d6")
	genuine := bridge.IBridgeMessage{
		Id:          42,
		Fee:         1,
		GasLimit:    100_000,
		From:        owner,
		SrcChainId:  mock.MockChainID.Uint64(),
		SrcOwner:    owner,
		DestChainId: mock.MockChainID.Uint64(),
		DestOwner:   owner,
		To:          owner,
		Value:       big.NewInt(1),
		Data:        []byte{},
	}
	sent := messageSentLog(t, msgHash, genuine, sentInBlock)

	filterer, err := bridge.NewBridgeFilterer(common.Address{}, &sentLogs{logs: []types.Log{sent}})
	require.NoError(t, err)

	// The forged message holds the ID, so the bridge reports the genuine one as delivered.
	destBridge := &mock.Bridge{HasGetMessageStatus: true, GetMessageStatusResult: relayer.EventStatusDone}
	repo := mock.NewEventRepository()
	q := &publishRecordingQueue{}

	svc, _ := newTestService(Sync, FilterAndSubscribe)
	svc.bridge = &sourceBridge{filterer: filterer}
	svc.destBridge = destBridge
	svc.eventRepo = repo
	svc.queue = q
	svc.cfg = &Config{ConfirmationTimeout: time.Second, BackOffRetryInterval: time.Millisecond}
	svc.confirmations = 1

	storedStatus := func() relayer.EventStatus {
		saved := repo.SavedEvents()
		require.Len(t, saved, 1, "the message keeps the one row it was given")

		return saved[0].Status
	}

	// The indexer handles the genuine event as it is emitted.
	event, err := filterer.ParseMessageSent(sent)
	require.NoError(t, err)
	require.NoError(t, svc.handleMessageSentEvent(context.Background(), mock.MockChainID, event, false))
	require.Equal(t, relayer.EventStatusDone, storedStatus())
	require.Empty(t, q.published)

	// An operator finds the row by the ID the forged message took, which the README's query reads
	// from the stored event at $.Message.Id.
	var (
		stored        map[string]json.RawMessage
		storedMessage map[string]interface{}
	)

	require.NoError(t, json.Unmarshal(repo.SavedEvents()[0].Data, &stored))
	require.NoError(t, json.Unmarshal(stored["Message"], &storedMessage))
	require.EqualValues(t, genuine.Id, storedMessage["Id"])

	// From here on the source event is only ever read back from its block by the crawler.
	svc.watchMode = CrawlPastBlocks
	svc.syncMode = Resync
	target := sentInBlock
	svc.targetBlockNumber = &target

	// A crawl while the ID is still taken changes nothing.
	require.NoError(t, svc.filter(context.Background()))
	assert.Equal(t, relayer.EventStatusDone, storedStatus())
	assert.Empty(t, q.published)

	// clearProcessedIds releases the ID, and the bridge reports the genuine message as new.
	destBridge.GetMessageStatusResult = relayer.EventStatusNew

	require.NoError(t, svc.filter(context.Background()))
	assert.Equal(t, relayer.EventStatusNew, storedStatus())
	require.Len(t, q.published, 1)

	var body queue.QueueMessageSentBody

	require.NoError(t, json.Unmarshal(q.published[0], &body))
	assert.Equal(t, repo.SavedEvents()[0].ID, body.ID, "the processor writes its claim back to the stored row")
	assert.Equal(t, msgHash, body.Event.MsgHash)
	assert.Equal(t, genuine, body.Event.Message)

	// Once the message is delivered, a further crawl records that and queues nothing more.
	destBridge.GetMessageStatusResult = relayer.EventStatusDone

	require.NoError(t, svc.filter(context.Background()))
	assert.Equal(t, relayer.EventStatusDone, storedStatus())
	assert.Len(t, q.published, 1)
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
