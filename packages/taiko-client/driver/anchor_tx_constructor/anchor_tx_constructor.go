package anchortxconstructor

import (
	"context"
	"fmt"
	"math/big"

	"github.com/decred/dcrd/dcrec/secp256k1/v4"
	"github.com/ethereum/go-ethereum/accounts/abi/bind"
	"github.com/ethereum/go-ethereum/common"
	consensus "github.com/ethereum/go-ethereum/consensus/taiko"
	"github.com/ethereum/go-ethereum/core/types"
	"github.com/ethereum/go-ethereum/log"

	"github.com/taikoxyz/taiko-mono/packages/taiko-client/bindings/encoding"
	shastaBindings "github.com/taikoxyz/taiko-mono/packages/taiko-client/bindings/shasta"
	"github.com/taikoxyz/taiko-mono/packages/taiko-client/driver/signer"
	"github.com/taikoxyz/taiko-mono/packages/taiko-client/pkg/rpc"
)

// AnchorTxConstructor is responsible for assembling the anchor transaction
// in each L2 block, which must be the first transaction, and its sender must be
// the golden touch account.
type AnchorTxConstructor struct {
	rpc    *rpc.Client
	signer *signer.FixedKSigner
}

func New(rpc *rpc.Client) *AnchorTxConstructor {
	return &AnchorTxConstructor{rpc, signer.NewFixedKSigner("0x" + encoding.GoldenTouchPrivKey)}
}

func (c *AnchorTxConstructor) AssembleAnchorV4Tx(
	ctx context.Context,
	parent *types.Header,
	anchorBlockNumber *big.Int,
	anchorBlockHash common.Hash,
	anchorStateRoot common.Hash,
	baseFee *big.Int,
) (*types.Transaction, error) {
	opts, err := c.transactOpts(ctx, parent, baseFee)
	if err != nil {
		return nil, err
	}

	return c.rpc.ShastaClients.Anchor.AnchorV4(
		opts,
		shastaBindings.ICheckpointStoreCheckpoint{
			BlockNumber: anchorBlockNumber,
			BlockHash:   anchorBlockHash,
			StateRoot:   anchorStateRoot,
		},
	)
}

func (c *AnchorTxConstructor) transactOpts(
	ctx context.Context,
	parent *types.Header,
	baseFee *big.Int,
) (*bind.TransactOpts, error) {
	signer := types.LatestSignerForChainID(c.rpc.L2.ChainID)

	nonce, err := c.rpc.L2AccountNonce(ctx, consensus.GoldenTouchAccount, parent.Hash())
	if err != nil {
		return nil, fmt.Errorf("failed to get account nonce: %w", err)
	}

	log.Info(
		"Golden touch account nonce",
		"address", consensus.GoldenTouchAccount,
		"nonce", nonce,
		"parent", parent.Number,
		"parentHash", parent.Hash(),
	)

	return &bind.TransactOpts{
		From: consensus.GoldenTouchAccount,
		Signer: func(_ common.Address, tx *types.Transaction) (*types.Transaction, error) {
			return tx.WithSignature(signer, c.signTxPayload(signer.Hash(tx).Bytes()))
		},
		Nonce:     new(big.Int).SetUint64(nonce),
		Context:   ctx,
		GasFeeCap: baseFee,
		GasTipCap: common.Big0,
		GasLimit:  consensus.AnchorV3V4GasLimit,
		NoSend:    true,
	}, nil
}

func (c *AnchorTxConstructor) signTxPayload(hash []byte) []byte {
	for _, k := range []uint32{1, 2} {
		if sig, ok := c.signer.SignWithK(new(secp256k1.ModNScalar).SetInt(k), hash); ok {
			return sig
		}
	}

	log.Crit("Failed to sign Anchor.anchorV4 transaction using K = 1 and K = 2")
	return nil
}
