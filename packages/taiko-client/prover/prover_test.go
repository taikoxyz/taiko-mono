package prover

import (
	"context"
	"os"
	"testing"
	"time"

	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/crypto"
	"github.com/stretchr/testify/suite"

	"github.com/taikoxyz/taiko-mono/packages/taiko-client/bindings/metadata"
	"github.com/taikoxyz/taiko-mono/packages/taiko-client/driver"
	"github.com/taikoxyz/taiko-mono/packages/taiko-client/internal/testutils"
	"github.com/taikoxyz/taiko-mono/packages/taiko-client/proposer"
)

type ProverTestSuite struct {
	testutils.ClientTestSuite
	p        *Prover
	cancel   context.CancelFunc
	d        *driver.Driver
	proposer *proposer.Proposer
}

func (s *ProverTestSuite) SetupTest() {
	s.ClientTestSuite.SetupTest()

	var (
		prop              = new(proposer.Proposer)
		l1ProverPrivKey   = s.KeyFromEnv("L1_PROVER_PRIVATE_KEY")
		l1ProposerPrivKey = s.KeyFromEnv("L1_PROPOSER_PRIVATE_KEY")
		clientConfig      = s.ClientConfig()
	)
	clientConfig.Timeout = 3 * time.Second

	ctx, cancel := context.WithCancel(context.Background())
	s.p = new(Prover)
	s.Nil(InitFromConfig(ctx, s.p, &Config{
		ClientConfig:             clientConfig,
		Dummy:                    true,
		ProveUnassignedProposals: true,
		LocalProposerAddresses:   []common.Address{crypto.PubkeyToAddress(l1ProposerPrivKey.PublicKey)},
		BackOffRetryInterval:     3 * time.Second,
		BackOffMaxRetries:        12,
		TxmgrConfigs:             s.TxMgrConfig(l1ProverPrivKey),
		PrivateTxmgrConfigs:      s.TxMgrConfig(l1ProverPrivKey),
		ZKVMProofBufferSize:      1,
		BlockConfirmations:       0,
	}))
	s.cancel = cancel

	d := new(driver.Driver)
	s.Nil(d.InitFromConfig(context.Background(), &driver.Config{
		ClientConfig:       s.ClientConfig(),
		BlobServerEndpoint: s.ParseL1HttpURLFromEnv(),
	}))
	s.d = d

	s.Nil(prop.InitFromConfig(context.Background(), &proposer.Config{
		ClientConfig:            s.ClientConfig(),
		L2SuggestedFeeRecipient: common.HexToAddress(os.Getenv("L2_SUGGESTED_FEE_RECIPIENT")),
		ProposeInterval:         1024 * time.Hour,
		MaxTxListsPerEpoch:      1,
		TxmgrConfigs:            s.TxMgrConfig(l1ProposerPrivKey),
		PrivateTxmgrConfigs:     s.TxMgrConfig(l1ProposerPrivKey),
	}))

	s.proposer = prop
}

func (s *ProverTestSuite) TestInitError() {
	ctx, cancel := context.WithCancel(context.Background())
	cancel()

	s.ErrorIs(InitFromConfig(ctx, new(Prover), &Config{ClientConfig: s.ClientConfig()}), context.Canceled)
}

func (s *ProverTestSuite) TestOnProposal() {
	coreState, err := s.RPCClient.GetCoreState(nil)
	s.Nil(err)
	s.Equal(uint64(2), coreState.NextProposalId.Uint64())
	payload, err := s.RPCClient.GetProposalByID(context.Background(), common.Big1)
	s.Nil(err)
	s.NotNil(payload)

	// `WaitProposalHeader` only resolves a proposal's last block once a block of a newer
	// proposal sits on top of it (boundary confirmation), so each proposal we prove below
	// must have a following proposal already inserted to seal it.

	// Propose a second proposal to seal the first proposal inserted by the shared test setup.
	secondProposal := s.ProposeAndInsertValidBlock(s.proposer, s.d.ChainSyncer().EventSyncer())

	// Prove the first proposal inserted by shared test setup.
	header, err := s.RPCClient.L1.HeaderByHash(context.Background(), payload.Raw.BlockHash)
	s.Nil(err)
	meta := metadata.NewTaikoProposalMetadataShasta(payload, header.Time)
	s.Nil(s.p.eventHandlers.proposalHandler.Handle(context.Background(), meta, func() {}))
	s.Nil(s.p.proofSubmitter.RequestProof(s.p.ctx, <-s.p.proofSubmissionCh))
	s.Nil(s.p.aggregateOp(<-s.p.batchesAggregationNotify))
	s.Nil(s.p.submitProofAggregationOp(<-s.p.batchProofGenerationCh))

	s.ProposeAndInsertValidBlock(s.proposer, s.d.ChainSyncer().EventSyncer())
	s.Nil(s.p.eventHandlers.proposalHandler.Handle(context.Background(), secondProposal, func() {}))
	s.Nil(s.p.proofSubmitter.RequestProof(s.p.ctx, <-s.p.proofSubmissionCh))
	s.Nil(s.p.aggregateOp(<-s.p.batchesAggregationNotify))
	s.Nil(s.p.submitProofAggregationOp(<-s.p.batchProofGenerationCh))

	coreState, err = s.RPCClient.GetCoreState(nil)
	s.Nil(err)
	s.Equal(uint64(2), coreState.LastFinalizedProposalId.Uint64())
}

func (s *ProverTestSuite) TearDownTest() {
	defer s.ClientTestSuite.TearDownTest()

	s.cancel()
	s.p.Close(context.Background())
}

func TestProverTestSuite(t *testing.T) {
	suite.Run(t, new(ProverTestSuite))
}
