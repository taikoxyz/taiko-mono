package processor

import (
	"context"
	"math/big"
	"net/http/httptest"
	"testing"
	"time"

	"github.com/ethereum-optimism/optimism/op-service/txmgr"
	"github.com/ethereum/go-ethereum/common/hexutil"
	"github.com/ethereum/go-ethereum/core/types"
	"github.com/ethereum/go-ethereum/crypto"
	"github.com/ethereum/go-ethereum/rpc"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"

	"github.com/taikoxyz/taiko-mono/packages/relayer/pkg/signer"
)

// chainIDAPI answers eth_chainId, the one call txmgr.NewConfig makes.
type chainIDAPI struct{}

func (chainIDAPI) ChainId() *hexutil.Big { return (*hexutil.Big)(big.NewInt(167000)) }

func Test_newTxmgrConfigSendsAsTheProcessorSigner(t *testing.T) {
	server := rpc.NewServer()
	require.NoError(t, server.RegisterName("eth", chainIDAPI{}))
	t.Cleanup(server.Stop)

	httpServer := httptest.NewServer(server)
	t.Cleanup(httpServer.Close)

	key, err := crypto.HexToECDSA(dummyEcdsaKey)
	require.NoError(t, err)

	processorSigner := signer.NewLocal(key)

	cfg, err := newTxmgrConfig(txmgr.CLIConfig{
		L1RPCURL:                  httpServer.URL,
		NetworkTimeout:            time.Second,
		FeeLimitMultiplier:        5,
		ResubmissionTimeout:       time.Second,
		ReceiptQueryInterval:      time.Second,
		TxNotInMempoolTimeout:     time.Second,
		SafeAbortNonceTooLowCount: 3,
	}, processorSigner)
	require.NoError(t, err)
	t.Cleanup(cfg.Backend.Close)

	assert.Equal(t, processorSigner.Address, cfg.From)

	signed, err := cfg.Signer(context.Background(), cfg.From, types.NewTx(&types.DynamicFeeTx{
		ChainID:   cfg.ChainID,
		Gas:       21_000,
		GasFeeCap: big.NewInt(2),
		GasTipCap: big.NewInt(1),
		To:        &cfg.From,
	}))
	require.NoError(t, err)

	sender, err := types.Sender(types.LatestSignerForChainID(cfg.ChainID), signed)
	require.NoError(t, err)
	assert.Equal(t, processorSigner.Address, sender)
}
