package submitter

import (
	"context"
	"math/big"
	"testing"
	"time"

	"github.com/stretchr/testify/require"

	"github.com/taikoxyz/taiko-mono/packages/taiko-client/bindings/metadata"
	proofProducer "github.com/taikoxyz/taiko-mono/packages/taiko-client/prover/proof_producer"
)

type recordingProofProducer struct {
	proofProducer.ProofProducer
	requestedTypes          []proofProducer.ProofType
	requestedCompanionTypes []proofProducer.ProofType
}

func (p *recordingProofProducer) RequestProof(
	_ context.Context,
	opts *proofProducer.ProposalProofRequestOptions,
	batchID *big.Int,
	meta *metadata.TaikoProposalMetadataShasta,
	_ time.Time,
) (*proofProducer.ProofResponse, error) {
	p.requestedTypes = append(p.requestedTypes, opts.ProofType)
	p.requestedCompanionTypes = append(p.requestedCompanionTypes, opts.CompanionProofType)
	return &proofProducer.ProofResponse{
		BatchID:   batchID,
		Meta:      meta,
		Opts:      opts,
		ProofType: opts.ProofType,
	}, nil
}

func TestRequestProposalProofSelectsProofTypes(t *testing.T) {
	const (
		r0, sp1      = proofProducer.ProofTypeZKR0, proofProducer.ProofTypeZKSP1
		sgx, sgxGeth = proofProducer.ProofTypeSgx, proofProducer.ProofTypeSgxGeth
	)
	// Every case runs with proposal 99 as the last finalized one.
	for _, tc := range []struct {
		name       string
		submitter  *ProofSubmitter
		distance   int64
		proposalID int64
		primary    proofProducer.ProofType
		companion  proofProducer.ProofType
	}{
		{"RISC0 within distance", &ProofSubmitter{}, 30, 129, r0, sgxGeth},
		{"SP1 beyond distance", &ProofSubmitter{}, 30, 130, sp1, sgxGeth},
		{"default distance, next proposal", &ProofSubmitter{}, 0, 100, sp1, sgxGeth},
		{"default distance, far proposal", &ProofSubmitter{}, 0, 1000, sp1, sgxGeth},
		{"force SP1", &ProofSubmitter{forceSP1Proof: true}, 30, 129, sp1, sgxGeth},
		{"force SGX over force SP1", &ProofSubmitter{forceSP1Proof: true, forceSGXProof: true}, 30, 129, sgx, sgxGeth},
		{"RISC0 with SGX_RETH", &ProofSubmitter{sgxRethCompanionProof: true}, 30, 129, r0, sgx},
		{"SP1 with SGX_RETH", &ProofSubmitter{sgxRethCompanionProof: true, forceSP1Proof: true}, 30, 129, sp1, sgx},
		{"SP1 share start", &ProofSubmitter{sp1ProofPercentage: 30}, 1000, 100, sp1, sgxGeth},
		{"SP1 share end", &ProofSubmitter{sp1ProofPercentage: 30}, 1000, 129, sp1, sgxGeth},
		{"RISC0 share start", &ProofSubmitter{sp1ProofPercentage: 30}, 1000, 130, r0, sgxGeth},
		{"RISC0 share end", &ProofSubmitter{sp1ProofPercentage: 30}, 1000, 199, r0, sgxGeth},
		{"next SP1 share", &ProofSubmitter{sp1ProofPercentage: 30}, 1000, 200, sp1, sgxGeth},
		{"no SP1 share", &ProofSubmitter{}, 1000, 100, r0, sgxGeth},
		{"SP1 share of 100", &ProofSubmitter{sp1ProofPercentage: 100}, 1000, 199, sp1, sgxGeth},
	} {
		t.Run(tc.name, func(t *testing.T) {
			producer := new(recordingProofProducer)
			tc.submitter.zkvmProofProducer = producer
			tc.submitter.maxRisc0ProofProposalDistance = big.NewInt(tc.distance)
			fixture := newRisc0SP1FallbackSubmitter(&fakeRisc0Backlog{})
			tc.submitter.ctx, tc.submitter.risc0Backlog = fixture.ctx, fixture.risc0Backlog
			tc.submitter.proofBuffers, tc.submitter.proofCacheMaps = fixture.proofBuffers, fixture.proofCacheMaps

			_, err := tc.submitter.requestProposalProof(
				context.Background(),
				&proofProducer.ProposalProofRequestOptions{},
				newShastaMetaForTest(tc.proposalID),
				time.Now(),
				big.NewInt(99),
			)

			require.NoError(t, err)
			require.Equal(t, []proofProducer.ProofType{tc.primary}, producer.requestedTypes)
			require.Equal(t, []proofProducer.ProofType{tc.companion}, producer.requestedCompanionTypes)
		})
	}
}
