package producer

import (
	"context"
	"errors"
	"math/big"
	"time"

	"github.com/taikoxyz/taiko-mono/packages/taiko-client/bindings/metadata"
)

var (
	ErrEmptyProof      = errors.New("proof is empty")
	ErrInvalidLength   = errors.New("invalid items length")
	ErrProofInProgress = errors.New("work_in_progress")
	ErrRetry           = errors.New("retry")
	ErrProofFailed     = errors.New("proof task failed")
	StatusRegistered   = "registered"
	StatusFailed       = "failed"
	StatusCancelled    = "cancelled"
)

// ProofRequestBody represents a request body to generate a proof.
type ProofRequestBody struct {
	Meta metadata.TaikoProposalMetaData
}

type ProofResponse struct {
	BatchID   *big.Int
	Meta      metadata.TaikoProposalMetaData
	Opts      *ProposalProofRequestOptions
	ProofType ProofType
}

type BatchProofs struct {
	ProofResponses []*ProofResponse
	BatchProof     []byte
	BatchIDs       []*big.Int
	ProofType      ProofType
	VerifierID     uint8
	// The companion sub-proof submitted alongside BatchProof: the SGX_GETH proof by
	// default, or the SGX_RETH proof with --prover.sgxRethCompanionProof.
	CompanionBatchProof []byte
	CompanionVerifierID uint8
}

type ProofProducer interface {
	RequestProof(
		ctx context.Context,
		opts *ProposalProofRequestOptions,
		batchID *big.Int,
		meta metadata.TaikoProposalMetaData,
		requestAt time.Time,
	) (*ProofResponse, error)
	Aggregate(ctx context.Context, items []*ProofResponse, requestAt time.Time) (*BatchProofs, error)
}
