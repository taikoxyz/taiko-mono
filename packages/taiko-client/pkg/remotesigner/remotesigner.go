// Package remotesigner lets a key role sign through a remote signer such as op-signer, so the key can
// live in a KMS-backed signing service instead of the client process. op-service's signer client does
// the transport: JSON-RPC over mutual TLS, client certificates reloaded from disk, and one
// health_status call at startup. It reads the CA once, so a new CA needs a restart. This package
// treats what the signer returns as untrusted.
package remotesigner

import (
	"context"
	"crypto/tls"
	"errors"
	"fmt"
	"math/big"

	opcrypto "github.com/ethereum-optimism/optimism/op-service/crypto"
	optls "github.com/ethereum-optimism/optimism/op-service/tls"
	"github.com/ethereum-optimism/optimism/op-service/txmgr"
	"github.com/ethereum-optimism/optimism/op-service/txmgr/metrics"
	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/core/types"
	"github.com/ethereum/go-ethereum/log"
)

// NewTxManager builds the transaction manager of one L1 key role. Without a remote signer it is
// txmgr.NewSimpleTxManager. With one, every transaction is signed through eth_signTransaction and
// must come back signed by the configured address with the signing hash of the transaction asked for,
// or signing fails and nothing is sent.
func NewTxManager(
	name string,
	l log.Logger,
	m metrics.TxMetricer,
	cfg txmgr.CLIConfig,
) (*txmgr.SimpleTxManager, error) {
	if !cfg.SignerCLIConfig.Enabled() {
		return txmgr.NewSimpleTxManager(name, l, m, cfg)
	}
	conf, err := newRemoteConfig(cfg, l)
	if err != nil {
		return nil, err
	}
	return txmgr.NewSimpleTxManagerFromConfig(name, l, m, conf)
}

// newRemoteConfig is txmgr.NewConfig for a remote signer, with each signed transaction checked.
// txmgr.NewConfig calls health_status, so a wrong endpoint, CA or client certificate fails here.
func newRemoteConfig(cfg txmgr.CLIConfig, l log.Logger) (*txmgr.Config, error) {
	if err := checkClientCert(cfg.SignerCLIConfig.TLSConfig); err != nil {
		return nil, err
	}
	conf, err := txmgr.NewConfig(cfg, l)
	if err != nil {
		return nil, err
	}
	conf.Signer = checkSigned(conf.Signer, conf.From, conf.ChainID)
	return conf, nil
}

// checkClientCert fails when the client certificate and key files cannot be loaded. op-service's
// signer client would otherwise start without a certificate, and its first TLS handshake would panic.
func checkClientCert(cfg optls.CLIConfig) error {
	if _, err := tls.LoadX509KeyPair(cfg.TLSCert, cfg.TLSKey); err != nil {
		return fmt.Errorf("load remote signer client certificate: %w", err)
	}
	return nil
}

// checkSigned wraps sign so that it returns a transaction only when it recovers to from and has the
// signing hash of the transaction it was asked to sign.
func checkSigned(sign opcrypto.SignerFn, from common.Address, chainID *big.Int) opcrypto.SignerFn {
	txSigner := types.LatestSignerForChainID(chainID)
	return func(ctx context.Context, address common.Address, tx *types.Transaction) (*types.Transaction, error) {
		signed, err := sign(ctx, address, tx)
		if err != nil {
			return nil, err
		}
		if txSigner.Hash(signed) != txSigner.Hash(tx) {
			return nil, errors.New("remote signer signed a transaction with different fields")
		}
		sender, err := types.Sender(txSigner, signed)
		if err != nil {
			return nil, fmt.Errorf("recover remote signed transaction sender: %w", err)
		}
		if sender != from {
			return nil, fmt.Errorf("remote signer signed as %s, want %s", sender, from)
		}
		return signed, nil
	}
}
