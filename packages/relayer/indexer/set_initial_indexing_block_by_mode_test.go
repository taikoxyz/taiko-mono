package indexer

import (
	"context"
	"fmt"
	"maps"
	"math"
	"math/big"
	"slices"
	"testing"

	"github.com/ethereum/go-ethereum"
	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/core/types"
	"github.com/stretchr/testify/assert"
	"github.com/taikoxyz/taiko-mono/packages/relayer"
	"github.com/taikoxyz/taiko-mono/packages/relayer/pkg/mock"
)

func Test_setInitialIndexingBlockByMode(t *testing.T) {
	tests := []struct {
		name       string
		mode       SyncMode
		chainID    *big.Int
		wantErr    bool
		wantHeight uint64
	}{
		{
			"resync",
			Resync,
			mock.MockChainID,
			false,
			0,
		},
		{
			"sync",
			Sync,
			mock.MockChainID,
			false,
			mock.LatestBlockNumber.Uint64() - 1,
		},
		{
			"sync error getting latest block",
			Sync,
			big.NewInt(328938),
			true,
			0,
		},
		{
			"invalidMode",
			SyncMode("fake"),
			mock.MockChainID,
			true,
			0,
		},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			svc, _ := newTestService(tt.mode, FilterAndSubscribe)
			err := svc.setInitialIndexingBlockByMode(
				tt.mode,
				tt.chainID,
			)

			assert.Equal(t, tt.wantErr, err != nil)

			assert.Equal(t, tt.wantHeight, svc.latestIndexedBlockNumber)
		})
	}
}

func TestSyncRejectsWrongResumeHeader(t *testing.T) {
	svc, _ := newTestService(Sync, FilterAndSubscribe)
	svc.srcEthClient = &mockEthClientWithBlocks{
		blocks: map[uint64]*types.Header{
			mock.LatestBlockNumber.Uint64():     {Number: big.NewInt(1)},
			mock.LatestBlockNumber.Uint64() + 1: {Number: new(big.Int).Add(mock.LatestBlockNumber, big.NewInt(1))},
		},
		latest: mock.LatestBlockNumber.Uint64() + 1,
	}

	err := svc.setInitialIndexingBlockByMode(Sync, svc.srcChainId)
	assert.ErrorContains(t, err, "unexpected header")
	assert.Zero(t, svc.latestIndexedBlockNumber)
}

// indexedBlocks is an event repository with one event for each indexed block.
type indexedBlocks struct {
	mock.EventRepository
	hashes map[uint64]common.Hash
}

func (r *indexedBlocks) FindLatestBlockIDUpTo(
	_ context.Context, _ string, _, _, maxBlockID uint64,
) (latest uint64, err error) {
	for number := range r.hashes {
		if number <= maxBlockID {
			latest = max(latest, number)
		}
	}

	return latest, nil
}

func (r *indexedBlocks) FindLatestBlockID(ctx context.Context, event string, src, dest uint64) (uint64, error) {
	return r.FindLatestBlockIDUpTo(ctx, event, src, dest, math.MaxUint64)
}

func (r *indexedBlocks) HasEventInBlock(
	_ context.Context, _ string, _, _, number uint64, hash common.Hash,
) (bool, error) {
	return r.hashes[number] == hash, nil
}

// DeleteOrphanedEvents keeps an event without a block hash, as the database does.
func (r *indexedBlocks) DeleteOrphanedEvents(
	_ context.Context, _ string, _, _, number uint64, canonical common.Hash,
) error {
	if stored := r.hashes[number]; stored != canonical && stored != relayer.ZeroHash {
		delete(r.hashes, number)
	}

	return nil
}

// chain is a source chain that has the blocks 0 to head and no others.
type chain struct {
	mockEthClientWithBlocks
	head uint64
	fork string
}

func (c *chain) HeaderByNumber(_ context.Context, number *big.Int) (*types.Header, error) {
	if number == nil {
		number = new(big.Int).SetUint64(c.head)
	}

	if number.Uint64() > c.head {
		return nil, ethereum.NotFound
	}

	header := &types.Header{Number: number}
	if number.Uint64() > 100 {
		header.Extra = []byte(c.fork)
	}

	return header, nil
}

func TestSyncResumesAtTheNewestBlockThatTheChainStillHas(t *testing.T) {
	old := &chain{head: 1000, fork: "old"}
	behind := &chain{head: 200, fork: "old"}
	rewound := &chain{head: 145, fork: "new"}
	regrown := &chain{head: 1000, fork: "new"}

	tests := []struct {
		name    string
		chain   *chain
		indexed []uint64
		// unknown is an indexed block whose events have no block hash.
		unknown uint64
		want    uint64
		kept    []uint64
	}{
		{"no rewind", old, []uint64{90, 150}, 0, 149, []uint64{90, 150}},
		{"a node that is only behind", behind, []uint64{90, 150, 900}, 0, 149, []uint64{90, 150, 900}},
		{"a node that is behind on another fork", rewound, []uint64{90, 140, 150}, 0, 89, []uint64{90, 140, 150}},
		{"a rewind to below the indexed blocks", rewound, []uint64{90, 150, 900}, 0, 89, []uint64{90, 150, 900}},
		{"new blocks at the indexed heights", regrown, []uint64{80, 90, 150, 900}, 0, 89, []uint64{80, 90, 150}},
		{"an unknown hash above a replaced block", regrown, []uint64{90, 140, 150}, 150, 89, []uint64{90, 140, 150}},
		{"a rewind to below everything", &chain{head: 50, fork: "new"}, []uint64{90, 150}, 0, 0, []uint64{90, 150}},
		{"nothing indexed", old, nil, 0, 0, nil},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			repo := &indexedBlocks{hashes: map[uint64]common.Hash{}}

			for _, number := range tt.indexed {
				header, err := old.HeaderByNumber(t.Context(), new(big.Int).SetUint64(number))
				assert.NoError(t, err)

				repo.hashes[number] = header.Hash()
			}

			if tt.unknown != 0 {
				repo.hashes[tt.unknown] = relayer.ZeroHash
			}

			svc, _ := newTestService(Sync, FilterAndSubscribe)
			svc.srcEthClient = tt.chain
			svc.eventRepo = repo

			assert.NoError(t, svc.setInitialIndexingBlockByMode(Sync, svc.srcChainId))
			assert.Equal(t, tt.want, svc.latestIndexedBlockNumber)
			assert.ElementsMatch(t, tt.kept, slices.Collect(maps.Keys(repo.hashes)))
		})
	}
}

// newEventSaver returns a function that handles the log of a message in a block, and the rows that it writes.
func newEventSaver(t *testing.T, event string, repo relayer.EventRepository) func(block uint64) int {
	t.Helper()

	svc, _ := newTestService(Sync, FilterAndSubscribe)
	svc.eventRepo = repo
	svc.eventName = event

	return func(block uint64) int {
		t.Helper()

		id, err := svc.saveEventToDB(
			t.Context(), fmt.Appendf(nil, `{"block":%d}`, block), "0x1", svc.srcChainId, relayer.EventStatusNew, "", nil,
			big.NewInt(1), &types.Log{BlockNumber: block},
		)
		assert.NoError(t, err)

		return id
	}
}

func TestSaveEventToDBKeepsTheLowestBlockOfAMessage(t *testing.T) {
	for _, event := range []string{relayer.EventNameMessageSent, relayer.EventNameMessageProcessed} {
		t.Run(event, func(t *testing.T) {
			repo := mock.NewEventRepository()
			save := newEventSaver(t, event, repo)

			id := save(150)

			for _, tt := range []struct{ block, want uint64 }{{110, 110}, {110, 110}, {150, 110}, {90, 90}} {
				assert.Equal(t, id, save(tt.block))

				rows := repo.SavedEvents()
				assert.Len(t, rows, 1)
				assert.Equal(t, tt.want, rows[0].EmittedBlockID)
				assert.JSONEq(t, fmt.Sprintf(`{"block":%d}`, tt.want), string(rows[0].Data))
			}
		})
	}
}

// cleanedUp is an event repository in which another indexer deletes a row right before its block is lowered.
// That indexer can have saved the event again by then.
type cleanedUp struct {
	*mock.EventRepository
	savedAgain bool
}

func (r *cleanedUp) LowerEmittedBlock(ctx context.Context, id int, block uint64, data string) (bool, error) {
	old := r.SavedEvents()[0]

	if err := r.Delete(ctx, id); err != nil {
		return false, err
	}

	if r.savedAgain {
		if _, err := r.Save(ctx, &relayer.SaveEventOpts{
			Event: old.Event, MsgHash: old.MsgHash, EmittedBlockID: block, Data: data,
			ChainID: big.NewInt(old.ChainID), DestChainID: big.NewInt(old.DestChainID),
		}); err != nil {
			return false, err
		}
	}

	return r.EventRepository.LowerEmittedBlock(ctx, id, block, data)
}

func TestSaveEventToDBSavesAMessageThatWasDeletedMeanwhile(t *testing.T) {
	for _, savedAgain := range []bool{false, true} {
		t.Run(fmt.Sprintf("saved again: %t", savedAgain), func(t *testing.T) {
			repo := &cleanedUp{EventRepository: mock.NewEventRepository(), savedAgain: savedAgain}
			save := newEventSaver(t, relayer.EventNameMessageSent, repo)

			old, id := save(150), save(110)
			rows := repo.SavedEvents()

			assert.NotEqual(t, old, id)
			assert.Len(t, rows, 1)
			assert.Equal(t, id, rows[0].ID)
			assert.Equal(t, uint64(110), rows[0].EmittedBlockID)
		})
	}
}
