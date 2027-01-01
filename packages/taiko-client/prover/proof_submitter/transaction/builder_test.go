package transaction

import (
	"context"

	"github.com/ethereum/go-ethereum/accounts/abi/bind"
	"github.com/ethereum/go-ethereum/common"

	"github.com/taikoxyz/taiko-mono/packages/taiko-client/bindings/encoding"
	"github.com/taikoxyz/taiko-mono/packages/taiko-client/bindings/metadata"
	shastaBindings "github.com/taikoxyz/taiko-mono/packages/taiko-client/bindings/shasta"
	producer "github.com/taikoxyz/taiko-mono/packages/taiko-client/prover/proof_producer"
)

func (s *TransactionTestSuite) TestBuildTxs() {
	header, err := s.RPCClient.L2.HeaderByNumber(context.Background(), nil)
	s.Nil(err)
	s.NotNil(header)

	builder := s.builder.BuildProveBatchesShasta(context.Background(), &producer.BatchProofs{
		ProofResponses: []*producer.ProofResponse{{
			BatchID: common.Big1,
			Meta:    metadata.NewTaikoProposalMetadataShasta(&shastaBindings.ShastaInboxClientProposed{Id: common.Big1}, 0),
			Opts: &producer.ProposalProofRequestOptions{
				LastHeader:       header,
				FirstBlockNumber: header.Number,
			},
			ProofType: producer.ProofTypeZKSP1,
		}},
		CompanionBatchProof: []byte{0x01},
		CompanionVerifierID: 1,
		BatchProof:          []byte{0x06},
		VerifierID:          6,
	})
	candidate, err := builder(&bind.TransactOpts{})
	s.Nil(err)

	// ComposeVerifier rejects sub-proofs that are not in ascending verifier ID order.
	subProofs, err := encoding.EncodeBatchesSubProofs([]encoding.SubProofShasta{
		{VerifierId: 1, Proof: []byte{0x01}},
		{VerifierId: 6, Proof: []byte{0x06}},
	})
	s.Nil(err)
	args, err := encoding.ShastaInboxABI.Methods["prove"].Inputs.Unpack(candidate.TxData[4:])
	s.Nil(err)
	s.Equal(subProofs, args[1])
}
