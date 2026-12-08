package producer

import (
	"context"
	"encoding/json"
	"math/big"
	"net/http"
	"net/http/httptest"
	"sync"
	"testing"
	"time"

	"github.com/ethereum/go-ethereum/common"
	"github.com/stretchr/testify/require"

	"github.com/taikoxyz/taiko-mono/packages/taiko-client/bindings/metadata"
	shastaBindings "github.com/taikoxyz/taiko-mono/packages/taiko-client/bindings/shasta"
)

func TestComposeProducerRequestProof(t *testing.T) {
	var (
		producer = &ComposeProofProducer{
			Dummy:              true,
			DummyProofProducer: DummyProofProducer{},
		}
		blockID = common.Big32
		opts    = &ProposalProofRequestOptions{
			ProofType:          ProofTypeZKR0,
			CompanionProofType: ProofTypeSgxGeth,
		}
	)
	res, err := producer.RequestProof(
		context.Background(),
		opts,
		blockID,
		metadata.NewTaikoProposalMetadataShasta(&shastaBindings.ShastaInboxClientProposed{Id: blockID}, 0),
		time.Now(),
	)
	require.Nil(t, err)

	require.Equal(t, res.BatchID, blockID)
	require.NotEmpty(t, res.Proof)
	require.True(t, opts.CompanionProofGenerated)
}

func TestComposeProducerAggregateUsesItemProofType(t *testing.T) {
	opts := &ProposalProofRequestOptions{
		ProofType:          ProofTypeZKSP1,
		CompanionProofType: ProofTypeSgxGeth,
	}
	producer := &ComposeProofProducer{
		VerifierIDs: map[ProofType]uint8{
			ProofTypeSgxGeth: 1,
			ProofTypeZKSP1:   6,
		},
		Dummy:              true,
		DummyProofProducer: DummyProofProducer{},
	}

	result, err := producer.Aggregate(
		context.Background(),
		[]*ProofResponse{
			{
				BatchID:   common.Big1,
				ProofType: ProofTypeZKSP1,
				Meta: metadata.NewTaikoProposalMetadataShasta(
					&shastaBindings.ShastaInboxClientProposed{Id: common.Big1},
					0,
				),
				Opts: opts,
			},
		},
		time.Now(),
	)

	require.NoError(t, err)
	require.Equal(t, ProofTypeZKSP1, result.ProofType)
	require.True(t, opts.CompanionProofAggregationGenerated)
}

func TestComposeProducerAggregateUsesSGXRethVerifierID(t *testing.T) {
	producer := &ComposeProofProducer{
		VerifierIDs: map[ProofType]uint8{
			ProofTypeSgxGeth: 1,
			ProofTypeSgx:     4,
		},
		Dummy:              true,
		DummyProofProducer: DummyProofProducer{},
	}

	result, err := producer.Aggregate(
		context.Background(),
		[]*ProofResponse{
			{
				BatchID:   common.Big1,
				ProofType: ProofTypeSgx,
				Meta: metadata.NewTaikoProposalMetadataShasta(
					&shastaBindings.ShastaInboxClientProposed{Id: common.Big1},
					0,
				),
				Opts: &ProposalProofRequestOptions{
					ProofType:          ProofTypeSgx,
					CompanionProofType: ProofTypeSgxGeth,
				},
			},
		},
		time.Now(),
	)

	require.NoError(t, err)
	require.Equal(t, ProofTypeSgx, result.ProofType)
	require.Equal(t, uint8(4), result.VerifierID)
	require.Equal(t, uint8(1), result.CompanionVerifierID)
}

func TestComposeProducerAggregateRejectsInconsistentCompanionProofTypes(t *testing.T) {
	producer := &ComposeProofProducer{
		VerifierIDs: map[ProofType]uint8{
			ProofTypeSgxGeth: 1,
			ProofTypeZKR0:    5,
			ProofTypeZKSP1:   6,
		},
		Dummy: true,
	}
	items := []*ProofResponse{
		{
			BatchID:   common.Big1,
			ProofType: ProofTypeZKSP1,
			Meta: metadata.NewTaikoProposalMetadataShasta(
				&shastaBindings.ShastaInboxClientProposed{Id: common.Big1},
				0,
			),
			Opts: &ProposalProofRequestOptions{CompanionProofType: ProofTypeZKR0},
		},
		{
			BatchID:   common.Big2,
			ProofType: ProofTypeZKSP1,
			Meta: metadata.NewTaikoProposalMetadataShasta(
				&shastaBindings.ShastaInboxClientProposed{Id: common.Big2},
				0,
			),
			Opts: &ProposalProofRequestOptions{CompanionProofType: ProofTypeSgxGeth},
		},
	}

	_, err := producer.Aggregate(context.Background(), items, time.Now())

	require.ErrorContains(t, err, "inconsistent companion proof type: expected risc0, got sgxgeth")
}

// TestComposeProducerZkOnlyRequestProofDummy ensures the ZK-only composition uses SP1 as
// the primary proof and RISC0 as its companion.
func TestComposeProducerZkOnlyRequestProofDummy(t *testing.T) {
	var (
		producer = &ComposeProofProducer{
			Dummy:              true,
			DummyProofProducer: DummyProofProducer{},
		}
		blockID = common.Big32
		opts    = &ProposalProofRequestOptions{
			ProofType:          ProofTypeZKSP1,
			CompanionProofType: ProofTypeZKR0,
		}
	)
	res, err := producer.RequestProof(
		context.Background(),
		opts,
		blockID,
		metadata.NewTaikoProposalMetadataShasta(&shastaBindings.ShastaInboxClientProposed{Id: blockID}, 0),
		time.Now(),
	)
	require.Nil(t, err)

	require.Equal(t, res.BatchID, blockID)
	require.Equal(t, ProofTypeZKSP1, res.ProofType)
	require.NotEmpty(t, res.Proof)
}

// TestComposeProducerZkOnlyAggregateDummy ensures the ZK-only aggregation pairs the primary
// proof with a RISC0 companion proof instead of an SGX_GETH one.
func TestComposeProducerZkOnlyAggregateDummy(t *testing.T) {
	producer := &ComposeProofProducer{
		VerifierIDs: map[ProofType]uint8{
			ProofTypeZKR0:  5,
			ProofTypeZKSP1: 6,
		},
		Dummy:              true,
		DummyProofProducer: DummyProofProducer{},
	}

	result, err := producer.Aggregate(
		context.Background(),
		[]*ProofResponse{
			{
				BatchID:   common.Big1,
				ProofType: ProofTypeZKSP1,
				Meta: metadata.NewTaikoProposalMetadataShasta(
					&shastaBindings.ShastaInboxClientProposed{Id: common.Big1},
					0,
				),
				Opts: &ProposalProofRequestOptions{
					ProofType:          ProofTypeZKSP1,
					CompanionProofType: ProofTypeZKR0,
				},
			},
		},
		time.Now(),
	)

	require.NoError(t, err)
	require.Equal(t, ProofTypeZKSP1, result.ProofType)
	require.Equal(t, uint8(6), result.VerifierID)
	require.Equal(t, uint8(5), result.CompanionVerifierID)
	require.NotEmpty(t, result.BatchProof)
	require.NotEmpty(t, result.CompanionBatchProof)
}

func TestComposeProducerZkOnlyAggregateRequiresRisc0VerifierID(t *testing.T) {
	producer := &ComposeProofProducer{
		VerifierIDs: map[ProofType]uint8{
			ProofTypeZKSP1: 6,
		},
		Dummy:              true,
		DummyProofProducer: DummyProofProducer{},
	}

	_, err := producer.Aggregate(
		context.Background(),
		[]*ProofResponse{
			{
				BatchID:   common.Big1,
				ProofType: ProofTypeZKSP1,
				Meta: metadata.NewTaikoProposalMetadataShasta(
					&shastaBindings.ShastaInboxClientProposed{Id: common.Big1},
					0,
				),
				Opts: &ProposalProofRequestOptions{
					ProofType:          ProofTypeZKSP1,
					CompanionProofType: ProofTypeZKR0,
				},
			},
		},
		time.Now(),
	)

	require.ErrorContains(t, err, "no verifier ID")
}

// raikoRequestRecorder records the proof requests a test raiko server receives and answers
// each with the given per-proof-type proof hex string.
type raikoRequestRecorder struct {
	mu                sync.Mutex
	requests          []RaikoRequestProofBodyV4
	proofs            map[ProofType]string
	statuses          map[ProofType]string
	taskErrors        map[ProofType]string
	responseProofType ProofType
}

func (r *raikoRequestRecorder) handler() http.HandlerFunc {
	return func(w http.ResponseWriter, req *http.Request) {
		if req.Method != http.MethodPost || req.URL.Path != "/v4/proof/proposal" {
			w.WriteHeader(http.StatusNotFound)
			return
		}

		var body RaikoRequestProofBodyV4
		if err := json.NewDecoder(req.Body).Decode(&body); err != nil {
			w.WriteHeader(http.StatusBadRequest)
			return
		}
		r.mu.Lock()
		r.requests = append(r.requests, body)
		r.mu.Unlock()

		responseProofType := body.ProofType
		if r.responseProofType != "" {
			responseProofType = r.responseProofType
		}
		_ = json.NewEncoder(w).Encode(&RaikoRequestProofBodyResponse{
			ProofType: responseProofType,
			Data: &RaikoProofData{
				Proof:  r.proofs[body.ProofType],
				Status: r.statuses[body.ProofType],
				Error:  r.taskErrors[body.ProofType],
			},
		})
	}
}

func (r *raikoRequestRecorder) requestedTypes() map[ProofType]int {
	r.mu.Lock()
	defer r.mu.Unlock()
	types := make(map[ProofType]int, len(r.requests))
	for _, req := range r.requests {
		types[req.ProofType]++
	}
	return types
}

func TestComposeProducerRequestProofRequestsSGXRethAndSgxGethCompanion(t *testing.T) {
	recorder := &raikoRequestRecorder{proofs: map[ProofType]string{
		ProofTypeSgx:     "0xaaaa",
		ProofTypeSgxGeth: "0xbbbb",
	}}
	server := httptest.NewServer(recorder.handler())
	defer server.Close()

	producer := &ComposeProofProducer{
		RaikoHostEndpoint:   server.URL,
		RaikoRequestTimeout: time.Second,
	}
	opts := &ProposalProofRequestOptions{
		ProofType:          ProofTypeSgx,
		CompanionProofType: ProofTypeSgxGeth,
		L2BlockNums:        []*big.Int{common.Big1},
	}

	result, err := producer.RequestProof(
		context.Background(),
		opts,
		common.Big1,
		metadata.NewTaikoProposalMetadataShasta(&shastaBindings.ShastaInboxClientProposed{Id: common.Big1}, 0),
		time.Now(),
	)

	require.NoError(t, err)
	require.Equal(t, ProofTypeSgx, result.ProofType)
	require.Equal(t, common.Hex2Bytes("aaaa"), result.Proof)
	require.Equal(t, map[ProofType]int{ProofTypeSgx: 1, ProofTypeSgxGeth: 1}, recorder.requestedTypes())
}

func TestComposeProducerRequestProofRequestsPrimaryAndSgxGethCompanion(t *testing.T) {
	recorder := &raikoRequestRecorder{proofs: map[ProofType]string{
		ProofTypeZKR0:    "0xaaaa",
		ProofTypeSgxGeth: "0xbbbb",
	}}
	server := httptest.NewServer(recorder.handler())
	defer server.Close()

	producer := &ComposeProofProducer{
		RaikoHostEndpoint:   server.URL,
		RaikoRequestTimeout: time.Second,
	}
	opts := &ProposalProofRequestOptions{
		ProofType:          ProofTypeZKR0,
		CompanionProofType: ProofTypeSgxGeth,
		L2BlockNums:        []*big.Int{common.Big1},
	}

	result, err := producer.RequestProof(
		context.Background(),
		opts,
		common.Big1,
		metadata.NewTaikoProposalMetadataShasta(&shastaBindings.ShastaInboxClientProposed{Id: common.Big1}, 0),
		time.Now(),
	)

	require.NoError(t, err)
	require.Equal(t, ProofTypeZKR0, result.ProofType)
	require.Equal(t, common.Hex2Bytes("aaaa"), result.Proof)
	require.Equal(t, map[ProofType]int{ProofTypeZKR0: 1, ProofTypeSgxGeth: 1}, recorder.requestedTypes())
	require.True(t, opts.RethProofGenerated)
	require.True(t, opts.CompanionProofGenerated)
}

func TestComposeProducerAggregateRequestsPrimaryAndSgxGethCompanion(t *testing.T) {
	recorder := &raikoRequestRecorder{proofs: map[ProofType]string{
		ProofTypeZKR0:    "0xaaaa",
		ProofTypeSgxGeth: "0xbbbb",
	}}
	server := httptest.NewServer(recorder.handler())
	defer server.Close()

	producer := &ComposeProofProducer{
		VerifierIDs: map[ProofType]uint8{
			ProofTypeSgxGeth: 1,
			ProofTypeZKR0:    5,
		},
		RaikoHostEndpoint:   server.URL,
		RaikoRequestTimeout: time.Second,
	}
	opts := &ProposalProofRequestOptions{
		ProofType:          ProofTypeZKR0,
		CompanionProofType: ProofTypeSgxGeth,
		L2BlockNums:        []*big.Int{common.Big1},
	}

	result, err := producer.Aggregate(
		context.Background(),
		[]*ProofResponse{
			{
				BatchID:   common.Big1,
				ProofType: ProofTypeZKR0,
				Meta: metadata.NewTaikoProposalMetadataShasta(
					&shastaBindings.ShastaInboxClientProposed{Id: common.Big1},
					0,
				),
				Opts: opts,
			},
		},
		time.Now(),
	)

	require.NoError(t, err)
	require.Equal(t, map[ProofType]int{ProofTypeZKR0: 1, ProofTypeSgxGeth: 1}, recorder.requestedTypes())
	require.Equal(t, uint8(5), result.VerifierID)
	require.Equal(t, common.Hex2Bytes("aaaa"), result.BatchProof)
	require.Equal(t, uint8(1), result.CompanionVerifierID)
	require.Equal(t, common.Hex2Bytes("bbbb"), result.CompanionBatchProof)
	require.True(t, opts.RethProofAggregationGenerated)
	require.True(t, opts.CompanionProofAggregationGenerated)
}

func TestComposeProducerAggregateRequestsPrimaryAndSGXRethCompanion(t *testing.T) {
	recorder := &raikoRequestRecorder{proofs: map[ProofType]string{
		ProofTypeZKSP1: "0xaaaa",
		ProofTypeSgx:   "0xbbbb",
	}}
	server := httptest.NewServer(recorder.handler())
	defer server.Close()

	producer := &ComposeProofProducer{
		VerifierIDs: map[ProofType]uint8{
			ProofTypeSgx:   4,
			ProofTypeZKSP1: 6,
		},
		RaikoHostEndpoint:   server.URL,
		RaikoRequestTimeout: time.Second,
	}
	opts := &ProposalProofRequestOptions{
		ProofType:          ProofTypeZKSP1,
		CompanionProofType: ProofTypeSgx,
		L2BlockNums:        []*big.Int{common.Big1},
	}

	result, err := producer.Aggregate(
		context.Background(),
		[]*ProofResponse{
			{
				BatchID:   common.Big1,
				ProofType: ProofTypeZKSP1,
				Meta: metadata.NewTaikoProposalMetadataShasta(
					&shastaBindings.ShastaInboxClientProposed{Id: common.Big1},
					0,
				),
				Opts: opts,
			},
		},
		time.Now(),
	)

	require.NoError(t, err)
	require.Equal(t, map[ProofType]int{ProofTypeZKSP1: 1, ProofTypeSgx: 1}, recorder.requestedTypes())
	require.Equal(t, uint8(6), result.VerifierID)
	require.Equal(t, common.Hex2Bytes("aaaa"), result.BatchProof)
	require.Equal(t, uint8(4), result.CompanionVerifierID)
	require.Equal(t, common.Hex2Bytes("bbbb"), result.CompanionBatchProof)
}

func TestComposeProducerZkOnlyRequestProofRequestsBothZkProofs(t *testing.T) {
	recorder := &raikoRequestRecorder{proofs: map[ProofType]string{
		// A single SP1 proof from raiko is null, only the RISC0 companion carries bytes.
		ProofTypeZKSP1: "",
		ProofTypeZKR0:  "0xff01",
	}}
	server := httptest.NewServer(recorder.handler())
	defer server.Close()

	var (
		producer = &ComposeProofProducer{
			VerifierIDs: map[ProofType]uint8{
				ProofTypeZKR0:  5,
				ProofTypeZKSP1: 6,
			},
			RaikoHostEndpoint:   server.URL,
			RaikoRequestTimeout: time.Second,
		}
		opts = &ProposalProofRequestOptions{
			ProofType:          ProofTypeZKSP1,
			CompanionProofType: ProofTypeZKR0,
			L2BlockNums:        []*big.Int{common.Big1},
		}
	)

	res, err := producer.RequestProof(
		context.Background(),
		opts,
		common.Big1,
		metadata.NewTaikoProposalMetadataShasta(&shastaBindings.ShastaInboxClientProposed{Id: common.Big1}, 0),
		time.Now(),
	)

	require.NoError(t, err)
	require.Equal(t, ProofTypeZKSP1, res.ProofType)
	require.Equal(t, map[ProofType]int{ProofTypeZKSP1: 1, ProofTypeZKR0: 1}, recorder.requestedTypes())
	for _, req := range recorder.requests {
		require.False(t, req.Aggregate)
	}
	require.True(t, opts.RethProofGenerated)
	require.True(t, opts.CompanionProofGenerated)
}

func TestComposeProducerZkOnlyAggregateRequestsBothZkAggregations(t *testing.T) {
	recorder := &raikoRequestRecorder{proofs: map[ProofType]string{
		ProofTypeZKSP1: "0xaaaa",
		ProofTypeZKR0:  "0xbbbb",
	}}
	server := httptest.NewServer(recorder.handler())
	defer server.Close()

	var (
		producer = &ComposeProofProducer{
			VerifierIDs: map[ProofType]uint8{
				ProofTypeZKR0:  5,
				ProofTypeZKSP1: 6,
			},
			RaikoHostEndpoint:   server.URL,
			RaikoRequestTimeout: time.Second,
		}
		opts = &ProposalProofRequestOptions{
			ProofType:          ProofTypeZKSP1,
			CompanionProofType: ProofTypeZKR0,
			L2BlockNums:        []*big.Int{common.Big1},
		}
	)

	result, err := producer.Aggregate(
		context.Background(),
		[]*ProofResponse{
			{
				BatchID:   common.Big1,
				ProofType: ProofTypeZKSP1,
				Meta: metadata.NewTaikoProposalMetadataShasta(
					&shastaBindings.ShastaInboxClientProposed{Id: common.Big1},
					0,
				),
				Opts: opts,
			},
		},
		time.Now(),
	)

	require.NoError(t, err)
	require.Equal(t, ProofTypeZKSP1, result.ProofType)
	require.Equal(t, map[ProofType]int{ProofTypeZKSP1: 1, ProofTypeZKR0: 1}, recorder.requestedTypes())
	for _, req := range recorder.requests {
		require.True(t, req.Aggregate)
	}
	require.Equal(t, uint8(6), result.VerifierID)
	require.Equal(t, common.Hex2Bytes("aaaa"), result.BatchProof)
	require.Equal(t, uint8(5), result.CompanionVerifierID)
	require.Equal(t, common.Hex2Bytes("bbbb"), result.CompanionBatchProof)
	require.True(t, opts.RethProofAggregationGenerated)
	require.True(t, opts.CompanionProofAggregationGenerated)
}

func TestComposeProducerZkOnlyRequestProofRejectsMismatchedCompanionType(t *testing.T) {
	recorder := &raikoRequestRecorder{
		proofs: map[ProofType]string{
			ProofTypeZKSP1: "",
			ProofTypeZKR0:  "0xff01",
		},
		responseProofType: ProofTypeZKSP1,
	}
	server := httptest.NewServer(recorder.handler())
	defer server.Close()

	producer := &ComposeProofProducer{
		VerifierIDs: map[ProofType]uint8{
			ProofTypeZKR0:  5,
			ProofTypeZKSP1: 6,
		},
		RaikoHostEndpoint:   server.URL,
		RaikoRequestTimeout: time.Second,
	}
	opts := &ProposalProofRequestOptions{
		ProofType:          ProofTypeZKSP1,
		CompanionProofType: ProofTypeZKR0,
		L2BlockNums:        []*big.Int{common.Big1},
	}

	_, err := producer.RequestProof(
		context.Background(),
		opts,
		common.Big1,
		metadata.NewTaikoProposalMetadataShasta(&shastaBindings.ShastaInboxClientProposed{Id: common.Big1}, 0),
		time.Now(),
	)

	require.ErrorContains(t, err, "requested risc0, got sp1")
	require.False(t, opts.CompanionProofGenerated)
}

func TestComposeProducerZkOnlyAggregateRejectsMismatchedCompanionType(t *testing.T) {
	recorder := &raikoRequestRecorder{
		proofs: map[ProofType]string{
			ProofTypeZKSP1: "0xaaaa",
			ProofTypeZKR0:  "0xbbbb",
		},
		responseProofType: ProofTypeZKSP1,
	}
	server := httptest.NewServer(recorder.handler())
	defer server.Close()

	producer := &ComposeProofProducer{
		VerifierIDs: map[ProofType]uint8{
			ProofTypeZKR0:  5,
			ProofTypeZKSP1: 6,
		},
		RaikoHostEndpoint:   server.URL,
		RaikoRequestTimeout: time.Second,
	}
	opts := &ProposalProofRequestOptions{
		ProofType:          ProofTypeZKSP1,
		CompanionProofType: ProofTypeZKR0,
		L2BlockNums:        []*big.Int{common.Big1},
	}

	_, err := producer.Aggregate(
		context.Background(),
		[]*ProofResponse{
			{
				BatchID:   common.Big1,
				ProofType: ProofTypeZKSP1,
				Meta: metadata.NewTaikoProposalMetadataShasta(
					&shastaBindings.ShastaInboxClientProposed{Id: common.Big1},
					0,
				),
				Opts: opts,
			},
		},
		time.Now(),
	)

	require.ErrorContains(t, err, "requested risc0, got sp1")
	require.False(t, opts.CompanionProofAggregationGenerated)
}

// TestComposeProducerAggregateRejectsEmptySP1Proof ensures an aggregated SP1 response without
// proof bytes is reported as an error. Validate lets an empty SP1 proof through because raiko
// answers single SP1 requests without one, so Aggregate has to check the bytes it decodes.
func TestComposeProducerAggregateRejectsEmptySP1Proof(t *testing.T) {
	recorder := &raikoRequestRecorder{proofs: map[ProofType]string{
		ProofTypeZKSP1: "",
		ProofTypeZKR0:  "0xbbbb",
	}}
	server := httptest.NewServer(recorder.handler())
	defer server.Close()

	producer := &ComposeProofProducer{
		VerifierIDs: map[ProofType]uint8{
			ProofTypeZKR0:  5,
			ProofTypeZKSP1: 6,
		},
		RaikoHostEndpoint:   server.URL,
		RaikoRequestTimeout: time.Second,
	}

	_, err := producer.Aggregate(
		context.Background(),
		[]*ProofResponse{
			{
				BatchID:   common.Big1,
				ProofType: ProofTypeZKSP1,
				Meta: metadata.NewTaikoProposalMetadataShasta(
					&shastaBindings.ShastaInboxClientProposed{Id: common.Big1},
					0,
				),
				Opts: &ProposalProofRequestOptions{
					ProofType:          ProofTypeZKSP1,
					CompanionProofType: ProofTypeZKR0,
					L2BlockNums:        []*big.Int{common.Big1},
				},
			},
		},
		time.Now(),
	)

	require.ErrorIs(t, err, ErrEmptyProof)
}

// TestComposeProducerAggregateRejectsEmptySP1CompanionProof covers the same response when SP1
// is the companion proof type.
func TestComposeProducerAggregateRejectsEmptySP1CompanionProof(t *testing.T) {
	recorder := &raikoRequestRecorder{proofs: map[ProofType]string{
		ProofTypeZKR0:  "0xaaaa",
		ProofTypeZKSP1: "",
	}}
	server := httptest.NewServer(recorder.handler())
	defer server.Close()

	producer := &ComposeProofProducer{
		VerifierIDs: map[ProofType]uint8{
			ProofTypeZKR0:  5,
			ProofTypeZKSP1: 6,
		},
		RaikoHostEndpoint:   server.URL,
		RaikoRequestTimeout: time.Second,
	}

	_, err := producer.Aggregate(
		context.Background(),
		[]*ProofResponse{
			{
				BatchID:   common.Big1,
				ProofType: ProofTypeZKR0,
				Meta: metadata.NewTaikoProposalMetadataShasta(
					&shastaBindings.ShastaInboxClientProposed{Id: common.Big1},
					0,
				),
				Opts: &ProposalProofRequestOptions{
					ProofType:          ProofTypeZKR0,
					CompanionProofType: ProofTypeZKSP1,
					L2BlockNums:        []*big.Int{common.Big1},
				},
			},
		},
		time.Now(),
	)

	require.ErrorIs(t, err, ErrEmptyProof)
}

// TestComposeProducerRequestProofRejectsFailedSP1Task ensures a failed SP1 task is not taken as a
// generated proof. Raiko answers a single SP1 request without proof bytes, so only the task status
// tells a failure apart from a success.
func TestComposeProducerRequestProofRejectsFailedSP1Task(t *testing.T) {
	recorder := &raikoRequestRecorder{
		proofs:     map[ProofType]string{ProofTypeSgxGeth: "0xbbbb"},
		statuses:   map[ProofType]string{ProofTypeZKSP1: StatusFailed},
		taskErrors: map[ProofType]string{ProofTypeZKSP1: "prover network rejected the request"},
	}
	server := httptest.NewServer(recorder.handler())
	defer server.Close()

	producer := &ComposeProofProducer{
		RaikoHostEndpoint:   server.URL,
		RaikoRequestTimeout: time.Second,
	}
	opts := &ProposalProofRequestOptions{
		ProofType:          ProofTypeZKSP1,
		CompanionProofType: ProofTypeSgxGeth,
		L2BlockNums:        []*big.Int{common.Big1},
	}

	_, err := producer.RequestProof(
		context.Background(),
		opts,
		common.Big1,
		metadata.NewTaikoProposalMetadataShasta(&shastaBindings.ShastaInboxClientProposed{Id: common.Big1}, 0),
		time.Now(),
	)

	require.ErrorIs(t, err, ErrProofFailed)
	require.ErrorContains(t, err, "prover network rejected the request")
	require.False(t, opts.RethProofGenerated)
}

// TestComposeProducerAggregateRejectsCancelledSP1Task ensures a cancelled SP1 aggregation task is
// reported as a failed task instead of being decoded as a proof.
func TestComposeProducerAggregateRejectsCancelledSP1Task(t *testing.T) {
	recorder := &raikoRequestRecorder{
		proofs:   map[ProofType]string{ProofTypeSgxGeth: "0xbbbb"},
		statuses: map[ProofType]string{ProofTypeZKSP1: StatusCancelled},
	}
	server := httptest.NewServer(recorder.handler())
	defer server.Close()

	producer := &ComposeProofProducer{
		VerifierIDs: map[ProofType]uint8{
			ProofTypeSgxGeth: 1,
			ProofTypeZKSP1:   6,
		},
		RaikoHostEndpoint:   server.URL,
		RaikoRequestTimeout: time.Second,
	}
	opts := &ProposalProofRequestOptions{
		ProofType:          ProofTypeZKSP1,
		CompanionProofType: ProofTypeSgxGeth,
		L2BlockNums:        []*big.Int{common.Big1},
	}

	_, err := producer.Aggregate(
		context.Background(),
		[]*ProofResponse{
			{
				BatchID:   common.Big1,
				ProofType: ProofTypeZKSP1,
				Meta: metadata.NewTaikoProposalMetadataShasta(
					&shastaBindings.ShastaInboxClientProposed{Id: common.Big1},
					0,
				),
				Opts: opts,
			},
		},
		time.Now(),
	)

	require.ErrorIs(t, err, ErrProofFailed)
	require.ErrorContains(t, err, "status: cancelled")
	require.False(t, opts.RethProofAggregationGenerated)
}
