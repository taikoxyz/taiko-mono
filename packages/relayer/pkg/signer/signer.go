// Package signer signs the transactions of one relayer key role, either with a private key held in
// process or through a remote JSON-RPC signer such as op-signer.
package signer

import (
	"context"
	"crypto/ecdsa"
	"errors"
	"fmt"
	"log/slog"
	"math/big"
	"net/url"
	"time"

	opcrypto "github.com/ethereum-optimism/optimism/op-service/crypto"
	opsigner "github.com/ethereum-optimism/optimism/op-service/signer"
	optls "github.com/ethereum-optimism/optimism/op-service/tls"
	"github.com/ethereum/go-ethereum/accounts/abi/bind"
	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/core/types"
	"github.com/ethereum/go-ethereum/crypto"
	"github.com/ethereum/go-ethereum/log"
)

// callTimeout bounds each signature by a remote signer: connecting, the TLS handshake, the request
// and the response together.
const callTimeout = 10 * time.Second

// ErrRemoteSigner wraps every error a remote signer returns for a transaction it was asked to sign:
// the signer could not be reached, refused or failed the request, or answered with something other
// than that transaction. None of these says anything about the transaction itself.
var ErrRemoteSigner = errors.New("remote signer")

// errBadSignedTx means the remote signer answered with something other than the requested
// transaction signed by the configured address. Such an answer is never returned to the caller.
var errBadSignedTx = errors.New("unexpected signed transaction")

// Signer is the address a key role sends from and the way its transactions get signed.
type Signer struct {
	Address common.Address
	// ForChain returns the function that signs Address's transactions on a chain.
	ForChain opcrypto.SignerFactory
}

// TLSFiles are the PEM files of the connection to a remote signer: the CA that issued the signer's
// server certificate, and the client certificate and key the signer identifies this process by.
type TLSFiles struct {
	CA   string
	Cert string
	Key  string
}

// NewLocal signs with key in process.
func NewLocal(key *ecdsa.PrivateKey) *Signer {
	return &Signer{
		Address: crypto.PubkeyToAddress(key.PublicKey),
		ForChain: func(chainID *big.Int) opcrypto.SignerFn {
			return opcrypto.SignerFnFromBind(opcrypto.PrivateKeySignerFn(key, chainID))
		},
	}
}

// NewRemote signs through eth_signTransaction on the JSON-RPC signer at the https endpoint, which
// signs as address. The connection trusts only files.CA and presents the client certificate in
// files; when those files are replaced, new connections present the new certificate. files.CA is
// read once, so a new CA needs a restart. NewRemote fails unless the signer answers health_status.
func NewRemote(endpoint string, address common.Address, files TLSFiles) (*Signer, error) {
	if u, err := url.Parse(endpoint); err != nil || u.Scheme != "https" {
		return nil, fmt.Errorf("remote signer endpoint %q is not an https URL", endpoint)
	}

	client, err := opsigner.NewSignerClient(
		log.NewLogger(slog.Default().Handler()),
		endpoint,
		nil,
		optls.CLIConfig{Enabled: true, TLSCaCert: files.CA, TLSCert: files.Cert, TLSKey: files.Key},
	)
	if err != nil {
		return nil, fmt.Errorf("remote signer: %w", err)
	}

	return &Signer{
		Address: address,
		ForChain: func(chainID *big.Int) opcrypto.SignerFn {
			return func(ctx context.Context, from common.Address, tx *types.Transaction) (*types.Transaction, error) {
				if from != address {
					return nil, bind.ErrNotAuthorized
				}

				signed, err := signRemote(ctx, client, chainID, address, tx)
				if err != nil {
					return nil, fmt.Errorf("%w: %w", ErrRemoteSigner, err)
				}

				return signed, nil
			}
		},
	}, nil
}

// signRemote asks the signer behind client to sign tx as address, and returns its answer only if
// that is tx signed by address.
func signRemote(
	ctx context.Context,
	client *opsigner.SignerClient,
	chainID *big.Int,
	address common.Address,
	tx *types.Transaction,
) (*types.Transaction, error) {
	ctx, cancel := context.WithTimeout(ctx, callTimeout)
	defer cancel()

	signed, err := client.SignTransaction(ctx, chainID, address, tx)
	if err != nil {
		return nil, err
	}

	txSigner := types.LatestSignerForChainID(chainID)

	sender, err := types.Sender(txSigner, signed)
	if err != nil {
		return nil, fmt.Errorf("%w: %w", errBadSignedTx, err)
	}

	if sender != address {
		return nil, fmt.Errorf("%w: signed by %s, want %s", errBadSignedTx, sender, address)
	}

	if txSigner.Hash(signed) != txSigner.Hash(tx) {
		return nil, fmt.Errorf("%w: it signed a different transaction", errBadSignedTx)
	}

	return signed, nil
}
