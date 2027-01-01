package indexer

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"math/big"
	"slices"
	"strings"
	"testing"

	"github.com/ethereum/go-ethereum"
	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/core/types"
	"github.com/ethereum/go-ethereum/rpc"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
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

// storedEvents is an event repository that looks up the blocks of its events as the database does.
type storedEvents struct {
	*mock.EventRepository
}

func (r *storedEvents) FindLatestBlockIDUpTo(
	_ context.Context, _ string, _, _, maxBlockID uint64,
) (latest uint64, err error) {
	for _, e := range r.SavedEvents() {
		if e.EmittedBlockID <= maxBlockID {
			latest = max(latest, e.EmittedBlockID)
		}
	}

	return latest, nil
}

func (r *storedEvents) HasEventInBlock(
	_ context.Context, _ string, _, _, number uint64, hash common.Hash,
) (bool, error) {
	return slices.ContainsFunc(r.SavedEvents(), func(e *relayer.Event) bool {
		return e.EmittedBlockID == number && strings.Contains(string(e.Data), hash.Hex())
	}), nil
}

// chain is a source chain that has the blocks 0 to head and no others. It has no finalized block if
// finalized is 0.
type chain struct {
	mockEthClientWithBlocks
	head      uint64
	fork      string
	finalized uint64
}

func (c *chain) HeaderByNumber(_ context.Context, number *big.Int) (*types.Header, error) {
	if number == nil {
		number = new(big.Int).SetUint64(c.head)
	}

	if number.IsInt64() && number.Int64() == rpc.FinalizedBlockNumber.Int64() {
		if c.finalized == 0 {
			return nil, ethereum.NotFound
		}

		number = new(big.Int).SetUint64(c.finalized)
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

func (c *chain) hash(t *testing.T, number uint64) common.Hash {
	t.Helper()

	header, err := c.HeaderByNumber(t.Context(), new(big.Int).SetUint64(number))
	require.NoError(t, err)

	return header.Hash()
}

// newRestartableIndexer returns an indexer with no events, a function that saves the event of a message in a block,
// and one that restarts the indexer on a chain and returns the block that it resumes after.
func newRestartableIndexer(t *testing.T, event string) (
	repo *storedEvents, save func(msgHash string, block uint64, hash common.Hash), restart func(*chain) uint64,
) {
	t.Helper()

	svc, _ := newTestService(Sync, FilterAndSubscribe)
	repo = &storedEvents{mock.NewEventRepository()}
	svc.eventRepo = repo
	svc.eventName = event

	save = func(msgHash string, block uint64, hash common.Hash) {
		t.Helper()

		raw := types.Log{BlockNumber: block, BlockHash: hash}
		data, err := json.Marshal(struct{ Raw types.Log }{raw})
		require.NoError(t, err)

		_, err = svc.saveEventToDB(
			t.Context(), data, msgHash, svc.srcChainId, relayer.EventStatusNew, "", nil, big.NewInt(1), &raw,
		)
		require.NoError(t, err)
	}

	restart = func(c *chain) uint64 {
		t.Helper()

		svc.srcEthClient = c
		require.NoError(t, svc.setInitialIndexingBlockByMode(Sync, svc.srcChainId))

		return svc.latestIndexedBlockNumber
	}

	return repo, save, restart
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
	}{
		{"no rewind", old, []uint64{90, 150}, 0, 149},
		{"a finalized block", &chain{head: 1000, fork: "old", finalized: 160}, []uint64{90, 150, 900}, 0, 149},
		{"a node that is only behind", behind, []uint64{90, 150, 900}, 0, 149},
		{"a node that is behind on another fork", rewound, []uint64{90, 140, 150}, 0, 89},
		{"a rewind to below the indexed blocks", rewound, []uint64{90, 150, 900}, 0, 89},
		{"new blocks at the indexed heights", regrown, []uint64{80, 90, 150, 900}, 0, 89},
		{"an unknown hash above a replaced block", regrown, []uint64{90, 140, 150}, 150, 89},
		{"a rewind to below everything", &chain{head: 50, fork: "new"}, []uint64{90, 150}, 0, 0},
		{"nothing indexed", old, nil, 0, 0},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			repo, save, restart := newRestartableIndexer(t, relayer.EventNameMessageSent)

			for _, number := range tt.indexed {
				hash := old.hash(t, number)
				if number == tt.unknown {
					hash = relayer.ZeroHash
				}

				save(fmt.Sprint(number), number, hash)
			}

			assert.Equal(t, tt.want, restart(tt.chain))
			assert.Equal(t, len(tt.indexed), repo.SavedCount())
		})
	}
}

// noFinalizedBlock is a chain that answers every request for the finalized block with an error.
type noFinalizedBlock struct {
	*chain
	err error
}

func (c *noFinalizedBlock) HeaderByNumber(ctx context.Context, number *big.Int) (*types.Header, error) {
	if number != nil && number.Sign() < 0 {
		return nil, c.err
	}

	return c.chain.HeaderByNumber(ctx, number)
}

func TestSyncUsesTheHeadOnlyIfTheNodeHasNoFinalizedBlock(t *testing.T) {
	svc, _ := newTestService(Sync, FilterAndSubscribe)

	for _, err := range []error{ethereum.NotFound, errors.New("finalized block not found")} {
		svc.srcEthClient = &noFinalizedBlock{&chain{head: 50}, err}
		require.NoError(t, svc.setInitialIndexingBlockByMode(Sync, svc.srcChainId))
	}

	for _, err := range []error{context.DeadlineExceeded, errors.New("404 page not found")} {
		svc.srcEthClient = &noFinalizedBlock{&chain{head: 50}, err}
		require.ErrorIs(t, svc.setInitialIndexingBlockByMode(Sync, svc.srcChainId), err)
	}
}

// The chain can leave a block and come back to it, and the replay can fail to save an event.
func TestSyncNeverLosesAStoredMessage(t *testing.T) {
	old := &chain{head: 1000, fork: "old"}
	short := &chain{head: 160, fork: "short"}

	for _, event := range []string{relayer.EventNameMessageSent, relayer.EventNameMessageProcessed} {
		for _, moved := range []uint64{110, 150} {
			t.Run(fmt.Sprintf("%s also in block %d", event, moved), func(t *testing.T) {
				repo, save, restart := newRestartableIndexer(t, event)

				save("0x1", 90, old.hash(t, 90))
				save("0x2", 150, old.hash(t, 150))

				assert.Equal(t, uint64(89), restart(short))
				save("0x2", moved, short.hash(t, moved))

				// Back on the old chain, the handler of message 2 fails and the next message is saved.
				assert.Equal(t, uint64(149), restart(old))
				save("0x3", 170, old.hash(t, 170))
				assert.Equal(t, uint64(169), restart(old))

				var stored []string
				for _, e := range repo.SavedEvents() {
					stored = append(stored, e.MsgHash)
				}

				assert.Equal(t, []string{"0x1", "0x2", "0x3"}, stored)
			})
		}
	}
}
