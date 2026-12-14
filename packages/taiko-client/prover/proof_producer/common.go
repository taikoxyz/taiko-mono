package producer

import (
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"time"

	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/log"
	"github.com/go-resty/resty/v2"

	"github.com/taikoxyz/taiko-mono/packages/taiko-client/internal/metrics"
)

// RaikoRequestProofBodyResponse represents the JSON body of the response of the proof requests.
type RaikoRequestProofBodyResponse struct {
	Data            *RaikoProofData `json:"data"`
	ErrorMessage    string          `json:"message"`
	Error           string          `json:"error"`
	ProofType       ProofType       `json:"proof_type"`
	ProposalIDStart uint64          `json:"proposal_id_start"`
	ProposalIDEnd   uint64          `json:"proposal_id_end"`
}

// Validate validates the response of the proof requests.
func (res *RaikoRequestProofBodyResponse) Validate() error {
	if len(res.ErrorMessage) > 0 || len(res.Error) > 0 {
		return fmt.Errorf(
			"failed to get proof, err: %s, msg: %s, type: %s",
			res.Error,
			res.ErrorMessage,
			res.ProofType,
		)
	}

	if res.Data == nil {
		return fmt.Errorf("unexpected structure error, proofType: %s", res.ProofType)
	}
	if res.Data.Status == ErrProofInProgress.Error() {
		return ErrProofInProgress
	}
	if res.Data.Status == StatusRegistered {
		return ErrRetry
	}
	// Raiko answers a failed or cancelled task with HTTP 200, no proof and the reason in data.error.
	if res.Data.Status == StatusFailed || res.Data.Status == StatusCancelled {
		return fmt.Errorf(
			"%w, status: %s, err: %s, type: %s",
			ErrProofFailed,
			res.Data.Status,
			res.Data.Error,
			res.ProofType,
		)
	}
	// Note: Since the single sp1 proof from raiko is null, we need to ignore the case.
	if ProofTypeZKSP1 != res.ProofType &&
		len(res.Data.Proof) == 0 {
		return ErrEmptyProof
	}

	return nil
}

// decodeRaikoProof decodes the hex proof string of a raiko response. Validate lets an empty SP1
// proof through, because raiko answers single SP1 requests without one, so callers that need the
// proof bytes get ErrEmptyProof here instead of slicing an empty string.
func decodeRaikoProof(proof string) ([]byte, error) {
	b := common.FromHex(proof)
	if len(b) == 0 {
		return nil, ErrEmptyProof
	}
	return b, nil
}

// RaikoProofData represents the JSON body of the response of the proof requests.
type RaikoProofData struct {
	Proof  string `json:"proof"`
	Status string `json:"status"`
	Error  string `json:"error"`
}

// raikoHTTPClient is the shared resty client used for all raiko HTTP requests.
// Each request carries its own deadline via the per-call context, matching the
// previous net/http behavior.
var raikoHTTPClient = resty.New()

// requestRaiko sends an HTTP request to a raiko endpoint with the shared resty
// client and unmarshals a successful (HTTP 200) JSON response into U. A nil body
// is sent without a request body; a non-nil body is JSON-encoded. The response is
// always parsed as JSON, regardless of the Content-Type the server returns.
func requestRaiko[U any](
	ctx context.Context,
	method string,
	url string,
	apiKey string,
	body any,
) (*U, error) {
	var output U
	req := raikoHTTPClient.R().
		SetContext(ctx).
		ForceContentType("application/json").
		SetResult(&output)
	if body != nil {
		req = req.SetHeader("Content-Type", "application/json").SetBody(body)
	}
	if len(apiKey) > 0 {
		req = req.SetHeader("X-API-KEY", apiKey)
	}

	log.Debug("Requesting raiko", "url", url, "method", method, "body", raikoRequestLogBody(body))
	resp, err := req.Execute(method, url)
	if err != nil {
		return nil, err
	}

	if resp.StatusCode() != http.StatusOK {
		// Check for rate limiting (429 Too Many Requests)
		if resp.StatusCode() == http.StatusTooManyRequests {
			log.Error("Rate limit on L2 RPC has been reached. Using your own Taiko L2 node as RPC for Raiko is recommended")
		}

		return nil, fmt.Errorf("failed to request raiko, url: %s, statusCode: %d", url, resp.StatusCode())
	}

	log.Debug("Raiko response", "url", url, "body", string(resp.Body()))
	return &output, nil
}

// requestHTTPProof sends a POST request with the given JSON body to a raiko proof
// endpoint and unmarshals the response into U.
func requestHTTPProof[T, U any](ctx context.Context, url string, apiKey string, reqBody T) (*U, error) {
	return requestRaiko[U](ctx, http.MethodPost, url, apiKey, reqBody)
}

func raikoRequestLogBody(body any) any {
	if body == nil {
		return nil
	}
	encoded, err := json.Marshal(body)
	if err != nil {
		return body
	}
	return string(encoded)
}

// updateProvingMetrics updates the metrics for the given proof type, including
// the generation time and the number of proofs generated.
func updateProvingMetrics(proofType ProofType, requestAt time.Time, isAggregation bool) {
	generationTime := time.Since(requestAt).Seconds()
	if isAggregation {
		// nolint:exhaustive
		// We deliberately handle only known proof types and catch others in default case
		switch proofType {
		case ProofTypeSgxGeth:
			metrics.ProverSgxGethAggregationGenerationTime.Set(generationTime)
			metrics.ProverSgxGethAggregationGenerationTimeSum.Add(generationTime)
			metrics.ProverSgxGethProofAggregationGeneratedCounter.Add(1)
		case ProofTypeSgx:
			metrics.ProverSGXAggregationGenerationTime.Set(generationTime)
			metrics.ProverSGXAggregationGenerationTimeSum.Add(generationTime)
			metrics.ProverSgxProofAggregationGeneratedCounter.Add(1)
		case ProofTypeZKR0:
			metrics.ProverR0AggregationGenerationTime.Set(generationTime)
			metrics.ProverR0AggregationGenerationTimeSum.Add(generationTime)
			metrics.ProverR0ProofAggregationGeneratedCounter.Add(1)
		case ProofTypeZKSP1:
			metrics.ProverSP1AggregationGenerationTime.Set(generationTime)
			metrics.ProverSP1AggregationGenerationTimeSum.Add(generationTime)
			metrics.ProverSp1ProofAggregationGeneratedCounter.Add(1)
		default:
			log.Error("Unknown proof type", "proofType", proofType)
		}
	} else {
		// nolint:exhaustive
		// We deliberately handle only known proof types and catch others in default case
		switch proofType {
		case ProofTypeSgxGeth:
			metrics.ProverSgxGethProofGenerationTime.Set(generationTime)
			metrics.ProverSgxGethProofGenerationTimeSum.Add(generationTime)
			metrics.ProverSgxGethProofGeneratedCounter.Add(1)
		case ProofTypeSgx:
			metrics.ProverSgxProofGenerationTime.Set(generationTime)
			metrics.ProverSgxProofGenerationTimeSum.Add(generationTime)
			metrics.ProverSgxProofGeneratedCounter.Add(1)
		case ProofTypeZKR0:
			metrics.ProverR0ProofGenerationTime.Set(generationTime)
			metrics.ProverR0ProofGenerationTimeSum.Add(generationTime)
			metrics.ProverR0ProofGeneratedCounter.Add(1)
		case ProofTypeZKSP1:
			metrics.ProverSP1ProofGenerationTime.Set(generationTime)
			metrics.ProverSP1ProofGenerationTimeSum.Add(generationTime)
			metrics.ProverSp1ProofGeneratedCounter.Add(1)
		default:
			log.Error("Unknown proof type", "proofType", proofType)
		}
	}
}
