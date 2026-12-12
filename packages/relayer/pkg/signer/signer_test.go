package signer

import (
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/pem"
	"io"
	"math/big"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"slices"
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
// arguments and signs that with key. mutate, when set, alters the arguments first. hang makes it
// never answer, and unhealthy makes it serve no health_status.
type fakeSigner struct {
	key       *ecdsa.PrivateKey
	mutate    func(*opsigner.TransactionArgs)
	hang      bool
	unhealthy bool
}

func (s *fakeSigner) SignTransaction(ctx context.Context, args opsigner.TransactionArgs) (hexutil.Bytes, error) {
	if s.hang {
		<-ctx.Done()
		return nil, ctx.Err()
	}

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

// healthAPI answers health_status as op-signer does.
type healthAPI struct{}

func (healthAPI) Status() string { return "" }

// testCA issues the certificates of one test PKI and writes them as PEM files.
type testCA struct {
	cert *x509.Certificate
	key  *ecdsa.PrivateKey
}

func newTestCA(t *testing.T) *testCA {
	t.Helper()

	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	require.NoError(t, err)

	tmpl := &x509.Certificate{
		SerialNumber:          randomSerial(t),
		Subject:               pkix.Name{CommonName: "test CA"},
		NotBefore:             time.Now().Add(-time.Hour),
		NotAfter:              time.Now().Add(time.Hour),
		IsCA:                  true,
		BasicConstraintsValid: true,
		KeyUsage:              x509.KeyUsageCertSign,
	}

	der, err := x509.CreateCertificate(rand.Reader, tmpl, tmpl, &key.PublicKey, key)
	require.NoError(t, err)

	cert, err := x509.ParseCertificate(der)
	require.NoError(t, err)

	return &testCA{cert: cert, key: key}
}

func (ca *testCA) writeCert(t *testing.T, file string) {
	t.Helper()

	writePEM(t, file, "CERTIFICATE", ca.cert.Raw)
}

// issue writes a certificate for name, valid for 127.0.0.1 and signed by ca, to certFile and its key
// to keyFile, and returns its serial number. As op-signer expects, the first DNS SAN is name.
func (ca *testCA) issue(t *testing.T, name, certFile, keyFile string) string {
	t.Helper()

	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	require.NoError(t, err)

	tmpl := &x509.Certificate{
		SerialNumber: randomSerial(t),
		Subject:      pkix.Name{CommonName: name},
		DNSNames:     []string{name},
		IPAddresses:  []net.IP{net.IPv4(127, 0, 0, 1)},
		NotBefore:    time.Now().Add(-time.Hour),
		NotAfter:     time.Now().Add(time.Hour),
		KeyUsage:     x509.KeyUsageDigitalSignature,
		ExtKeyUsage:  []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth, x509.ExtKeyUsageClientAuth},
	}

	der, err := x509.CreateCertificate(rand.Reader, tmpl, ca.cert, &key.PublicKey, ca.key)
	require.NoError(t, err)

	keyDER, err := x509.MarshalECPrivateKey(key)
	require.NoError(t, err)

	writePEM(t, keyFile, "EC PRIVATE KEY", keyDER)
	writePEM(t, certFile, "CERTIFICATE", der)

	return tmpl.SerialNumber.String()
}

func randomSerial(t *testing.T) *big.Int {
	t.Helper()

	serial, err := rand.Int(rand.Reader, new(big.Int).Lsh(big.NewInt(1), 64))
	require.NoError(t, err)

	return serial
}

func writePEM(t *testing.T, file, blockType string, der []byte) {
	t.Helper()

	require.NoError(t, os.WriteFile(file, pem.EncodeToMemory(&pem.Block{Type: blockType, Bytes: der}), 0o600))
}

// recorder keeps one value per request it sees.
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

// signerServer is a fake signer served over TLS the way op-signer serves: it verifies a client
// certificate against its CA, answers 401 to a request without one, and serves each request on a
// new connection. files hold the server's CA and a client certificate it accepts, whose serial is
// clientSerial; clientSerials records the client certificate serial of every request.
type signerServer struct {
	endpoint      string
	ca            *testCA
	files         TLSFiles
	clientSerial  string
	clientSerials *recorder
}

func serveSigner(t *testing.T, fake *fakeSigner) *signerServer {
	t.Helper()

	dir := t.TempDir()
	ca := newTestCA(t)

	serverCert, serverKey := filepath.Join(dir, "server.crt"), filepath.Join(dir, "server.key")
	ca.issue(t, "localhost", serverCert, serverKey)

	keyPair, err := tls.LoadX509KeyPair(serverCert, serverKey)
	require.NoError(t, err)

	files := TLSFiles{
		CA:   filepath.Join(dir, "ca.crt"),
		Cert: filepath.Join(dir, "tls.crt"),
		Key:  filepath.Join(dir, "tls.key"),
	}
	ca.writeCert(t, files.CA)
	clientSerial := ca.issue(t, "relayer", files.Cert, files.Key)

	rpcServer := rpc.NewServer()
	require.NoError(t, rpcServer.RegisterName("eth", fake))

	if !fake.unhealthy {
		require.NoError(t, rpcServer.RegisterName("health", healthAPI{}))
	}

	t.Cleanup(rpcServer.Stop)

	clientSerials := new(recorder)
	server := httptest.NewUnstartedServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if len(r.TLS.PeerCertificates) == 0 {
			http.Error(w, "client certificate was not provided", http.StatusUnauthorized)
			return
		}

		clientSerials.add(r.TLS.PeerCertificates[0].SerialNumber.String())
		rpcServer.ServeHTTP(w, r)
	}))

	clientCAs := x509.NewCertPool()
	clientCAs.AddCert(ca.cert)
	server.TLS = &tls.Config{
		Certificates: []tls.Certificate{keyPair},
		ClientCAs:    clientCAs,
		ClientAuth:   tls.VerifyClientCertIfGiven,
	}
	server.Config.SetKeepAlivesEnabled(false)
	server.StartTLS()
	t.Cleanup(server.Close)

	return &signerServer{
		endpoint:      server.URL,
		ca:            ca,
		files:         files,
		clientSerial:  clientSerial,
		clientSerials: clientSerials,
	}
}

func TestRemoteSignsTheSameBytesAsLocal(t *testing.T) {
	key := testKey(t)
	local := NewLocal(key)

	server := serveSigner(t, &fakeSigner{key: key})
	remote, err := NewRemote(t.Context(), server.endpoint, local.Address, server.files)
	require.NoError(t, err)

	for name, tx := range testTxs() {
		t.Run(name, func(t *testing.T) {
			want, err := local.ForChain(testChainID)(t.Context(), local.Address, tx)
			require.NoError(t, err)

			got, err := remote.ForChain(testChainID)(t.Context(), remote.Address, tx)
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
	server := serveSigner(t, &fakeSigner{key: testKey(t)})
	remote, err := NewRemote(t.Context(), server.endpoint, crypto.PubkeyToAddress(testKey(t).PublicKey), server.files)
	require.NoError(t, err)

	requests := len(server.clientSerials.all())
	other := common.HexToAddress("0x0000000000000000000000000000000000000bad")
	_, err = remote.ForChain(testChainID)(t.Context(), other, testTxs()["processMessage call"])

	require.ErrorIs(t, err, bind.ErrNotAuthorized)
	assert.Len(t, server.clientSerials.all(), requests)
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
		"different value": {key: key, mutate: func(args *opsigner.TransactionArgs) {
			args.Value = (*hexutil.Big)(big.NewInt(1))
		}},
		"different chain": {key: key, mutate: func(args *opsigner.TransactionArgs) {
			args.ChainID = (*hexutil.Big)(big.NewInt(1))
		}},
	}

	for name, fake := range fakes {
		t.Run(name, func(t *testing.T) {
			server := serveSigner(t, fake)
			remote, err := NewRemote(t.Context(), server.endpoint, address, server.files)
			require.NoError(t, err)

			signed, err := remote.ForChain(testChainID)(t.Context(), address, testTxs()["processMessage call"])

			require.ErrorIs(t, err, errBadSignedTx)
			require.ErrorIs(t, err, ErrRemoteSigner)
			assert.Nil(t, signed)
		})
	}
}

func TestNewRemoteFailsWithoutAWorkingSigner(t *testing.T) {
	key := testKey(t)
	address := crypto.PubkeyToAddress(key.PublicKey)

	tests := []struct {
		name   string
		fake   fakeSigner
		change func(t *testing.T, s *signerServer)
	}{
		{
			name: "no client certificate",
			change: func(t *testing.T, s *signerServer) {
				dir := t.TempDir()
				s.files.Cert, s.files.Key = filepath.Join(dir, "tls.crt"), filepath.Join(dir, "tls.key")
			},
		},
		{
			name: "a client certificate from another CA",
			change: func(t *testing.T, s *signerServer) {
				newTestCA(t).issue(t, "relayer", s.files.Cert, s.files.Key)
			},
		},
		{
			name: "a server certificate from another CA",
			change: func(t *testing.T, s *signerServer) {
				newTestCA(t).writeCert(t, s.files.CA)
			},
		},
		{
			name: "a plain http endpoint that answers health_status",
			change: func(t *testing.T, s *signerServer) {
				rpcServer := rpc.NewServer()
				require.NoError(t, rpcServer.RegisterName("health", healthAPI{}))
				t.Cleanup(rpcServer.Stop)

				plain := httptest.NewServer(rpcServer)
				t.Cleanup(plain.Close)

				s.endpoint = plain.URL
			},
		},
		{
			name:   "no health_status",
			fake:   fakeSigner{unhealthy: true},
			change: func(*testing.T, *signerServer) {},
		},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			tt.fake.key = key
			server := serveSigner(t, &tt.fake)
			tt.change(t, server)

			remote, err := NewRemote(t.Context(), server.endpoint, address, server.files)

			require.Error(t, err)
			assert.Nil(t, remote)
		})
	}
}

func TestRemotePresentsTheClientCertificateOnDisk(t *testing.T) {
	key := testKey(t)
	address := crypto.PubkeyToAddress(key.PublicKey)
	tx := testTxs()["processMessage call"]

	server := serveSigner(t, &fakeSigner{key: key})
	remote, err := NewRemote(t.Context(), server.endpoint, address, server.files)
	require.NoError(t, err)

	sign := remote.ForChain(testChainID)

	_, err = sign(t.Context(), address, tx)
	require.NoError(t, err)
	assert.Equal(t, []string{server.clientSerial, server.clientSerial}, server.clientSerials.all())

	// Reissue the certificate in place, as a rotation does. The server serves every request on a new
	// connection, so once the files are reloaded every request presents the new certificate.
	rotated := server.ca.issue(t, "relayer", server.files.Cert, server.files.Key)

	assert.Eventually(t, func() bool {
		_, err := sign(context.Background(), address, tx)
		seen := server.clientSerials.all()

		return assert.NoError(t, err) && seen[len(seen)-1] == rotated
	}, 10*time.Second, 200*time.Millisecond)
}

func TestRemoteCallsFailWithinTheDeadline(t *testing.T) {
	key := testKey(t)
	address := crypto.PubkeyToAddress(key.PublicKey)

	requireFailsInTime := func(t *testing.T, call func() error) {
		t.Helper()

		start := time.Now()
		err := call()

		require.Error(t, err)
		assert.Less(t, time.Since(start), callTimeout+2*time.Second)
	}

	t.Run("a server that accepts connections and never answers", func(t *testing.T) {
		t.Parallel()

		files := serveSigner(t, &fakeSigner{key: key}).files

		listener, err := net.Listen("tcp", "127.0.0.1:0")
		require.NoError(t, err)
		t.Cleanup(func() { _ = listener.Close() })

		go func() {
			for {
				conn, err := listener.Accept()
				if err != nil {
					return
				}

				go func() {
					_, _ = io.Copy(io.Discard, conn)
					_ = conn.Close()
				}()
			}
		}()

		requireFailsInTime(t, func() error {
			_, err := NewRemote(context.Background(), "https://"+listener.Addr().String(), address, files)
			return err
		})
	})

	t.Run("a signer that never answers eth_signTransaction", func(t *testing.T) {
		t.Parallel()

		server := serveSigner(t, &fakeSigner{key: key, hang: true})
		remote, err := NewRemote(context.Background(), server.endpoint, address, server.files)
		require.NoError(t, err)

		requireFailsInTime(t, func() error {
			_, err := remote.ForChain(testChainID)(context.Background(), address, testTxs()["processMessage call"])
			return err
		})
	})
}
