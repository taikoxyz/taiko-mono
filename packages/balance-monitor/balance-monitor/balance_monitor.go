package balanceMonitor

import (
	"context"
	"errors"
	"fmt"
	"log/slog"
	"math"
	"math/big"
	"strings"
	"sync"
	"time"

	"github.com/ethereum/go-ethereum/accounts/abi"
	"github.com/ethereum/go-ethereum/accounts/abi/bind"
	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/ethclient"
	"github.com/prometheus/client_golang/prometheus"
	"github.com/urfave/cli/v2"
)

// defaultCheckTimeout bounds each balance check. An address has three checks (L1 ETH, L2 ETH and
// ERC-20), so one address takes at most 30 seconds per tick.
const defaultCheckTimeout = 10 * time.Second

type BalanceMonitor struct {
	l1EthClient        *ethclient.Client
	l2EthClient        *ethclient.Client
	addresses          []common.Address
	erc20Addresses     []common.Address
	interval           time.Duration
	checkTimeout       time.Duration
	erc20DecimalsCache map[tokenDecimalsKey]uint8
	ctx                context.Context
	wg                 sync.WaitGroup
}

type tokenDecimalsKey struct {
	chain   string
	address common.Address
}

// InitFromCli inits a new Indexer from command line or environment variables.
func (b *BalanceMonitor) InitFromCli(ctx context.Context, c *cli.Context) error {
	cfg, err := NewConfigFromCliContext(c)
	if err != nil {
		return err
	}

	return InitFromConfig(ctx, b, cfg)
}

func InitFromConfig(ctx context.Context, b *BalanceMonitor, cfg *Config) (err error) {
	l1EthClient, err := ethclient.Dial(cfg.L1RPCUrl)
	if err != nil {
		return err
	}

	l2EthClient, err := ethclient.Dial(cfg.L2RPCUrl)
	if err != nil {
		return err
	}

	b.l1EthClient = l1EthClient
	b.l2EthClient = l2EthClient
	b.addresses = cfg.Addresses
	b.erc20Addresses = cfg.ERC20Addresses
	b.interval = cfg.Interval
	b.checkTimeout = defaultCheckTimeout
	b.erc20DecimalsCache = make(map[tokenDecimalsKey]uint8)
	b.ctx = ctx

	return nil
}

func (b *BalanceMonitor) Name() string {
	return "BalanceMonitor"
}

func (b *BalanceMonitor) Close(ctx context.Context) {
	// Wait for the background event loop to exit before closing the RPC
	// clients, so we never close a client that the loop is still using.
	b.wg.Wait()

	if b.l1EthClient != nil {
		b.l1EthClient.Close()
	}
	if b.l2EthClient != nil {
		b.l2EthClient.Close()
	}
}

// Start launches the balance-checking loop in a background goroutine and returns
// immediately. The previous implementation ran the loop on the caller's
// goroutine and only returned once the context was cancelled, which deadlocked
// graceful shutdown: the CLI wrapper registers signal handling and the deferred
// Close only after Start returns, but Start could only return after that same
// Close cancelled the context.
func (b *BalanceMonitor) Start() error {
	b.wg.Add(1)
	go b.eventLoop()

	return nil
}

func (b *BalanceMonitor) eventLoop() {
	defer b.wg.Done()

	ticker := time.NewTicker(b.interval)
	defer ticker.Stop()

	for {
		select {
		case <-b.ctx.Done():
			return
		case <-ticker.C:
			for _, address := range b.addresses {
				// Each check sets its own timeout, so an RPC that hangs cannot use up the time of the
				// checks after it.
				b.checkEthBalance(b.ctx, b.l1EthClient, l1EthBalanceGauge, "L1", address)
				b.checkEthBalance(b.ctx, b.l2EthClient, l2EthBalanceGauge, "L2", address)
				b.checkErc20Balances(b.ctx, address)
			}
		}
	}
}

// checkErc20Balances sets the ERC-20 gauge of an address to the sum of its L1 and L2 token
// balances. If a balanceOf call fails, the gauge keeps its last value, as the ETH gauges do, so an
// RPC error is not reported as a balance drop. A token with no contract on a chain counts as zero
// there, because one ERC20_ADDRESSES list is used for both chains.
func (b *BalanceMonitor) checkErc20Balances(ctx context.Context, address common.Address) {
	ctx, cancel := context.WithTimeout(ctx, b.checkTimeout)
	defer cancel()

	var balance float64
	for _, tokenAddress := range b.erc20Addresses {
		l1Balance, err := b.checkErc20Balance(ctx, b.l1EthClient, "L1", tokenAddress, address)
		if err != nil {
			return
		}
		l2Balance, err := b.checkErc20Balance(ctx, b.l2EthClient, "L2", tokenAddress, address)
		if err != nil {
			return
		}
		balance += l1Balance + l2Balance
	}
	l1Erc20BalanceGauge.WithLabelValues(address.Hex()).Set(balance)
	slog.Info("ERC-20 Balance", "address", address.Hex(), "balance", balance)
}

func (b *BalanceMonitor) checkEthBalance(ctx context.Context, client *ethclient.Client, gauge *prometheus.GaugeVec, clientLabel string, address common.Address) {
	ctx, cancel := context.WithTimeout(ctx, b.checkTimeout)
	defer cancel()

	balance, err := b.getEthBalance(ctx, client, address)
	if err != nil {
		slog.Warn(fmt.Sprintf("Failed to get %s ETH balance for address", clientLabel), "address", address.Hex(), "error", err)
		return
	}
	balanceFloat, _ := new(big.Float).Quo(new(big.Float).SetInt(balance), big.NewFloat(1e18)).Float64()
	gauge.WithLabelValues(address.Hex()).Set(balanceFloat)
	slog.Info(fmt.Sprintf("%s ETH Balance", clientLabel), "address", address.Hex(), "balance", balanceFloat)
}

func (b *BalanceMonitor) checkErc20Balance(ctx context.Context, client *ethclient.Client, clientLabel string, tokenAddress, holderAddress common.Address) (float64, error) {
	tokenBalance, err := b.getErc20Balance(ctx, client, tokenAddress, holderAddress)
	if errors.Is(err, bind.ErrNoCode) {
		slog.Info(fmt.Sprintf("No %s ERC-20 contract at token address, counting its balance as 0", clientLabel), "address", holderAddress.Hex(), "tokenAddress", tokenAddress.Hex())
		return 0, nil
	}
	if err != nil {
		slog.Warn(fmt.Sprintf("Failed to get %s ERC-20 balance for address", clientLabel), "address", holderAddress.Hex(), "tokenAddress", tokenAddress.Hex(), "error", err)
		return 0, err
	}
	tokenDecimals := b.getCachedErc20Decimals(ctx, client, clientLabel, tokenAddress)
	tokenBalanceFloat, _ := new(big.Float).Quo(new(big.Float).SetInt(tokenBalance), big.NewFloat(math.Pow(10, float64(tokenDecimals)))).Float64()

	// Plain ERC-20 tokens have no bondBalanceOf, so a failed call counts as no bonded balance.
	var tokenBondBalanceFloat float64 = 0
	tokenBondBalance, err := b.getErc20BondBalance(ctx, client, tokenAddress, holderAddress)
	if err != nil {
		slog.Warn(fmt.Sprintf("Failed to get %s ERC-20 bond balance for address", clientLabel), "address", holderAddress.Hex(), "tokenAddress", tokenAddress.Hex(), "error", err)
		tokenBondBalanceFloat = 0
	} else {
		tokenBondBalanceFloat, _ = new(big.Float).Quo(new(big.Float).SetInt(tokenBondBalance), big.NewFloat(math.Pow(10, float64(tokenDecimals)))).Float64()
	}

	balance := tokenBalanceFloat + tokenBondBalanceFloat
	slog.Info(fmt.Sprintf("%s ERC-20 Balance", clientLabel), "tokenAddress", tokenAddress.Hex(), "address", holderAddress.Hex(), "balance", balance)
	return balance, nil
}

func (b *BalanceMonitor) getCachedErc20Decimals(ctx context.Context, client *ethclient.Client, clientLabel string, tokenAddress common.Address) uint8 {
	// Token decimals can differ for the same address on different chains.
	cacheKey := tokenDecimalsKey{chain: clientLabel, address: tokenAddress}
	tokenDecimals, ok := b.erc20DecimalsCache[cacheKey]
	if !ok {
		// If not in the cache, fetch the decimals from the contract
		var err error
		tokenDecimals, err = b.getErc20Decimals(ctx, client, tokenAddress)
		if err != nil {
			slog.Warn(fmt.Sprintf("Failed to get %s ERC-20 decimals for token. Use default value: 18", clientLabel), "tokenAddress", tokenAddress.Hex(), "error", err)
			return 18
		}
		// Only cache successful lookups so failures can be retried.
		b.erc20DecimalsCache[cacheKey] = tokenDecimals
	}
	return tokenDecimals
}

const erc20BalanceOfABI = `[{"constant":true,"inputs":[{"name":"_owner","type":"address"}],"name":"balanceOf","outputs":[{"name":"balance","type":"uint256"}],"type":"function"},{"constant":true,"inputs":[],"name":"decimals","outputs":[{"name":"","type":"uint8"}],"type":"function"}]`
const erc20BondBalanceOfABI = `[{"constant":true,"inputs":[{"name":"_user","type":"address"}],"name":"bondBalanceOf","outputs":[{"name":"balance","type":"uint256"}],"type":"function"},{"constant":true,"inputs":[],"name":"decimals","outputs":[{"name":"","type":"uint8"}],"type":"function"}]`

type ERC20 interface {
	BalanceOf(opts *bind.CallOpts, account common.Address) (*big.Int, error)
}

func (b *BalanceMonitor) getEthBalance(ctx context.Context, client *ethclient.Client, address common.Address) (*big.Int, error) {
	balance, err := client.BalanceAt(ctx, address, nil)
	if err != nil {
		return nil, err
	}

	return balance, nil
}

func (b *BalanceMonitor) getTokenBalance(ctx context.Context, client *ethclient.Client, tokenAddress, holderAddress common.Address, methodName string, abiDef string) (*big.Int, error) {
	parsedABI, err := abi.JSON(strings.NewReader(abiDef))
	if err != nil {
		return nil, err
	}

	tokenContract := bind.NewBoundContract(tokenAddress, parsedABI, client, client, client)

	var result []interface{}
	err = tokenContract.Call(&bind.CallOpts{
		Context: ctx,
	}, &result, methodName, holderAddress)

	if err != nil {
		return nil, err
	}

	if len(result) == 0 {
		return nil, fmt.Errorf("no result from token contract call")
	}

	balance, ok := result[0].(*big.Int)
	if !ok {
		if val, ok := result[0].(big.Int); ok {
			return &val, nil
		}
		return nil, fmt.Errorf("unexpected type for balance result: %T", result[0])
	}

	return balance, nil
}

func (b *BalanceMonitor) getErc20Balance(ctx context.Context, client *ethclient.Client, tokenAddress, holderAddress common.Address) (*big.Int, error) {
	return b.getTokenBalance(ctx, client, tokenAddress, holderAddress, "balanceOf", erc20BalanceOfABI)
}

func (b *BalanceMonitor) getErc20BondBalance(ctx context.Context, client *ethclient.Client, tokenAddress, holderAddress common.Address) (*big.Int, error) {
	return b.getTokenBalance(ctx, client, tokenAddress, holderAddress, "bondBalanceOf", erc20BondBalanceOfABI)
}

func (b *BalanceMonitor) getErc20Decimals(ctx context.Context, client *ethclient.Client, tokenAddress common.Address) (uint8, error) {
	parsedABI, err := abi.JSON(strings.NewReader(erc20BalanceOfABI))
	if err != nil {
		return 0, err
	}

	tokenContract := bind.NewBoundContract(tokenAddress, parsedABI, client, client, client)

	var result []interface{}
	err = tokenContract.Call(&bind.CallOpts{
		Context: ctx,
	}, &result, "decimals")

	if err != nil {
		return 0, err
	}

	if len(result) == 0 {
		return 0, fmt.Errorf("no result from token contract call")
	}

	decimals, ok := result[0].(uint8)
	if !ok {
		return 0, fmt.Errorf("unexpected type for decimals result")
	}

	return decimals, nil
}
