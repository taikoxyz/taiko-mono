package submitter

import (
	"context"
	"errors"
	"math/big"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	cmap "github.com/orcaman/concurrent-map/v2"
	"github.com/stretchr/testify/suite"

	"github.com/taikoxyz/taiko-mono/packages/taiko-client/bindings/metadata"
	proofProducer "github.com/taikoxyz/taiko-mono/packages/taiko-client/prover/proof_producer"
)

// fakeRisc0Backlog is a programmable Risc0BacklogController for unit tests.
type fakeRisc0Backlog struct {
	clearCalls  atomic.Int32
	clearErr    error
	clean       bool
	statusErr   error
	statusCalls atomic.Int32
}

func (f *fakeRisc0Backlog) ClearBacklog(_ context.Context) error {
	f.clearCalls.Add(1)
	return f.clearErr
}

func (f *fakeRisc0Backlog) StatusClean(_ context.Context) (bool, error) {
	f.statusCalls.Add(1)
	return f.clean, f.statusErr
}

// newRisc0SP1FallbackSubmitter wires mainnet-sized (5) RISC0 and SP1 buffers and caches,
// with a forced aggregation interval that never elapses during a test.
func newRisc0SP1FallbackSubmitter(backlog proofProducer.Risc0BacklogController) *ProofSubmitter {
	return &ProofSubmitter{
		maxRisc0ProofProposalDistance: big.NewInt(30),
		risc0Backlog:                  backlog,
		proofPollingInterval:          time.Millisecond,
		// fireClearAsync reads s.ctx; the breach tests trigger it indirectly.
		ctx: context.Background(),
		proofBuffers: map[proofProducer.ProofType]*proofProducer.ProofBuffer{
			proofProducer.ProofTypeZKR0:  proofProducer.NewProofBuffer(5),
			proofProducer.ProofTypeZKSP1: proofProducer.NewProofBuffer(5),
		},
		proofCacheMaps: map[proofProducer.ProofType]cmap.ConcurrentMap[string, *proofProducer.ProofResponse]{
			proofProducer.ProofTypeZKR0:  cmap.New[*proofProducer.ProofResponse](),
			proofProducer.ProofTypeZKSP1: cmap.New[*proofProducer.ProofResponse](),
		},
		proofSubmissionCh:         make(chan *metadata.TaikoProposalMetadataShasta, 8),
		batchAggregationNotify:    make(chan proofProducer.ProofType, 2),
		flushCacheNotify:          make(chan proofProducer.ProofType, 1),
		forceBatchProvingInterval: time.Hour,
	}
}

type Risc0SP1FallbackTestSuite struct {
	suite.Suite
}

func TestRisc0SP1FallbackTestSuite(t *testing.T) {
	suite.Run(t, new(Risc0SP1FallbackTestSuite))
}

func (s *Risc0SP1FallbackTestSuite) TestMarkSP1FallbackOnlyFirstCallerWins() {
	sub := &ProofSubmitter{}
	s.Nil(sub.maxSP1FallbackProposalID())
	s.True(sub.trackSP1FallbackProposal(big.NewInt(11)))  // first caller latches
	s.False(sub.trackSP1FallbackProposal(big.NewInt(11))) // already latched
	s.NotNil(sub.maxSP1FallbackProposalID())

	sub.resumeRisc0()
	s.Nil(sub.maxSP1FallbackProposalID())
	s.True(sub.trackSP1FallbackProposal(big.NewInt(11))) // can latch again after a resume
}

func (s *Risc0SP1FallbackTestSuite) TestDecideZKProofTypeDefaultDistanceNeverTouchesBacklog() {
	for _, sp1ProofPercentage := range []uint64{0, 50} {
		fake := &fakeRisc0Backlog{clean: true}
		sub := newRisc0SP1FallbackSubmitter(fake)
		sub.maxRisc0ProofProposalDistance = big.NewInt(0) // what init passes for the flag default
		sub.sp1ProofPercentage = sp1ProofPercentage
		for _, proposalID := range []int64{11, 60, 99, 1000} {
			s.Equal(proofProducer.ProofTypeZKSP1,
				sub.decideZKProofType(context.Background(), big.NewInt(proposalID), big.NewInt(10)))
		}
		s.Nil(sub.maxSP1FallbackProposalID())
		s.Zero(fake.clearCalls.Load())
		s.Zero(fake.statusCalls.Load())
	}
}

func (s *Risc0SP1FallbackTestSuite) TestDecideZKProofTypeForceSP1DoesNotClearBacklog() {
	fake := &fakeRisc0Backlog{}
	sub := newRisc0SP1FallbackSubmitter(fake)
	sub.forceSP1Proof = true

	s.Equal(proofProducer.ProofTypeZKSP1, sub.decideZKProofType(context.Background(), big.NewInt(41), big.NewInt(10)))
	s.Nil(sub.maxSP1FallbackProposalID())
	s.Equal(int32(0), fake.clearCalls.Load())
}

func (s *Risc0SP1FallbackTestSuite) TestDecideZKProofTypeSP1ShareBreachDoesNotLatchWhileSP1ShareBlocks() {
	fake := &fakeRisc0Backlog{}
	sub := newRisc0SP1FallbackSubmitter(fake)
	sub.sp1ProofPercentage = 30

	// 120 is in the SP1 share (120 % 100 < 30) and beyond 10 + 30, but 11, which blocks
	// finalization, is in the SP1 share too: falling back to SP1 would not unblock it.
	s.Equal(proofProducer.ProofTypeZKSP1, sub.decideZKProofType(context.Background(), big.NewInt(120), big.NewInt(10)))
	s.Nil(sub.maxSP1FallbackProposalID())
	s.Equal(int32(0), fake.clearCalls.Load())
}

func (s *Risc0SP1FallbackTestSuite) TestDecideZKProofTypeSP1ShareBreachLatchesWhileRisc0ShareBlocks() {
	fake := &fakeRisc0Backlog{clean: true}
	sub := newRisc0SP1FallbackSubmitter(fake)
	sub.maxRisc0ProofProposalDistance = big.NewInt(20)
	sub.sp1ProofPercentage = 30

	// RISC0-share 190 blocks finalization at 189. With a 30-proposal window only 190-219 are
	// requested, and every breach (210-219 > 189 + 20) is in the SP1 share, so 210 must latch.
	s.Equal(proofProducer.ProofTypeZKSP1, sub.decideZKProofType(context.Background(), big.NewInt(210), big.NewInt(189)))
	s.Equal(uint64(210), sub.maxSP1FallbackProposalID().Uint64())

	s.Eventually(func() bool { return fake.clearCalls.Load() == 1 }, time.Second, time.Millisecond)

	// The blocked RISC0-share proposal is now re-proven via SP1 until the fallback range drains.
	s.Equal(proofProducer.ProofTypeZKSP1, sub.decideZKProofType(context.Background(), big.NewInt(190), big.NewInt(189)))
	s.NotNil(sub.maxSP1FallbackProposalID())
	s.Equal(int32(0), fake.statusCalls.Load())
}

func (s *Risc0SP1FallbackTestSuite) TestDecideZKProofTypeSP1ShareDuringFallbackSkipsTrackAndResume() {
	fake := &fakeRisc0Backlog{clean: true}
	sub := newRisc0SP1FallbackSubmitter(fake)
	sub.sp1ProofPercentage = 30
	s.True(sub.trackSP1FallbackProposal(big.NewInt(105)))

	// 111 <= 110 + 1 would let a RISC0-share proposal resume RISC0, but SP1-share
	// proposals never evaluate the resume condition, and 111 is within the distance.
	s.Equal(proofProducer.ProofTypeZKSP1, sub.decideZKProofType(context.Background(), big.NewInt(111), big.NewInt(110)))
	s.Equal(uint64(105), sub.maxSP1FallbackProposalID().Uint64())
	s.Equal(int32(0), fake.statusCalls.Load())
}

func (s *Risc0SP1FallbackTestSuite) TestDecideZKProofTypeRisc0ShareBeyondDistanceStillLatches() {
	fake := &fakeRisc0Backlog{}
	sub := newRisc0SP1FallbackSubmitter(fake)
	sub.sp1ProofPercentage = 30

	// 141 is in the RISC0 share (141 % 100 >= 30) and 141 > 100 + 30 breaches the distance.
	s.Equal(proofProducer.ProofTypeZKSP1, sub.decideZKProofType(context.Background(), big.NewInt(141), big.NewInt(100)))
	s.NotNil(sub.maxSP1FallbackProposalID())

	s.Eventually(func() bool { return fake.clearCalls.Load() == 1 }, time.Second, time.Millisecond)
}

func (s *Risc0SP1FallbackTestSuite) TestDecideZKProofTypeWithinDistanceStaysRisc0() {
	sub := newRisc0SP1FallbackSubmitter(&fakeRisc0Backlog{})
	s.Equal(proofProducer.ProofTypeZKR0, sub.decideZKProofType(context.Background(), big.NewInt(40), big.NewInt(10)))
	s.Nil(sub.maxSP1FallbackProposalID())
}

func (s *Risc0SP1FallbackTestSuite) TestDecideZKProofTypeBreachLatchesAndClearsOnce() {
	fake := &fakeRisc0Backlog{}
	sub := newRisc0SP1FallbackSubmitter(fake)

	s.Equal(
		proofProducer.ProofTypeZKSP1,
		sub.decideZKProofType(context.Background(), big.NewInt(41), big.NewInt(10)),
	) // breach
	s.NotNil(sub.maxSP1FallbackProposalID())

	s.Eventually(func() bool { return fake.clearCalls.Load() == 1 }, time.Second, time.Millisecond)
}

func (s *Risc0SP1FallbackTestSuite) TestFireClearAsyncRetriesThenGivesUp() {
	fake := &fakeRisc0Backlog{clearErr: errors.New("clear failed")}
	sub := newRisc0SP1FallbackSubmitter(fake)

	// Distance breach: 41 > 10 + 30 -> latch + fireClearAsync (which will keep failing).
	s.Equal(proofProducer.ProofTypeZKSP1, sub.decideZKProofType(context.Background(), big.NewInt(41), big.NewInt(10)))
	s.NotNil(sub.maxSP1FallbackProposalID())

	// fireClearAsync retries 1 + clearBackoffMaxRetries times, then gives up.
	s.Eventually(func() bool {
		return fake.clearCalls.Load() == int32(clearBackoffMaxRetries)+1
	}, 2*time.Second, 5*time.Millisecond)

	// Still latched after clear ultimately failed (best-effort; resume is gated elsewhere).
	s.NotNil(sub.maxSP1FallbackProposalID())
}

func (s *Risc0SP1FallbackTestSuite) TestDecideZKProofTypeResume() {
	for _, tc := range []struct {
		name        string
		backlog     *fakeRisc0Backlog
		proposalID  int64
		expected    proofProducer.ProofType
		statusCalls int32
	}{
		{"drained and clean", &fakeRisc0Backlog{clean: true}, 11, proofProducer.ProofTypeZKR0, 1},
		// 20 > 10+1: the status must not be queried before the backlog is drained.
		{"not drained", &fakeRisc0Backlog{clean: true}, 20, proofProducer.ProofTypeZKSP1, 0},
		{"not clean", &fakeRisc0Backlog{}, 11, proofProducer.ProofTypeZKSP1, 1},
		// A status error degrades to the backlog-drained condition alone.
		{"status error", &fakeRisc0Backlog{statusErr: errors.New("absent")}, 11, proofProducer.ProofTypeZKR0, 1},
	} {
		s.Run(tc.name, func() {
			sub := newRisc0SP1FallbackSubmitter(tc.backlog)
			s.True(sub.trackSP1FallbackProposal(big.NewInt(tc.proposalID)))

			s.Equal(tc.expected, sub.decideZKProofType(context.Background(), big.NewInt(tc.proposalID), big.NewInt(10)))
			s.Equal(tc.expected == proofProducer.ProofTypeZKSP1, sub.maxSP1FallbackProposalID() != nil)
			s.Equal(tc.statusCalls, tc.backlog.statusCalls.Load())
		})
	}
}

func (s *Risc0SP1FallbackTestSuite) TestDecideZKProofTypeConcurrentBreachClearsOnce() {
	fake := &fakeRisc0Backlog{}
	sub := newRisc0SP1FallbackSubmitter(fake)

	const n = 50
	var (
		wg          sync.WaitGroup
		nonFallback atomic.Int32
	)
	wg.Add(n)
	for i := 0; i < n; i++ {
		go func() {
			defer wg.Done()
			// 41 > 10 + 30 -> every caller sees a breach and must use SP1.
			if sub.decideZKProofType(context.Background(), big.NewInt(41), big.NewInt(10)) != proofProducer.ProofTypeZKSP1 {
				nonFallback.Add(1)
			}
		}()
	}
	wg.Wait()

	s.Equal(int32(0), nonFallback.Load()) // every caller saw the breach
	s.NotNil(sub.maxSP1FallbackProposalID())
	s.Eventually(func() bool { return fake.clearCalls.Load() == 1 }, time.Second, time.Millisecond)
}

func (s *Risc0SP1FallbackTestSuite) TestDecideZKProofTypeBreachClearsLocalRisc0Buffers() {
	fake := &fakeRisc0Backlog{}
	sub := newRisc0SP1FallbackSubmitter(fake)
	risc0Buffer := sub.proofBuffers[proofProducer.ProofTypeZKR0]
	sp1Buffer := sub.proofBuffers[proofProducer.ProofTypeZKSP1]
	risc0Cache := sub.proofCacheMaps[proofProducer.ProofTypeZKR0]
	sp1Cache := sub.proofCacheMaps[proofProducer.ProofTypeZKSP1]

	// One buffered proof and one cached proof of each type.
	_, err := risc0Buffer.Write(newZKProofResponseForTest(5, proofProducer.ProofTypeZKR0))
	s.NoError(err)
	risc0Cache.Set("6", newZKProofResponseForTest(6, proofProducer.ProofTypeZKR0))
	_, err = sp1Buffer.Write(newZKProofResponseForTest(7, proofProducer.ProofTypeZKSP1))
	s.NoError(err)
	sp1Cache.Set("8", newZKProofResponseForTest(8, proofProducer.ProofTypeZKSP1))

	// Breach (41 > 10+30): latch, flush local RISC0 buffer/cache, resend, clear raiko.
	s.Equal(proofProducer.ProofTypeZKSP1, sub.decideZKProofType(context.Background(), big.NewInt(41), big.NewInt(10)))
	s.NotNil(sub.maxSP1FallbackProposalID())
	s.Equal(0, risc0Buffer.Len())
	s.Equal(0, risc0Cache.Count())
	s.Equal(1, sp1Buffer.Len())
	s.Equal(1, sp1Cache.Count())

	resent := map[uint64]bool{}
	for i := 0; i < 2; i++ {
		select {
		case meta := <-sub.proofSubmissionCh:
			resent[meta.GetProposalID().Uint64()] = true
		case <-time.After(time.Second):
			s.FailNow("expected resend on proofSubmissionCh")
		}
	}
	s.True(resent[5])
	s.True(resent[6])

	s.Eventually(func() bool { return fake.clearCalls.Load() == 1 }, time.Second, time.Millisecond)
}

func newZKProofResponseForTest(id int64, proofType proofProducer.ProofType) *proofProducer.ProofResponse {
	return &proofProducer.ProofResponse{BatchID: big.NewInt(id), Meta: newShastaMetaForTest(id), ProofType: proofType}
}

func (s *Risc0SP1FallbackTestSuite) TestDecideZKProofTypeResumeAggregatesSP1Tail() {
	sub := newRisc0SP1FallbackSubmitter(&fakeRisc0Backlog{clean: true})
	sp1Buffer := sub.proofBuffers[proofProducer.ProofTypeZKSP1]

	// The fallback cycle drains 11 and 12 with SP1: a partial batch, so it does not aggregate yet.
	s.True(sub.trackSP1FallbackProposal(big.NewInt(11)))
	for _, id := range []int64{11, 12} {
		s.NoError(sub.handleProofResponse(
			big.NewInt(11), newZKProofResponseForTest(id, proofProducer.ProofTypeZKSP1),
		))
	}
	s.False(sp1Buffer.IsAggregating())

	// 11 <= 10 + 1 and the backend is clean: 13 resumes RISC0.
	s.Equal(proofProducer.ProofTypeZKR0, sub.decideZKProofType(context.Background(), big.NewInt(13), big.NewInt(10)))
	s.Nil(sub.maxSP1FallbackProposalID())

	// 13 cannot enter the RISC0 buffer until 11 and 12 are finalized, so the resume must
	// aggregate their partial batch now instead of after forceBatchProvingInterval.
	s.NoError(sub.handleProofResponse(
		big.NewInt(11), newZKProofResponseForTest(13, proofProducer.ProofTypeZKR0),
	))
	s.Zero(sub.proofBuffers[proofProducer.ProofTypeZKR0].Len())
	s.True(sub.proofCacheMaps[proofProducer.ProofTypeZKR0].Has("13"))

	s.True(sp1Buffer.IsAggregating())
	s.Equal([]proofProducer.ProofType{proofProducer.ProofTypeZKSP1}, drainAggregationNotify(sub))
}

func (s *Risc0SP1FallbackTestSuite) TestDecideZKProofTypeConcurrentResumeAggregatesSP1TailOnce() {
	sub := newRisc0SP1FallbackSubmitter(&fakeRisc0Backlog{clean: true})
	s.True(sub.trackSP1FallbackProposal(big.NewInt(11)))
	s.NoError(sub.handleProofResponse(
		big.NewInt(11), newZKProofResponseForTest(11, proofProducer.ProofTypeZKSP1),
	))

	const n = 50
	var wg sync.WaitGroup
	wg.Add(n)
	for i := 0; i < n; i++ {
		go func() {
			defer wg.Done()
			sub.decideZKProofType(context.Background(), big.NewInt(12), big.NewInt(10))
		}()
	}
	wg.Wait()

	s.Nil(sub.maxSP1FallbackProposalID())
	s.Equal([]proofProducer.ProofType{proofProducer.ProofTypeZKSP1}, drainAggregationNotify(sub))
}

func (s *Risc0SP1FallbackTestSuite) TestResumeWithOutOfOrderSP1ProofAggregatesRisc0RunEnd() {
	sub := newRisc0SP1FallbackSubmitter(&fakeRisc0Backlog{clean: true})
	sp1Buffer, risc0Buffer := sub.proofBuffers[proofProducer.ProofTypeZKSP1], sub.proofBuffers[proofProducer.ProofTypeZKR0]

	// The fallback cycle proves 11, 12 and, out of order, 14 with SP1 while 13 is still in flight.
	s.True(sub.trackSP1FallbackProposal(big.NewInt(11)))
	for _, id := range []int64{11, 12, 14} {
		s.NoError(sub.handleProofResponse(
			big.NewInt(11), newZKProofResponseForTest(id, proofProducer.ProofTypeZKSP1),
		))
	}
	s.True(sub.proofCacheMaps[proofProducer.ProofTypeZKSP1].Has("14"))

	// 13 resumes RISC0, and 11 and 12 are aggregated and finalized.
	s.Equal(proofProducer.ProofTypeZKR0, sub.decideZKProofType(context.Background(), big.NewInt(13), big.NewInt(10)))
	drainAggregationNotify(sub)
	sp1Buffer.ClearItems(11, 12)

	// 13 is proven with RISC0, but 14 keeps its SP1 proof, so 13 ends a RISC0 run.
	s.NoError(sub.handleProofResponse(
		big.NewInt(13), newZKProofResponseForTest(13, proofProducer.ProofTypeZKR0),
	))
	s.Equal(1, risc0Buffer.Len())
	s.True(risc0Buffer.IsAggregating())
	s.Equal([]proofProducer.ProofType{proofProducer.ProofTypeZKR0}, drainAggregationNotify(sub))
}

func drainAggregationNotify(sub *ProofSubmitter) []proofProducer.ProofType {
	var proofTypes []proofProducer.ProofType
	for {
		select {
		case proofType := <-sub.batchAggregationNotify:
			proofTypes = append(proofTypes, proofType)
		default:
			return proofTypes
		}
	}
}
