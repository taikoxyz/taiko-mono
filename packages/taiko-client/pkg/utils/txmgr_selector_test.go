package utils

import (
	"testing"
	"time"

	"github.com/ethereum-optimism/optimism/op-service/txmgr"
	"github.com/stretchr/testify/require"
)

func TestSelect(t *testing.T) {
	public, private := &txmgr.SimpleTxManager{}, &txmgr.SimpleTxManager{}
	requireSelected := func(s *TxMgrSelector, want *txmgr.SimpleTxManager) {
		got, isPrivate := s.Select()
		require.Same(t, want, got)
		require.Equal(t, want == private, isPrivate)
	}

	// The proposer passes a nil *SimpleTxManager when there is no private mempool.
	requireSelected(NewTxMgrSelector(public, (*txmgr.SimpleTxManager)(nil)), public)

	s := NewTxMgrSelector(public, private)
	requireSelected(s, private)
	s.RecordPrivateTxMgrFailed()
	requireSelected(s, public)
	*s.privateTxMgrFailedAt = time.Now().Add(-2 * privateTxMgrRetryInterval)
	requireSelected(s, private)
}
