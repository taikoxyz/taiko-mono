package balanceMonitor

import (
	"context"
	"encoding/json"
	"io"
	"math/big"
	"net/http"
	"net/http/httptest"
	"testing"
	"time"

	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/common/hexutil"
	"github.com/ethereum/go-ethereum/crypto"
	"github.com/ethereum/go-ethereum/ethclient"
	"github.com/ethereum/go-ethereum/rpc"
	"github.com/prometheus/client_golang/prometheus/testutil"
)

type erc20RPCMock struct {
	decimals         uint8
	decimalsCalls    int
	decimalsFailures int
	balanceOfFails   bool
	// balanceOf is the whole-token balance that balanceOf returns.
	balanceOf int64
	// noCode holds the token addresses that have no contract on this chain.
	noCode map[common.Address]bool
}

func (m *erc20RPCMock) GetCode(_ context.Context, address common.Address, _ json.RawMessage) (hexutil.Bytes, error) {
	if m.noCode[address] {
		return nil, nil
	}
	return hexutil.Bytes{1}, nil
}

func (m *erc20RPCMock) Call(_ context.Context, args json.RawMessage, _ json.RawMessage) (hexutil.Bytes, error) {
	var call struct {
		To    common.Address `json:"to"`
		Data  string         `json:"data"`
		Input string         `json:"input"`
	}
	if err := json.Unmarshal(args, &call); err != nil {
		return nil, err
	}
	if m.noCode[call.To] {
		return nil, nil
	}
	if call.Data == "" {
		call.Data = call.Input
	}
	callData, err := hexutil.Decode(call.Data)
	if err != nil {
		return nil, err
	}
	if len(callData) < 4 {
		return nil, nil
	}

	result := new(big.Int)
	switch {
	case len(callData) == 4:
		m.decimalsCalls++
		if m.decimalsCalls <= m.decimalsFailures {
			return nil, context.DeadlineExceeded
		}
		result.SetUint64(uint64(m.decimals))
	case string(callData[:4]) == string(crypto.Keccak256([]byte("balanceOf(address)"))[:4]):
		if m.balanceOfFails {
			return nil, context.DeadlineExceeded
		}
		result.Exp(big.NewInt(10), new(big.Int).SetUint64(uint64(m.decimals)), nil)
		result.Mul(result, big.NewInt(m.balanceOf))
	case string(callData[:4]) == string(crypto.Keccak256([]byte("bondBalanceOf(address)"))[:4]):
		// The mock has no bonded balance.
	default:
		return nil, nil
	}

	return hexutil.Bytes(result.FillBytes(make([]byte, 32))), nil
}

func newERC20RPCClient(t *testing.T, decimals uint8) (*ethclient.Client, *erc20RPCMock) {
	t.Helper()

	server := rpc.NewServer()
	mock := &erc20RPCMock{decimals: decimals, balanceOf: 1}
	if err := server.RegisterName("eth", mock); err != nil {
		t.Fatalf("failed to register mock RPC API: %v", err)
	}
	t.Cleanup(server.Stop)

	rpcClient := rpc.DialInProc(server)
	t.Cleanup(rpcClient.Close)
	return ethclient.NewClient(rpcClient), mock
}

func mustCheckErc20Balance(t *testing.T, b *BalanceMonitor, client *ethclient.Client, clientLabel string, tokenAddress, holderAddress common.Address) float64 {
	t.Helper()

	balance, err := b.checkErc20Balance(context.Background(), client, clientLabel, tokenAddress, holderAddress)
	if err != nil {
		t.Fatalf("checkErc20Balance(%s) returned error: %v", clientLabel, err)
	}
	return balance
}

// TestCheckErc20BalancesKeepsGaugeOnFailedBalanceOf checks that a failed balanceOf call, from an
// RPC error or from shutdown cancelling the context, leaves the ERC-20 gauge at its last value
// instead of reporting a balance drop.
func TestCheckErc20BalancesKeepsGaugeOnFailedBalanceOf(t *testing.T) {
	for i, tt := range []struct {
		name string
		fail func(cancel context.CancelFunc, l1RPC *erc20RPCMock)
	}{
		{name: "L1 RPC error", fail: func(_ context.CancelFunc, l1RPC *erc20RPCMock) { l1RPC.balanceOfFails = true }},
		{name: "context cancelled", fail: func(cancel context.CancelFunc, _ *erc20RPCMock) { cancel() }},
	} {
		t.Run(tt.name, func(t *testing.T) {
			l1Client, l1RPC := newERC20RPCClient(t, 18)
			l2Client, _ := newERC20RPCClient(t, 18)
			t.Cleanup(l1Client.Close)
			t.Cleanup(l2Client.Close)

			b := &BalanceMonitor{
				l1EthClient:        l1Client,
				l2EthClient:        l2Client,
				checkTimeout:       time.Minute,
				erc20Addresses:     []common.Address{common.HexToAddress("0x00000000000000000000000000000000000000ab")},
				erc20DecimalsCache: make(map[tokenDecimalsKey]uint8),
			}
			// The gauge is global, so each case uses its own holder address.
			holderAddress := common.BigToAddress(big.NewInt(int64(0xcd0 + i)))
			gauge := l1Erc20BalanceGauge.WithLabelValues(holderAddress.Hex())
			ctx, cancel := context.WithCancel(context.Background())
			defer cancel()

			b.checkErc20Balances(ctx, holderAddress)
			if got := testutil.ToFloat64(gauge); got != 2 {
				t.Fatalf("expected L1 + L2 balance of 2, got %v", got)
			}

			tt.fail(cancel, l1RPC)
			b.checkErc20Balances(ctx, holderAddress)
			if got := testutil.ToFloat64(gauge); got != 2 {
				t.Fatalf("expected the gauge to keep 2 after a failed balanceOf, got %v", got)
			}
		})
	}
}

// TestCheckErc20BalancesCountsMissingContractAsZero checks that a token with no contract on one
// chain counts as zero there, so the gauge of a holder with a single-chain token and a dual-chain
// token still follows both balances on every tick.
func TestCheckErc20BalancesCountsMissingContractAsZero(t *testing.T) {
	l1Client, l1RPC := newERC20RPCClient(t, 18)
	l2Client, l2RPC := newERC20RPCClient(t, 18)
	t.Cleanup(l1Client.Close)
	t.Cleanup(l2Client.Close)

	dualChainToken := common.HexToAddress("0x00000000000000000000000000000000000000ab")
	l1OnlyToken := common.HexToAddress("0x00000000000000000000000000000000000000ac")
	l2RPC.noCode = map[common.Address]bool{l1OnlyToken: true}

	b := &BalanceMonitor{
		l1EthClient:        l1Client,
		l2EthClient:        l2Client,
		checkTimeout:       time.Minute,
		erc20Addresses:     []common.Address{dualChainToken, l1OnlyToken},
		erc20DecimalsCache: make(map[tokenDecimalsKey]uint8),
	}
	holderAddress := common.HexToAddress("0x00000000000000000000000000000000000000ce")
	gauge := l1Erc20BalanceGauge.WithLabelValues(holderAddress.Hex())
	gauge.Set(7)

	// Each L1 balance plus the dual-chain token's L2 balance; the L1-only token adds 0 on L2.
	for tick, balanceOf := range []int64{1, 2} {
		l1RPC.balanceOf = balanceOf
		b.checkErc20Balances(context.Background(), holderAddress)
		if got, want := testutil.ToFloat64(gauge), float64(2*balanceOf+1); got != want {
			t.Fatalf("tick %d: expected an ERC-20 balance of %v, got %v", tick+1, want, got)
		}
	}
}

func TestCheckErc20BalanceCachesDecimalsPerChain(t *testing.T) {
	l1Client, l1RPC := newERC20RPCClient(t, 18)
	l2Client, l2RPC := newERC20RPCClient(t, 6)
	t.Cleanup(l1Client.Close)
	t.Cleanup(l2Client.Close)

	b := &BalanceMonitor{erc20DecimalsCache: make(map[tokenDecimalsKey]uint8)}
	tokenAddress := common.HexToAddress("0x00000000000000000000000000000000000000ab")
	holderAddress := common.HexToAddress("0x00000000000000000000000000000000000000cd")

	l1Balance := mustCheckErc20Balance(t, b, l1Client, "L1", tokenAddress, holderAddress)
	l2Balance := mustCheckErc20Balance(t, b, l2Client, "L2", tokenAddress, holderAddress)
	if l1Balance != 1 || l2Balance != 1 {
		t.Fatalf("expected normalized balances of 1 on both chains, got L1=%v L2=%v", l1Balance, l2Balance)
	}
	if l1RPC.decimalsCalls != 1 || l2RPC.decimalsCalls != 1 {
		t.Fatalf("expected decimals to be fetched once per chain, got L1=%d L2=%d", l1RPC.decimalsCalls, l2RPC.decimalsCalls)
	}

	// Rechecking each chain should use its own cached value.
	mustCheckErc20Balance(t, b, l1Client, "L1", tokenAddress, holderAddress)
	mustCheckErc20Balance(t, b, l2Client, "L2", tokenAddress, holderAddress)
	if l1RPC.decimalsCalls != 1 || l2RPC.decimalsCalls != 1 {
		t.Fatalf("expected cached decimals on subsequent checks, got L1=%d L2=%d", l1RPC.decimalsCalls, l2RPC.decimalsCalls)
	}
}

func TestCheckErc20BalanceRetriesDecimalsAfterFailure(t *testing.T) {
	for _, tt := range []struct {
		name            string
		decimals        uint8
		fallbackBalance float64
	}{
		{name: "zero decimals", decimals: 0, fallbackBalance: 1e-18},
		{name: "six decimals", decimals: 6, fallbackBalance: 1e-12},
		{name: "eighteen decimals", decimals: 18, fallbackBalance: 1},
	} {
		t.Run(tt.name, func(t *testing.T) {
			client, mock := newERC20RPCClient(t, tt.decimals)
			t.Cleanup(client.Close)
			mock.decimalsFailures = 1

			b := &BalanceMonitor{erc20DecimalsCache: make(map[tokenDecimalsKey]uint8)}
			tokenAddress := common.HexToAddress("0x00000000000000000000000000000000000000ab")
			holderAddress := common.HexToAddress("0x00000000000000000000000000000000000000cd")
			cacheKey := tokenDecimalsKey{chain: "L1", address: tokenAddress}

			balance := mustCheckErc20Balance(t, b, client, "L1", tokenAddress, holderAddress)
			if balance != tt.fallbackBalance {
				t.Fatalf("expected fallback balance %v, got %v", tt.fallbackBalance, balance)
			}
			if _, ok := b.erc20DecimalsCache[cacheKey]; ok {
				t.Fatal("failed decimals lookup must not populate the cache")
			}
			if mock.decimalsCalls != 1 {
				t.Fatalf("expected one failed decimals call, got %d", mock.decimalsCalls)
			}

			balance = mustCheckErc20Balance(t, b, client, "L1", tokenAddress, holderAddress)
			if balance != 1 {
				t.Fatalf("expected normalized balance of 1 after recovery, got %v", balance)
			}
			if decimals, ok := b.erc20DecimalsCache[cacheKey]; !ok || decimals != tt.decimals {
				t.Fatalf("expected cached decimals %d after recovery, got %d (present: %v)", tt.decimals, decimals, ok)
			}
			if mock.decimalsCalls != 2 {
				t.Fatalf("expected decimals lookup to retry after failure, got %d calls", mock.decimalsCalls)
			}

			balance = mustCheckErc20Balance(t, b, client, "L1", tokenAddress, holderAddress)
			if balance != 1 {
				t.Fatalf("expected normalized balance of 1 from cached decimals, got %v", balance)
			}
			if mock.decimalsCalls != 2 {
				t.Fatalf("expected successful decimals lookup to be cached, got %d calls", mock.decimalsCalls)
			}
		})
	}
}

// TestStartReturnsImmediately proves the fix for the shutdown deadlock: Start
// must return right away and run the check loop in a background goroutine.
//
// Pre-fix, Start ran the loop on the caller's goroutine and only returned once
// the context was cancelled, so the CLI wrapper could never reach its signal
// handling or deferred Close. On the pre-fix code this test times out.
func TestStartReturnsImmediately(t *testing.T) {
	b := &BalanceMonitor{interval: time.Millisecond}
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	b.ctx = ctx

	done := make(chan error, 1)
	go func() { done <- b.Start() }()

	select {
	case err := <-done:
		if err != nil {
			t.Fatalf("Start() returned unexpected error: %v", err)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("Start() blocked; it must return immediately and run the loop in a goroutine")
	}
}

// TestCloseWaitsForEventLoop proves the graceful-shutdown half: after Start,
// Close must block until the background loop exits on context cancellation, so
// the RPC clients are not closed while the loop is still using them.
//
// Pre-fix, Close had no WaitGroup and returned immediately, so the "Close must
// not have returned yet" assertion fails against the original code.
func TestCloseWaitsForEventLoop(t *testing.T) {
	b := &BalanceMonitor{interval: time.Millisecond}
	ctx, cancel := context.WithCancel(context.Background())
	b.ctx = ctx

	if err := b.Start(); err != nil {
		t.Fatalf("Start() returned error: %v", err)
	}

	// Close must block while the event loop is still running.
	closed := make(chan struct{})
	go func() {
		b.Close(context.Background())
		close(closed)
	}()

	select {
	case <-closed:
		t.Fatal("Close() returned before the event loop exited; it must wait for the loop")
	case <-time.After(200 * time.Millisecond):
		// Expected: Close is still waiting.
	}

	// Cancelling the context lets the loop exit, after which Close returns.
	cancel()

	select {
	case <-closed:
	case <-time.After(2 * time.Second):
		t.Fatal("Close() blocked after context cancellation; the loop did not exit")
	}
}

type ethBalanceRPCMock struct{}

func (ethBalanceRPCMock) GetBalance(context.Context, common.Address, string) (*hexutil.Big, error) {
	return (*hexutil.Big)(big.NewInt(1e18)), nil
}

// TestHungL1RPCDoesNotBlockL2EthGauge checks that an L1 RPC that accepts requests but never answers
// does not use up the time of the L2 check, so the L2 ETH gauge still follows the balance.
func TestHungL1RPCDoesNotBlockL2EthGauge(t *testing.T) {
	l1Requested := make(chan struct{}, 1)
	l1Server := httptest.NewServer(http.HandlerFunc(func(_ http.ResponseWriter, r *http.Request) {
		// The server only notices that the client gave up once the body is read.
		_, _ = io.Copy(io.Discard, r.Body)
		select {
		case l1Requested <- struct{}{}:
		default:
		}
		<-r.Context().Done()
	}))
	t.Cleanup(l1Server.Close)

	l2RPC := rpc.NewServer()
	t.Cleanup(l2RPC.Stop)
	if err := l2RPC.RegisterName("eth", ethBalanceRPCMock{}); err != nil {
		t.Fatalf("failed to register mock RPC API: %v", err)
	}
	l2Server := httptest.NewServer(l2RPC)
	t.Cleanup(l2Server.Close)

	ctx, cancel := context.WithCancel(context.Background())
	address := common.HexToAddress("0x00000000000000000000000000000000000000cf")
	b := new(BalanceMonitor)
	if err := InitFromConfig(ctx, b, &Config{
		Addresses: []common.Address{address},
		L1RPCUrl:  l1Server.URL,
		L2RPCUrl:  l2Server.URL,
		Interval:  10 * time.Millisecond,
	}); err != nil {
		t.Fatalf("InitFromConfig() returned error: %v", err)
	}
	b.checkTimeout = 200 * time.Millisecond

	// A stale value from an earlier tick; the L2 RPC now reports 1 ETH.
	gauge := l2EthBalanceGauge.WithLabelValues(address.Hex())
	gauge.Set(5)

	if err := b.Start(); err != nil {
		t.Fatalf("Start() returned error: %v", err)
	}
	t.Cleanup(func() {
		cancel()
		b.Close(context.Background())
	})

	select {
	case <-l1Requested:
	case <-time.After(5 * time.Second):
		t.Fatal("the L1 RPC was not called")
	}
	deadline := time.Now().Add(5 * time.Second)
	for testutil.ToFloat64(gauge) != 1 {
		if time.Now().After(deadline) {
			t.Fatalf("expected the L2 ETH gauge to update to 1 while the L1 RPC hangs, got %v", testutil.ToFloat64(gauge))
		}
		time.Sleep(10 * time.Millisecond)
	}
}
