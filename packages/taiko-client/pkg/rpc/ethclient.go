package rpc

import (
	"context"
	"math/big"
	"net/http"
	"strings"
	"time"

	"github.com/ethereum-optimism/optimism/op-service/eth"
	"github.com/ethereum/go-ethereum"
	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/core/types"
	"github.com/ethereum/go-ethereum/ethclient"
	"github.com/ethereum/go-ethereum/rpc"

	"github.com/taikoxyz/taiko-mono/packages/taiko-client/internal/metrics"
)

// isHTTPEndpoint reports whether the given RPC URL uses an HTTP transport.
// WebSocket endpoints (ws://, wss://) return false; everything else returns true,
// because go-ethereum's rpc.DialOptions falls back to HTTP for any non-ws scheme.
func isHTTPEndpoint(rawURL string) bool {
	lower := strings.ToLower(rawURL)
	return !strings.HasPrefix(lower, "ws://") && !strings.HasPrefix(lower, "wss://")
}

const (
	statusSuccess = "success"
	statusError   = "error"
)

func recordRPCMetrics(method, endpoint string, start time.Time, err error) {
	duration := time.Since(start).Seconds()
	status := statusSuccess
	if err != nil {
		status = statusError
		errorType, _, _ := strings.Cut(err.Error(), ":")
		metrics.RPCCallErrorsCounter.WithLabelValues(method, endpoint, errorType).Inc()
	}

	metrics.RPCCallsCounter.WithLabelValues(method, endpoint, status).Inc()
	metrics.RPCCallDurationHistogram.WithLabelValues(method, endpoint).Observe(duration)
}

// withMetrics runs one eth client call with the default timeout and records its metrics.
func withMetrics[T any](
	ctx context.Context, c *EthClient, method string, call func(context.Context) (T, error),
) (T, error) {
	start := time.Now()
	ctx, cancel := CtxWithTimeoutOrDefault(ctx, c.timeout)
	defer cancel()

	result, err := call(ctx)
	recordRPCMetrics(method, c.rpcURL, start, err)
	return result, err
}

type ethClient struct {
	*ethclient.Client
}

// EthClient is a wrapper for go-ethereum eth client with a timeout attached.
type EthClient struct {
	ChainID *big.Int

	*rpc.Client
	*ethClient

	timeout time.Duration
	rpcURL  string
	isHTTP  bool
}

func NewEthClient(ctx context.Context, url string, timeout time.Duration) (*EthClient, error) {
	var timeoutVal = DefaultRpcTimeout
	if timeout != 0 {
		timeoutVal = timeout
	}

	// Create HTTP client with rate-limited transport to handle 429 responses
	httpClient := &http.Client{
		Transport: &RateLimitedTransport{MaxRetries: RateLimitMaxRetries},
	}

	client, err := rpc.DialOptions(ctx, url, rpc.WithHTTPClient(httpClient))
	if err != nil {
		return nil, err
	}

	ethClient := &ethClient{ethclient.NewClient(client)}
	chainID, err := ethClient.ChainID(ctx)
	if err != nil {
		client.Close()
		return nil, err
	}

	return &EthClient{
		ChainID:   chainID,
		Client:    client,
		ethClient: ethClient,
		timeout:   timeoutVal,
		rpcURL:    url,
		isHTTP:    isHTTPEndpoint(url),
	}, nil
}

// IsHTTP reports whether this client uses an HTTP transport (true) or a
// WebSocket transport (false). HTTP-backed clients cannot use eth_subscribe
// and must rely on polling for head/log notifications.
func (c *EthClient) IsHTTP() bool { return c.isHTTP }

func (c *EthClient) CallContext(ctx context.Context, result interface{}, method string, args ...interface{}) error {
	start := time.Now()
	err := c.Client.CallContext(ctx, result, method, args...)
	recordRPCMetrics(method, c.rpcURL, start, err)
	return err
}

func (c *EthClient) BlockByHash(ctx context.Context, hash common.Hash) (*types.Block, error) {
	return withMetrics(ctx, c, "eth_getBlockByHash", func(ctx context.Context) (*types.Block, error) {
		return c.ethClient.BlockByHash(ctx, hash)
	})
}

// BlockByNumber returns a block from the current canonical chain. If number is nil, the
// latest known block is returned.
func (c *EthClient) BlockByNumber(ctx context.Context, number *big.Int) (*types.Block, error) {
	return withMetrics(ctx, c, "eth_getBlockByNumber", func(ctx context.Context) (*types.Block, error) {
		return c.ethClient.BlockByNumber(ctx, number)
	})
}

func (c *EthClient) BlockNumber(ctx context.Context) (uint64, error) {
	return withMetrics(ctx, c, "eth_blockNumber", c.ethClient.BlockNumber)
}

func (c *EthClient) PeerCount(ctx context.Context) (uint64, error) {
	return withMetrics(ctx, c, "net_peerCount", c.ethClient.PeerCount)
}

func (c *EthClient) HeaderByHash(ctx context.Context, hash common.Hash) (*types.Header, error) {
	return withMetrics(ctx, c, "eth_getBlockByHash", func(ctx context.Context) (*types.Header, error) {
		return c.ethClient.HeaderByHash(ctx, hash)
	})
}

// HeaderByNumber returns a block header from the current canonical chain. If number is
// nil, the latest known header is returned.
func (c *EthClient) HeaderByNumber(ctx context.Context, number *big.Int) (*types.Header, error) {
	return withMetrics(ctx, c, "eth_getBlockByNumber", func(ctx context.Context) (*types.Header, error) {
		return c.ethClient.HeaderByNumber(ctx, number)
	})
}

func (c *EthClient) TransactionByHash(
	ctx context.Context,
	hash common.Hash,
) (tx *types.Transaction, isPending bool, err error) {
	start := time.Now()
	ctxWithTimeout, cancel := CtxWithTimeoutOrDefault(ctx, c.timeout)
	defer cancel()

	tx, isPending, err = c.ethClient.TransactionByHash(ctxWithTimeout, hash)
	recordRPCMetrics("eth_getTransactionByHash", c.rpcURL, start, err)
	return tx, isPending, err
}

// SyncProgress retrieves the current progress of the sync algorithm. If there's
// no sync currently running, it returns nil.
func (c *EthClient) SyncProgress(ctx context.Context) (*ethereum.SyncProgress, error) {
	return withMetrics(ctx, c, "eth_syncing", c.ethClient.SyncProgress)
}

// CodeAt returns the contract code of the given account.
// The block number can be nil, in which case the code is taken from the latest known block.
func (c *EthClient) CodeAt(
	ctx context.Context,
	account common.Address,
	blockNumber *big.Int,
) ([]byte, error) {
	return withMetrics(ctx, c, "eth_getCode", func(ctx context.Context) ([]byte, error) {
		return c.ethClient.CodeAt(ctx, account, blockNumber)
	})
}

// CallContract executes a message call transaction, which is directly executed in the VM
// of the node, but never mined into the blockchain.
//
// blockNumber selects the block height at which the call runs. It can be nil, in which
// case the code is taken from the latest known block. Note that state from very old
// blocks might not be available.
func (c *EthClient) CallContract(
	ctx context.Context,
	msg ethereum.CallMsg,
	blockNumber *big.Int,
) ([]byte, error) {
	return withMetrics(ctx, c, "eth_call", func(ctx context.Context) ([]byte, error) {
		return c.ethClient.CallContract(ctx, msg, blockNumber)
	})
}

func (c *EthClient) CallContractAtHash(
	ctx context.Context,
	msg ethereum.CallMsg,
	blockHash common.Hash,
) ([]byte, error) {
	return withMetrics(ctx, c, "eth_call", func(ctx context.Context) ([]byte, error) {
		return c.ethClient.CallContractAtHash(ctx, msg, blockHash)
	})
}

// AnvilGetBlobByHash returns the blob stored by Anvil for the given versioned hash.
func (c *EthClient) AnvilGetBlobByHash(ctx context.Context, hash common.Hash) (*eth.Blob, error) {
	ctxWithTimeout, cancel := CtxWithTimeoutOrDefault(ctx, c.timeout)
	defer cancel()

	var result *eth.Blob
	if err := c.CallContext(ctxWithTimeout, &result, "anvil_getBlobByHash", hash); err != nil {
		return nil, err
	}
	if result == nil {
		return nil, ethereum.NotFound
	}

	return result, nil
}
