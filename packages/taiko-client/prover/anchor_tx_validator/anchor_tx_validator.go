package anchortxvalidator

import (
	"bytes"
	"fmt"
	"math/big"

	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/consensus/taiko"
	"github.com/ethereum/go-ethereum/core/types"

	"github.com/taikoxyz/taiko-mono/packages/taiko-client/bindings/encoding"
	"github.com/taikoxyz/taiko-mono/packages/taiko-client/pkg/rpc"
)

// AnchorTxValidator is responsible for validating the anchor transaction in
// each L2 block, which is always the first transaction.
type AnchorTxValidator struct {
	taikoAnchorAddress common.Address
	goldenTouchAddress common.Address
	chainID            *big.Int
	rpc                *rpc.Client
}

// New creates a new AnchorTxValidator instance.
func New(taikoAnchor common.Address, chainID *big.Int, rpc *rpc.Client) (*AnchorTxValidator, error) {
	if rpc.ShastaClients == nil || rpc.ShastaClients.Anchor == nil {
		return nil, fmt.Errorf("anchor client is not initialized")
	}

	goldenTouchAddress, err := rpc.ShastaClients.Anchor.GOLDENTOUCHADDRESS(nil)
	if err != nil {
		return nil, fmt.Errorf("failed to get golden touch address: %w", err)
	}

	return &AnchorTxValidator{
		taikoAnchorAddress: taikoAnchor,
		goldenTouchAddress: goldenTouchAddress,
		chainID:            chainID,
		rpc:                rpc,
	}, nil
}

// ValidateAnchorTx checks whether the given transaction is a valid `Anchor.anchorV4` transaction.
func (v *AnchorTxValidator) ValidateAnchorTx(tx *types.Transaction) error {
	if tx.To() == nil || *tx.To() != v.taikoAnchorAddress {
		return fmt.Errorf(
			"invalid anchor transaction recipient: %v (expected %s)",
			tx.To(),
			v.taikoAnchorAddress,
		)
	}

	sender, err := types.LatestSignerForChainID(v.chainID).Sender(tx)
	if err != nil {
		return fmt.Errorf("failed to get anchor transaction sender: %w", err)
	}

	if sender != v.goldenTouchAddress {
		return fmt.Errorf("invalid anchor transaction sender: %s", sender)
	}

	// The execution client, not this check, refuses a block with the anchor of a retired fork.
	for _, selector := range [][]byte{taiko.AnchorSelector, taiko.AnchorV2Selector, taiko.AnchorV3Selector} {
		if bytes.HasPrefix(tx.Data(), selector) {
			return nil
		}
	}

	method, err := encoding.ShastaAnchorABI.MethodById(tx.Data())
	if err != nil {
		return fmt.Errorf("failed to get anchor transaction method: %w", err)
	}
	if method.Name != "anchorV4" {
		return fmt.Errorf("invalid anchor transaction method: %s", method.Name)
	}

	return nil
}
