package anchortxvalidator

import (
	"crypto/ecdsa"
	"math/big"
	"testing"

	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/consensus/taiko"
	"github.com/ethereum/go-ethereum/core/types"
	"github.com/ethereum/go-ethereum/crypto"
	"github.com/stretchr/testify/require"

	"github.com/taikoxyz/taiko-mono/packages/taiko-client/bindings/encoding"
)

func TestValidateAnchorTx(t *testing.T) {
	goldenTouch, err := crypto.HexToECDSA(encoding.GoldenTouchPrivKey)
	require.NoError(t, err)
	other, err := crypto.GenerateKey()
	require.NoError(t, err)

	anchor := common.Address{1}
	v := &AnchorTxValidator{
		taikoAnchorAddress: anchor,
		goldenTouchAddress: crypto.PubkeyToAddress(goldenTouch.PublicKey),
		chainID:            common.Big1,
	}
	methods := encoding.ShastaAnchorABI.Methods

	for _, tc := range []struct {
		name    string
		to      common.Address
		key     *ecdsa.PrivateKey
		chainID int64
		data    []byte
		want    string
	}{
		{"recipient", common.Address{2}, goldenTouch, 1, methods["anchorV4"].ID, "invalid anchor transaction recipient"},
		{"sender", anchor, other, 1, methods["anchorV4"].ID, "invalid anchor transaction sender"},
		{"chain ID", anchor, goldenTouch, 2, methods["anchorV4"].ID, "failed to get anchor transaction sender"},
		{"no selector", anchor, goldenTouch, 1, nil, "failed to get anchor transaction method"},
		{"other method", anchor, goldenTouch, 1, methods["getBlockState"].ID, "invalid anchor transaction method"},
		{"anchor", anchor, goldenTouch, 1, taiko.AnchorSelector, ""},
		{"anchorV2", anchor, goldenTouch, 1, taiko.AnchorV2Selector, ""},
		{"anchorV3", anchor, goldenTouch, 1, taiko.AnchorV3Selector, ""},
		{"anchorV4", anchor, goldenTouch, 1, methods["anchorV4"].ID, ""},
	} {
		t.Run(tc.name, func(t *testing.T) {
			chainID := big.NewInt(tc.chainID)
			tx := types.MustSignNewTx(tc.key, types.LatestSignerForChainID(chainID), &types.DynamicFeeTx{
				ChainID: chainID,
				To:      &tc.to,
				Data:    tc.data,
			})
			if err := v.ValidateAnchorTx(tx); tc.want == "" {
				require.NoError(t, err)
			} else {
				require.ErrorContains(t, err, tc.want)
			}
		})
	}
}
