package state

import (
	"context"
	"sync"

	"github.com/ethereum/go-ethereum/core/types"
)

// SharedState represents the internal state of a prover.
type SharedState struct {
	lastHandledProposalID uint64
	l1Current             *types.Header
	// proposalCursorMu guards both cursors once the prover loops run. The getters and setters do
	// not take it, because their callers run inside WithProposalCursor.
	proposalCursorMu sync.Mutex
}

// New creates a new prover shared state instance.
func New() *SharedState {
	return new(SharedState)
}

// GetLastHandledProposalID returns the last handled proposal ID.
func (s *SharedState) GetLastHandledProposalID() uint64 {
	return s.lastHandledProposalID
}

// SetLastHandledProposalID sets the last handled proposal ID.
func (s *SharedState) SetLastHandledProposalID(proposalID uint64) {
	s.lastHandledProposalID = proposalID
}

// WithProposalCursor runs fn while holding the proposal cursor lock.
func (s *SharedState) WithProposalCursor(fn func() error) error {
	s.proposalCursorMu.Lock()
	defer s.proposalCursorMu.Unlock()

	return fn()
}

// RollbackProposalCursor rolls both proposal cursors back atomically relative to
// a proposal scan. It never advances either cursor and returns false if the
// context is canceled before the cursors are mutated.
func (s *SharedState) RollbackProposalCursor(
	ctx context.Context,
	proposalID uint64,
	header *types.Header,
) bool {
	if ctx.Err() != nil {
		return false
	}

	s.proposalCursorMu.Lock()
	defer s.proposalCursorMu.Unlock()

	if ctx.Err() != nil {
		return false
	}

	s.lastHandledProposalID = min(s.lastHandledProposalID, proposalID)
	if s.l1Current.Number.Cmp(header.Number) > 0 {
		s.l1Current = header
	}
	return true
}

// GetL1Current returns the current L1 header cursor.
func (s *SharedState) GetL1Current() *types.Header {
	return s.l1Current
}

// SetL1Current sets the current L1 header cursor.
func (s *SharedState) SetL1Current(header *types.Header) {
	s.l1Current = header
}
