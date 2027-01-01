package transaction

import (
	"context"
	"fmt"
	"math/big"

	"github.com/ethereum-optimism/optimism/op-service/txmgr"
	"github.com/ethereum/go-ethereum/accounts/abi/bind"
	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/log"

	"github.com/taikoxyz/taiko-mono/packages/taiko-client/bindings/encoding"
	shastaBindings "github.com/taikoxyz/taiko-mono/packages/taiko-client/bindings/shasta"
	"github.com/taikoxyz/taiko-mono/packages/taiko-client/pkg/rpc"
	proofProducer "github.com/taikoxyz/taiko-mono/packages/taiko-client/prover/proof_producer"
)

type TxBuilder func(txOpts *bind.TransactOpts) (*txmgr.TxCandidate, error)

type ProveBatchesTxBuilder struct {
	rpc          *rpc.Client
	inboxAddress common.Address
}

func NewProveBatchesTxBuilder(
	rpc *rpc.Client,
	inboxAddress common.Address,
) *ProveBatchesTxBuilder {
	return &ProveBatchesTxBuilder{rpc: rpc, inboxAddress: inboxAddress}
}

func (a *ProveBatchesTxBuilder) BuildProveBatchesShasta(
	ctx context.Context,
	batchProof *proofProducer.BatchProofs,
) TxBuilder {
	return func(txOpts *bind.TransactOpts) (*txmgr.TxCandidate, error) {
		var (
			proposals = make([]*shastaBindings.ShastaInboxClientProposed, len(batchProof.ProofResponses))
			input     = &shastaBindings.IInboxProveInput{
				Commitment: shastaBindings.IInboxCommitment{ActualProver: txOpts.From},
			}
		)

		for i, proofResponse := range batchProof.ProofResponses {
			proposals[i] = proofResponse.Meta.Shasta().GetEventData()
			lastHeader := proofResponse.Opts.LastHeader

			proposalHash, err := a.rpc.GetProposalHash(nil, proposals[i].Id)
			if err != nil {
				return nil, encoding.TryParsingCustomError(err)
			}

			if i == 0 {
				input.Commitment.FirstProposalId = proposals[i].Id
				// The parent of the first proposal's first block is the previous proposal's
				// last block, so its hash is exactly that block's ParentHash. Reading the
				// block by number works for beacon-synced blocks (no L1Origin) and the
				// genesis-parent case alike.
				block, err := a.rpc.L2.BlockByNumber(ctx, proofResponse.Opts.FirstBlockNumber)
				if err != nil {
					return nil, err
				}
				input.Commitment.FirstProposalParentBlockHash = block.ParentHash()
			}

			if i == len(batchProof.ProofResponses)-1 {
				input.Commitment.LastProposalHash = proposalHash
				input.Commitment.EndBlockNumber = lastHeader.Number
				input.Commitment.EndStateRoot = lastHeader.Root
			}

			input.Commitment.Transitions = append(input.Commitment.Transitions, shastaBindings.IInboxTransition{
				Proposer:  proposals[i].Proposer,
				Timestamp: new(big.Int).SetUint64(proofResponse.Meta.Shasta().GetTimestamp()),
				BlockHash: lastHeader.Hash(),
			})

			log.Info(
				"Build proposal proof submission transaction",
				"proposalID", proposals[i].Id,
				"proposalHash", proposalHash,
				"end", lastHeader.Number,
				"designatedProver", proposals[i].Proposer,
				"actualProver", txOpts.From,
				"firstProposalParentBlockHash", common.Bytes2Hex(input.Commitment.FirstProposalParentBlockHash[:]),
			)
		}

		for i := 1; i < len(proposals); i++ {
			if proposals[i].Id.Uint64() != proposals[i-1].Id.Uint64()+1 {
				return nil, fmt.Errorf(
					"non-consecutive proposals: %d -> %d",
					proposals[i-1].Id,
					proposals[i].Id)
			}
		}

		inputData, err := a.rpc.EncodeProveInput(&bind.CallOpts{Context: txOpts.Context}, input)
		if err != nil {
			return nil, encoding.TryParsingCustomError(err)
		}
		log.Info(
			"Verifier information",
			"companionVerifierID", batchProof.CompanionVerifierID,
			"companionProof", common.Bytes2Hex(batchProof.CompanionBatchProof),
			"VerifierID", batchProof.VerifierID,
		)

		// ComposeVerifier requires ascending verifier IDs. The companion is SGX_GETH (1) or SGX_RETH (4),
		// always below the primary proof's ID (see prover/init.go).
		encodedSubProofs, err := encoding.EncodeBatchesSubProofs([]encoding.SubProofShasta{
			{VerifierId: batchProof.CompanionVerifierID, Proof: batchProof.CompanionBatchProof},
			{VerifierId: batchProof.VerifierID, Proof: batchProof.BatchProof},
		})
		if err != nil {
			return nil, err
		}

		data, err := encoding.ShastaInboxABI.Pack("prove", inputData, encodedSubProofs)
		if err != nil {
			return nil, encoding.TryParsingCustomError(err)
		}

		return &txmgr.TxCandidate{
			TxData:   data,
			To:       &a.inboxAddress,
			GasLimit: txOpts.GasLimit,
		}, nil
	}
}
