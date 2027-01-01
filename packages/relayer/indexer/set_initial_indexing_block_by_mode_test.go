package indexer

import (
	"context"
	"encoding/json"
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

func TestSaveEventToDBMovesAMessageToTheBlockThatHoldsItNow(t *testing.T) {
	for _, event := range []string{relayer.EventNameMessageSent, relayer.EventNameMessageProcessed} {
		t.Run(event, func(t *testing.T) {
			old, regrown := &chain{head: 1000, fork: "old"}, &chain{head: 1000, fork: "new"}
			repo := mock.NewEventRepository()

			svc, _ := newTestService(Sync, FilterAndSubscribe)
			svc.eventRepo = repo
			svc.eventName = event

			// save handles the log of a block of the chain `from` while the node has the chain `now`.
			save := func(now, from *chain, block uint64) int {
				t.Helper()

				header, err := from.HeaderByNumber(t.Context(), new(big.Int).SetUint64(block))
				assert.NoError(t, err)

				svc.srcEthClient = now
				raw := &types.Log{BlockNumber: block, BlockHash: header.Hash()}
				data, err := json.Marshal(map[string]any{"Raw": map[string]any{"blockHash": raw.BlockHash}})
				assert.NoError(t, err)

				id, err := svc.saveEventToDB(
					t.Context(), data, "0x1", svc.srcChainId, relayer.EventStatusNew, "", nil, big.NewInt(1), raw,
				)
				assert.NoError(t, err)

				return id
			}

			check := func(block uint64, on *chain) {
				t.Helper()

				header, err := on.HeaderByNumber(t.Context(), new(big.Int).SetUint64(block))
				assert.NoError(t, err)

				rows := repo.SavedEvents()
				assert.Len(t, rows, 1)
				assert.Equal(t, block, rows[0].EmittedBlockID)
				assert.Equal(t, header.Hash(), storedBlockHash(rows[0]))
			}

			id := save(old, old, 150)
			check(150, old)

			assert.Equal(t, id, save(regrown, regrown, 110))
			check(110, regrown)

			// Logs of replaced blocks arrive late, also from above the head.
			assert.Equal(t, id, save(regrown, old, 150))
			assert.Equal(t, id, save(&chain{head: 140, fork: "new"}, old, 150))
			check(110, regrown)

			// The same height on another fork.
			assert.Equal(t, id, save(old, old, 110))
			check(110, old)
		})
	}
}

// deletesFirst is an event repository whose row goes away right before it is moved.
type deletesFirst struct {
	*mock.EventRepository
	deleted bool
}

func (r *deletesFirst) UpdateEmittedBlock(context.Context, int, uint64, string) (bool, error) {
	r.deleted = true

	return false, nil
}

func TestSaveEventToDBSavesAMessageThatWasDeletedMeanwhile(t *testing.T) {
	repo := &deletesFirst{EventRepository: mock.NewEventRepository()}

	svc, _ := newTestService(Sync, FilterAndSubscribe)
	svc.eventRepo = repo
	svc.srcEthClient = &chain{head: 1000, fork: "new"}

	save := func(block uint64) int {
		t.Helper()

		header, err := svc.srcEthClient.HeaderByNumber(t.Context(), new(big.Int).SetUint64(block))
		assert.NoError(t, err)

		id, err := svc.saveEventToDB(
			t.Context(), []byte("{}"), "0x1", svc.srcChainId, relayer.EventStatusNew, "", nil, big.NewInt(1),
			&types.Log{BlockNumber: block, BlockHash: header.Hash()},
		)
		assert.NoError(t, err)

		return id
	}

	first := save(150)

	assert.False(t, repo.deleted)
	assert.NotEqual(t, first, save(110))
	assert.True(t, repo.deleted)
	assert.Equal(t, uint64(110), repo.SavedEvents()[1].EmittedBlockID)
}
