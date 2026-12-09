// Package remotesigner lets an L1 key role sign its transactions through a remote JSON-RPC signer,
// so the key can live in a KMS-backed signing service instead of the client process.
package remotesigner

import (
	"context"
	"crypto/tls"
	"crypto/x509"
	"encoding/json"
	"errors"
	"fmt"
	"math/big"
	"net/http"
	"os"

	opsigner "github.com/ethereum-optimism/optimism/op-service/signer"
	optls "github.com/ethereum-optimism/optimism/op-service/tls"
	"github.com/ethereum-optimism/optimism/op-service/tls/certman"
	"github.com/ethereum-optimism/optimism/op-service/txmgr"
	"github.com/ethereum-optimism/optimism/op-service/txmgr/metrics"
	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/common/hexutil"
	"github.com/ethereum/go-ethereum/core/types"
	"github.com/ethereum/go-ethereum/crypto"
	"github.com/ethereum/go-ethereum/log"
	"github.com/ethereum/go-ethereum/rpc"
)

// NewTxManager builds the transaction manager of one L1 key role. It signs through the remote signer
// when cfg.SignerCLIConfig is enabled, and with cfg.PrivateKey otherwise. A non-empty idTokenAudience
// makes every request to the remote signer carry a Google ID token for that audience.
func NewTxManager(
	ctx context.Context,
	name string,
	l log.Logger,
	m metrics.TxMetricer,
	cfg txmgr.CLIConfig,
	idTokenAudience string,
) (*txmgr.SimpleTxManager, error) {
	if !cfg.SignerCLIConfig.Enabled() {
		return txmgr.NewSimpleTxManager(name, l, m, cfg)
	}

	// txmgr.NewConfig builds its own signer, which cannot add ID tokens or check responses.
	// Hand it a throwaway key that never signs anything, then replace its signer.
	throwawayKey, err := crypto.GenerateKey()
	if err != nil {
		return nil, err
	}
	remoteCfg := cfg.SignerCLIConfig
	cfg.PrivateKey = common.Bytes2Hex(crypto.FromECDSA(throwawayKey))
	cfg.SignerCLIConfig = opsigner.NewCLIConfig()
	conf, err := txmgr.NewConfig(cfg, l)
	if err != nil {
		return nil, err
	}

	remote, err := newSigner(l, remoteCfg, idTokenAudience, conf.ChainID)
	if err != nil {
		return nil, err
	}
	healthCtx, cancel := context.WithTimeout(ctx, conf.NetworkTimeout)
	defer cancel()
	var health json.RawMessage
	if err := remote.client.CallContext(healthCtx, &health, "health_status"); err != nil {
		return nil, fmt.Errorf("remote signer health_status: %w", err)
	}

	conf.Signer = remote.signTransaction
	conf.From = remote.address
	return txmgr.NewSimpleTxManagerFromConfig(name, l, m, conf)
}

// signer signs transactions through eth_signTransaction and treats each response as untrusted.
type signer struct {
	client   *rpc.Client
	address  common.Address
	chainID  *big.Int
	txSigner types.Signer
}

func newSigner(l log.Logger, cfg opsigner.CLIConfig, idTokenAudience string, chainID *big.Int) (*signer, error) {
	opts := []rpc.ClientOption{rpc.WithHeaders(cfg.Headers)}
	if cfg.TLSConfig.Enabled {
		httpClient, err := newMTLSClient(l, cfg.TLSConfig)
		if err != nil {
			return nil, err
		}
		opts = append(opts, rpc.WithHTTPClient(httpClient))
	}
	if idTokenAudience != "" {
		opts = append(opts, rpc.WithHTTPAuth(newIDTokenSource(idTokenAudience).setAuthHeader))
	}
	client, err := rpc.DialOptions(context.Background(), cfg.Endpoint, opts...)
	if err != nil {
		return nil, fmt.Errorf("dial remote signer: %w", err)
	}
	return &signer{
		client:   client,
		address:  common.HexToAddress(cfg.Address),
		chainID:  chainID,
		txSigner: types.LatestSignerForChainID(chainID),
	}, nil
}

// newMTLSClient builds the same mutual TLS client as op-service's signer client.
func newMTLSClient(l log.Logger, cfg optls.CLIConfig) (*http.Client, error) {
	caCert, err := os.ReadFile(cfg.TLSCaCert)
	if err != nil {
		return nil, fmt.Errorf("read signer TLS CA: %w", err)
	}
	caPool := x509.NewCertPool()
	caPool.AppendCertsFromPEM(caCert)
	cm, err := certman.New(l, cfg.TLSCert, cfg.TLSKey)
	if err != nil {
		return nil, fmt.Errorf("read signer TLS cert or key: %w", err)
	}
	if err := cm.Watch(); err != nil {
		return nil, fmt.Errorf("watch signer TLS cert: %w", err)
	}
	return &http.Client{Transport: &http.Transport{TLSClientConfig: &tls.Config{
		MinVersion:           tls.VersionTLS13,
		RootCAs:              caPool,
		GetClientCertificate: cm.GetClientCertificate,
	}}}, nil
}

// signTransaction implements opcrypto.SignerFn for the configured address. It returns the remote
// signature only when the signed transaction recovers to that address and has the signing hash of
// the transaction it asked for.
func (s *signer) signTransaction(
	ctx context.Context,
	_ common.Address,
	tx *types.Transaction,
) (*types.Transaction, error) {
	args := opsigner.NewTransactionArgsFromTransaction(s.chainID, &s.address, tx.WithoutBlobTxSidecar())
	// Send the calldata as both "data" and "input"; geth and op-signer accept the pair when equal.
	args.Data = args.Input

	var raw hexutil.Bytes
	if err := s.client.CallContext(ctx, &raw, "eth_signTransaction", args); err != nil {
		return nil, fmt.Errorf("eth_signTransaction: %w", err)
	}
	signed := new(types.Transaction)
	if err := signed.UnmarshalBinary(raw); err != nil {
		return nil, fmt.Errorf("decode remote signed transaction: %w", err)
	}
	if s.txSigner.Hash(signed) != s.txSigner.Hash(tx) {
		return nil, errors.New("remote signer signed a transaction with different fields")
	}
	sender, err := types.Sender(s.txSigner, signed)
	if err != nil {
		return nil, fmt.Errorf("recover remote signed transaction sender: %w", err)
	}
	if sender != s.address {
		return nil, fmt.Errorf("remote signer signed as %s, want %s", sender, s.address)
	}

	if sidecar := tx.BlobTxSidecar(); sidecar != nil {
		signed = signed.WithBlobTxSidecar(sidecar)
	}
	return signed, nil
}
