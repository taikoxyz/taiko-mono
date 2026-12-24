package remotesigner

import (
	"context"
	"math/big"
	"net/http/httptest"
	"path/filepath"
	"sync/atomic"
	"testing"
	"time"

	opcrypto "github.com/ethereum-optimism/optimism/op-service/crypto"
	opsigner "github.com/ethereum-optimism/optimism/op-service/signer"
	"github.com/ethereum-optimism/optimism/op-service/txmgr"
	"github.com/ethereum-optimism/optimism/op-service/txmgr/metrics"
	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/common/hexutil"
	"github.com/ethereum/go-ethereum/core/types"
	"github.com/ethereum/go-ethereum/crypto/kzg4844"
	"github.com/ethereum/go-ethereum/log"
	"github.com/ethereum/go-ethereum/rpc"
	"github.com/holiman/uint256"
	"github.com/stretchr/testify/require"
)

// fakeL1 answers what txmgr asks before it sends a transaction, and counts the transactions it gets.
type fakeL1 struct{ sent atomic.Int32 }

func (*fakeL1) ChainId() *hexutil.Big              { return (*hexutil.Big)(testChainID) }
func (*fakeL1) MaxPriorityFeePerGas() *hexutil.Big { return (*hexutil.Big)(big.NewInt(1)) }
func (*fakeL1) BlobBaseFee() *hexutil.Big          { return (*hexutil.Big)(big.NewInt(1)) }

func (*fakeL1) GetBlockByNumber(rpc.BlockNumber, bool) *types.Header {
	return &types.Header{Number: big.NewInt(1), Difficulty: new(big.Int), BaseFee: big.NewInt(1)}
}

func (*fakeL1) Call(map[string]any, rpc.BlockNumberOrHash) hexutil.Bytes { return nil }

func (*fakeL1) GetTransactionCount(common.Address, rpc.BlockNumberOrHash) hexutil.Uint64 { return 0 }

func (l1 *fakeL1) SendRawTransaction(raw hexutil.Bytes) (common.Hash, error) {
	l1.sent.Add(1)
	tx := new(types.Transaction)
	return tx.Hash(), tx.UnmarshalBinary(raw)
}

func startFakeL1(t *testing.T, l1 *fakeL1) string {
	t.Helper()
	srv := rpc.NewServer()
	require.NoError(t, srv.RegisterName("eth", l1))
	httpSrv := httptest.NewServer(srv)
	t.Cleanup(httpSrv.Close)
	t.Cleanup(srv.Stop)
	return httpSrv.URL
}

func txmgrConfig(t *testing.T, signer opsigner.CLIConfig) txmgr.CLIConfig {
	return txmgr.CLIConfig{
		L1RPCURL:                  startFakeL1(t, new(fakeL1)),
		SignerCLIConfig:           signer,
		SafeAbortNonceTooLowCount: txmgr.DefaultBatcherFlagValues.SafeAbortNonceTooLowCount,
		FeeLimitMultiplier:        txmgr.DefaultBatcherFlagValues.FeeLimitMultiplier,
		FeeLimitThresholdGwei:     txmgr.DefaultBatcherFlagValues.FeeLimitThresholdGwei,
		MinBaseFeeGwei:            txmgr.DefaultBatcherFlagValues.MinBaseFeeGwei,
		MinTipCapGwei:             txmgr.DefaultBatcherFlagValues.MinTipCapGwei,
		ResubmissionTimeout:       txmgr.DefaultBatcherFlagValues.ResubmissionTimeout,
		ReceiptQueryInterval:      time.Second,
		NetworkTimeout:            time.Second,
		TxNotInMempoolTimeout:     txmgr.DefaultBatcherFlagValues.TxNotInMempoolTimeout,
	}
}

// newRemoteSigner builds the signer txmgr uses for a client of server presenting a fresh certificate.
func newRemoteSigner(t *testing.T, server *signerServer, address common.Address) *txmgr.Config {
	t.Helper()
	certFile, keyFile := server.ca.newClientCert(t)
	conf, err := newRemoteConfig(txmgrConfig(t, server.remoteConfig(address, certFile, keyFile)), log.Root())
	require.NoError(t, err)
	return conf
}

// sign calls the signer the way txmgr does, with a context bounded by the network timeout.
func sign(conf *txmgr.Config, tx *types.Transaction) (*types.Transaction, error) {
	ctx, cancel := context.WithTimeout(context.Background(), conf.NetworkTimeout)
	defer cancel()
	return conf.Signer(ctx, conf.From, tx)
}

func dynamicFeeTx() *types.Transaction {
	to := common.HexToAddress("0x00000000000000000000000000000000000000aa")
	return types.NewTx(&types.DynamicFeeTx{
		ChainID:   testChainID,
		Nonce:     7,
		GasTipCap: big.NewInt(2_000_000_000),
		GasFeeCap: big.NewInt(30_000_000_000),
		Gas:       210_000,
		To:        &to,
		Value:     big.NewInt(1),
		Data:      []byte{0xde, 0xad, 0xbe, 0xef},
	})
}

func blobTx() *types.Transaction {
	sidecar := types.NewBlobTxSidecar(
		types.BlobSidecarVersion0,
		[]kzg4844.Blob{{1}},
		[]kzg4844.Commitment{{2}},
		[]kzg4844.Proof{{3}},
	)
	return types.NewTx(&types.BlobTx{
		ChainID:    uint256.MustFromBig(testChainID),
		Nonce:      8,
		GasTipCap:  uint256.NewInt(2_000_000_000),
		GasFeeCap:  uint256.NewInt(30_000_000_000),
		Gas:        210_000,
		To:         common.HexToAddress("0x00000000000000000000000000000000000000bb"),
		Value:      uint256.NewInt(0),
		Data:       []byte{0xca, 0xfe},
		BlobFeeCap: uint256.NewInt(1_000_000_000),
		BlobHashes: sidecar.BlobHashes(),
		Sidecar:    sidecar,
	})
}

func TestSignTransactionMatchesLocalKey(t *testing.T) {
	key, address := newKey(t)
	remote := newRemoteSigner(t, startSignerServer(t, newTestCA(t), &fakeSigner{key: key}), address)
	local := opcrypto.PrivateKeySignerFn(key, testChainID)

	for name, tx := range map[string]*types.Transaction{"eip1559": dynamicFeeTx(), "eip4844": blobTx()} {
		t.Run(name, func(t *testing.T) {
			want, err := local(address, tx)
			require.NoError(t, err)
			got, err := sign(remote, tx)
			require.NoError(t, err)

			wantBytes, err := want.MarshalBinary()
			require.NoError(t, err)
			gotBytes, err := got.MarshalBinary()
			require.NoError(t, err)
			require.Equal(t, wantBytes, gotBytes)
		})
	}
}

func TestSignTransactionRejectsMismatchedResponse(t *testing.T) {
	key, address := newKey(t)
	otherKey, _ := newKey(t)

	for name, fake := range map[string]*fakeSigner{
		"different sender": {key: otherKey},
		"different fields": {key: key, tamper: func(args *opsigner.TransactionArgs) {
			nonce := *args.Nonce + 1
			args.Nonce = &nonce
		}},
	} {
		t.Run(name, func(t *testing.T) {
			remote := newRemoteSigner(t, startSignerServer(t, newTestCA(t), fake), address)
			for _, tx := range []*types.Transaction{dynamicFeeTx(), blobTx()} {
				_, err := sign(remote, tx)
				require.Error(t, err)
			}
		})
	}
}

func TestRemoteSignerNeedsTrustedClientCertificate(t *testing.T) {
	key, address := newKey(t)
	server := startSignerServer(t, newTestCA(t), &fakeSigner{key: key})

	t.Run("no client certificate", func(t *testing.T) {
		dir := t.TempDir()
		certFile, keyFile := filepath.Join(dir, "missing.crt"), filepath.Join(dir, "missing.key")
		_, err := newRemoteConfig(txmgrConfig(t, server.remoteConfig(address, certFile, keyFile)), log.Root())
		require.ErrorContains(t, err, "load remote signer client certificate")
	})

	t.Run("certificate from another CA", func(t *testing.T) {
		certFile, keyFile := newTestCA(t).newClientCert(t)
		_, err := newRemoteConfig(txmgrConfig(t, server.remoteConfig(address, certFile, keyFile)), log.Root())
		require.ErrorContains(t, err, "failed to create the signer client")
	})
}

func TestRemoteSignerPresentsRotatedCertificate(t *testing.T) {
	key, address := newKey(t)
	ca := newTestCA(t)
	server := startSignerServer(t, ca, &fakeSigner{key: key})
	dir := t.TempDir()
	certFile, keyFile := filepath.Join(dir, "tls.crt"), filepath.Join(dir, "tls.key")
	first := ca.issue(t, certFile, keyFile, "client")
	remote, err := newRemoteConfig(txmgrConfig(t, server.remoteConfig(address, certFile, keyFile)), log.Root())
	require.NoError(t, err)

	_, err = sign(remote, dynamicFeeTx())
	require.NoError(t, err)
	require.Equal(t, first, server.lastSerial())

	rotated := ca.issue(t, certFile, keyFile, "client")
	require.Eventually(t, func() bool {
		_, err := sign(remote, dynamicFeeTx())
		return err == nil && server.lastSerial().Cmp(rotated) == 0
	}, 15*time.Second, 250*time.Millisecond)
}

func TestRemoteSignerCallsHaveDeadline(t *testing.T) {
	key, address := newKey(t)

	t.Run("signing", func(t *testing.T) {
		server := startSignerServer(t, newTestCA(t), &fakeSigner{key: key})
		remote := newRemoteSigner(t, server, address)
		server.hang.Store(true)

		err := returnsWithin(t, remote.NetworkTimeout+time.Second, func() error {
			_, err := sign(remote, dynamicFeeTx())
			return err
		})
		require.ErrorIs(t, err, context.DeadlineExceeded)
	})

	t.Run("startup health_status", func(t *testing.T) {
		server := startSignerServer(t, newTestCA(t), &fakeSigner{key: key})
		server.hang.Store(true)
		certFile, keyFile := server.ca.newClientCert(t)

		// op-service's signer client gives health_status 3 seconds.
		err := returnsWithin(t, 5*time.Second, func() error {
			_, err := newRemoteConfig(txmgrConfig(t, server.remoteConfig(address, certFile, keyFile)), log.Root())
			return err
		})
		require.ErrorIs(t, err, context.DeadlineExceeded)
	})
}

func TestNewTxManagerSignsAsConfiguredAddress(t *testing.T) {
	key, address := newKey(t)
	fake := &fakeSigner{key: key}
	server := startSignerServer(t, newTestCA(t), fake)
	certFile, keyFile := server.ca.newClientCert(t)

	txMgr, err := NewTxManager(
		"test",
		log.Root(),
		new(metrics.NoopTxMetrics),
		txmgrConfig(t, server.remoteConfig(address, certFile, keyFile)),
	)
	require.NoError(t, err)
	require.Equal(t, address, txMgr.From())
	require.EqualValues(t, 1, fake.health.Load())
}

func TestTxManagerNeverSendsMismatchedTransaction(t *testing.T) {
	key, address := newKey(t)
	var asked atomic.Bool
	fake := &fakeSigner{key: key, tamper: func(args *opsigner.TransactionArgs) {
		asked.Store(true)
		nonce := *args.Nonce + 1
		args.Nonce = &nonce
	}}
	server := startSignerServer(t, newTestCA(t), fake)
	certFile, keyFile := server.ca.newClientCert(t)
	l1 := new(fakeL1)
	cfg := txmgrConfig(t, server.remoteConfig(address, certFile, keyFile))
	cfg.L1RPCURL = startFakeL1(t, l1)
	txMgr, err := NewTxManager("test", log.Root(), new(metrics.NoopTxMetrics), cfg)
	require.NoError(t, err)

	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	_, err = txMgr.Send(ctx, txmgr.TxCandidate{To: &address, GasLimit: 21_000})
	require.Error(t, err)
	require.True(t, asked.Load())
	require.Zero(t, l1.sent.Load())
}
