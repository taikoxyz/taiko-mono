package submitter

import (
	"context"
	"math/big"
	"net/http/httptest"
	"os"
	"os/exec"
	"testing"
	"time"

	"github.com/cenkalti/backoff/v4"
	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/common/hexutil"
	"github.com/ethereum/go-ethereum/core/types"
	"github.com/ethereum/go-ethereum/log"
	gethrpc "github.com/ethereum/go-ethereum/rpc"
	cmap "github.com/orcaman/concurrent-map/v2"
	"github.com/stretchr/testify/require"

	"github.com/taikoxyz/taiko-mono/packages/taiko-client/bindings/metadata"
	shastaBindings "github.com/taikoxyz/taiko-mono/packages/taiko-client/bindings/shasta"
	"github.com/taikoxyz/taiko-mono/packages/taiko-client/pkg/rpc"
	proofProducer "github.com/taikoxyz/taiko-mono/packages/taiko-client/prover/proof_producer"
)

func TestProofDistributionWithOutOfOrderResponses(t *testing.T) {
	buffer := proofProducer.NewProofBuffer(8)
	cacheMap := cmap.New[*proofProducer.ProofResponse]()

	submitter := &ProofSubmitter{
		proofBuffers: map[proofProducer.ProofType]*proofProducer.ProofBuffer{
			proofProducer.ProofTypeSgx: buffer,
		},
		proofCacheMaps: map[proofProducer.ProofType]cmap.ConcurrentMap[string, *proofProducer.ProofResponse]{
			proofProducer.ProofTypeSgx: cacheMap,
		},
		batchAggregationNotify:    make(chan proofProducer.ProofType, 1),
		flushCacheNotify:          make(chan proofProducer.ProofType, 1),
		forceBatchProvingInterval: time.Hour,
	}

	fromID := big.NewInt(1)

	responses := []*proofProducer.ProofResponse{
		newProofResponse(1),
		newProofResponse(3),
		newProofResponse(2),
	}

	for i := range responses {
		require.NoError(t, submitter.handleProofResponse(fromID, responses[i]))
	}

	bufferItems := buffer.ReadAll()
	require.Len(t, bufferItems, 3)
	require.Equal(t, uint64(1), bufferItems[0].BatchID.Uint64())
	require.Equal(t, uint64(2), bufferItems[1].BatchID.Uint64())
	require.Equal(t, uint64(3), bufferItems[2].BatchID.Uint64())

	require.Empty(t, cacheMap.Keys())
}

func TestIsProposalOutOfRange(t *testing.T) {
	t.Run("count less than one disables range check", func(t *testing.T) {
		submitter := &ProofSubmitter{proposalWindowSize: big.NewInt(0)}
		require.False(t, submitter.isProposalOutOfRange(big.NewInt(1000), big.NewInt(1)))
	})

	t.Run("count equals one only allows next proposal", func(t *testing.T) {
		submitter := &ProofSubmitter{proposalWindowSize: big.NewInt(1)}
		lastFinalizedProposalID := big.NewInt(10)
		require.False(t, submitter.isProposalOutOfRange(big.NewInt(11), lastFinalizedProposalID))
		require.True(t, submitter.isProposalOutOfRange(big.NewInt(12), lastFinalizedProposalID))
	})

	t.Run("upper bound is inclusive", func(t *testing.T) {
		submitter := &ProofSubmitter{proposalWindowSize: big.NewInt(100)}
		lastFinalizedProposalID := big.NewInt(1000)
		require.False(t, submitter.isProposalOutOfRange(big.NewInt(1100), lastFinalizedProposalID))
		require.True(t, submitter.isProposalOutOfRange(big.NewInt(1101), lastFinalizedProposalID))
	})
}

func TestFlushCacheSkipsEmptyCache(t *testing.T) {
	submitter := &ProofSubmitter{
		proofBuffers: map[proofProducer.ProofType]*proofProducer.ProofBuffer{
			proofProducer.ProofTypeSgx: proofProducer.NewProofBuffer(8),
		},
		proofCacheMaps: map[proofProducer.ProofType]cmap.ConcurrentMap[string, *proofProducer.ProofResponse]{
			proofProducer.ProofTypeSgx: cmap.New[*proofProducer.ProofResponse](),
		},
	}

	require.NotPanics(t, func() {
		require.NoError(t, submitter.FlushCache(t.Context(), proofProducer.ProofTypeSgx))
	})
}

// reorgedChain serves L1 and an L2 that reorgs after the read of proposal 2, which then ended at block 2. Now
// proposal 1 ends at block 3.
type reorgedChain struct{}

func (reorgedChain) ChainId() hexutil.Uint64 { return 1 }

func (reorgedChain) LastBlockIDByBatchID(proposalID *hexutil.Big) *hexutil.Big {
	if proposalID.ToInt().Cmp(common.Big2) == 0 {
		return (*hexutil.Big)(common.Big2)
	}
	return (*hexutil.Big)(common.Big3)
}

func (reorgedChain) L1OriginByID(_ *hexutil.Big) any { return nil }

func (reorgedChain) GetBlockByNumber(number *hexutil.Big, _ bool) *types.Header {
	block := number.ToInt()
	return &types.Header{Number: block, Difficulty: new(big.Int), Extra: []byte{0, 0, 0, 0, 0, 0, byte(block.Uint64())}}
}

// Call returns a core state without finalized proposals.
func (reorgedChain) Call(_, _ any) hexutil.Bytes { return make(hexutil.Bytes, 6*32) }

// requireProverStops runs the calling test again in a child process, where run has to end the process with the log
// message.
func requireProverStops(t *testing.T, message string, run func(*ProofSubmitter) error) {
	const child = "TEST_PROVER_STOPS"
	if os.Getenv(child) == "" {
		cmd := exec.Command(os.Args[0], "-test.run=^"+t.Name()+"$")
		cmd.Env = append(os.Environ(), child+"=1")
		output, err := cmd.CombinedOutput()
		require.Error(t, err)
		require.Contains(t, string(output), message)
		require.NotContains(t, string(output), "FAIL")
		return
	}

	log.SetDefault(log.NewLogger(log.NewTerminalHandler(os.Stderr, false)))
	server := gethrpc.NewServer()
	for _, namespace := range []string{"eth", "taiko", "taikoAuth"} {
		require.NoError(t, server.RegisterName(namespace, reorgedChain{}))
	}
	client, err := rpc.NewEthClient(t.Context(), httptest.NewServer(server).URL, 0)
	require.NoError(t, err)
	inbox, err := shastaBindings.NewShastaInboxClient(common.Address{}, client)
	require.NoError(t, err)
	t.Errorf("the prover goes on: %v", run(&ProofSubmitter{rpc: &rpc.Client{
		L1:            client,
		L2:            client,
		L2Engine:      &rpc.EngineClient{Client: client.Client},
		ShastaClients: &rpc.ShastaClients{Inbox: inbox},
	}}))
}

func TestRequestProofStopsProverOnReversedBlockRange(t *testing.T) {
	requireProverStops(t, "L1 reorg replaced a proposal", func(s *ProofSubmitter) error {
		return s.RequestProof(t.Context(), newShastaMetaForTest(2))
	})
}

func TestBatchSubmitProofsStopsProverOnEmptyBlockRange(t *testing.T) {
	requireProverStops(t, "Proof covers no blocks", func(s *ProofSubmitter) error {
		proof := newProofResponse(2)
		proof.Meta = newShastaMetaForTest(2)
		proof.Opts = &proofProducer.ProposalProofRequestOptions{
			EventL1Hash:      reorgedChain{}.GetBlockByNumber((*hexutil.Big)(common.Big0), false).Hash(),
			FirstBlockNumber: common.Big3,
			LastHeader:       &types.Header{Number: common.Big2},
		}
		return s.BatchSubmitProofs(t.Context(), &proofProducer.BatchProofs{
			ProofResponses: []*proofProducer.ProofResponse{proof},
			BatchIDs:       []*big.Int{proof.BatchID},
			ProofType:      proof.ProofType,
		})
	})
}

type failingProofProducer struct{ proofProducer.ProofProducer }

func (failingProofProducer) Aggregate(
	context.Context, []*proofProducer.ProofResponse, time.Time,
) (*proofProducer.BatchProofs, error) {
	return nil, proofProducer.ErrProofInProgress
}

func TestAggregateProofsByTypeClearsBufferWhenRetryStops(t *testing.T) {
	buffer := proofProducer.NewProofBuffer(1)
	_, err := buffer.Write(newProofResponse(1))
	require.NoError(t, err)
	require.True(t, buffer.MarkAggregatingIfNot())
	submitter := &ProofSubmitter{
		zkvmProofProducer:    failingProofProducer{},
		proofBuffers:         map[proofProducer.ProofType]*proofProducer.ProofBuffer{proofProducer.ProofTypeSgx: buffer},
		proofPollingInterval: backoff.Stop,
	}

	require.ErrorIs(t,
		submitter.AggregateProofsByType(t.Context(), proofProducer.ProofTypeSgx), proofProducer.ErrProofInProgress)

	// The buffer takes the next proof and can be aggregated again.
	_, err = buffer.Write(newProofResponse(2))
	require.NoError(t, err)
	require.True(t, buffer.MarkAggregatingIfNot())
}

func newShastaMetaForTest(id int64) *metadata.TaikoProposalMetadataShasta {
	return metadata.NewTaikoProposalMetadataShasta(
		&shastaBindings.ShastaInboxClientProposed{
			Id:       big.NewInt(id),
			Proposer: common.Address{},
		},
		0,
	)
}

func newProofResponse(id int64) *proofProducer.ProofResponse {
	return &proofProducer.ProofResponse{
		BatchID:   big.NewInt(id),
		ProofType: proofProducer.ProofTypeSgx,
	}
}
