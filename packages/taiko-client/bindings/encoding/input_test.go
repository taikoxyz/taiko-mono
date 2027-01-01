package encoding

import (
	"fmt"
	"math/big"
	"testing"

	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/core"
	"github.com/ethereum/go-ethereum/params"
	"github.com/stretchr/testify/require"
)

// TestEncodeShastaExtraDataIndependentFields asserts the percentage and the proposal ID never read
// each other's bytes, including when either is zero and when the ID fills its whole uint48.
func TestEncodeShastaExtraDataIndependentFields(t *testing.T) {
	maxProposalID := new(big.Int).Sub(
		new(big.Int).Lsh(big.NewInt(1), uint(params.ShastaExtraDataProposalIDLength*8)),
		big.NewInt(1),
	)
	proposalIDs := []*big.Int{big.NewInt(0), big.NewInt(1), big.NewInt(1337), maxProposalID}

	// The inbox accepts 0 to 100 (LibInboxSetup.validateConfig), and both ends are valid configurations.
	for pctg := uint8(0); pctg <= 100; pctg++ {
		for _, proposalID := range proposalIDs {
			t.Run(fmt.Sprintf("pctg=%d/proposalID=%s", pctg, proposalID), func(t *testing.T) {
				extraData, err := EncodeShastaExtraData(pctg, proposalID)
				require.Nil(t, err)
				require.Len(t, extraData, params.ShastaExtraDataLen)

				require.Equal(t, pctg, core.DecodeShastaBasefeeSharingPctg(extraData))

				decodedID, err := core.DecodeShastaProposalID(extraData)
				require.Nil(t, err)
				require.Zero(t, proposalID.Cmp(decodedID))
			})
		}
	}
}

// TestEncodeShastaExtraDataRejectsInvalidProposalID pins the three cases the encoder refuses, so an
// out-of-range proposal ID never silently truncates into the percentage byte.
func TestEncodeShastaExtraDataRejectsInvalidProposalID(t *testing.T) {
	tooLarge := new(big.Int).Lsh(big.NewInt(1), uint(params.ShastaExtraDataProposalIDLength*8))

	for _, tt := range []struct {
		name       string
		proposalID *big.Int
		wantErr    string
	}{
		{"nil", nil, "proposal ID is nil"},
		{"negative", big.NewInt(-1), "proposal ID is negative"},
		{"tooLarge", tooLarge, "proposal ID too large"},
	} {
		t.Run(tt.name, func(t *testing.T) {
			_, err := EncodeShastaExtraData(100, tt.proposalID)
			require.ErrorContains(t, err, tt.wantErr)
		})
	}
}

// TestCalculateShastaMixHash pins keccak256(abi.encode(uint256(0), uint256(1))).
func TestCalculateShastaMixHash(t *testing.T) {
	want := common.FromHex("0xa6eef7e35abe7026729641147f7915573c7e97b47efa546f5f6e3230263bcb49")
	require.Equal(t, want, CalculateShastaMixHash(common.Big0, common.Big1))
}
