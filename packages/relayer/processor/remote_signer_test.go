package processor

import (
	"context"
	"crypto/x509"
	"encoding/json"
	"encoding/pem"
	"fmt"
	"math/big"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"testing"

	"github.com/ethereum-optimism/optimism/op-service/retry"
	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/common/hexutil"
	"github.com/ethereum/go-ethereum/core/types"
	"github.com/ethereum/go-ethereum/crypto"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"

	"github.com/taikoxyz/taiko-mono/packages/relayer/pkg/queue"
	"github.com/taikoxyz/taiko-mono/packages/relayer/pkg/signer"
)

// rpcReply writes a JSON-RPC response to the request with id, holding value under key.
func rpcReply(w http.ResponseWriter, id json.RawMessage, key string, value any) {
	w.Header().Set("Content-Type", "application/json")
	_ = json.NewEncoder(w).Encode(map[string]any{"jsonrpc": "2.0", "id": id, key: value})
}

// remoteSignerAnswering returns the processor's real remote signer, connected to a fake signer over
// TLS that answers health_status, so startup succeeds, and answers eth_signTransaction with
// signTx. The fake does not check the client certificate, so the client presents the server's own.
func remoteSignerAnswering(
	t *testing.T,
	address common.Address,
	signTx func(w http.ResponseWriter, id json.RawMessage),
) *signer.Signer {
	t.Helper()

	server := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var request struct {
			ID     json.RawMessage `json:"id"`
			Method string          `json:"method"`
		}

		if err := json.NewDecoder(r.Body).Decode(&request); err != nil {
			http.Error(w, err.Error(), http.StatusBadRequest)
			return
		}

		if request.Method == "health_status" {
			rpcReply(w, request.ID, "result", "")
			return
		}

		signTx(w, request.ID)
	}))
	t.Cleanup(server.Close)

	keyPair := server.TLS.Certificates[0]
	keyDER, err := x509.MarshalPKCS8PrivateKey(keyPair.PrivateKey)
	require.NoError(t, err)

	dir := t.TempDir()
	files := signer.TLSFiles{
		CA:   filepath.Join(dir, "ca.crt"),
		Cert: filepath.Join(dir, "tls.crt"),
		Key:  filepath.Join(dir, "tls.key"),
	}

	for file, block := range map[string]*pem.Block{
		files.CA:   {Type: "CERTIFICATE", Bytes: server.Certificate().Raw},
		files.Cert: {Type: "CERTIFICATE", Bytes: keyPair.Certificate[0]},
		files.Key:  {Type: "PRIVATE KEY", Bytes: keyDER},
	} {
		require.NoError(t, os.WriteFile(file, pem.EncodeToMemory(block), 0o600))
	}

	remote, err := signer.NewRemote(t.Context(), server.URL, address, files)
	require.NoError(t, err)

	return remote
}

// A claim is a value-0 processMessage call to the bridge, so a remote signer that cannot sign it
// says nothing about the claim: the signer is down, misconfigured, or refused under its policy.
// The claim has to wait on the transient queue until the signer is fixed, not go to the
// dead-letter queue, which nothing consumes.
func TestHandleProcessMessageResultParksRemoteSignerFailures(t *testing.T) {
	chainID := big.NewInt(167000)
	address := common.HexToAddress("0x71C7656EC7ab88b098defB751B7401B5f6d8976F")
	bridge := common.HexToAddress("0xC4279588B8dA563D264e286E2ee7CE8c244444d6")
	claim := types.NewTx(&types.DynamicFeeTx{
		ChainID:   chainID,
		Nonce:     3,
		GasTipCap: big.NewInt(1),
		GasFeeCap: big.NewInt(2),
		Gas:       250_000,
		To:        &bridge,
		Data:      common.FromHex("0x2c4c1e5c"),
	})

	otherKey, err := crypto.GenerateKey()
	require.NoError(t, err)

	signedByAnotherKey, err := types.SignTx(claim, types.LatestSignerForChainID(chainID), otherKey)
	require.NoError(t, err)

	signedByAnotherKeyRaw, err := signedByAnotherKey.MarshalBinary()
	require.NoError(t, err)

	rpcError := func(code int, message string) func(http.ResponseWriter, json.RawMessage) {
		return func(w http.ResponseWriter, id json.RawMessage) {
			rpcReply(w, id, "error", map[string]any{"code": code, "message": message})
		}
	}

	httpStatus := func(code int) func(http.ResponseWriter, json.RawMessage) {
		return func(w http.ResponseWriter, _ json.RawMessage) {
			http.Error(w, http.StatusText(code), code)
		}
	}

	tests := []struct {
		name   string
		signTx func(http.ResponseWriter, json.RawMessage)
	}{
		{
			name: "KMS failure (-32010)",
			signTx: rpcError(-32010,
				"GCP KMS sign request failed: rpc error: code = ResourceExhausted desc = Quota exceeded"),
		},
		{name: "policy refusal (-32011)", signTx: rpcError(-32011, "to address not authorized")},
		{
			name:   "certificate name mapped to no key (-32000)",
			signTx: rpcError(-32000, "Forbidden: client 'relayer' is not authorized to use any keys"),
		},
		{name: "no client certificate (HTTP 401)", signTx: httpStatus(http.StatusUnauthorized)},
		{name: "HTTP 403", signTx: httpStatus(http.StatusForbidden)},
		{
			name: "answer signed by another key",
			signTx: func(w http.ResponseWriter, id json.RawMessage) {
				rpcReply(w, id, "result", hexutil.Bytes(signedByAnotherKeyRaw))
			},
		},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			remote := remoteSignerAnswering(t, address, tt.signTx)

			_, signErr := remote.ForChain(chainID)(t.Context(), address, claim)
			require.Error(t, signErr)

			// What txmgr.Send returns once it has spent all its attempts to build and sign the
			// transaction.
			err := fmt.Errorf("failed to create the tx: %w", &retry.ErrFailedPermanently{LastErr: signErr})

			q := &recordingQueue{}
			p := newTestProcessor(false)
			p.queue = q

			p.handleProcessMessageResult(context.Background(), queue.Message{Body: []byte(`{}`)}, false, 0, err)

			assert.Equal(t, 1, q.acked, "parked for another attempt, not dead-lettered")
			assert.Equal(t, 0, q.nacked)
			assert.Equal(t, p.queueName()+"-transient", q.publishedQueue)
		})
	}
}
