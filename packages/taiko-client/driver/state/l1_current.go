package state

import (
	"context"
	"errors"
	"fmt"
	"math/big"

	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/core"
	"github.com/ethereum/go-ethereum/core/types"
	"github.com/ethereum/go-ethereum/log"
)

func (s *State) GetL1Current() *types.Header {
	return s.l1Current.Load().(*types.Header)
}

func (s *State) SetL1Current(h *types.Header) {
	if h == nil {
		log.Warn("Empty l1 current cursor")
		return
	}
	log.Debug("Set L1 current cursor", "number", h.Number)
	s.l1Current.Store(h)
}

// ResetL1Current resets the l1Current cursor to the L1 anchor block of the last L2 block of the previous proposal,
// or to the inbox activation block if the given L2 block belongs to the first proposal.
func (s *State) ResetL1Current(ctx context.Context, blockID *big.Int) error {
	if blockID == nil {
		return errors.New("empty block ID")
	}

	if blockID.Cmp(common.Big0) == 0 {
		log.Info("Reset L1 current cursor to genesis L1 height", "blockID", blockID)
		l1Current, err := s.rpc.GetGenesisL1Header(ctx)
		if err != nil {
			return fmt.Errorf("failed to get L1 header at genesis height: %w", err)
		}
		s.SetL1Current(l1Current)
		return nil
	}

	block, err := s.rpc.L2.BlockByNumber(ctx, blockID)
	if err != nil {
		return fmt.Errorf("failed to get L2 header by number (%d): %w", blockID, err)
	}

	if block.Transactions().Len() == 0 {
		return fmt.Errorf("no transactions found in block %d", blockID)
	}

	var proposedIn *big.Int
	// The cursor comes from the last block of the proposal before the one that contains this block.
	proposalID, err := core.DecodeShastaProposalID(block.Extra())
	if err != nil {
		return fmt.Errorf("failed to decode proposal ID from block %d: %w", blockID, err)
	}
	if proposalID.Cmp(common.Big1) <= 0 {
		if proposedIn, err = s.rpc.GetActivationBlockNumber(ctx); err != nil {
			return fmt.Errorf("failed to get activation block number: %w", err)
		}
	} else {
		blockIDFromLastProposal, err := s.rpc.L2Engine.LastBlockIDByBatchID(ctx, new(big.Int).Sub(proposalID, common.Big1))
		if err != nil {
			return fmt.Errorf("failed to get last block ID for proposal %d: %w", new(big.Int).Sub(proposalID, common.Big1), err)
		}
		if blockIDFromLastProposal == nil {
			return fmt.Errorf("no last block ID found for proposal %d", new(big.Int).Sub(proposalID, common.Big1))
		}

		blockFromLastProposal, err := s.rpc.L2.BlockByNumber(ctx, blockIDFromLastProposal.ToInt())
		if err != nil {
			return fmt.Errorf("failed to get L2 block by number (%d): %w", blockIDFromLastProposal.ToInt(), err)
		}
		if blockFromLastProposal.Transactions().Len() == 0 {
			return fmt.Errorf("no transactions found in block %d", blockIDFromLastProposal.ToInt())
		}
		_, anchorBlockNumber, err := s.rpc.GetSyncedL1SnippetFromAnchor(blockFromLastProposal.Transactions()[0])
		if err != nil {
			return fmt.Errorf("failed to decode anchorV4 block params: %w", err)
		}
		proposedIn = new(big.Int).SetUint64(anchorBlockNumber)
	}

	l1Current, err := s.rpc.L1.HeaderByNumber(ctx, proposedIn)
	if err != nil {
		return fmt.Errorf("failed to fetch L1 header by number (%d): %w", proposedIn, err)
	}
	s.SetL1Current(l1Current)

	log.Info("Reset L1 current cursor", "blockID", blockID, "height", l1Current.Number, "hash", l1Current.Hash())

	return nil
}
