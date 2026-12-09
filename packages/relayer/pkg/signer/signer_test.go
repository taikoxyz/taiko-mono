package signer

import (
	"context"
	"crypto/ecdsa"
	"encoding/base64"
	"fmt"
	"math/big"
	"net/http"
	"net/http/httptest"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"

	opsigner "github.com/ethereum-optimism/optimism/op-service/signer"
	"github.com/ethereum/go-ethereum/accounts/abi/bind"
	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/common/hexutil"
	"github.com/ethereum/go-ethereum/core/types"
	"github.com/ethereum/go-ethereum/crypto"
	"github.com/ethereum/go-ethereum/rpc"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
)

var testChainID = big.NewInt(167000)

func testKey(t *testing.T) *ecdsa.PrivateKey {
	t.Helper()

	key, err := crypto.HexToECDSA("8da4ef21b864d2cc526dbdb2a120bd2874c36c9d0a1fb7f8c63d7f7a8b41de8f")
	require.NoError(t, err)

	return key
}

// testTxs are unsigned EIP-1559 transactions, the only type the relayer sends.
func testTxs() map[string]*types.Transaction {
	bridge := common.HexToAddress("0x1670000000000000000000000000000000000001")

	return map[string]*types.Transaction{
		"processMessage call": types.NewTx(&types.DynamicFeeTx{
			ChainID:   testChainID,
			Nonce:     7,
			GasTipCap: big.NewInt(1_000_000_000),
			GasFeeCap: big.NewInt(3_000_000_000),
			Gas:       250_000,
			To:        &bridge,
			Value:     big.NewInt(0),
			Data:      common.FromHex("0x2c4c1e5c00000000000000000000000000000000000000000000000000000000000000a0"),
		}),
		"with value and access list": types.NewTx(&types.DynamicFeeTx{
			ChainID:   testChainID,
			Nonce:     8,
			GasTipCap: big.NewInt(2),
			GasFeeCap: big.NewInt(5),
			Gas:       21_000,
			To:        &bridge,
			Value:     big.NewInt(1_000_000),
			AccessList: types.AccessList{{
				Address:     bridge,
				StorageKeys: []common.Hash{common.HexToHash("0x01")},
			}},
		}),
	}
}

// fakeSigner serves eth_signTransaction as op-signer does: it rebuilds the transaction from its
// arguments and signs that with key. mutate, when set, alters the arguments first.
type fakeSigner struct {
	key    *ecdsa.PrivateKey
	mutate func(*opsigner.TransactionArgs)
}

func (s *fakeSigner) SignTransaction(args opsigner.TransactionArgs) (hexutil.Bytes, error) {
	if s.mutate != nil {
		s.mutate(&args)
	}

	if err := args.Check(); err != nil {
		return nil, err
	}

	txData, err := args.ToTransactionData()
	if err != nil {
		return nil, err
	}

	tx, err := types.SignNewTx(s.key, types.LatestSignerForChainID(args.ChainID.ToInt()), txData)
	if err != nil {
		return nil, err
	}

	return tx.MarshalBinary()
}

// recorder keeps one header value per request it sees.
type recorder struct {
	mu   sync.Mutex
	seen []string
}

func (r *recorder) add(v string) {
	r.mu.Lock()
	defer r.mu.Unlock()

	r.seen = append(r.seen, v)
}

func (r *recorder) all() []string {
	r.mu.Lock()
	defer r.mu.Unlock()

	return slices.Clone(r.seen)
}

// serveSigner serves fake over HTTP and records the Authorization header of every request.
func serveSigner(t *testing.T, fake *fakeSigner) (string, *recorder) {
	t.Helper()

	rpcServer := rpc.NewServer()
	require.NoError(t, rpcServer.RegisterName("eth", fake))
	t.Cleanup(rpcServer.Stop)

	auth := new(recorder)
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		auth.add(r.Header.Get("Authorization"))
		rpcServer.ServeHTTP(w, r)
	}))
	t.Cleanup(server.Close)

	return server.URL, auth
}

// serveMetadata stands in for the instance metadata server at GCE_METADATA_HOST. Each token it
// issues expires ttl after issue; it records every token and the audience each was asked for.
func serveMetadata(t *testing.T, ttl time.Duration) (tokens, audiences *recorder) {
	t.Helper()

	tokens, audiences = new(recorder), new(recorder)
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/computeMetadata/v1/instance/service-accounts/default/identity" ||
			r.Header.Get("Metadata-Flavor") != "Google" ||
			r.URL.Query().Get("format") != "full" {
			http.Error(w, "not a metadata identity request", http.StatusBadRequest)
			return
		}

		claims := fmt.Sprintf(`{"exp":%d,"n":%d}`, time.Now().Add(ttl).Unix(), len(tokens.all()))
		token := "eyJhbGciOiJSUzI1NiJ9." + base64.RawURLEncoding.EncodeToString([]byte(claims)) + ".c2ln"

		tokens.add(token)
		audiences.add(r.URL.Query().Get("audience"))

		_, _ = fmt.Fprint(w, token)
	}))
	t.Cleanup(server.Close)

	t.Setenv("GCE_METADATA_HOST", strings.TrimPrefix(server.URL, "http://"))

	return tokens, audiences
}

func TestRemoteSignsTheSameBytesAsLocal(t *testing.T) {
	key := testKey(t)
	local := NewLocal(key)

	endpoint, _ := serveSigner(t, &fakeSigner{key: key})
	remote, err := NewRemote(endpoint, local.Address, "")
	require.NoError(t, err)

	for name, tx := range testTxs() {
		t.Run(name, func(t *testing.T) {
			want, err := local.ForChain(testChainID)(context.Background(), local.Address, tx)
			require.NoError(t, err)

			got, err := remote.ForChain(testChainID)(context.Background(), remote.Address, tx)
			require.NoError(t, err)

			wantRaw, err := want.MarshalBinary()
			require.NoError(t, err)

			gotRaw, err := got.MarshalBinary()
			require.NoError(t, err)

			assert.Equal(t, hexutil.Encode(wantRaw), hexutil.Encode(gotRaw))
		})
	}
}

func TestRemoteRefusesToSignForAnotherAddress(t *testing.T) {
	endpoint, requests := serveSigner(t, &fakeSigner{key: testKey(t)})
	remote, err := NewRemote(endpoint, crypto.PubkeyToAddress(testKey(t).PublicKey), "")
	require.NoError(t, err)

	other := common.HexToAddress("0x0000000000000000000000000000000000000bad")
	_, err = remote.ForChain(testChainID)(context.Background(), other, testTxs()["processMessage call"])

	require.ErrorIs(t, err, bind.ErrNotAuthorized)
	assert.Empty(t, requests.all())
}

func TestRemoteRejectsAnUnexpectedTransaction(t *testing.T) {
	key := testKey(t)
	address := crypto.PubkeyToAddress(key.PublicKey)

	otherKey, err := crypto.GenerateKey()
	require.NoError(t, err)

	fakes := map[string]*fakeSigner{
		"signed by another key": {key: otherKey},
		"different nonce": {key: key, mutate: func(args *opsigner.TransactionArgs) {
			nonce := *args.Nonce + 1
			args.Nonce = &nonce
		}},
		"different recipient": {key: key, mutate: func(args *opsigner.TransactionArgs) {
			to := common.HexToAddress("0x0000000000000000000000000000000000000bad")
			args.To = &to
		}},
		"different chain": {key: key, mutate: func(args *opsigner.TransactionArgs) {
			args.ChainID = (*hexutil.Big)(big.NewInt(1))
		}},
	}

	for name, fake := range fakes {
		t.Run(name, func(t *testing.T) {
			endpoint, _ := serveSigner(t, fake)
			remote, err := NewRemote(endpoint, address, "")
			require.NoError(t, err)

			signed, err := remote.ForChain(testChainID)(context.Background(), address, testTxs()["processMessage call"])

			require.ErrorIs(t, err, errBadSignedTx)
			assert.Nil(t, signed)
		})
	}
}

func TestRemoteAuthorization(t *testing.T) {
	key := testKey(t)
	address := crypto.PubkeyToAddress(key.PublicKey)
	tx := testTxs()["processMessage call"]

	signTwice := func(t *testing.T, audience string) []string {
		t.Helper()

		endpoint, auth := serveSigner(t, &fakeSigner{key: key})
		remote, err := NewRemote(endpoint, address, audience)
		require.NoError(t, err)

		for range 2 {
			_, err := remote.ForChain(testChainID)(context.Background(), address, tx)
			require.NoError(t, err)
		}

		return auth.all()
	}

	t.Run("an audience sends a cached ID token", func(t *testing.T) {
		tokens, audiences := serveMetadata(t, time.Hour)

		seen := signTwice(t, "https://signer.example/relayer")

		require.Len(t, tokens.all(), 1)
		assert.Equal(t, []string{"https://signer.example/relayer"}, audiences.all())
		assert.Equal(t, []string{"Bearer " + tokens.all()[0], "Bearer " + tokens.all()[0]}, seen)
	})

	t.Run("a token within five minutes of expiry is replaced", func(t *testing.T) {
		tokens, _ := serveMetadata(t, 4*time.Minute)

		seen := signTwice(t, "https://signer.example/relayer")

		require.Len(t, tokens.all(), 2)
		assert.Equal(t, []string{"Bearer " + tokens.all()[0], "Bearer " + tokens.all()[1]}, seen)
	})

	t.Run("no audience sends no Authorization header", func(t *testing.T) {
		tokens, _ := serveMetadata(t, time.Hour)

		seen := signTwice(t, "")

		assert.Empty(t, tokens.all())
		assert.Equal(t, []string{"", ""}, seen)
	})
}
