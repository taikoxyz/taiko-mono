package handler

import (
	"context"
	"fmt"

	"github.com/ethereum/go-ethereum/accounts/abi/bind"
	"github.com/ethereum/go-ethereum/log"

	"github.com/taikoxyz/taiko-mono/packages/taiko-client/bindings/metadata"
	"github.com/taikoxyz/taiko-mono/packages/taiko-client/pkg/rpc"
)

type AssignmentExpiredEventHandler struct {
	rpc               *rpc.Client
	proofSubmissionCh chan<- *metadata.TaikoProposalMetadataShasta
}

func NewAssignmentExpiredEventHandler(
	rpc *rpc.Client,
	proofSubmissionCh chan *metadata.TaikoProposalMetadataShasta,
) *AssignmentExpiredEventHandler {
	return &AssignmentExpiredEventHandler{
		rpc,
		proofSubmissionCh,
	}
}

func (h *AssignmentExpiredEventHandler) Handle(
	ctx context.Context,
	meta *metadata.TaikoProposalMetadataShasta,
) error {
	proposalID := meta.GetProposalID()
	coreState, err := h.rpc.GetCoreState(&bind.CallOpts{Context: ctx})
	if err != nil {
		return fmt.Errorf("failed to get core state: %w", err)
	}

	if proposalID.Cmp(coreState.LastFinalizedProposalId) <= 0 {
		log.Info(
			"Proposal already finalized, skip proof submission",
			"proposalID", proposalID,
			"lastFinalizedProposalId", coreState.LastFinalizedProposalId,
		)
		return nil
	}

	log.Info(
		"Proof assignment window expired",
		"proposalID", proposalID,
		"assignedProver", meta.GetProposer(),
	)
	go func() { h.proofSubmissionCh <- meta }()
	return nil
}
