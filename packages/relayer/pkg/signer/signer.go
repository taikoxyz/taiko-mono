// Package signer signs the transactions of one relayer key role, either with a private key held in
// process or through a remote JSON-RPC signer.
package signer

import (
	"context"
	"crypto/ecdsa"
	"errors"
	"fmt"
	"math/big"

	opcrypto "github.com/ethereum-optimism/optimism/op-service/crypto"
	opsigner "github.com/ethereum-optimism/optimism/op-service/signer"
	"github.com/ethereum/go-ethereum/accounts/abi/bind"
	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/common/hexutil"
	"github.com/ethereum/go-ethereum/core/types"
	"github.com/ethereum/go-ethereum/crypto"
	"github.com/ethereum/go-ethereum/rpc"
)

// errBadSignedTx means the remote signer answered with something other than the requested
// transaction signed by the configured address. Such an answer is never returned to the caller.
var errBadSignedTx = errors.New("remote signer returned an unexpected transaction")

// Signer is the address a key role sends from and the way its transactions get signed.
type Signer struct {
	Address common.Address
	// ForChain returns the function that signs Address's transactions on a chain.
	ForChain opcrypto.SignerFactory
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

// NewRemote signs through eth_signTransaction on the JSON-RPC signer at endpoint, which signs as
// address. With an idTokenAudience, every request carries a Google ID token for that audience.
// An http or https endpoint is not contacted until the first transaction is signed.
func NewRemote(endpoint string, address common.Address, idTokenAudience string) (*Signer, error) {
	var opts []rpc.ClientOption
	if idTokenAudience != "" {
		opts = append(opts, rpc.WithHTTPAuth(newIDTokenSource(idTokenAudience).authorize))
	}

	client, err := rpc.DialOptions(context.Background(), endpoint, opts...)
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

				return signRemote(ctx, client, chainID, address, tx)
			}
		},
	}, nil
}

// signRemote asks the signer behind client to sign tx as address, and returns its answer only if
// that is tx signed by address.
func signRemote(
	ctx context.Context,
	client *rpc.Client,
	chainID *big.Int,
	address common.Address,
	tx *types.Transaction,
) (*types.Transaction, error) {
	var raw hexutil.Bytes
	if err := client.CallContext(
		ctx,
		&raw,
		"eth_signTransaction",
		opsigner.NewTransactionArgsFromTransaction(chainID, &address, tx),
	); err != nil {
		return nil, fmt.Errorf("remote signer eth_signTransaction: %w", err)
	}

	signed := new(types.Transaction)
	if err := signed.UnmarshalBinary(raw); err != nil {
		return nil, fmt.Errorf("%w: %w", errBadSignedTx, err)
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
