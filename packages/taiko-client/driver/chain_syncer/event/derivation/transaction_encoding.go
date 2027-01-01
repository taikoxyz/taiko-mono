package derivation

import (
	"fmt"
	"math/big"

	"github.com/ethereum/go-ethereum/core/types"

	"github.com/taikoxyz/taiko-mono/packages/taiko-client/bindings/manifest"
)

// validateManifestTransactions checks the execution encoding before retaining a source.
// One incompatible transaction invalidates the whole source, preserving the normal
// default-source path that inserts an anchor before handing the list to the engine.
func validateManifestTransactions(m *manifest.DerivationSourceManifest) error {
	for blockIndex, block := range m.Blocks {
		for txIndex, tx := range block.Transactions {
			if err := validateTransactionEncoding(tx); err != nil {
				return fmt.Errorf("block %d transaction %d: %w", blockIndex, txIndex, err)
			}
		}
	}
	return nil
}

// validateTransactionEncoding checks the grammar shared by the Rust manifest decoder
// and alethia-reth's execution transaction decoder. Signer recovery and execution
// validity are deliberately left to the engine.
func validateTransactionEncoding(tx *types.Transaction) error {
	switch tx.Type() {
	case types.LegacyTxType, types.AccessListTxType, types.DynamicFeeTxType,
		types.BlobTxType, types.SetCodeTxType:
	default:
		return fmt.Errorf("unsupported transaction type %d", tx.Type())
	}
	for _, field := range []struct {
		name  string
		value *big.Int
		bits  int
	}{
		{"maxFeePerGas", tx.GasFeeCap(), 128},
		{"maxPriorityFeePerGas", tx.GasTipCap(), 128},
		{"value", tx.Value(), 256},
	} {
		if field.value.BitLen() > field.bits {
			return fmt.Errorf("%s exceeds uint%d", field.name, field.bits)
		}
	}
	v, r, s := tx.RawSignatureValues()
	if r.BitLen() > 256 || s.BitLen() > 256 {
		return fmt.Errorf("signature scalar exceeds uint256")
	}
	if !tx.ChainId().IsUint64() {
		return fmt.Errorf("chain ID exceeds uint64")
	}
	if tx.Type() == types.LegacyTxType {
		// 27 and 28 are signatures without a chain ID; EIP-155 values start at 35.
		if v.Cmp(big.NewInt(35)) < 0 && v.Cmp(big.NewInt(27)) != 0 && v.Cmp(big.NewInt(28)) != 0 {
			return fmt.Errorf("invalid legacy signature v")
		}
		return nil
	}
	if v.BitLen() > 1 {
		return fmt.Errorf("invalid typed transaction parity")
	}
	if tx.Type() == types.BlobTxType {
		if tx.BlobGasFeeCap().BitLen() > 128 {
			return fmt.Errorf("maxFeePerBlobGas exceeds uint128")
		}
		if tx.BlobTxSidecar() != nil {
			return fmt.Errorf("blob sidecar wrapper is not an execution transaction")
		}
	}
	return nil
}
