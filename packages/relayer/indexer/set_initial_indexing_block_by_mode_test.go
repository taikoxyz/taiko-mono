package indexer

import (
	"context"
	"math/big"
	"testing"

	"github.com/ethereum/go-ethereum"
	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/core/types"
	"github.com/stretchr/testify/assert"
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

func (r *indexedBlocks) DeleteOrphanedEvents(
	_ context.Context, _ string, _, _, number uint64, canonical common.Hash,
) (int, error) {
	if r.hashes[number] == canonical {
		return 0, nil
	}

	delete(r.hashes, number)

	return 1, nil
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

	tests := []struct {
		name    string
		chain   *chain
		indexed []uint64
		want    uint64
		kept    []uint64
	}{
		{"no rewind", old, []uint64{90, 150, 900}, 899, []uint64{90, 150, 900}},
		{"a node that is only behind", &chain{head: 200, fork: "old"}, []uint64{90, 150, 900}, 149, []uint64{90, 150, 900}},
		{"a rewind to below the indexed blocks", &chain{head: 130, fork: "new"}, []uint64{90, 150, 900}, 89, []uint64{90, 150, 900}},
		{"new blocks at the indexed heights", &chain{head: 200, fork: "new"}, []uint64{80, 90, 140, 150, 900}, 89, []uint64{80, 90, 900}},
		{"new blocks above the indexed heights", &chain{head: 1000, fork: "new"}, []uint64{90, 150, 900}, 89, []uint64{90}},
		{"a rewind to below everything", &chain{head: 50, fork: "new"}, []uint64{90, 150}, 0, []uint64{90, 150}},
		{"nothing indexed", old, nil, 0, nil},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			repo := &indexedBlocks{hashes: map[uint64]common.Hash{}}

			for _, number := range tt.indexed {
				header, err := old.HeaderByNumber(t.Context(), new(big.Int).SetUint64(number))
				assert.NoError(t, err)

				repo.hashes[number] = header.Hash()
			}

			svc, _ := newTestService(Sync, FilterAndSubscribe)
			svc.srcEthClient = tt.chain
			svc.eventRepo = repo

			assert.NoError(t, svc.setInitialIndexingBlockByMode(Sync, svc.srcChainId))
			assert.Equal(t, tt.want, svc.latestIndexedBlockNumber)

			var kept []uint64
			for number := range repo.hashes {
				kept = append(kept, number)
			}

			assert.ElementsMatch(t, tt.kept, kept)
		})
	}
}
