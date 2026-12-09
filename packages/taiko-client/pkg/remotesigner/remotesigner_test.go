package remotesigner

import (
	"context"
	"crypto/ecdsa"
	"encoding/base64"
	"fmt"
	"math/big"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"
	"time"

	opcrypto "github.com/ethereum-optimism/optimism/op-service/crypto"
	opsigner "github.com/ethereum-optimism/optimism/op-service/signer"
	optls "github.com/ethereum-optimism/optimism/op-service/tls"
	"github.com/ethereum-optimism/optimism/op-service/txmgr"
	"github.com/ethereum-optimism/optimism/op-service/txmgr/metrics"
	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/common/hexutil"
	"github.com/ethereum/go-ethereum/core/types"
	"github.com/ethereum/go-ethereum/crypto"
	"github.com/ethereum/go-ethereum/crypto/kzg4844"
	"github.com/ethereum/go-ethereum/log"
	"github.com/ethereum/go-ethereum/rpc"
	"github.com/holiman/uint256"
	"github.com/stretchr/testify/require"
)

var testChainID = big.NewInt(1)

// fakeSigner is an in-process remote signer that signs every eth_signTransaction request with key,
// after tamper (when set) edits the request.
type fakeSigner struct {
	key    *ecdsa.PrivateKey
	tamper func(*opsigner.TransactionArgs)
}

func (f *fakeSigner) SignTransaction(args opsigner.TransactionArgs) (hexutil.Bytes, error) {
	if err := args.Check(); err != nil {
		return nil, err
	}
	// Read the calldata from "data", the field name the remote signer contract uses.
	args.Input = nil
	if f.tamper != nil {
		f.tamper(&args)
	}
	data, err := args.ToTransactionData()
	if err != nil {
		return nil, err
	}
	tx, err := types.SignNewTx(f.key, types.LatestSignerForChainID(testChainID), data)
	if err != nil {
		return nil, err
	}
	return tx.MarshalBinary()
}

type fakeHealth struct{}

func (fakeHealth) Status() string { return "ok" }

type fakeL1 struct{}

func (fakeL1) ChainId() *hexutil.Big { return (*hexutil.Big)(testChainID) }

// recordingServer serves a JSON-RPC server over HTTP and records the Authorization header of each request.
type recordingServer struct {
	url string

	mu   sync.Mutex
	auth []string
}

func (s *recordingServer) authHeaders() []string {
	s.mu.Lock()
	defer s.mu.Unlock()
	return append([]string(nil), s.auth...)
}

func startRPCServer(t *testing.T, services map[string]any) *recordingServer {
	t.Helper()
	srv := rpc.NewServer()
	for namespace, service := range services {
		require.NoError(t, srv.RegisterName(namespace, service))
	}
	s := new(recordingServer)
	httpSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		s.mu.Lock()
		s.auth = append(s.auth, r.Header.Get("Authorization"))
		s.mu.Unlock()
		srv.ServeHTTP(w, r)
	}))
	t.Cleanup(httpSrv.Close)
	t.Cleanup(srv.Stop)
	s.url = httpSrv.URL
	return s
}

func startFakeSigner(t *testing.T, f *fakeSigner) *recordingServer {
	return startRPCServer(t, map[string]any{"eth": f, "health": fakeHealth{}})
}

// startFakeMetadata serves ID tokens for audience that expire expiresIn after they are issued, and
// returns a function listing the tokens issued so far.
func startFakeMetadata(t *testing.T, audience string, expiresIn time.Duration) func() []string {
	t.Helper()
	var (
		mu     sync.Mutex
		issued []string
	)
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/computeMetadata/v1/instance/service-accounts/default/identity" ||
			r.URL.Query().Get("audience") != audience ||
			r.URL.Query().Get("format") != "full" ||
			r.Header.Get("Metadata-Flavor") != "Google" {
			http.Error(w, "bad metadata request", http.StatusBadRequest)
			return
		}
		mu.Lock()
		defer mu.Unlock()
		payload := fmt.Sprintf(`{"exp":%d,"n":%d}`, time.Now().Add(expiresIn).Unix(), len(issued))
		token := "eyJhbGciOiJSUzI1NiJ9." + base64.RawURLEncoding.EncodeToString([]byte(payload)) + ".sig"
		issued = append(issued, token)
		_, _ = fmt.Fprint(w, token)
	}))
	t.Cleanup(srv.Close)
	t.Setenv("GCE_METADATA_HOST", strings.TrimPrefix(srv.URL, "http://"))
	return func() []string {
		mu.Lock()
		defer mu.Unlock()
		return append([]string(nil), issued...)
	}
}

func remoteConfig(endpoint string, address common.Address) opsigner.CLIConfig {
	return opsigner.CLIConfig{
		Endpoint:  endpoint,
		Address:   address.Hex(),
		Headers:   http.Header{},
		TLSConfig: optls.CLIConfig{Enabled: false},
	}
}

func newTestSigner(t *testing.T, endpoint string, address common.Address, audience string) *signer {
	t.Helper()
	s, err := newSigner(log.Root(), remoteConfig(endpoint, address), audience, testChainID)
	require.NoError(t, err)
	return s
}

func newKey(t *testing.T) (*ecdsa.PrivateKey, common.Address) {
	t.Helper()
	key, err := crypto.GenerateKey()
	require.NoError(t, err)
	return key, crypto.PubkeyToAddress(key.PublicKey)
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
	remote := newTestSigner(t, startFakeSigner(t, &fakeSigner{key: key}).url, address, "")
	local := opcrypto.PrivateKeySignerFn(key, testChainID)

	for name, tx := range map[string]*types.Transaction{"eip1559": dynamicFeeTx(), "eip4844": blobTx()} {
		t.Run(name, func(t *testing.T) {
			want, err := local(address, tx)
			require.NoError(t, err)
			got, err := remote.signTransaction(context.Background(), address, tx)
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
			remote := newTestSigner(t, startFakeSigner(t, fake).url, address, "")
			for _, tx := range []*types.Transaction{dynamicFeeTx(), blobTx()} {
				_, err := remote.signTransaction(context.Background(), address, tx)
				require.Error(t, err)
			}
		})
	}
}

func TestSignTransactionIDTokenAuth(t *testing.T) {
	key, address := newKey(t)

	t.Run("audience set", func(t *testing.T) {
		const audience = "https://signer.example.com"
		issued := startFakeMetadata(t, audience, time.Hour)
		server := startFakeSigner(t, &fakeSigner{key: key})
		remote := newTestSigner(t, server.url, address, audience)

		for range 2 {
			_, err := remote.signTransaction(context.Background(), address, dynamicFeeTx())
			require.NoError(t, err)
		}
		tokens := issued()
		require.Len(t, tokens, 1)
		require.Equal(t, []string{"Bearer " + tokens[0], "Bearer " + tokens[0]}, server.authHeaders())
	})

	t.Run("no audience", func(t *testing.T) {
		server := startFakeSigner(t, &fakeSigner{key: key})
		remote := newTestSigner(t, server.url, address, "")

		_, err := remote.signTransaction(context.Background(), address, dynamicFeeTx())
		require.NoError(t, err)
		require.Equal(t, []string{""}, server.authHeaders())
	})
}

func TestIDTokenRefreshedNearExpiry(t *testing.T) {
	const audience = "https://signer.example.com"
	issued := startFakeMetadata(t, audience, 4*time.Minute)
	source := newIDTokenSource(audience)

	var headers []string
	for range 2 {
		h := http.Header{}
		require.NoError(t, source.setAuthHeader(h))
		headers = append(headers, h.Get("Authorization"))
	}
	tokens := issued()
	require.Len(t, tokens, 2)
	require.Equal(t, []string{"Bearer " + tokens[0], "Bearer " + tokens[1]}, headers)
}

func TestNewTxManagerSignsAsConfiguredAddress(t *testing.T) {
	key, address := newKey(t)
	l1 := startRPCServer(t, map[string]any{"eth": fakeL1{}})
	signerServer := startFakeSigner(t, &fakeSigner{key: key})

	cfg := txmgr.CLIConfig{
		L1RPCURL:                  l1.url,
		SignerCLIConfig:           remoteConfig(signerServer.url, address),
		SafeAbortNonceTooLowCount: txmgr.DefaultBatcherFlagValues.SafeAbortNonceTooLowCount,
		FeeLimitMultiplier:        txmgr.DefaultBatcherFlagValues.FeeLimitMultiplier,
		FeeLimitThresholdGwei:     txmgr.DefaultBatcherFlagValues.FeeLimitThresholdGwei,
		MinBaseFeeGwei:            txmgr.DefaultBatcherFlagValues.MinBaseFeeGwei,
		MinTipCapGwei:             txmgr.DefaultBatcherFlagValues.MinTipCapGwei,
		ResubmissionTimeout:       txmgr.DefaultBatcherFlagValues.ResubmissionTimeout,
		ReceiptQueryInterval:      time.Second,
		NetworkTimeout:            txmgr.DefaultBatcherFlagValues.NetworkTimeout,
		TxNotInMempoolTimeout:     txmgr.DefaultBatcherFlagValues.TxNotInMempoolTimeout,
	}
	txMgr, err := NewTxManager(context.Background(), "test", log.Root(), new(metrics.NoopTxMetrics), cfg, "")
	require.NoError(t, err)
	require.Equal(t, address, txMgr.From())
	// The startup health_status check reached the signer.
	require.Len(t, signerServer.authHeaders(), 1)
}
