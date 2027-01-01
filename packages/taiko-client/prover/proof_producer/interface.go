package producer

import (
	"math/big"

	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/core/types"
)

type ProofType string

const (
	ProofTypeSgxGeth ProofType = "sgxgeth"
	ProofTypeSgx     ProofType = "sgx"
	ProofTypeZKR0    ProofType = "risc0"
	ProofTypeZKSP1   ProofType = "sp1"
)

type ProposalProofRequestOptions struct {
	LastHeader    *types.Header
	ProverAddress common.Address
	EventL1Hash   common.Hash
	// CompanionProofGenerated and CompanionProofAggregationGenerated record whether the
	// companion proof has been generated: SGX_GETH by default, or SGX_RETH with
	// --prover.sgxRethCompanionProof.
	CompanionProofGenerated            bool
	CompanionProofAggregationGenerated bool
	RethProofGenerated                 bool
	RethProofAggregationGenerated      bool
	ProofType                          ProofType
	CompanionProofType                 ProofType
	FirstBlockNumber                   *big.Int
	LastAnchorBlockNumber              *big.Int
}
