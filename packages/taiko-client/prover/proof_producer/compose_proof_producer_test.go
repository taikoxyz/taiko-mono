package producer

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"sync"
	"testing"
	"time"

	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/core/types"
	"github.com/stretchr/testify/require"

	"github.com/taikoxyz/taiko-mono/packages/taiko-client/bindings/metadata"
	shastaBindings "github.com/taikoxyz/taiko-mono/packages/taiko-client/bindings/shasta"
)

func TestComposeProducerRequestProof(t *testing.T) {
	var (
		producer = &ComposeProofProducer{
			Dummy: true,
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
	require.True(t, opts.CompanionProofGenerated)
}

func TestComposeProducerAggregateUsesItemProofType(t *testing.T) {
	opts := newTestOptions(ProofTypeSgx, ProofTypeSgxGeth)
	producer := &ComposeProofProducer{
		VerifierIDs: map[ProofType]uint8{
			ProofTypeSgxGeth: 1,
			ProofTypeSgx:     4,
		},
		Dummy: true,
	}

	result, err := aggregate(producer, opts)

	require.NoError(t, err)
	require.Equal(t, ProofTypeSgx, result.ProofType)
	require.Equal(t, uint8(4), result.VerifierID)
	require.Equal(t, uint8(1), result.CompanionVerifierID)
	require.True(t, opts.CompanionProofAggregationGenerated)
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

func (r *raikoRequestRecorder) handler(t *testing.T) http.HandlerFunc {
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
		if err := json.NewEncoder(w).Encode(&RaikoRequestProofBodyResponse{
			ProofType: responseProofType,
			Data: &RaikoProofData{
				Proof:  r.proofs[body.ProofType],
				Status: r.statuses[body.ProofType],
				Error:  r.taskErrors[body.ProofType],
			},
		}); err != nil {
			t.Errorf("encode proof response: %v", err)
		}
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

// newRecordedProducer returns a producer whose raiko host is the given recorder.
func newRecordedProducer(t *testing.T, recorder *raikoRequestRecorder) *ComposeProofProducer {
	server := httptest.NewServer(recorder.handler(t))
	t.Cleanup(server.Close)
	return &ComposeProofProducer{
		VerifierIDs: map[ProofType]uint8{
			ProofTypeSgxGeth: 1,
			ProofTypeSgx:     4,
			ProofTypeZKR0:    5,
			ProofTypeZKSP1:   6,
		},
		RaikoHostEndpoint:   server.URL,
		RaikoRequestTimeout: time.Second,
	}
}

func newTestOptions(proofType, companionProofType ProofType) *ProposalProofRequestOptions {
	return &ProposalProofRequestOptions{
		ProofType:          proofType,
		CompanionProofType: companionProofType,
		LastHeader:         &types.Header{Number: common.Big1},
		FirstBlockNumber:   common.Big1,
	}
}

func requestProof(producer *ComposeProofProducer, opts *ProposalProofRequestOptions) (*ProofResponse, error) {
	meta := metadata.NewTaikoProposalMetadataShasta(&shastaBindings.ShastaInboxClientProposed{Id: common.Big1}, 0)
	return producer.RequestProof(context.Background(), opts, common.Big1, meta, time.Now())
}

func aggregate(producer *ComposeProofProducer, opts *ProposalProofRequestOptions) (*BatchProofs, error) {
	meta := metadata.NewTaikoProposalMetadataShasta(&shastaBindings.ShastaInboxClientProposed{Id: common.Big1}, 0)
	return producer.Aggregate(context.Background(), []*ProofResponse{
		{BatchID: common.Big1, ProofType: opts.ProofType, Meta: meta, Opts: opts},
	}, time.Now())
}

func TestComposeProducerRequestProofRequestsPrimaryAndSgxGethCompanion(t *testing.T) {
	for _, primary := range []ProofType{ProofTypeSgx, ProofTypeZKR0, ProofTypeZKSP1} {
		t.Run(string(primary), func(t *testing.T) {
			recorder := &raikoRequestRecorder{proofs: map[ProofType]string{
				primary:          "0xaaaa",
				ProofTypeSgxGeth: "0xbbbb",
			}}
			opts := newTestOptions(primary, ProofTypeSgxGeth)

			result, err := requestProof(newRecordedProducer(t, recorder), opts)

			require.NoError(t, err)
			require.Equal(t, primary, result.ProofType)
			require.Equal(t, map[ProofType]int{primary: 1, ProofTypeSgxGeth: 1}, recorder.requestedTypes())
			require.True(t, opts.RethProofGenerated)
			require.True(t, opts.CompanionProofGenerated)
		})
	}
}

func TestComposeProducerRequestProofRefusesEmptyBlockRange(t *testing.T) {
	recorder := &raikoRequestRecorder{}
	opts := newTestOptions(ProofTypeSgx, ProofTypeSgxGeth)
	opts.FirstBlockNumber = common.Big2

	_, err := requestProof(newRecordedProducer(t, recorder), opts)

	require.ErrorIs(t, err, ErrInvalidLength)
	require.Empty(t, recorder.requestedTypes())
}

func TestComposeProducerAggregateRequestsPrimaryAndCompanion(t *testing.T) {
	for _, tc := range []struct {
		primary, companion     ProofType
		primaryID, companionID uint8
	}{
		{ProofTypeSgx, ProofTypeSgxGeth, 4, 1},
		{ProofTypeZKR0, ProofTypeSgxGeth, 5, 1},
		{ProofTypeZKSP1, ProofTypeSgx, 6, 4},
	} {
		t.Run(string(tc.primary), func(t *testing.T) {
			recorder := &raikoRequestRecorder{proofs: map[ProofType]string{
				tc.primary:   "0xaaaa",
				tc.companion: "0xbbbb",
			}}
			opts := newTestOptions(tc.primary, tc.companion)

			result, err := aggregate(newRecordedProducer(t, recorder), opts)

			require.NoError(t, err)
			require.Equal(t, map[ProofType]int{tc.primary: 1, tc.companion: 1}, recorder.requestedTypes())
			require.Equal(t, tc.primaryID, result.VerifierID)
			require.Equal(t, common.Hex2Bytes("aaaa"), result.BatchProof)
			require.Equal(t, tc.companionID, result.CompanionVerifierID)
			require.Equal(t, common.Hex2Bytes("bbbb"), result.CompanionBatchProof)
			require.True(t, opts.RethProofAggregationGenerated)
			require.True(t, opts.CompanionProofAggregationGenerated)
		})
	}
}

func TestComposeProducerRequestProofRejectsMismatchedCompanionType(t *testing.T) {
	recorder := &raikoRequestRecorder{
		proofs: map[ProofType]string{
			ProofTypeZKSP1:   "",
			ProofTypeSgxGeth: "0xff01",
		},
		responseProofType: ProofTypeZKSP1,
	}
	opts := newTestOptions(ProofTypeZKSP1, ProofTypeSgxGeth)

	_, err := requestProof(newRecordedProducer(t, recorder), opts)

	require.ErrorContains(t, err, "requested sgxgeth, got sp1")
	require.False(t, opts.CompanionProofGenerated)
}

func TestComposeProducerAggregateRejectsMismatchedCompanionType(t *testing.T) {
	recorder := &raikoRequestRecorder{
		proofs: map[ProofType]string{
			ProofTypeZKSP1:   "0xaaaa",
			ProofTypeSgxGeth: "0xbbbb",
		},
		responseProofType: ProofTypeZKSP1,
	}
	opts := newTestOptions(ProofTypeZKSP1, ProofTypeSgxGeth)

	_, err := aggregate(newRecordedProducer(t, recorder), opts)

	require.ErrorContains(t, err, "requested sgxgeth, got sp1")
	require.False(t, opts.CompanionProofAggregationGenerated)
}

// TestComposeProducerAggregateRejectsEmptySP1Proof ensures an aggregated SP1 response without
// proof bytes is reported as an error. Validate lets an empty SP1 proof through because raiko
// answers single SP1 requests without one, so Aggregate has to check the bytes it decodes.
func TestComposeProducerAggregateRejectsEmptySP1Proof(t *testing.T) {
	recorder := &raikoRequestRecorder{proofs: map[ProofType]string{
		ProofTypeZKSP1:   "",
		ProofTypeSgxGeth: "0xbbbb",
	}}

	_, err := aggregate(newRecordedProducer(t, recorder), newTestOptions(ProofTypeZKSP1, ProofTypeSgxGeth))

	require.ErrorIs(t, err, ErrEmptyProof)
}

// TestComposeProducerAggregateRejectsEmptyCompanionProof covers a companion proof without bytes.
func TestComposeProducerAggregateRejectsEmptyCompanionProof(t *testing.T) {
	recorder := &raikoRequestRecorder{proofs: map[ProofType]string{
		ProofTypeZKSP1:   "0xaaaa",
		ProofTypeSgxGeth: "0x",
	}}
	opts := newTestOptions(ProofTypeZKSP1, ProofTypeSgxGeth)

	_, err := aggregate(newRecordedProducer(t, recorder), opts)

	require.ErrorIs(t, err, ErrEmptyProof)
	require.False(t, opts.CompanionProofAggregationGenerated)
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
	opts := newTestOptions(ProofTypeZKSP1, ProofTypeSgxGeth)

	_, err := requestProof(newRecordedProducer(t, recorder), opts)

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
	opts := newTestOptions(ProofTypeZKSP1, ProofTypeSgxGeth)

	_, err := aggregate(newRecordedProducer(t, recorder), opts)

	require.ErrorIs(t, err, ErrProofFailed)
	require.ErrorContains(t, err, "status: cancelled")
	require.False(t, opts.RethProofAggregationGenerated)
}
