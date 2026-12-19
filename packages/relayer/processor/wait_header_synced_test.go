package processor

import (
	"context"
	"encoding/binary"
	"errors"
	"fmt"
	"math/big"
	"testing"
	"testing/synctest"
	"time"

	"github.com/ethereum/go-ethereum"
	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/core/types"
	"github.com/ethereum/go-ethereum/rpc"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"

	"github.com/taikoxyz/taiko-mono/packages/relayer"
	"github.com/taikoxyz/taiko-mono/packages/relayer/pkg/mock"
	"github.com/taikoxyz/taiko-mono/packages/relayer/pkg/proof"
)

func TestWaitHeaderSyncedReturnsTheRepositoryError(t *testing.T) {
	repo := &mock.EventRepository{}
	repo.CheckpointSyncedEventByBlockNumberOrGreaterFunc = func(
		_ context.Context, _, _, _ uint64,
	) (*relayer.Event, error) {
		return nil, errors.New("db is down")
	}

	p := newTestProcessor(false)
	p.eventRepo = repo

	ev, err := p.waitHeaderSynced(context.Background(), 1)

	require.ErrorContains(t, err, "db is down")
	assert.Nil(t, ev)
}

func TestWaitHeaderSyncedPollsUntilTheCheckpointAppears(t *testing.T) {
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

	ev, err := p.waitHeaderSynced(ctx, 1)

	require.NoError(t, err)
	require.NotNil(t, ev)
	assert.Equal(t, uint64(42), ev.BlockID)
	assert.Equal(t, 3, calls)
}

func TestWaitHeaderSyncedReturnsTheRepositoryErrorFromThePollLoop(t *testing.T) {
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

	ev, err := p.waitHeaderSynced(ctx, 1)

	require.ErrorContains(t, err, "db went away")
	assert.Nil(t, ev)
}

func TestWaitHeaderSyncedGivesUpWhenTheContextIsCancelled(t *testing.T) {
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
	ev, err := p.waitHeaderSynced(ctx, 1)

	require.ErrorIs(t, err, context.DeadlineExceeded)
	assert.Nil(t, ev)
}

const testAnchor = uint64(0x010203040506)

type signalProofRevert string

func (e signalProofRevert) Error() string  { return "execution reverted" }
func (e signalProofRevert) ErrorData() any { return string(e) }

type etnaDestination struct {
	mock.EthClient
	head        *types.Header
	flag        []byte
	flagErr     error
	roots       []uint64
	root        []byte
	verify      func([]byte) error
	estimateErr error
}

func (d *etnaDestination) EstimateGas(context.Context, ethereum.CallMsg) (uint64, error) {
	return 1, d.estimateErr
}

// abigen reads code when a call returns nothing, so a passing verifySignalReceived needs some.
func (d *etnaDestination) CodeAt(_ context.Context, account common.Address, _ *big.Int) ([]byte, error) {
	if account == common.HexToAddress("0x200") {
		return []byte{0}, nil
	}

	return nil, nil
}

func (d *etnaDestination) HeaderByNumber(context.Context, *big.Int) (*types.Header, error) {
	return d.head, nil
}

func (d *etnaDestination) CallContract(_ context.Context, msg ethereum.CallMsg, _ *big.Int) ([]byte, error) {
	switch common.Bytes2Hex(msg.Data[:4]) {
	case "62d09453": // Bridge.signalService()
		return common.HexToHash("0x200").Bytes(), nil
	case "4446d266": // usesBeaconRoots()
		return d.flag, d.flagErr
	case "758db216": // getStateRoot(uint64)
		if len(msg.Data) != 36 || *msg.To != common.HexToAddress("0x200") {
			return nil, errors.New("unexpected getStateRoot call")
		}

		d.roots = append(d.roots, binary.BigEndian.Uint64(msg.Data[28:]))

		return d.root, nil
	case "ce9d0820": // verifySignalReceived
		return nil, d.verify(msg.Data)
	default:
		return nil, errors.New("unexpected contract call")
	}
}

func etnaFixture() (*Processor, *etnaDestination) {
	// Nonzero generation and miss bitmap surround the six-byte anchor.
	extra := make([]byte, 29)
	copy(extra, []byte{100, 0, 0, 0, 0, 0, 7, 1, 2, 3, 4, 5, 6, 0xff})

	root := mock.Header.Root
	dest := &etnaDestination{
		head: &types.Header{Extra: extra, Time: 1_800_000_000, ParentBeaconRoot: &root},
		flag: common.BigToHash(common.Big1).Bytes(),
		root: root.Bytes(),
	}

	p := newTestProcessor(false)
	p.destEthClient = dest

	return p, dest
}

func TestCheckpointOnlyDestinations(t *testing.T) {
	for _, tc := range []struct {
		name string
		flag []byte
		err  error
	}{
		{"L1", make([]byte, 32), nil},
		{"legacy", nil, errors.New("execution reverted")},
		{"empty", nil, nil},
	} {
		t.Run(tc.name, func(t *testing.T) {
			p, d := etnaFixture()
			d.head, d.flag, d.flagErr = nil, tc.flag, tc.err
			p.eventRepo = &mock.EventRepository{CheckpointSyncedEventByBlockNumberOrGreaterFunc: func(
				context.Context, uint64, uint64, uint64,
			) (*relayer.Event, error) {
				return &relayer.Event{BlockID: 42}, nil
			}}

			target, err := p.waitHeaderSynced(t.Context(), 41)
			require.NoError(t, err)
			assert.Equal(t, &proof.Target{BlockNumber: 42, BlockID: 42}, target)
			assert.Empty(t, d.roots)
		})
	}
}

func TestWaitAcrossEtnaFork(t *testing.T) {
	p, d := etnaFixture()
	root := d.head.ParentBeaconRoot
	d.head.ParentBeaconRoot = &common.Hash{}
	p.eventRepo = &mock.EventRepository{CheckpointSyncedEventByBlockNumberOrGreaterFunc: func(
		context.Context, uint64, uint64, uint64,
	) (*relayer.Event, error) {
		d.head.ParentBeaconRoot = root
		return nil, nil
	}}

	ctx, cancel := context.WithTimeout(t.Context(), 3*time.Second)
	defer cancel()

	target, err := p.waitHeaderSynced(ctx, testAnchor)
	require.NoError(t, err)
	assert.Equal(t, &proof.Target{BlockNumber: testAnchor, BlockID: d.head.Time, StateRoot: *root}, target)
	assert.Equal(t, []uint64{d.head.Time}, d.roots)
}

// laggingDestination has two backends that each make a block every blockTime seconds. The head
// comes from one, and getStateRoot from the other, which is lag blocks behind. Each getStateRoot
// ends a round, and a round lasts interval seconds.
type laggingDestination struct {
	*etnaDestination
	blockTime, interval, lag uint64
	rounds                   uint64
}

// headTime is the newest timestamp of the backend that serves the head, in the current round.
func (d *laggingDestination) headTime() uint64 {
	return d.head.Time + d.rounds*d.interval/d.blockTime*d.blockTime
}

func (d *laggingDestination) HeaderByNumber(context.Context, *big.Int) (*types.Header, error) {
	head := *d.head
	head.Time = d.headTime()

	return &head, nil
}

func (d *laggingDestination) CallContract(ctx context.Context, msg ethereum.CallMsg, n *big.Int) ([]byte, error) {
	if common.Bytes2Hex(msg.Data[:4]) == "758db216" { // getStateRoot(uint64)
		stored := binary.BigEndian.Uint64(msg.Data[28:])+d.lag*d.blockTime <= d.headTime()
		d.rounds++

		if !stored {
			return nil, signalProofRevert("0xf297591c") // SS_CHECKPOINT_NOT_FOUND()
		}
	}

	return d.etnaDestination.CallContract(ctx, msg, n)
}

// Behind a load balancer, getStateRoot can reach a backend that lags the one serving the head, by
// more than one poll. Etna makes a block every four seconds, and the example L1 processor
// configuration polls every two.
func TestWaitReturnsWhileABackendLagsTheHead(t *testing.T) {
	for _, tc := range []struct{ interval, lag uint64 }{{10, 1}, {2, 1}, {10, 3}} {
		t.Run(fmt.Sprintf("poll every %ds, %d blocks behind", tc.interval, tc.lag), func(t *testing.T) {
			p, d := etnaFixture()
			p.headerSyncIntervalSeconds = 0
			p.destEthClient = &laggingDestination{etnaDestination: d, blockTime: 4, interval: tc.interval, lag: tc.lag}

			ctx, cancel := context.WithTimeout(t.Context(), time.Second)
			defer cancel()

			target, err := p.waitHeaderSynced(ctx, testAnchor)
			require.NoError(t, err)
			assert.Equal(t, *d.head.ParentBeaconRoot, target.StateRoot)
		})
	}
}

// A backend that does not catch up must not hold the consumer. The claim goes to the delayed retry.
func TestWaitGivesUpOnARootThatDoesNotAppear(t *testing.T) {
	defer func(wait time.Duration) { etnaRootWait = wait }(etnaRootWait)

	etnaRootWait = time.Millisecond

	p, d := etnaFixture()
	p.headerSyncIntervalSeconds = 0
	p.destEthClient = &laggingDestination{etnaDestination: d, blockTime: 4, interval: 2, lag: 1 << 20}

	ctx, cancel := context.WithTimeout(t.Context(), time.Second)
	defer cancel()

	_, err := p.waitHeaderSynced(ctx, testAnchor)
	require.ErrorIs(t, err, proof.ErrProofUnavailable)
	assert.True(t, isTransientProcessMessageError(err))
}

// scriptedDestination answers the head read and getStateRoot with scripted errors before it falls
// back to etnaDestination. Calls count from one.
type scriptedDestination struct {
	*etnaDestination
	head, root   func(ctx context.Context, call int) error
	heads, roots int
}

func (d *scriptedDestination) HeaderByNumber(ctx context.Context, n *big.Int) (*types.Header, error) {
	d.heads++

	if d.head != nil {
		if err := d.head(ctx, d.heads); err != nil {
			return nil, err
		}
	}

	return d.etnaDestination.HeaderByNumber(ctx, n)
}

func (d *scriptedDestination) CallContract(ctx context.Context, msg ethereum.CallMsg, n *big.Int) ([]byte, error) {
	if common.Bytes2Hex(msg.Data[:4]) == "758db216" && d.root != nil { // getStateRoot(uint64)
		d.roots++

		if err := d.root(ctx, d.roots); err != nil {
			return nil, err
		}
	}

	return d.etnaDestination.CallContract(ctx, msg, n)
}

func noAnswer(ctx context.Context) error {
	<-ctx.Done()

	return ctx.Err()
}

// Once a timestamp is held, the hold ends after etnaRootWait whatever the destination does, so a
// claim cannot keep its consumer.
func TestWaitEndsTheHoldOnTime(t *testing.T) {
	missing := signalProofRevert("0xf297591c") // SS_CHECKPOINT_NOT_FOUND()

	for _, tc := range []struct {
		name  string
		poll  int64
		reply func(context.Context) error
	}{
		{"HTTP 503", 2, func(context.Context) error { return rpc.HTTPError{StatusCode: 503} }},
		{"no answer", 2, noAnswer},
		{"missing, 7s poll", 7, func(context.Context) error { return missing }},
		{"missing, 60s poll", 60, func(context.Context) error { return missing }},
	} {
		t.Run(tc.name, func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				p, d := etnaFixture()
				p.headerSyncIntervalSeconds = tc.poll
				p.destEthClient = &scriptedDestination{etnaDestination: d, root: func(ctx context.Context, call int) error {
					if call == 1 {
						return missing
					}

					return tc.reply(ctx)
				}}

				ctx, cancel := context.WithTimeout(t.Context(), 2*time.Minute)
				defer cancel()

				start := time.Now()
				_, err := p.waitHeaderSynced(ctx, testAnchor)
				require.ErrorIs(t, err, proof.ErrProofUnavailable)
				assert.LessOrEqual(t, time.Since(start), etnaRootWait)
			})
		})
	}
}

// A head read that never returns is abandoned after ETH_CLIENT_TIMEOUT, so the next poll can reach
// a backend that answers.
func TestWaitAbandonsAHeadReadThatDoesNotReturn(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		p, d := etnaFixture()
		p.destEthClient = &scriptedDestination{etnaDestination: d, head: func(ctx context.Context, call int) error {
			if call == 1 {
				return noAnswer(ctx)
			}

			return nil
		}}

		ctx, cancel := context.WithTimeout(t.Context(), 2*time.Minute)
		defer cancel()

		target, err := p.waitHeaderSynced(ctx, testAnchor)
		require.NoError(t, err)
		assert.Equal(t, *d.head.ParentBeaconRoot, target.StateRoot)
	})
}

func TestWaitRejectsUnavailableRoots(t *testing.T) {
	for name, change := range map[string]func(*etnaDestination){
		"old namespace":    func(d *etnaDestination) { d.head.ParentBeaconRoot, d.root = nil, nil },
		"unreadable root":  func(d *etnaDestination) { d.root = nil },
		"different root":   func(d *etnaDestination) { d.root = common.HexToHash("0x12").Bytes() },
		"wrong layout":     func(d *etnaDestination) { d.head.Extra = d.head.Extra[:13] },
		"wrong percentage": func(d *etnaDestination) { d.head.Extra[0] = 99 },
		"anchor behind":    func(d *etnaDestination) { d.head.Extra[12]-- },
		"RPC failure":      func(d *etnaDestination) { d.flagErr = errors.New("connection lost") },
		"invalid flag":     func(d *etnaDestination) { d.flag = common.HexToHash("0x2").Bytes() },
	} {
		t.Run(name, func(t *testing.T) {
			p, d := etnaFixture()
			change(d)

			ctx, cancel := context.WithTimeout(t.Context(), 20*time.Millisecond)
			defer cancel()

			_, err := p.waitHeaderSynced(ctx, testAnchor)
			require.ErrorIs(t, err, context.DeadlineExceeded)
		})
	}
}

func TestSignalServiceUpgrade(t *testing.T) {
	p, dest := etnaFixture()
	dest.flagErr = errors.New("connection lost")
	_, _, err := p.destSignalService(t.Context())
	require.Error(t, err)

	// A transient read must not mask the next result. A legacy getter is cached.
	dest.flagErr = errors.New("execution reverted")
	_, enabled, err := p.destSignalService(t.Context())
	require.NoError(t, err)
	require.False(t, enabled)

	dest.flagErr = nil
	_, enabled, err = p.destSignalService(t.Context())
	require.NoError(t, err)
	require.False(t, enabled)

	p.destService.until = time.Time{}
	_, enabled, err = p.destSignalService(t.Context())
	require.NoError(t, err)
	require.True(t, enabled)
}
