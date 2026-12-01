package processor

import (
	"context"
	"errors"
	"math/big"
	"testing"
	"time"

	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/core/types"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"

	"github.com/taikoxyz/taiko-mono/packages/relayer"
	"github.com/taikoxyz/taiko-mono/packages/relayer/pkg/mock"
)

func TestWaitProofTargetUsesCheckpointSaved(t *testing.T) {
	ethc := &mock.EthClient{}
	repo := &mock.EventRepository{}

	p := &Processor{
		eventRepo:                 repo,
		headerSyncIntervalSeconds: 1,
	}

	ctx, cancel := context.WithTimeout(context.Background(), time.Second)
	defer cancel()

	target, err := p.waitProofTarget(ctx, ethc, 2, 1)
	if err != nil {
		t.Fatalf("waitProofTarget err: %v", err)
	}

	if target == nil || target.etna != nil || target.checkpoint == nil ||
		target.checkpoint.ChainID != mock.MockChainID.Int64() {
		t.Fatalf("unexpected target: %#v", target)
	}
}

// chainIDErrClient fails the chain ID lookup, which is the first thing the wait needs.
type chainIDErrClient struct {
	mock.EthClient
}

func (c *chainIDErrClient) ChainID(_ context.Context) (*big.Int, error) {
	return nil, errors.New("dial tcp: connect: connection refused")
}

func TestWaitProofTargetReturnsTheChainIDError(t *testing.T) {
	p := newTestProcessor(false)

	// Without a chain ID the checkpoint lookup would be against the wrong chain, so this has to
	// fail rather than fall through to the poll loop.
	target, err := p.waitProofTarget(context.Background(), &chainIDErrClient{}, 2, 1)

	require.ErrorContains(t, err, "connection refused")
	assert.Nil(t, target)
}

func TestWaitProofTargetReturnsTheRepositoryError(t *testing.T) {
	repo := &mock.EventRepository{}
	repo.CheckpointSyncedEventByBlockNumberOrGreaterFunc = func(
		_ context.Context, _, _, _ uint64,
	) (*relayer.Event, error) {
		return nil, errors.New("db is down")
	}

	p := newTestProcessor(false)
	p.eventRepo = repo

	target, err := p.waitProofTarget(context.Background(), &mock.EthClient{}, 2, 1)

	require.ErrorContains(t, err, "db is down")
	assert.Nil(t, target)
}

func TestWaitProofTargetPollsUntilTheCheckpointAppears(t *testing.T) {
	var calls int

	repo := &mock.EventRepository{}
	repo.CheckpointSyncedEventByBlockNumberOrGreaterFunc = func(
		_ context.Context, _, _, _ uint64,
	) (*relayer.Event, error) {
		calls++

		// Not synced yet on the first look. The proof cannot be generated until it is, so the
		// wait has to keep polling rather than give up.
		if calls < 3 {
			return nil, nil
		}

		return &relayer.Event{BlockID: 42}, nil
	}

	p := newTestProcessor(false)
	p.eventRepo = repo
	p.headerSyncIntervalSeconds = 1

	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()

	target, err := p.waitProofTarget(ctx, &mock.EthClient{}, 2, 1)

	require.NoError(t, err)
	require.NotNil(t, target)
	require.NotNil(t, target.checkpoint)
	assert.Equal(t, uint64(42), target.checkpoint.BlockID)
	assert.Equal(t, 3, calls)
}

func TestWaitProofTargetReturnsTheRepositoryErrorFromThePollLoop(t *testing.T) {
	var calls int

	repo := &mock.EventRepository{}
	repo.CheckpointSyncedEventByBlockNumberOrGreaterFunc = func(
		_ context.Context, _, _, _ uint64,
	) (*relayer.Event, error) {
		calls++

		if calls == 1 {
			return nil, nil
		}

		return nil, errors.New("db went away")
	}

	p := newTestProcessor(false)
	p.eventRepo = repo
	p.headerSyncIntervalSeconds = 1

	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()

	target, err := p.waitProofTarget(ctx, &mock.EthClient{}, 2, 1)

	require.ErrorContains(t, err, "db went away")
	assert.Nil(t, target)
}

func TestWaitProofTargetGivesUpWhenTheContextIsCancelled(t *testing.T) {
	repo := &mock.EventRepository{}
	repo.CheckpointSyncedEventByBlockNumberOrGreaterFunc = func(
		_ context.Context, _, _, _ uint64,
	) (*relayer.Event, error) {
		return nil, nil
	}

	p := newTestProcessor(false)
	p.eventRepo = repo
	p.headerSyncIntervalSeconds = 1

	ctx, cancel := context.WithTimeout(context.Background(), 100*time.Millisecond)
	defer cancel()

	// A shutdown must not be blocked by a checkpoint that is never going to arrive.
	target, err := p.waitProofTarget(ctx, &mock.EthClient{}, 2, 1)

	require.ErrorIs(t, err, context.DeadlineExceeded)
	assert.Nil(t, target)
}

// testContext returns a context that ends the test's wait after five seconds, so a proof that
// can never be built fails the test instead of hanging it.
func testContext(t *testing.T) context.Context {
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	t.Cleanup(cancel)

	return ctx
}

// countingCheckpointRepo returns the checkpoint row at blockIDs[min(call, len-1)], or none when
// blockIDs is empty, and counts the lookups.
func countingCheckpointRepo(calls *int, blockIDs ...uint64) *mock.EventRepository {
	repo := &mock.EventRepository{}
	repo.CheckpointSyncedEventByBlockNumberOrGreaterFunc = func(
		_ context.Context, _, _, _ uint64,
	) (*relayer.Event, error) {
		*calls++

		if len(blockIDs) == 0 {
			return nil, nil
		}

		return &relayer.Event{BlockID: blockIDs[min(*calls, len(blockIDs))-1]}, nil
	}

	return repo
}

func TestWaitProofTargetUsesCheckpointsWithoutEIP4788(t *testing.T) {
	tests := []struct {
		name string
		rpc  func(rpc *etnaRPC)
	}{
		{
			// The L2 SignalService before its Etna upgrade.
			name: "SignalService without the getter",
			rpc:  func(rpc *etnaRPC) { rpc.flagErr = errors.New("execution reverted") },
		},
		{
			// The L1 SignalService of an L2→L1 processor.
			name: "SignalService returns false",
			rpc:  func(rpc *etnaRPC) { rpc.flagWord = make([]byte, 32) },
		},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			p, l2, l1, rpc := etnaFixture()
			tt.rpc(rpc)

			var calls int
			p.eventRepo = countingCheckpointRepo(&calls, 7)

			target, err := p.waitProofTarget(testContext(t), l1, 2, testAnchorBase)

			require.NoError(t, err)
			require.NotNil(t, target)
			require.NotNil(t, target.checkpoint)
			assert.Nil(t, target.etna)
			assert.Equal(t, 1, calls)
			assert.Equal(t, []uint64{7}, rpc.checkpointCalls)
			// An L2→L1 processor never reads the L1 head as if it were an L2 head.
			assert.Zero(t, l2.reads)
		})
	}
}

func TestWaitProofTargetUsesCheckpointsBeforeTheFork(t *testing.T) {
	p, l2, l1, rpc := etnaFixture()
	forkAt(l2, 10)

	var calls int
	p.eventRepo = countingCheckpointRepo(&calls, 7)

	target, err := p.waitProofTarget(testContext(t), l1, 2, testAnchorBase)

	require.NoError(t, err)
	require.NotNil(t, target)
	require.NotNil(t, target.checkpoint)
	assert.Equal(t, uint64(7), target.checkpoint.BlockID)
	assert.Equal(t, 1, calls)
	assert.Equal(t, []uint64{7}, rpc.checkpointCalls)
	// Only the head is read: a pre-fork head means no Etna block to look for.
	assert.Equal(t, 1, l2.reads)
}

func TestWaitProofTargetUsesTheEtnaAnchorAfterTheFork(t *testing.T) {
	p, _, l1, rpc := etnaFixture()

	var calls int
	p.eventRepo = countingCheckpointRepo(&calls, 7)

	target, err := p.waitProofTarget(testContext(t), l1, 2, testAnchorBase+2)

	require.NoError(t, err)
	require.NotNil(t, target)
	assert.Nil(t, target.checkpoint)
	assert.Equal(t, &etnaAnchor{
		l2Timestamp: testEtnaTimestamp + 6,
		l1Block:     testAnchorBase + 3,
		stateRoot:   testRoot(3),
	}, target.etna)
	// No checkpoint is saved after the fork, so the index is not consulted.
	assert.Zero(t, calls)
	assert.Empty(t, rpc.checkpointCalls)
}

func TestWaitProofTargetWaitsForTheFirstSettledEtnaBlock(t *testing.T) {
	p, l2, l1, _ := etnaFixture()

	// Block 9 is the first Etna block, and the settled block 3 predates it.
	forkAt(l2, 9)

	var calls int
	p.eventRepo = countingCheckpointRepo(&calls, 7)

	ctx, cancel := context.WithTimeout(context.Background(), 1500*time.Millisecond)
	defer cancel()

	target, err := p.waitProofTarget(ctx, l1, 2, testAnchorBase)

	require.ErrorIs(t, err, context.DeadlineExceeded)
	assert.Nil(t, target)
	assert.Zero(t, calls)
}

func TestWaitProofTargetWaitsForAnEtnaBlockCoveringTheMessage(t *testing.T) {
	p, _, l1, _ := etnaFixture()

	var calls int
	p.eventRepo = countingCheckpointRepo(&calls, 7)

	ctx, cancel := context.WithTimeout(context.Background(), 1500*time.Millisecond)
	defer cancel()

	// The settled block anchors to testAnchorBase + 3, below the message, and no checkpoint is
	// saved after the fork, so the wait holds out for a later Etna block.
	target, err := p.waitProofTarget(ctx, l1, 2, testAnchorBase+4)

	require.ErrorIs(t, err, context.DeadlineExceeded)
	assert.Nil(t, target)
	assert.Zero(t, calls)
}

func TestWaitProofTargetSwitchesToEtnaWhenTheForkPassesMidWait(t *testing.T) {
	p, l2, l1, _ := etnaFixture()

	// The first round sees a pre-fork head and no checkpoint covering the message yet; the next
	// sees the Etna chain.
	l2.heads = []*types.Header{unzenHeader(10, testEtnaTimestamp-2), l2.headers[9]}

	var calls int
	p.eventRepo = countingCheckpointRepo(&calls)

	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()

	target, err := p.waitProofTarget(ctx, l1, 2, testAnchorBase+2)

	require.NoError(t, err)
	require.NotNil(t, target)
	require.NotNil(t, target.etna)
	assert.Equal(t, testAnchorBase+3, target.etna.l1Block)
	assert.Equal(t, 1, calls)
}

func TestWaitProofTargetWaitsForACheckpointTheDestinationCanRead(t *testing.T) {
	p, l2, l1, rpc := etnaFixture()
	forkAt(l2, 10)

	// Checkpoint 7 was indexed before the SignalService's Etna upgrade emptied the store; 8 was
	// saved after it.
	rpc.checkpoints = map[uint64]bool{8: true}

	var calls int
	p.eventRepo = countingCheckpointRepo(&calls, 7, 7, 8)

	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()

	target, err := p.waitProofTarget(ctx, l1, 2, testAnchorBase)

	require.NoError(t, err)
	require.NotNil(t, target)
	require.NotNil(t, target.checkpoint)
	assert.Equal(t, uint64(8), target.checkpoint.BlockID)
	assert.Equal(t, []uint64{7, 7, 8}, rpc.checkpointCalls)
}

func TestWaitProofTargetKeepsWaitingOnDestinationReadErrors(t *testing.T) {
	rpcErr := errors.New("dial tcp: connect: connection refused")

	tests := []struct {
		name   string
		mutate func(l2 *l2Chain, rpc *etnaRPC)
		// lookups is whether the wait gets as far as the checkpoint index.
		lookups bool
	}{
		{
			name:   "SignalService unreadable",
			mutate: func(_ *l2Chain, rpc *etnaRPC) { rpc.flagErr = rpcErr },
		},
		{
			name:   "L2 head unreadable",
			mutate: func(l2 *l2Chain, _ *etnaRPC) { l2.headErr = rpcErr },
		},
		{
			name: "EIP-4788 root mismatch",
			mutate: func(_ *l2Chain, rpc *etnaRPC) {
				rpc.roots[testEtnaTimestamp+6] = common.HexToHash("0xbad")
			},
		},
		{
			name: "checkpoint unreadable",
			mutate: func(l2 *l2Chain, rpc *etnaRPC) {
				forkAt(l2, 10)
				rpc.checkpointErr = rpcErr
			},
			lookups: true,
		},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			p, l2, l1, rpc := etnaFixture()
			tt.mutate(l2, rpc)

			var calls int
			p.eventRepo = countingCheckpointRepo(&calls, 7)

			ctx, cancel := context.WithTimeout(context.Background(), 1500*time.Millisecond)
			defer cancel()

			// None of these ends the wait as a message error, and none builds a proof that might
			// not verify.
			target, err := p.waitProofTarget(ctx, l1, 2, testAnchorBase)

			require.ErrorIs(t, err, context.DeadlineExceeded)
			assert.Nil(t, target)
			assert.Equal(t, tt.lookups, calls > 0)
		})
	}
}

func TestWaitProofTargetOnANewNetwork(t *testing.T) {
	p, l2, l1, _ := etnaFixture()

	// Genesis keeps a zero root; every later block is an Etna block.
	for i, header := range l2.headers {
		header.Time = uint64(1 + 2*i)
		l2.roots[header.Time] = testRoot(uint64(i))
	}

	forkAt(l2, 1)

	target, err := p.waitProofTarget(testContext(t), l1, 2, testAnchorBase)

	require.NoError(t, err)
	require.NotNil(t, target)
	require.NotNil(t, target.etna)
	assert.Equal(t, uint64(7), target.etna.l2Timestamp)
}
