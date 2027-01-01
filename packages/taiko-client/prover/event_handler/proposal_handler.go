package handler

import (
	"slices"
	"time"

	"github.com/ethereum/go-ethereum/common"

	"github.com/taikoxyz/taiko-mono/packages/taiko-client/bindings/metadata"
	"github.com/taikoxyz/taiko-mono/packages/taiko-client/pkg/rpc"
	state "github.com/taikoxyz/taiko-mono/packages/taiko-client/prover/shared_state"
)

type ProposalEventHandler struct {
	SharedState              *state.SharedState
	ProverAddress            common.Address
	RPC                      *rpc.Client
	LocalProposerAddresses   []common.Address
	AssignmentExpiredCh      chan<- *metadata.TaikoProposalMetadataShasta
	ProofSubmissionCh        chan<- *metadata.TaikoProposalMetadataShasta
	BackOffRetryInterval     time.Duration
	BackOffMaxRetries        uint64
	ProveUnassignedProposals bool
}

// shouldProve checks whether the assigned prover is this prover or one of the local proposers.
func (h *ProposalEventHandler) shouldProve(assignedProver common.Address) bool {
	return assignedProver == h.ProverAddress ||
		slices.Contains(h.LocalProposerAddresses, assignedProver)
}
