package checkpoint

import (
	"bytes"
	"errors"
	"fmt"

	dbm "github.com/cometbft/cometbft-db"
	sm "github.com/cometbft/cometbft/state"
	"github.com/cometbft/cometbft/types"
	"github.com/syndtr/goleveldb/leveldb/opt"
)

// ErrExportValStateMismatch means stock state disagrees with the app's; the producer must alert.
var ErrExportValStateMismatch = errors.New("validator-state preimage disagrees with stock CometBFT")

// ExportIdentity binds a stock snapshot to the authenticated header at s.
type ExportIdentity struct {
	ChainID       string
	Height        int64
	InitialHeight int64
	LastBlockHash []byte
	AppHash       []byte
}

// VerifyExportState checks, read-only, that a stopped stock state store's Store.Load() matches
// identity and the preimage's sets, stored proposers included (DATA-5.4-8). LoadValidators
// cannot stand in: it may rebuild priorities with different rescaling (SYNC-9-5c).
func VerifyExportState(dataDir string, preimage []byte, identity ExportIdentity) error {
	height, current, next, err := DecodeValState(preimage)
	if err != nil {
		return err
	}
	if height != identity.Height {
		return errors.New("validator-state preimage has the wrong height")
	}
	stock, err := loadStockState(dataDir)
	if err != nil {
		return err
	}
	return verifyExportState(stock, identity, current, next)
}

// SnapshotReport is what snapshot-height prints for a stopped stock state snapshot.
type SnapshotReport struct {
	ChainID string `json:"chain_id"`
	// LastBlockHeight is the committed height x; the snapshot serves checkpoint x + 1.
	LastBlockHeight int64 `json:"last_block_height"`
}

// SnapshotHeight reads the committed height of a stopped stock state store; stock cannot stop
// at a chosen height (DATA-5.4-8).
func SnapshotHeight(dataDir string) (SnapshotReport, error) {
	stock, err := loadStockState(dataDir)
	if err != nil {
		return SnapshotReport{}, err
	}
	height, err := committedHeight(stock)
	if err != nil {
		return SnapshotReport{}, err
	}
	return SnapshotReport{ChainID: stock.ChainID, LastBlockHeight: height}, nil
}

// loadStockState loads the committed state from dataDir's goleveldb store, read-only.
func loadStockState(dataDir string) (sm.State, error) {
	db, err := dbm.NewGoLevelDBWithOpts("state", dataDir, &opt.Options{ReadOnly: true, ErrorIfMissing: true})
	if err != nil {
		return sm.State{}, fmt.Errorf("open stock state snapshot: %w", err)
	}
	defer db.Close()
	stock, err := sm.NewStore(db, sm.StoreOptions{}).Load()
	if err != nil {
		return sm.State{}, fmt.Errorf("read stock state snapshot: %w", err)
	}
	return stock, nil
}

// committedHeight is the height of stock's committed state; the post-InitChain state, stored
// with LastBlockHeight 0, is at InitialHeight - 1.
func committedHeight(stock sm.State) (int64, error) {
	switch {
	case stock.IsEmpty():
		return 0, errors.New("stock state snapshot holds no state")
	case stock.LastBlockHeight == 0:
		return stock.InitialHeight - 1, nil
	case stock.LastBlockHeight < stock.InitialHeight:
		return 0, fmt.Errorf("stock state snapshot height %d precedes its initial height %d",
			stock.LastBlockHeight, stock.InitialHeight)
	}
	return stock.LastBlockHeight, nil
}

func verifyExportState(stock sm.State, identity ExportIdentity, current, next *types.ValidatorSet) error {
	if stock.IsEmpty() || stock.ChainID != identity.ChainID ||
		stock.InitialHeight != identity.InitialHeight {
		return errors.New("stock state snapshot must be of the authenticated chain")
	}
	height, err := committedHeight(stock)
	if err != nil {
		return err
	}
	if height != identity.Height {
		return fmt.Errorf("stock state snapshot is at height %d, but checkpoint %d needs it at height %d",
			height, identity.Height+1, identity.Height)
	}
	if !bytes.Equal(stock.LastBlockID.Hash, identity.LastBlockHash) ||
		!bytes.Equal(stock.AppHash, identity.AppHash) {
		return errors.New("stock state snapshot must identify the authenticated predecessor")
	}
	if !sameExportSet(stock.Validators, current) || !sameExportSet(stock.NextValidators, next) {
		return ErrExportValStateMismatch
	}
	return nil
}

// sameExportSet compares members and stored proposer by key, power and priority (DATA-5.4-8).
func sameExportSet(a, b *types.ValidatorSet) bool {
	if a == nil || b == nil || a.Proposer == nil || b.Proposer == nil ||
		len(a.Validators) != len(b.Validators) || !sameValidator(a.Proposer, b.Proposer) {
		return false
	}
	for i, av := range a.Validators {
		if !sameValidator(av, b.Validators[i]) {
			return false
		}
	}
	return true
}

func sameValidator(a, b *types.Validator) bool {
	return bytes.Equal(a.Address, b.Address) && a.PubKey.Equals(b.PubKey) &&
		a.VotingPower == b.VotingPower && a.ProposerPriority == b.ProposerPriority
}
