package remotesigner

import (
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/pem"
	"math/big"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	opsigner "github.com/ethereum-optimism/optimism/op-service/signer"
	optls "github.com/ethereum-optimism/optimism/op-service/tls"
	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/common/hexutil"
	"github.com/ethereum/go-ethereum/core/types"
	"github.com/ethereum/go-ethereum/crypto"
	"github.com/ethereum/go-ethereum/rpc"
	"github.com/stretchr/testify/require"
)

var testChainID = big.NewInt(1)

// testCA issues the server and client certificates of one test.
type testCA struct {
	cert   *x509.Certificate
	key    *ecdsa.PrivateKey
	pool   *x509.CertPool
	file   string
	serial atomic.Int64
}

func newTestCA(t *testing.T) *testCA {
	t.Helper()
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	require.NoError(t, err)
	template := &x509.Certificate{
		SerialNumber:          big.NewInt(1),
		Subject:               pkix.Name{CommonName: "test CA"},
		NotBefore:             time.Now().Add(-time.Hour),
		NotAfter:              time.Now().Add(time.Hour),
		IsCA:                  true,
		BasicConstraintsValid: true,
		KeyUsage:              x509.KeyUsageCertSign,
	}
	der, err := x509.CreateCertificate(rand.Reader, template, template, &key.PublicKey, key)
	require.NoError(t, err)
	cert, err := x509.ParseCertificate(der)
	require.NoError(t, err)
	ca := &testCA{cert: cert, key: key, pool: x509.NewCertPool(), file: filepath.Join(t.TempDir(), "ca.crt")}
	ca.pool.AddCert(cert)
	ca.serial.Store(1)
	writePEM(t, ca.file, "CERTIFICATE", der)
	return ca
}

// issue writes a certificate for dnsName and its key to certFile and keyFile, replacing any files
// there by rename, and returns the certificate's serial number.
func (ca *testCA) issue(t *testing.T, certFile, keyFile, dnsName string) *big.Int {
	t.Helper()
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	require.NoError(t, err)
	serial := big.NewInt(ca.serial.Add(1))
	der, err := x509.CreateCertificate(rand.Reader, &x509.Certificate{
		SerialNumber: serial,
		Subject:      pkix.Name{CommonName: dnsName},
		DNSNames:     []string{dnsName},
		IPAddresses:  []net.IP{net.IPv4(127, 0, 0, 1)},
		NotBefore:    time.Now().Add(-time.Hour),
		NotAfter:     time.Now().Add(time.Hour),
		KeyUsage:     x509.KeyUsageDigitalSignature,
		ExtKeyUsage:  []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth, x509.ExtKeyUsageClientAuth},
	}, ca.cert, &key.PublicKey, ca.key)
	require.NoError(t, err)
	keyDER, err := x509.MarshalECPrivateKey(key)
	require.NoError(t, err)
	writePEM(t, keyFile, "EC PRIVATE KEY", keyDER)
	writePEM(t, certFile, "CERTIFICATE", der)
	return serial
}

// newClientCert issues a client certificate into a new directory and returns its file paths.
func (ca *testCA) newClientCert(t *testing.T) (certFile, keyFile string) {
	t.Helper()
	dir := t.TempDir()
	certFile, keyFile = filepath.Join(dir, "tls.crt"), filepath.Join(dir, "tls.key")
	ca.issue(t, certFile, keyFile, "client")
	return certFile, keyFile
}

func writePEM(t *testing.T, path, blockType string, der []byte) {
	t.Helper()
	tmp := path + ".new"
	require.NoError(t, os.WriteFile(tmp, pem.EncodeToMemory(&pem.Block{Type: blockType, Bytes: der}), 0o600))
	require.NoError(t, os.Rename(tmp, path))
}

// fakeSigner serves the op-signer methods: eth_signTransaction and opsigner_signBlockPayload sign
// with key, after tamper (when set) edits a transaction request; health_status returns "".
type fakeSigner struct {
	key    *ecdsa.PrivateKey
	tamper func(*opsigner.TransactionArgs)
	health atomic.Int32
}

func (f *fakeSigner) SignTransaction(args opsigner.TransactionArgs) (hexutil.Bytes, error) {
	if err := args.Check(); err != nil {
		return nil, err
	}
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

func (f *fakeSigner) SignBlockPayload(args opsigner.BlockPayloadArgs) (hexutil.Bytes, error) {
	hash, err := args.ToSigningHash()
	if err != nil {
		return nil, err
	}
	return crypto.Sign(hash[:], f.key)
}

type fakeHealth struct{ f *fakeSigner }

func (h fakeHealth) Status() string {
	h.f.health.Add(1)
	return ""
}

// signerServer serves a fakeSigner over TLS. Like op-signer it answers 401 to a client without a
// certificate and rejects one the CA did not issue. It closes each connection after one response, so
// every call makes a new TLS handshake.
type signerServer struct {
	url  string
	ca   *testCA
	hang atomic.Bool

	mu      sync.Mutex
	serials []*big.Int
	held    []net.Conn
}

func startSignerServer(t *testing.T, ca *testCA, f *fakeSigner) *signerServer {
	t.Helper()
	rpcSrv := rpc.NewServer()
	require.NoError(t, rpcSrv.RegisterName("eth", f))
	require.NoError(t, rpcSrv.RegisterName("opsigner", f))
	require.NoError(t, rpcSrv.RegisterName("health", fakeHealth{f}))
	t.Cleanup(rpcSrv.Stop)

	dir := t.TempDir()
	certFile, keyFile := filepath.Join(dir, "tls.crt"), filepath.Join(dir, "tls.key")
	ca.issue(t, certFile, keyFile, "localhost")
	serverCert, err := tls.LoadX509KeyPair(certFile, keyFile)
	require.NoError(t, err)

	s := &signerServer{ca: ca}
	httpSrv := httptest.NewUnstartedServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if len(r.TLS.PeerCertificates) == 0 {
			http.Error(w, "client certificate was not provided", http.StatusUnauthorized)
			return
		}
		rpcSrv.ServeHTTP(w, r)
	}))
	httpSrv.Listener = &hangListener{Listener: httpSrv.Listener, s: s}
	httpSrv.Config.SetKeepAlivesEnabled(false)
	httpSrv.TLS = &tls.Config{
		Certificates: []tls.Certificate{serverCert},
		ClientAuth:   tls.VerifyClientCertIfGiven,
		ClientCAs:    ca.pool,
		VerifyConnection: func(cs tls.ConnectionState) error {
			if len(cs.PeerCertificates) > 0 {
				s.mu.Lock()
				s.serials = append(s.serials, cs.PeerCertificates[0].SerialNumber)
				s.mu.Unlock()
			}
			return nil
		},
	}
	httpSrv.StartTLS()
	t.Cleanup(func() {
		httpSrv.Close()
		s.mu.Lock()
		defer s.mu.Unlock()
		for _, c := range s.held {
			c.Close()
		}
	})
	s.url = httpSrv.URL
	return s
}

// lastSerial returns the serial number of the client certificate of the latest handshake.
func (s *signerServer) lastSerial() *big.Int {
	s.mu.Lock()
	defer s.mu.Unlock()
	if len(s.serials) == 0 {
		return nil
	}
	return s.serials[len(s.serials)-1]
}

// remoteConfig returns the remote signer config of a client presenting certFile and keyFile.
func (s *signerServer) remoteConfig(address common.Address, certFile, keyFile string) opsigner.CLIConfig {
	return opsigner.CLIConfig{
		Endpoint: s.url,
		Address:  address.Hex(),
		Headers:  http.Header{},
		TLSConfig: optls.CLIConfig{
			Enabled:   true,
			TLSCaCert: s.ca.file,
			TLSCert:   certFile,
			TLSKey:    keyFile,
		},
	}
}

// hangListener accepts connections and, while its server's hang flag is set, holds them without
// ever reading or answering.
type hangListener struct {
	net.Listener
	s *signerServer
}

func (l *hangListener) Accept() (net.Conn, error) {
	for {
		c, err := l.Listener.Accept()
		if err != nil || !l.s.hang.Load() {
			return c, err
		}
		l.s.mu.Lock()
		l.s.held = append(l.s.held, c)
		l.s.mu.Unlock()
	}
}

// returnsWithin runs call and fails the test when it has not returned within limit.
func returnsWithin(t *testing.T, limit time.Duration, call func() error) error {
	t.Helper()
	done := make(chan error, 1)
	go func() { done <- call() }()
	select {
	case err := <-done:
		return err
	case <-time.After(limit):
		t.Fatalf("call did not return within %s", limit)
		return nil
	}
}

func newKey(t *testing.T) (*ecdsa.PrivateKey, common.Address) {
	t.Helper()
	key, err := crypto.GenerateKey()
	require.NoError(t, err)
	return key, crypto.PubkeyToAddress(key.PublicKey)
}
