package encoding

import (
	"errors"
	"fmt"
	"math/big"

	"github.com/ethereum/go-ethereum/accounts/abi"
	"github.com/ethereum/go-ethereum/crypto"
	"github.com/ethereum/go-ethereum/log"
	"github.com/ethereum/go-ethereum/params"

	shastaBindings "github.com/taikoxyz/taiko-mono/packages/taiko-client/bindings/shasta"
)

// ABI arguments marshaling components.
var (
	SubProofShastaComponents = []abi.ArgumentMarshaling{
		{Name: "verifierId", Type: "uint8"},
		{Name: "proof", Type: "bytes"},
	}
)

var (
	SubProofsShastaComponentsArrayType, _ = abi.NewType("tuple[]", "ComposeVerifier.SubProof", SubProofShastaComponents)
	SubProofsShastaComponentsArrayArgs    = abi.Arguments{
		{Name: "ComposeVerifier.SubProof[]", Type: SubProofsShastaComponentsArrayType},
	}
	uint256Type, _         = abi.NewType("uint256", "", nil)
	ShastaMixHashInputArgs = abi.Arguments{
		{Name: "parent.metadata.difficulty", Type: uint256Type},
		{Name: "block.number", Type: uint256Type},
	}
)

// Contract ABIs.
var (
	// Shasta / Unzen fork
	ShastaInboxABI  *abi.ABI
	ShastaAnchorABI *abi.ABI

	customErrorMaps []map[string]abi.Error

	// sgxVerifierErrors are the errors of SgxVerifier.verifyProof that Inbox.prove can return. The client has no
	// binding of that contract.
	sgxVerifierErrors = map[string]abi.Error{
		"SGX_INVALID_PROOF":    abi.NewError("SGX_INVALID_PROOF", nil),
		"SGX_INVALID_INSTANCE": abi.NewError("SGX_INVALID_INSTANCE", nil),
	}
)

func init() {
	var err error

	if ShastaInboxABI, err = shastaBindings.ShastaInboxClientMetaData.GetAbi(); err != nil {
		log.Crit("Get inbox ABI error", "error", err)
	}

	if ShastaAnchorABI, err = shastaBindings.ShastaAnchorMetaData.GetAbi(); err != nil {
		log.Crit("Get Anchor ABI error", "error", err)
	}

	customErrorMaps = []map[string]abi.Error{
		ShastaInboxABI.Errors,
		ShastaAnchorABI.Errors,
		sgxVerifierErrors,
	}
}

// EncodeBatchesSubProofs performs the solidity `abi.encode` for the given SubProof.
func EncodeBatchesSubProofs(subProofs []SubProofShasta) ([]byte, error) {
	b, err := SubProofsShastaComponentsArrayArgs.Pack(subProofs)
	if err != nil {
		return nil, fmt.Errorf("failed to abi.encode batch subproofs (count: %d), %w", len(subProofs), err)
	}
	return b, nil
}

// CalculateShastaMixHash calculates the mix hash for the given block.
func CalculateShastaMixHash(parentDifficulty *big.Int, blockNum *big.Int) ([]byte, error) {
	packed, err := ShastaMixHashInputArgs.Pack(parentDifficulty, blockNum)
	if err != nil {
		return nil, fmt.Errorf("failed to abi.encode block mix hash, %w", err)
	}

	return crypto.Keccak256(packed), nil
}

// EncodeShastaExtraData encodes basefeeSharingPctg and proposal ID into extraData.
// Format (7 bytes):
//   - Byte 0: basefeeSharingPctg (uint8)
//   - Bytes 1-6: proposalID (uint48, big-endian)
func EncodeShastaExtraData(basefeeSharingPctg uint8, proposalID *big.Int) ([]byte, error) {
	if proposalID == nil {
		return nil, errors.New("proposal ID is nil")
	}
	if proposalID.Sign() < 0 {
		return nil, fmt.Errorf("proposal ID is negative: %s", proposalID.String())
	}
	if proposalID.BitLen() > params.ShastaExtraDataProposalIDLength*8 {
		return nil, fmt.Errorf("proposal ID too large for extraData: %s", proposalID.String())
	}

	extraData := make([]byte, params.ShastaExtraDataLen)
	extraData[params.ShastaExtraDataBasefeeSharingPctgIndex] = basefeeSharingPctg

	proposalBytes := proposalID.Bytes()
	offset := params.ShastaExtraDataProposalIDIndex + params.ShastaExtraDataProposalIDLength - len(proposalBytes)
	copy(extraData[offset:offset+len(proposalBytes)], proposalBytes)

	return extraData, nil
}

// ValidateShastaExtraData checks the header data length and base fee sharing percentage.
func ValidateShastaExtraData(extraData []byte) error {
	if len(extraData) != params.ShastaExtraDataLen {
		return fmt.Errorf("invalid Shasta extra data length: got %d, want %d", len(extraData), params.ShastaExtraDataLen)
	}
	if percentage := extraData[params.ShastaExtraDataBasefeeSharingPctgIndex]; percentage > 100 {
		return fmt.Errorf("invalid Shasta base fee sharing percentage: %d exceeds 100", percentage)
	}
	return nil
}
