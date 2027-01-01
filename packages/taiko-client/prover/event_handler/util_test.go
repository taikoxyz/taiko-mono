package handler

import (
	"context"
	"math/big"
	"testing"
	"time"

	"github.com/ethereum/go-ethereum/common"
	"github.com/prometheus/client_golang/prometheus/testutil"
	"github.com/stretchr/testify/suite"

	"github.com/taikoxyz/taiko-mono/packages/taiko-client/bindings/metadata"
	shastaBindings "github.com/taikoxyz/taiko-mono/packages/taiko-client/bindings/shasta"
	"github.com/taikoxyz/taiko-mono/packages/taiko-client/internal/metrics"
	"github.com/taikoxyz/taiko-mono/packages/taiko-client/internal/testutils"
)

type ProverEventHandlerTestSuite struct {
	testutils.ClientTestSuite
}

func (s *ProverEventHandlerTestSuite) TestProvingWindowRemaining() {
	for _, offset := range []time.Duration{-time.Minute, time.Minute} {
		remaining, err := provingWindowRemaining(s.RPCClient, s.proposalExpiringIn(common.Address{}, offset))
		s.Nil(err)
		s.InDelta(offset, remaining, float64(5*time.Second))
	}
}

func (s *ProverEventHandlerTestSuite) TestCheckExpirationAndSubmitProof() {
	prover, other := common.Address{1}, common.Address{2}

	for _, tc := range []struct {
		name                     string
		proposer                 common.Address
		expiresIn                time.Duration
		proveUnassignedProposals bool
		submitted                bool
	}{
		{"own proposal", prover, time.Minute, false, true},
		{"own expired proposal", prover, -time.Minute, false, true},
		{"skipped unassigned proposal", other, time.Minute, false, false},
		{"skipped unassigned expired proposal", other, -time.Minute, false, false},
		{"unassigned proposal", other, time.Minute, true, false},
		{"unassigned expired proposal", other, -time.Minute, true, true},
	} {
		s.Run(tc.name, func() {
			ch := make(chan *metadata.TaikoProposalMetadataShasta, 1)
			handler := &ProposalEventHandler{
				ProverAddress:            prover,
				RPC:                      s.RPCClient,
				AssignmentExpiredCh:      make(chan *metadata.TaikoProposalMetadataShasta, 1),
				ProofSubmissionCh:        ch,
				ProveUnassignedProposals: tc.proveUnassignedProposals,
			}
			s.Nil(handler.checkExpirationAndSubmitProof(
				context.Background(),
				s.proposalExpiringIn(tc.proposer, tc.expiresIn),
			))
			s.Equal(tc.submitted, len(ch) == 1)
		})
	}
}

func (s *ProverEventHandlerTestSuite) TestAssignmentExpiredHandle() {
	coreState, err := s.RPCClient.GetCoreState(nil)
	s.Nil(err)

	ch := make(chan *metadata.TaikoProposalMetadataShasta, 2)
	handler := NewAssignmentExpiredEventHandler(s.RPCClient, ch)
	handle := func(id *big.Int) {
		s.Nil(handler.Handle(context.Background(), metadata.NewTaikoProposalMetadataShasta(
			&shastaBindings.ShastaInboxClientProposed{Id: id}, 0,
		)))
	}

	handle(coreState.LastFinalizedProposalId)
	s.Never(func() bool { return len(ch) > 0 }, 200*time.Millisecond, 20*time.Millisecond)

	next := new(big.Int).Add(coreState.LastFinalizedProposalId, common.Big1)
	handle(next)
	s.Require().Eventually(func() bool { return len(ch) == 1 }, 5*time.Second, 20*time.Millisecond)
	s.Equal(next, (<-ch).GetProposalID())
}

func (s *ProverEventHandlerTestSuite) TestProofsReceivedHandle() {
	metrics.ProverLatestVerifiedIDGauge.Set(1)
	s.Nil(NewProofsReceivedEventHandler(s.RPCClient).Handle(
		context.Background(),
		&shastaBindings.ShastaInboxClientProved{FirstNewProposalId: common.Big1, LastProposalId: common.Big1},
	))
	// Nothing is proven on the devnet yet: the last finalized L2 block is the genesis block.
	s.Zero(testutil.ToFloat64(metrics.ProverLatestVerifiedIDGauge))
}

// proposalExpiringIn returns an unproven proposal whose proving window ends after the given time.
func (s *ProverEventHandlerTestSuite) proposalExpiringIn(
	proposer common.Address,
	expiresIn time.Duration,
) *metadata.TaikoProposalMetadataShasta {
	configs, err := s.RPCClient.GetProtocolConfigs(nil)
	s.Nil(err)

	provingWindow := time.Duration(configs.ProvingWindow.Uint64()) * time.Second
	return metadata.NewTaikoProposalMetadataShasta(
		&shastaBindings.ShastaInboxClientProposed{Id: common.Big1, Proposer: proposer},
		uint64(time.Now().Add(expiresIn-provingWindow).Unix()),
	)
}

func TestProverEventHandlerTestSuite(t *testing.T) {
	suite.Run(t, new(ProverEventHandlerTestSuite))
}
