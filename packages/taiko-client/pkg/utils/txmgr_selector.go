package utils

import (
	"time"

	"github.com/ethereum-optimism/optimism/op-service/txmgr"
	"github.com/modern-go/reflect2"
)

const privateTxMgrRetryInterval = 5 * time.Minute

// TxMgrSelector is responsible for selecting the correct transaction manager,
// it will choose the transaction manager for a private mempool if it is available and works well,
// otherwise it will choose the normal transaction manager.
type TxMgrSelector struct {
	txMgr                txmgr.TxManager
	privateTxMgr         txmgr.TxManager
	privateTxMgrFailedAt *time.Time
}

func NewTxMgrSelector(txMgr, privateTxMgr txmgr.TxManager) *TxMgrSelector {
	return &TxMgrSelector{txMgr: txMgr, privateTxMgr: privateTxMgr}
}

func (s *TxMgrSelector) Select() (txmgr.TxManager, bool) {
	if reflect2.IsNil(s.privateTxMgr) {
		return s.txMgr, false
	}

	if s.privateTxMgrFailedAt == nil || time.Now().After(s.privateTxMgrFailedAt.Add(privateTxMgrRetryInterval)) {
		return s.privateTxMgr, true
	}

	return s.txMgr, false
}

func (s *TxMgrSelector) RecordPrivateTxMgrFailed() {
	now := time.Now()
	s.privateTxMgrFailedAt = &now
}
