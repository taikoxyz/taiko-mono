package producer

import (
	"bytes"
	"context"
	"fmt"
	"math/big"
	"net/http"
	"time"

	"golang.org/x/sync/errgroup"

	"github.com/ethereum/go-ethereum/log"

	"github.com/taikoxyz/taiko-mono/packages/taiko-client/bindings/metadata"
	"github.com/taikoxyz/taiko-mono/packages/taiko-client/pkg/rpc"
)

type RaikoCheckpoint struct {
	BlockNum  *big.Int `json:"block_number"`
	BlockHash string   `json:"block_hash"`
	StateRoot string   `json:"state_root"`
}

type RaikoRequestProofBodyV4 struct {
	ProofType ProofType          `json:"proof_type"`
	Aggregate bool               `json:"aggregate"`
	Proposals []*RaikoProposalV4 `json:"proposals"`
	Prover    string             `json:"prover,omitempty"`
}

type RaikoProposalV4 struct {
	ProposalID             *big.Int         `json:"proposal_id"`
	Checkpoint             *RaikoCheckpoint `json:"checkpoint,omitempty"`
	L1InclusionBlockNumber *big.Int         `json:"l1_inclusion_block_number"`
	L2BlockNumberStart     *big.Int         `json:"l2_block_number_start"`
	L2BlockNumberEnd       *big.Int         `json:"l2_block_number_end"`
	LastAnchorBlockNumber  *big.Int         `json:"last_anchor_block_number"`
}

// ComposeProofProducer requests the primary and the companion proof of a proposal from Raiko.
type ComposeProofProducer struct {
	// VerifierIDs maps a proof type to its verifier ID in the on-chain ComposeVerifier.
	VerifierIDs         map[ProofType]uint8
	RaikoHostEndpoint   string
	RaikoRequestTimeout time.Duration
	ApiKey              string
	Dummy               bool
}

func (s *ComposeProofProducer) RequestProof(
	ctx context.Context,
	opts *ProposalProofRequestOptions,
	proposalID *big.Int,
	meta *metadata.TaikoProposalMetadataShasta,
	requestAt time.Time,
) (*ProofResponse, error) {
	requestProofType := opts.ProofType

	log.Info(
		"Request proof from raiko-host service",
		"proposalID", proposalID,
		"proofType", requestProofType,
		"time", time.Since(requestAt),
		"dummy", s.Dummy,
	)

	var (
		optsList       = []*ProposalProofRequestOptions{opts}
		metas          = []*metadata.TaikoProposalMetadataShasta{meta}
		g              = new(errgroup.Group)
		rethProofError error
	)

	// The bytes submitted on-chain come from the aggregation, only the generation status matters here.
	g.Go(func() error {
		if s.Dummy {
			return nil
		}
		resp, err := s.requestBatchProof(
			ctx, optsList, metas, false, requestProofType, requestAt, opts.RethProofGenerated,
		)
		if err != nil {
			rethProofError = err
			return err
		}
		// Note: we mark `RethProofGenerated` with true to record if it is first time generated.
		opts.RethProofGenerated = true
		// Note: Since the single sp1 proof from raiko is null, we need to ignore the case.
		if ProofTypeZKSP1 != requestProofType {
			_, err = decodeRaikoProof(resp.Data.Proof)
		}
		return err
	})
	g.Go(func() error {
		if !s.Dummy {
			if _, err := s.requestBatchProof(
				ctx, optsList, metas, false, opts.CompanionProofType, requestAt, opts.CompanionProofGenerated,
			); err != nil {
				return err
			}
		}
		// Note: we mark `CompanionProofGenerated` with true to record if it is the first time generated.
		opts.CompanionProofGenerated = true
		return nil
	})
	if err := g.Wait(); err != nil {
		return nil, fmt.Errorf("failed to get batches proofs: %w and %w", err, rethProofError)
	}

	return &ProofResponse{BatchID: proposalID, Meta: meta, Opts: opts, ProofType: requestProofType}, nil
}

func (s *ComposeProofProducer) Aggregate(
	ctx context.Context,
	items []*ProofResponse,
	requestAt time.Time,
) (*BatchProofs, error) {
	proofType := items[0].ProofType
	companionProofType := items[0].Opts.CompanionProofType

	log.Info(
		"Aggregate batch proofs from raiko-host service",
		"proofType", proofType,
		"batchSize", len(items),
		"firstID", items[0].BatchID,
		"lastID", items[len(items)-1].BatchID,
		"time", time.Since(requestAt),
	)
	var (
		companionBatchProof []byte
		batchProofs         []byte
		batchIDs            = make([]*big.Int, 0, len(items))
		opts                = make([]*ProposalProofRequestOptions, 0, len(items))
		metas               = make([]*metadata.TaikoProposalMetadataShasta, 0, len(items))
		g                   = new(errgroup.Group)
	)
	for _, item := range items {
		opts = append(opts, item.Opts)
		metas = append(metas, item.Meta)
		batchIDs = append(batchIDs, item.Meta.GetProposalID())
	}
	g.Go(func() error {
		if s.Dummy {
			companionBatchProof = bytes.Repeat([]byte{0xbb}, 100)
		} else {
			resp, err := s.requestBatchProof(
				ctx, opts, metas, true, companionProofType, requestAt, items[0].Opts.CompanionProofAggregationGenerated,
			)
			if err != nil {
				return err
			}
			if companionBatchProof, err = decodeRaikoProof(resp.Data.Proof); err != nil {
				return err
			}
		}
		// Note: we mark `CompanionProofAggregationGenerated` in the first item with true.
		items[0].Opts.CompanionProofAggregationGenerated = true
		return nil
	})
	g.Go(func() error {
		if s.Dummy {
			batchProofs = bytes.Repeat([]byte{0xbb}, 100)
			return nil
		}
		resp, err := s.requestBatchProof(
			ctx, opts, metas, true, proofType, requestAt, items[0].Opts.RethProofAggregationGenerated,
		)
		if err != nil {
			return err
		}
		// Note: we mark `RethProofAggregationGenerated` in the first item with true.
		items[0].Opts.RethProofAggregationGenerated = true
		batchProofs, err = decodeRaikoProof(resp.Data.Proof)
		return err
	})
	if err := g.Wait(); err != nil {
		return nil, fmt.Errorf("failed to get batches proofs: %w", err)
	}

	return &BatchProofs{
		ProofResponses:      items,
		BatchProof:          batchProofs,
		BatchIDs:            batchIDs,
		ProofType:           proofType,
		VerifierID:          s.VerifierIDs[proofType],
		CompanionBatchProof: companionBatchProof,
		CompanionVerifierID: s.VerifierIDs[companionProofType],
	}, nil
}

// requestBatchProof sends one single or aggregation proof request to Raiko and validates the response.
func (s *ComposeProofProducer) requestBatchProof(
	ctx context.Context,
	opts []*ProposalProofRequestOptions,
	metas []*metadata.TaikoProposalMetadataShasta,
	isAggregation bool,
	proofType ProofType,
	requestAt time.Time,
	alreadyGenerated bool,
) (*RaikoRequestProofBodyResponse, error) {
	ctx, cancel := rpc.CtxWithTimeoutOrDefault(ctx, s.RaikoRequestTimeout)
	defer cancel()

	proposals := make([]*RaikoProposalV4, 0, len(opts))
	for i, meta := range metas {
		if opts[i].FirstBlockNumber.Cmp(opts[i].LastHeader.Number) > 0 {
			return nil, ErrInvalidLength
		}
		proposals = append(proposals, &RaikoProposalV4{
			ProposalID: meta.GetProposalID(),
			Checkpoint: &RaikoCheckpoint{
				BlockNum:  opts[i].LastHeader.Number,
				BlockHash: opts[i].LastHeader.Hash().Hex()[2:],
				StateRoot: opts[i].LastHeader.Root.Hex()[2:],
			},
			L1InclusionBlockNumber: meta.GetRawBlockHeight(),
			L2BlockNumberStart:     opts[i].FirstBlockNumber,
			L2BlockNumberEnd:       opts[i].LastHeader.Number,
			LastAnchorBlockNumber:  opts[i].LastAnchorBlockNumber,
		})
	}
	start, end := metas[0].GetProposalID(), metas[len(metas)-1].GetProposalID()
	output, err := requestRaiko[RaikoRequestProofBodyResponse](
		ctx,
		http.MethodPost,
		s.RaikoHostEndpoint+"/v4/proof/proposal",
		s.ApiKey,
		RaikoRequestProofBodyV4{
			ProofType: proofType,
			Aggregate: isAggregation,
			Proposals: proposals,
			Prover:    opts[0].ProverAddress.Hex(),
		},
	)
	if err != nil {
		return nil, err
	}
	if err := output.Validate(); err != nil {
		return nil, fmt.Errorf("invalid Raiko response(start: %d, end: %d): %w", start, end, err)
	}
	if output.ProofType != proofType {
		return nil, fmt.Errorf(
			"unexpected proof type from raiko: requested %s, got %s",
			proofType,
			output.ProofType,
		)
	}

	if !alreadyGenerated {
		log.Info(
			"Batch proof generated",
			"isAggregation", isAggregation,
			"proofType", proofType,
			"start", start,
			"end", end,
			"time", time.Since(requestAt),
		)
		updateProvingMetrics(proofType, requestAt, isAggregation)
	}

	return output, nil
}
