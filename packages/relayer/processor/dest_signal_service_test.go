package processor

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"math/big"
	"testing"
	"time"

	"github.com/ethereum/go-ethereum"
	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/params"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"

	"github.com/taikoxyz/taiko-mono/packages/relayer/pkg/mock"
)

var (
	testDestBridge    = common.HexToAddress("0x100")
	testSignalService = common.HexToAddress("0x200")
)

// etnaRPC serves the destination contract reads: the Bridge's signalService(), the SignalService's
// usesBeaconRoots() and getCheckpoint(uint48), and EIP-4788. By default the SignalService uses
// EIP-4788 and can read every checkpoint.
type etnaRPC struct {
	mock.EthClient
	// bridgeErr fails Bridge.signalService().
	bridgeErr error
	// flagWord and flagErr, when set, replace the usesBeaconRoots() result.
	flagWord  []byte
	flagErr   error
	flagCalls int
	// checkpoints, when set, lists the checkpoints the SignalService can read; the others revert.
	checkpoints     map[uint64]bool
	checkpointWord  []byte
	checkpointErr   error
	checkpointCalls []uint64
	verifySignal    func([]byte) error
	beaconWord      []byte
	roots           map[uint64]common.Hash
}

func (c *etnaRPC) CallContract(_ context.Context, msg ethereum.CallMsg, number *big.Int) ([]byte, error) {
	if number != nil || msg.To == nil {
		return nil, errors.New("expected an eth_call at latest to a contract")
	}

	switch *msg.To {
	case testDestBridge:
		if common.Bytes2Hex(msg.Data) != "62d09453" {
			return nil, fmt.Errorf("unexpected Bridge calldata: %x", msg.Data)
		}

		if c.bridgeErr != nil {
			return nil, c.bridgeErr
		}

		return common.BytesToHash(testSignalService[:]).Bytes(), nil
	case testSignalService:
		return c.callSignalService(msg.Data)
	case params.BeaconRootsAddress:
		if len(msg.Data) != 32 {
			return nil, fmt.Errorf("unexpected EIP-4788 calldata length: %d", len(msg.Data))
		}

		timestamp := common.Hash(msg.Data).Big()
		if !timestamp.IsUint64() {
			return nil, errors.New("unexpected EIP-4788 timestamp")
		}

		if c.beaconWord != nil {
			return c.beaconWord, nil
		}

		root, ok := c.roots[timestamp.Uint64()]
		if !ok {
			return nil, errors.New("execution reverted")
		}

		return root[:], nil
	default:
		return nil, fmt.Errorf("unexpected contract address: %s", msg.To)
	}
}

func (c *etnaRPC) callSignalService(data []byte) ([]byte, error) {
	switch {
	case c.verifySignal != nil && bytes.HasPrefix(data, common.FromHex("0xce9d0820")):
		return nil, c.verifySignal(data)
	case common.Bytes2Hex(data) == "4446d266": // usesBeaconRoots()
		c.flagCalls++

		if c.flagErr != nil || c.flagWord != nil {
			return c.flagWord, c.flagErr
		}

		return common.BigToHash(common.Big1).Bytes(), nil
	case len(data) == 36 && common.Bytes2Hex(data[:4]) == "8026b921": // getCheckpoint(uint48)
		blockNumber := new(big.Int).SetBytes(data[4:])
		if !blockNumber.IsUint64() || blockNumber.Uint64() >= 1<<48 {
			return nil, errors.New("unexpected checkpoint height")
		}

		c.checkpointCalls = append(c.checkpointCalls, blockNumber.Uint64())

		if c.checkpointErr != nil || c.checkpointWord != nil {
			return c.checkpointWord, c.checkpointErr
		}

		if c.checkpoints != nil && !c.checkpoints[blockNumber.Uint64()] {
			return nil, errors.New("execution reverted: SS_CHECKPOINT_NOT_FOUND")
		}

		// blockNumber, blockHash (zero, as Etna returns it) and stateRoot.
		checkpoint := common.BigToHash(blockNumber).Bytes()
		checkpoint = append(checkpoint, make([]byte, 32)...)

		return append(checkpoint, common.HexToHash("0x5157").Bytes()...), nil
	default:
		return nil, fmt.Errorf("unexpected SignalService calldata: %x", data)
	}
}

// withClock makes the processor's clock read the returned time, which the test moves with the
// returned function.
func withClock(p *Processor) func(time.Duration) {
	now := time.Unix(1_000_000, 0)
	p.now = func() time.Time { return now }

	return func(d time.Duration) { now = now.Add(d) }
}

// destFixture returns a processor whose destination Bridge and SignalService rpc serves.
func destFixture(rpc *etnaRPC) (*Processor, func(time.Duration)) {
	p := newTestProcessor(false)
	p.destBridgeAddress = testDestBridge
	p.destEthClient = rpc

	return p, withClock(p)
}

func TestDestSignalServiceWithoutADestinationBridgeIsUnknown(t *testing.T) {
	p := newTestProcessor(false)

	signalService, err := p.destSignalService(context.Background())

	require.NoError(t, err)
	assert.Equal(t, destSignalService{}, signalService)
}

func TestDestSignalServiceIsCachedForAMinute(t *testing.T) {
	rpc := &etnaRPC{}
	p, advance := destFixture(rpc)

	for i := 0; i < 3; i++ {
		signalService, err := p.destSignalService(context.Background())

		require.NoError(t, err)
		assert.Equal(t, destSignalService{address: testSignalService, usesBeaconRoots: true}, signalService)
	}

	assert.Equal(t, 1, rpc.flagCalls)

	advance(destSignalServiceCacheTTL - time.Second)

	_, err := p.destSignalService(context.Background())
	require.NoError(t, err)
	assert.Equal(t, 1, rpc.flagCalls)

	advance(time.Second)

	_, err = p.destSignalService(context.Background())
	require.NoError(t, err)
	assert.Equal(t, 2, rpc.flagCalls)
}

func TestDestSignalServiceCachesACheckpointOnlyDestination(t *testing.T) {
	tests := []struct {
		name string
		err  error
		word []byte
	}{
		{name: "SignalService before its Etna upgrade reverts", err: errors.New("execution reverted")},
		{name: "Besu revert", err: errors.New("Execution reverted")},
		{name: "no output", word: []byte{}},
		{name: "L1 SignalService returns false", word: make([]byte, 32)},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			rpc := &etnaRPC{flagErr: tt.err, flagWord: tt.word}
			p, _ := destFixture(rpc)

			for i := 0; i < 2; i++ {
				signalService, err := p.destSignalService(context.Background())

				require.NoError(t, err)
				assert.Equal(t, destSignalService{address: testSignalService}, signalService)
			}

			assert.Equal(t, 1, rpc.flagCalls)
		})
	}
}

func TestDestSignalServiceCachesABridgeWithoutTheGetter(t *testing.T) {
	rpc := &etnaRPC{bridgeErr: errors.New("execution reverted")}
	p, _ := destFixture(rpc)

	signalService, err := p.destSignalService(context.Background())

	require.NoError(t, err)
	assert.Equal(t, destSignalService{}, signalService)
	assert.Zero(t, rpc.flagCalls)
}

func TestDestSignalServiceDoesNotCacheFailedReads(t *testing.T) {
	tests := []struct {
		name     string
		rpc      *etnaRPC
		wantText string
	}{
		{
			name:     "connection refused",
			rpc:      &etnaRPC{flagErr: errors.New("dial tcp: connect: connection refused")},
			wantText: "SignalService.usesBeaconRoots(): dial tcp",
		},
		{
			name:     "timeout",
			rpc:      &etnaRPC{flagErr: fmt.Errorf("Post \"http://l2:8545\": %w", context.DeadlineExceeded)},
			wantText: "context deadline exceeded",
		},
		{
			name:     "EOF",
			rpc:      &etnaRPC{flagErr: fmt.Errorf("Post \"http://l2:8545\": %w", io.EOF)},
			wantText: "EOF",
		},
		{
			name:     "Bridge unreadable",
			rpc:      &etnaRPC{bridgeErr: errors.New("dial tcp: connect: connection refused")},
			wantText: "Bridge.signalService(): dial tcp",
		},
		{
			name:     "not a bool",
			rpc:      &etnaRPC{flagWord: common.BigToHash(common.Big2).Bytes()},
			wantText: "invalid bool",
		},
		{
			name:     "short output",
			rpc:      &etnaRPC{flagWord: []byte{1}},
			wantText: "expected 32 return bytes",
		},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			p, _ := destFixture(tt.rpc)

			for i := 0; i < 2; i++ {
				signalService, err := p.destSignalService(context.Background())

				require.ErrorContains(t, err, tt.wantText)
				assert.Equal(t, destSignalService{}, signalService)
			}

			if tt.rpc.bridgeErr == nil {
				assert.Equal(t, 2, tt.rpc.flagCalls)
			}
		})
	}
}

func TestDestSignalServiceSeesTheEtnaUpgradeAfterTheCacheExpires(t *testing.T) {
	rpc := &etnaRPC{flagErr: errors.New("execution reverted")}
	p, advance := destFixture(rpc)

	signalService, err := p.destSignalService(context.Background())
	require.NoError(t, err)
	assert.False(t, signalService.usesBeaconRoots)

	// The DAO upgrades the SignalService.
	rpc.flagErr = nil

	advance(destSignalServiceCacheTTL)

	signalService, err = p.destSignalService(context.Background())
	require.NoError(t, err)
	assert.True(t, signalService.usesBeaconRoots)
}

func TestHasCheckpoint(t *testing.T) {
	tests := []struct {
		name     string
		rpc      *etnaRPC
		want     bool
		wantText string
	}{
		{name: "readable", rpc: &etnaRPC{}, want: true},
		{
			// Saved before the SignalService moved to its VERSION namespace.
			name: "SS_CHECKPOINT_NOT_FOUND",
			rpc:  &etnaRPC{checkpoints: map[uint64]bool{}},
		},
		{
			name:     "RPC error",
			rpc:      &etnaRPC{checkpointErr: errors.New("dial tcp: connect: connection refused")},
			wantText: "SignalService.getCheckpoint(77): dial tcp",
		},
		{
			name:     "no code",
			rpc:      &etnaRPC{checkpointWord: []byte{}},
			wantText: "expected 96 return bytes, got 0",
		},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			p, _ := destFixture(tt.rpc)

			found, err := p.hasCheckpoint(context.Background(), testSignalService, 77)

			if tt.wantText != "" {
				require.ErrorContains(t, err, tt.wantText)
			} else {
				require.NoError(t, err)
			}

			assert.Equal(t, tt.want, found)
			assert.Equal(t, []uint64{77}, tt.rpc.checkpointCalls)
		})
	}
}
