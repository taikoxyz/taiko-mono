package checkpoint

import (
	"bufio"
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"syscall"

	dbm "github.com/cometbft/cometbft-db"
	abci "github.com/cometbft/cometbft/abci/types"
	"github.com/cometbft/cometbft/evidence"
	statepb "github.com/cometbft/cometbft/proto/tendermint/state"
	sm "github.com/cometbft/cometbft/state"
	bs "github.com/cometbft/cometbft/store"
	"github.com/cometbft/cometbft/types"
	"github.com/syndtr/goleveldb/leveldb/opt"
)

// The stock dir the Rust caller writes after authenticate_import accepts the window.
const (
	// genesisFile holds the original GenesisDoc JSON.
	genesisFile = "genesis.json"
	// validatorStateFile holds the raw appendix-A preimage of valStateHash(s) (DATA-5.4-3).
	validatorStateFile = "validator-state.bin"
	// blocksFile holds one Block JSON object per line, ascending from w+1 to s.
	blocksFile = "blocks.jsonl"
)

// stockInput is one decoded stock dir; its blocks stay on disk and are streamed.
type stockInput struct {
	genesisRaw []byte
	genesis    *types.GenesisDoc
	// height is s, the height of the derived validator state.
	height int64
	// current and next are the s+1 and s+2 sets.
	current, next *types.ValidatorSet
	// appHash is the post-s AppHash (CONS-3.1-8), installed, not recomputed.
	appHash []byte
	// blocks is the path of blocksFile.
	blocks string
}

// readStock decodes the stock dir's genesis and preimage; blocks are read by walk.
func readStock(dir string, appHash []byte) (*stockInput, error) {
	if len(appHash) != 32 {
		return nil, errors.New("app hash must have 32 bytes")
	}
	raw, err := os.ReadFile(filepath.Join(dir, genesisFile))
	if err != nil {
		return nil, err
	}
	g, err := decodeGenesis(raw)
	if err != nil {
		return nil, err
	}
	preimage, err := os.ReadFile(filepath.Join(dir, validatorStateFile))
	if err != nil {
		return nil, err
	}
	height, current, next, err := DecodeValState(preimage)
	if err != nil {
		return nil, err
	}
	return &stockInput{genesisRaw: raw, genesis: g, height: height, current: current, next: next, appHash: bytes.Clone(appHash), blocks: filepath.Join(dir, blocksFile)}, nil
}

// walk decodes blocksFile one line at a time and visits each height in file order.
func (in *stockInput) walk(visit func(*blockRecord) error) error {
	f, err := os.Open(in.blocks)
	if err != nil {
		return err
	}
	defer f.Close()
	reader := bufio.NewReaderSize(f, 64<<10)
	for {
		line, readErr := reader.ReadBytes('\n')
		if readErr != nil && readErr != io.EOF {
			return readErr
		}
		if len(line) == 0 && readErr == io.EOF {
			return nil
		}
		var item Block
		if err = json.Unmarshal(line, &item); err != nil {
			return err
		}
		record, err := decodeBlock(in.genesis, item)
		if err != nil {
			return err
		}
		if err = visit(record); err != nil {
			return err
		}
		if readErr == io.EOF {
			return nil
		}
	}
}

// state builds the post-s state (DATA-5.4-4).
func (in *stockInput) state(terminal *blockRecord) (sm.State, error) {
	if terminal == nil {
		return sm.State{}, errors.New("empty consensus window")
	}
	if terminal.block.Height != in.height {
		return sm.State{}, errors.New("terminal height differs from the validator-state preimage")
	}
	s, err := sm.MakeGenesisState(in.genesis)
	if err != nil {
		return sm.State{}, err
	}
	s.Version.Consensus.App = 1
	s.LastBlockHeight = in.height
	s.LastBlockID = terminal.id
	s.LastBlockTime = terminal.block.Time
	s.LastValidators = terminal.set.Copy()
	s.Validators = in.current.Copy()
	s.NextValidators = in.next.Copy()
	s.LastHeightValidatorsChanged = in.height + 2
	s.LastHeightConsensusParamsChanged = in.height + 1
	s.LastResultsHash = types.NewResults([]*abci.ExecTxResult{{}}).Hash()
	s.AppHash = bytes.Clone(in.appHash)
	return s, nil
}

func syncDir(path string) (err error) {
	f, e := os.Open(path)
	if e != nil {
		return e
	}
	defer func() { err = errors.Join(err, f.Close()) }()
	return f.Sync()
}

// syncStockTree fsyncs a closed tree, children before their directory, and refuses links and
// other unexpected inodes rather than follow an alias outside the fresh home.
func syncStockTree(path string) (err error) {
	info, err := os.Lstat(path)
	if err != nil {
		return err
	}
	if !info.IsDir() && (!info.Mode().IsRegular() || info.Sys().(*syscall.Stat_t).Nlink != 1) {
		return fmt.Errorf("unexpected inode in private stock staging: %s", path)
	}
	f, err := os.OpenFile(path, os.O_RDONLY|syscall.O_NOFOLLOW|syscall.O_NONBLOCK, 0)
	if err != nil {
		return err
	}
	defer func() { err = errors.Join(err, f.Close()) }()
	opened, err := f.Stat()
	if err != nil {
		return err
	}
	if !os.SameFile(info, opened) {
		return errors.New("stock staging inode changed during sync")
	}
	if info.IsDir() {
		names, err := f.Readdirnames(-1)
		if err != nil {
			return err
		}
		for _, name := range names {
			if err := syncStockTree(filepath.Join(path, name)); err != nil {
				return err
			}
		}
	}
	return f.Sync()
}

// Install creates an absent Comet home from a stock dir and checks it reopened read-only. It is
// the offline store tool CONS-3.1-1 permits for 5.4 import: it never signs or reads signer state.
func Install(home, stockDir string, appHash []byte) (Report, error) {
	return installFresh(home, stockDir, appHash, syncStockTree)
}

func installFresh(home, stockDir string, appHash []byte, flushTree func(string) error) (report Report, err error) {
	defer func() {
		if r := recover(); r != nil {
			err = fmt.Errorf("stock store installation failed: %v", r)
		}
		if err != nil {
			report = Report{}
		}
	}()
	in, err := readStock(stockDir, appHash)
	if err != nil {
		return Report{}, err
	}
	if err = os.Mkdir(home, 0700); err != nil {
		return Report{}, err
	}
	if err = os.Mkdir(filepath.Join(home, "config"), 0700); err != nil {
		return Report{}, err
	}
	if err = os.Mkdir(filepath.Join(home, "data"), 0700); err != nil {
		return Report{}, err
	}
	f, err := os.OpenFile(filepath.Join(home, "config", "genesis.json"), os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0600)
	if err != nil {
		return Report{}, err
	}
	_, writeErr := f.Write(in.genesisRaw)
	syncErr := f.Sync()
	closeErr := f.Close()
	if err = errors.Join(writeErr, syncErr, closeErr); err != nil {
		return Report{}, err
	}
	if report, err = writeStores(filepath.Join(home, "data"), in); err != nil {
		return Report{}, err
	}
	// A fresh instance ID makes a signer that signed on another home fence its last signed height
	// (RECOV-8.2-2, DATA-5.4-7).
	if _, err = writeStoreInstance(filepath.Join(home, "data")); err != nil {
		return Report{}, err
	}
	if err = flushTree(home); err != nil {
		return Report{}, err
	}
	if err = verifyReopened(home, in); err != nil {
		return Report{}, err
	}
	// Read-only reopen can still touch native diagnostics and lock files.
	if err = flushTree(home); err != nil {
		return Report{}, err
	}
	if err = syncDir(filepath.Dir(home)); err != nil {
		return Report{}, err
	}
	return report, nil
}

// writeStores writes the window, historical records and post-s state (DATA-5.4-3/4) and an empty
// evidence database (CONS-3.1-10).
func writeStores(data string, in *stockInput) (Report, error) {
	// NoSync is safe: a crash discards the unpublished image, which is synced whole afterwards.
	options := &opt.Options{NoSync: true, ErrorIfExist: true}
	stateDB, err := dbm.NewGoLevelDBWithOpts("state", data, options)
	if err != nil {
		return Report{}, err
	}
	defer stateDB.Close()
	blockDB, err := dbm.NewGoLevelDBWithOpts("blockstore", data, options)
	if err != nil {
		return Report{}, err
	}
	defer blockDB.Close()
	evidenceDB, err := dbm.NewGoLevelDBWithOpts("evidence", data, options)
	if err != nil {
		return Report{}, err
	}
	defer evidenceDB.Close()
	store := sm.NewStore(stateDB, sm.StoreOptions{})
	blocks := bs.NewBlockStore(blockDB)
	// Bootstrap cannot write historical records alone; the pinned stock key formats are used and
	// the reopen check covers compatibility.
	params := in.genesis.ConsensusParams.ToProto()
	var first int64
	var last *blockRecord
	var previousHash []byte
	var changed int64
	err = in.walk(func(record *blockRecord) error {
		b := record.block
		if last == nil {
			first = b.Height
		}
		last = record
		// Stock SaveBlock(h) writes C:h-1 and SC:h; C:s follows below.
		blocks.SaveBlock(b, record.parts, record.commit)
		batch := stateDB.NewBatch()
		defer batch.Close()
		var e error
		hash := record.set.Hash()
		if !bytes.Equal(hash, previousHash) {
			changed = b.Height
			previousHash = bytes.Clone(hash)
		}
		info := statepb.ValidatorsInfo{LastHeightChanged: changed}
		if fullSetHeight(b.Height, changed) {
			if e = checkFullSet(record.set); e != nil {
				return fmt.Errorf("validator set at %d: %w", b.Height, e)
			}
			info.ValidatorSet, e = record.set.ToProto()
			if e != nil {
				return e
			}
		}
		raw, e := info.Marshal()
		if e != nil {
			return e
		}
		if e = batch.Set(validatorsKey(b.Height), raw); e != nil {
			return e
		}
		cp := statepb.ConsensusParamsInfo{LastHeightChanged: first}
		if b.Height == first {
			cp.ConsensusParams = params
		}
		raw, e = cp.Marshal()
		if e != nil {
			return e
		}
		if e = batch.Set([]byte(fmt.Sprintf("consensusParamsKey:%d", b.Height)), raw); e != nil {
			return e
		}
		return batch.WriteSync()
	})
	if err != nil {
		return Report{}, err
	}
	state, err := in.state(last)
	if err != nil {
		return Report{}, err
	}
	// Stock writes C:s only with s+1, but evidence verification reads C:s, so install it too.
	terminal, err := last.commit.ToProto().Marshal()
	if err != nil {
		return Report{}, err
	}
	if err = blockDB.Set(blockCommitKey(state.LastBlockHeight), terminal); err != nil {
		return Report{}, err
	}
	for _, set := range []*types.ValidatorSet{state.LastValidators, state.Validators, state.NextValidators} {
		if err = checkFullSet(set); err != nil {
			return Report{}, fmt.Errorf("post-s validator set: %w", err)
		}
	}
	if err = store.Bootstrap(state); err != nil {
		return Report{}, err
	}
	if err = store.SetOfflineStateSyncHeight(state.LastBlockHeight); err != nil {
		return Report{}, err
	}
	if err = errors.Join(stateDB.Close(), blockDB.Close(), evidenceDB.Close()); err != nil {
		return Report{}, err
	}
	id := state.LastBlockID
	return Report{FirstHeight: first, LastHeight: state.LastBlockHeight, BlockID: BlockID{Hash: hexBytes(id.Hash), Parts: PartSet{Total: id.PartSetHeader.Total, Hash: hexBytes(id.PartSetHeader.Hash)}}}, nil
}

// fullSetHeight mirrors stock saveValidatorsInfo (valSetCheckpointInterval 100,000). The first
// window height counts as a change, so no record points below the window.
func fullSetHeight(height, lastChanged int64) bool {
	return height == lastChanged || height%100000 == 0
}

// validatorsKey, blockCommitKey and seenCommitKey are the pinned stock keys of state/store.go
// and store/store.go.
func validatorsKey(height int64) []byte  { return []byte(fmt.Sprintf("validatorsKey:%d", height)) }
func blockCommitKey(height int64) []byte { return []byte(fmt.Sprintf("C:%d", height)) }
func seenCommitKey(height int64) []byte  { return []byte(fmt.Sprintf("SC:%d", height)) }

func openReadOnly(home, name string) (*dbm.GoLevelDB, error) {
	return dbm.NewGoLevelDBWithOpts(name, filepath.Join(home, "data"), &opt.Options{ReadOnly: true, ErrorIfMissing: true})
}

// historicalValidatorLookup returns stock LoadValidatorsFast (no priority increment).
func historicalValidatorLookup(store sm.Store) (func(int64) (*types.ValidatorSet, error), error) {
	fast, ok := store.(interface {
		LoadValidatorsFast(int64) (*types.ValidatorSet, error)
	})
	if !ok {
		return nil, errors.New("pinned stock historical validator fast path unavailable")
	}
	return fast.LoadValidatorsFast, nil
}

// storedFullSet decodes the full set stored at height, or nil where stock keeps only a pointer.
func storedFullSet(db dbm.DB, height int64) (*types.ValidatorSet, error) {
	raw, err := db.Get(validatorsKey(height))
	if err != nil {
		return nil, err
	}
	if len(raw) == 0 {
		return nil, fmt.Errorf("missing reopened validators record at %d", height)
	}
	var info statepb.ValidatorsInfo
	if err = info.Unmarshal(raw); err != nil {
		return nil, err
	}
	if info.ValidatorSet == nil {
		return nil, nil
	}
	set, err := types.ValidatorSetFromProto(info.ValidatorSet)
	if err != nil {
		return nil, fmt.Errorf("reopened validator set at %d: %w", height, err)
	}
	if err = checkFullSet(set); err != nil {
		return nil, fmt.Errorf("reopened validator set at %d: %w", height, err)
	}
	return set, nil
}

// sameCommit compares a stored commit with the input one byte for byte.
func sameCommit(stored, input *types.Commit) bool {
	if stored == nil {
		return false
	}
	a, e1 := stored.ToProto().Marshal()
	b, e2 := input.ToProto().Marshal()
	return e1 == nil && e2 == nil && bytes.Equal(a, b)
}

// verifyReopened compares the reopened stores with a second decode of the stock dir (DATA-5.4-3).
// Stock LoadValidators is quadratic over a window, so it runs only at heights inside the evidence
// age limits and at full sets; other heights use LoadValidatorsFast on the same record.
func verifyReopened(home string, in *stockInput) (err error) {
	sd, e := openReadOnly(home, "state")
	if e != nil {
		return e
	}
	defer func() { err = errors.Join(err, sd.Close()) }()
	bd, e := openReadOnly(home, "blockstore")
	if e != nil {
		return e
	}
	defer func() { err = errors.Join(err, bd.Close()) }()
	ed, e := openReadOnly(home, "evidence")
	if e != nil {
		return e
	}
	defer func() { err = errors.Join(err, ed.Close()) }()
	if e = requireEmpty(ed); e != nil {
		return e
	}
	store := sm.NewStore(sd, sm.StoreOptions{})
	loadStored, e := historicalValidatorLookup(store)
	if e != nil {
		return e
	}
	s, e := store.Load()
	if e != nil {
		return e
	}
	blocks := bs.NewBlockStore(bd)
	var last *blockRecord
	if e = in.walk(func(record *blockRecord) error {
		last = record
		b := record.block
		read := blocks.LoadBlock(b.Height)
		if read == nil || !bytes.Equal(read.Hash(), b.Hash()) {
			return errors.New("reopened block mismatch")
		}
		meta := blocks.LoadBlockMeta(b.Height)
		if meta == nil || !meta.BlockID.Equals(record.id) || !bytes.Equal(meta.Header.Hash(), b.Hash()) || !meta.Header.Time.Equal(b.Time) {
			return fmt.Errorf("reopened block meta at %d differs from the authenticated header", b.Height)
		}
		if !sameCommit(blocks.LoadBlockCommit(b.Height), record.commit) {
			return fmt.Errorf("reopened C:%d differs from the input commit", b.Height)
		}
		if b.Height == in.height && !sameCommit(blocks.LoadSeenCommit(b.Height), record.commit) {
			return fmt.Errorf("reopened SC:%d differs from the input commit", b.Height)
		}
		full, e := storedFullSet(sd, b.Height)
		if e != nil {
			return e
		}
		vals, e := loadStored(b.Height)
		if e != nil || !bytes.Equal(vals.Hash(), record.set.Hash()) {
			return errors.New("reopened historical validators mismatch")
		}
		if full != nil || !evidence.IsEvidenceExpired(s.LastBlockHeight, s.LastBlockTime, b.Height, b.Time, s.ConsensusParams.Evidence) {
			vals, e = store.LoadValidators(b.Height)
			if e != nil || !bytes.Equal(vals.Hash(), record.set.Hash()) {
				return fmt.Errorf("reopened stock LoadValidators(%d) mismatch: %v", b.Height, e)
			}
		}
		params, e := store.LoadConsensusParams(b.Height)
		if e != nil || !fixedParams(params) {
			return errors.New("reopened historical params mismatch")
		}
		return nil
	}); e != nil {
		return e
	}
	want, e := in.state(last)
	if e != nil {
		return e
	}
	if !bytes.Equal(s.Bytes(), want.Bytes()) {
		return errors.New("reopened stock state mismatch")
	}
	for offset, set := range []*types.ValidatorSet{want.LastValidators, want.Validators, want.NextValidators} {
		height := want.LastBlockHeight + int64(offset)
		stored, e := storedFullSet(sd, height)
		if e != nil {
			return e
		}
		if stored == nil || !bytes.Equal(stored.Hash(), set.Hash()) || !bytes.Equal(stored.Proposer.Address, set.Proposer.Address) {
			return fmt.Errorf("reopened full validator set at %d mismatch", height)
		}
	}
	for _, set := range []*types.ValidatorSet{s.LastValidators, s.Validators, s.NextValidators} {
		if e = checkFullSet(set); e != nil {
			return fmt.Errorf("reopened post-s state: %w", e)
		}
	}
	return nil
}

// requireEmpty refuses an evidence database holding any key: the stock pool starts empty.
func requireEmpty(db dbm.DB) (err error) {
	it, err := db.Iterator(nil, nil)
	if err != nil {
		return err
	}
	defer func() { err = errors.Join(err, it.Close()) }()
	if it.Valid() {
		return errors.New("reopened evidence store is not empty")
	}
	return it.Error()
}
