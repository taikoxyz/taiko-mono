package checkpoint

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/json"
	"errors"
	"fmt"
	"io/fs"
	"net"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"sync"
	"testing"
	"time"

	dbm "github.com/cometbft/cometbft-db"
	abciserver "github.com/cometbft/cometbft/abci/server"
	abci "github.com/cometbft/cometbft/abci/types"
	"github.com/cometbft/cometbft/consensus"
	"github.com/cometbft/cometbft/crypto/merkle"
	"github.com/cometbft/cometbft/crypto/secp256k1eth"
	"github.com/cometbft/cometbft/libs/log"
	pb "github.com/cometbft/cometbft/proto/tendermint/types"
	"github.com/cometbft/cometbft/proxy"
	sm "github.com/cometbft/cometbft/state"
	bs "github.com/cometbft/cometbft/store"
	"github.com/cometbft/cometbft/types"
)

// firstHeight is the fixtures' initial_height; the failure needs one above 1.
const firstHeight = 71

// firstBlockApp is a deterministic ABCI app with the Etna app's height rules (CONS-3.1-9).
type firstBlockApp struct {
	abci.BaseApplication
	mu sync.Mutex
	// genesisHash is InitChain's app hash.
	genesisHash []byte
	// committed is 0 or firstHeight; committedHash the app hash after it.
	committed     int64
	committedHash []byte
	pending       []byte
	// salt changes the FinalizeBlock result.
	salt string
	// updates are the validator updates FinalizeBlock returns.
	updates []abci.ValidatorUpdate
	// failInitChain makes that many InitChain calls fail.
	failInitChain int
	calls         []string
}

func (a *firstBlockApp) record(call string) {
	a.mu.Lock()
	defer a.mu.Unlock()
	a.calls = append(a.calls, call)
}

func (a *firstBlockApp) callLog() []string {
	a.mu.Lock()
	defer a.mu.Unlock()
	return append([]string(nil), a.calls...)
}

func (a *firstBlockApp) resetCalls() {
	a.mu.Lock()
	defer a.mu.Unlock()
	a.calls = nil
}

func (a *firstBlockApp) Info(context.Context, *abci.RequestInfo) (*abci.ResponseInfo, error) {
	a.mu.Lock()
	defer a.mu.Unlock()
	return &abci.ResponseInfo{AppVersion: 1, LastBlockHeight: a.committed, LastBlockAppHash: a.committedHash}, nil
}

func (a *firstBlockApp) InitChain(context.Context, *abci.RequestInitChain) (*abci.ResponseInitChain, error) {
	a.record("InitChain")
	a.mu.Lock()
	defer a.mu.Unlock()
	if a.failInitChain > 0 {
		a.failInitChain--
		return nil, errors.New("the app stopped")
	}
	return &abci.ResponseInitChain{AppHash: a.genesisHash}, nil
}

// resultHash is the app hash after block hash h.
func (a *firstBlockApp) resultHash(h []byte) []byte {
	sum := sha256.Sum256(append(append([]byte("after:"), h...), a.salt...))
	return sum[:]
}

func (a *firstBlockApp) FinalizeBlock(_ context.Context, req *abci.RequestFinalizeBlock) (*abci.ResponseFinalizeBlock, error) {
	a.record("FinalizeBlock")
	a.mu.Lock()
	defer a.mu.Unlock()
	a.pending = a.resultHash(req.Hash)
	res := finalizeResponse(len(req.Txs), a.pending)
	res.ValidatorUpdates = a.updates
	return res, nil
}

func (a *firstBlockApp) Commit(context.Context, *abci.RequestCommit) (*abci.ResponseCommit, error) {
	a.record("Commit")
	a.mu.Lock()
	defer a.mu.Unlock()
	a.committed, a.committedHash = firstHeight, a.pending
	return &abci.ResponseCommit{}, nil
}

// finalizeResponse is the Etna result: one fixed ExecTxResult per transaction (CONS-3.1-8).
func finalizeResponse(txs int, appHash []byte) *abci.ResponseFinalizeBlock {
	results := make([]*abci.ExecTxResult, txs)
	for i := range results {
		results[i] = &abci.ExecTxResult{}
	}
	return &abci.ResponseFinalizeBlock{TxResults: results, AppHash: appHash}
}

// serve runs app behind a stock ABCI socket server and returns its address.
func serve(t *testing.T, app abci.Application) string {
	t.Helper()
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	server := abciserver.NewSocketServerWithListener(listener, app)
	server.SetLogger(log.NewNopLogger())
	if err = server.Start(); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = server.Stop() })
	return "tcp://" + listener.Addr().String()
}

// firstBlockFixture is one generation's genesis, its fallback keys and its certified first block.
type firstBlockFixture struct {
	genesis *types.GenesisDoc
	keys    []secp256k1eth.PrivKey
	vals    *types.ValidatorSet
	// state is the stock state InitChain leaves: height 0 with InitChain's app hash.
	state  sm.State
	block  *types.Block
	parts  *types.PartSet
	id     types.BlockID
	commit *types.Commit
	app    *firstBlockApp
}

// newFirstBlockFixture builds a genesis of n power-1 keys at firstHeight and a first block
// committed by the first signers validators.
func newFirstBlockFixture(t *testing.T, n, signers int, envelope string) *firstBlockFixture {
	t.Helper()
	f := &firstBlockFixture{app: &firstBlockApp{genesisHash: bytes.Repeat([]byte{0x11}, 32)}}
	var genVals []types.GenesisValidator
	for i := 0; i < n; i++ {
		key := secp256k1eth.PrivKey(bytes.Repeat([]byte{byte(7 + i)}, 32))
		f.keys = append(f.keys, key)
		genVals = append(genVals, types.GenesisValidator{PubKey: key.PubKey(), Power: 1})
	}
	f.genesis = &types.GenesisDoc{GenesisTime: time.Unix(100, 0).UTC(), ChainID: "etna-first-block", InitialHeight: firstHeight, ConsensusParams: etnaParams(), Validators: genVals, AppState: json.RawMessage(`{}`)}
	if err := f.genesis.ValidateAndComplete(); err != nil {
		t.Fatal(err)
	}
	state, err := sm.MakeGenesisState(f.genesis)
	if err != nil {
		t.Fatal(err)
	}
	state.Version.Consensus.App = 1
	state.AppHash = f.app.genesisHash
	state.LastResultsHash = merkle.HashFromByteSlices(nil)
	f.state, f.vals = state, state.Validators
	f.block, f.parts, f.id, f.commit = f.makeBlock(t, envelope, signers)
	return f
}

// makeBlock builds the first block, committed by the first signers genesis validators.
func (f *firstBlockFixture) makeBlock(t *testing.T, envelope string, signers int) (*types.Block, *types.PartSet, types.BlockID, *types.Commit) {
	t.Helper()
	block, err := f.state.MakeBlock(firstHeight, []types.Tx{types.Tx(envelope)}, &types.Commit{}, nil, f.vals.GetProposer().Address)
	if err != nil {
		t.Fatal(err)
	}
	parts, err := block.MakePartSet(types.BlockPartSizeBytes)
	if err != nil {
		t.Fatal(err)
	}
	id := types.BlockID{Hash: block.Hash(), PartSetHeader: parts.Header()}
	commit := &types.Commit{Height: firstHeight, Round: 0, BlockID: id}
	byAddress := map[string]secp256k1eth.PrivKey{}
	for _, k := range f.keys {
		byAddress[string(k.PubKey().Address())] = k
	}
	for index, val := range f.vals.Validators {
		if index >= signers {
			commit.Signatures = append(commit.Signatures, types.CommitSig{BlockIDFlag: types.BlockIDFlagAbsent})
			continue
		}
		key := byAddress[string(val.Address)]
		vote := &types.Vote{Type: pb.PrecommitType, Height: firstHeight, Round: 0, BlockID: id, Timestamp: block.Time.Add(time.Second), ValidatorAddress: val.Address, ValidatorIndex: int32(index)}
		if vote.Signature, err = key.Sign(types.VoteSignBytes(f.genesis.ChainID, vote.ToProto())); err != nil {
			t.Fatal(err)
		}
		commit.Signatures = append(commit.Signatures, vote.CommitSig())
	}
	return block, parts, id, commit
}

// home writes a stopped home as stock leaves it after a crash between saving the first block
// and saving its state.
func (f *firstBlockFixture) home(t *testing.T, withBlock bool) string {
	t.Helper()
	home := filepath.Join(t.TempDir(), "comet")
	for _, dir := range []string{"config", "data/cs.wal"} {
		if err := os.MkdirAll(filepath.Join(home, dir), 0o700); err != nil {
			t.Fatal(err)
		}
	}
	if err := f.genesis.SaveAs(filepath.Join(home, "config/genesis.json")); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(home, "data/cs.wal/wal"), []byte("#ENDHEIGHT 71 and the votes"), 0o600); err != nil {
		t.Fatal(err)
	}
	f.withStores(t, home, func(states sm.Store, blocks *bs.BlockStore) {
		if err := states.Save(f.state); err != nil {
			t.Fatal(err)
		}
		if withBlock {
			blocks.SaveBlock(f.block, f.parts, f.commit)
		}
	})
	return home
}

// withStores opens home's stock state and block stores read-write for visit.
func (f *firstBlockFixture) withStores(t *testing.T, home string, visit func(sm.Store, *bs.BlockStore)) {
	t.Helper()
	data := filepath.Join(home, "data")
	stateDB, err := dbm.NewGoLevelDB("state", data)
	if err != nil {
		t.Fatal(err)
	}
	defer stateDB.Close()
	blockDB, err := dbm.NewGoLevelDB("blockstore", data)
	if err != nil {
		t.Fatal(err)
	}
	defer blockDB.Close()
	visit(sm.NewStore(stateDB, sm.StoreOptions{}), bs.NewBlockStore(blockDB))
}

// stockHandshake runs the pinned stock Handshaker and returns its error or panic.
func (f *firstBlockFixture) stockHandshake(t *testing.T, home string, app abci.Application) (err error) {
	t.Helper()
	f.withStores(t, home, func(states sm.Store, blocks *bs.BlockStore) {
		state, e := states.LoadFromDBOrGenesisDoc(f.genesis)
		if e != nil {
			t.Fatal(e)
		}
		conns := proxy.NewAppConns(proxy.NewLocalClientCreator(app), proxy.NopMetrics())
		conns.SetLogger(log.NewNopLogger())
		if e = conns.Start(); e != nil {
			t.Fatal(e)
		}
		defer func() { _ = conns.Stop() }()
		handshaker := consensus.NewHandshaker(states, state, blocks, f.genesis)
		handshaker.SetLogger(log.NewNopLogger())
		defer func() {
			if r := recover(); r != nil {
				err = fmt.Errorf("stock handshake panicked: %v", r)
			}
		}()
		err = handshaker.Handshake(conns)
	})
	return err
}

func (f *firstBlockFixture) stored(t *testing.T, home string) (stateHeight int64, appHash []byte, storeHeight int64) {
	t.Helper()
	f.withStores(t, home, func(states sm.Store, blocks *bs.BlockStore) {
		state, err := states.Load()
		if err != nil {
			t.Fatal(err)
		}
		stateHeight, appHash, storeHeight = state.LastBlockHeight, state.AppHash, blocks.Height()
	})
	return
}

func tree(t *testing.T, root string) map[string]string {
	t.Helper()
	files := map[string]string{}
	err := filepath.WalkDir(root, func(path string, entry fs.DirEntry, err error) error {
		if err != nil || entry.IsDir() {
			return err
		}
		raw, err := os.ReadFile(path)
		rel, _ := filepath.Rel(root, path)
		files[rel] = string(raw)
		return err
	})
	if err != nil {
		t.Fatal(err)
	}
	return files
}

func (f *firstBlockFixture) repair(t *testing.T, home, addr, peer string) (RepairReport, string, error) {
	t.Helper()
	backup := filepath.Join(t.TempDir(), "backup")
	report, err := RepairFirstBlock(RepairOptions{Home: home, Backup: backup, App: addr, PeerExport: peer})
	return report, backup, err
}

var instancePattern = regexp.MustCompile(`^[0-9a-f]{32}\n$`)

// readInstance checks the store instance ID file's format and mode and returns its value.
func readInstance(t *testing.T, home string) string {
	t.Helper()
	path := filepath.Join(home, "data", StoreInstanceFile)
	info, err := os.Stat(path)
	if err != nil {
		t.Fatal(err)
	}
	raw, _ := os.ReadFile(path)
	if info.Mode().Perm() != 0o600 || !instancePattern.Match(raw) {
		t.Fatalf("store instance %q mode %v", raw, info.Mode())
	}
	return strings.TrimSpace(string(raw))
}

// Vector 9.q.
func TestStockHandshakeStopsOnTheFirstBlockAndTheRepairResumesIt(t *testing.T) {
	f := newFirstBlockFixture(t, 4, 3, "certified-envelope")
	home := f.home(t, true)
	err := f.stockHandshake(t, home, f.app)
	if err == nil || !strings.Contains(err.Error(), "StoreBlockHeight (71) > StateBlockHeight + 1 (1)") {
		t.Fatalf("stock handshake did not stop on the first block: %v", err)
	}
	f.app.resetCalls()
	original := tree(t, filepath.Join(home, "data"))

	report, backup, err := f.repair(t, home, serve(t, f.app), "")
	if err != nil {
		t.Fatal(err)
	}
	if got := tree(t, backup); fmt.Sprint(got) != fmt.Sprint(original) {
		t.Fatalf("the backup is not the original data directory:\n%v\n%v", got, original)
	}
	if got := f.app.callLog(); strings.Join(got, ",") != "InitChain,FinalizeBlock,Commit" {
		t.Fatalf("app calls %v", got)
	}
	afterHash := f.app.resultHash(f.id.Hash)
	want := RepairReport{Height: firstHeight, BlockID: BlockID{Hash: hexBytes(f.id.Hash), Parts: PartSet{Total: f.id.PartSetHeader.Total, Hash: hexBytes(f.id.PartSetHeader.Hash)}}, AppHash: hexBytes(afterHash), Source: "local", Applied: "executed", Backup: backup, StoreInstance: readInstance(t, home)}
	if report != want {
		t.Fatalf("report %+v, want %+v", report, want)
	}
	if h, hash, store := f.stored(t, home); h != firstHeight || !bytes.Equal(hash, afterHash) || store != firstHeight {
		t.Fatalf("stored state %d %X, block store %d", h, hash, store)
	}
	if wal, _ := os.ReadFile(filepath.Join(home, "data/cs.wal/wal")); string(wal) != "#ENDHEIGHT 71 and the votes" {
		t.Fatalf("the WAL changed: %q", wal)
	}
	if err = f.stockHandshake(t, home, f.app); err != nil {
		t.Fatalf("the stock handshake still stops after the repair: %v", err)
	}

	again, _, err := f.repair(t, home, serve(t, f.app), "")
	if err != nil || again.Applied != "already_repaired" || again.AppHash != want.AppHash || again.StoreInstance != "" || readInstance(t, home) != want.StoreInstance {
		t.Fatalf("rerun %+v: %v", again, err)
	}
}

// RECOV-8.2-2: a refusal must not fence the signer needlessly.
func TestRepairWritesTheStoreInstanceOnlyWhenItChangesTheStores(t *testing.T) {
	const prior = "0123456789abcdef0123456789abcdef"
	withInstance := func(t *testing.T, home string) {
		t.Helper()
		if err := os.WriteFile(filepath.Join(home, "data", StoreInstanceFile), []byte(prior+"\n"), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	other := newFirstBlockFixture(t, 4, 3, "another-envelope")
	contradicting, err := encodeFirstBlock(other.block, other.commit, other.vals)
	if err != nil {
		t.Fatal(err)
	}
	for _, tc := range []struct {
		name    string
		signers int
		setup   func(*firstBlockFixture, string)
		peer    func(*testing.T) string
		want    string
	}{
		{name: "uncertified", signers: 2, want: "does not certify"},
		{name: "app at another height", signers: 3, setup: func(f *firstBlockFixture, _ string) {
			f.app.committed, f.app.committedHash = 5, bytes.Repeat([]byte{0x33}, 32)
		}, want: "first-block contradiction"},
		{name: "another certified block", signers: 3, peer: func(t *testing.T) string { return writeExport(t, contradicting) }, want: "first-block contradiction"},
		{name: "not the first-block failure", signers: 3, setup: func(f *firstBlockFixture, home string) {
			f.withStores(t, home, func(_ sm.Store, blocks *bs.BlockStore) {
				next := &types.Block{Header: f.block.Header}
				next.Height, next.LastCommit = firstHeight+1, f.commit
				parts, err := next.MakePartSet(types.BlockPartSizeBytes)
				if err != nil {
					t.Fatal(err)
				}
				blocks.SaveBlock(next, parts, &types.Commit{Height: firstHeight + 1, BlockID: types.BlockID{Hash: next.Hash(), PartSetHeader: parts.Header()}, Signatures: f.commit.Signatures})
			})
		}, want: "not the first-block failure"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			f := newFirstBlockFixture(t, 4, tc.signers, "certified-envelope")
			home := f.home(t, true)
			withInstance(t, home)
			if tc.setup != nil {
				tc.setup(f, home)
			}
			peer := ""
			if tc.peer != nil {
				peer = tc.peer(t)
			}
			if _, _, err := f.repair(t, home, serve(t, f.app), peer); err == nil || !strings.Contains(err.Error(), tc.want) {
				t.Fatalf("got %v, want %q", err, tc.want)
			}
			if got := readInstance(t, home); got != prior {
				t.Fatalf("a refused repair replaced the store instance ID with %s", got)
			}
		})
	}
	f := newFirstBlockFixture(t, 4, 3, "certified-envelope")
	home := f.home(t, true)
	withInstance(t, home)
	report, _, err := f.repair(t, home, serve(t, f.app), "")
	if err != nil || report.StoreInstance == prior || report.StoreInstance != readInstance(t, home) {
		t.Fatalf("a repair that changed the stores reported %+v (%v), ID %s", report, err, readInstance(t, home))
	}
}

func TestRepairReplaysTheKeptResponseOfAnAppThatCommitted(t *testing.T) {
	for _, tc := range []struct {
		name, kept string
		wantErr    string
	}{
		{"replayed", "same", ""},
		{"missing response", "none", "kept no FinalizeBlock response"},
		{"contradicting response", "other", "first-block contradiction"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			f := newFirstBlockFixture(t, 1, 1, "certified-envelope")
			home := f.home(t, true)
			after := f.app.resultHash(f.id.Hash)
			f.app.committed, f.app.committedHash = firstHeight, after
			if tc.kept != "none" {
				hash := after
				if tc.kept == "other" {
					hash = bytes.Repeat([]byte{0x22}, 32)
				}
				f.withStores(t, home, func(states sm.Store, _ *bs.BlockStore) {
					if err := states.SaveFinalizeBlockResponse(firstHeight, finalizeResponse(1, hash)); err != nil {
						t.Fatal(err)
					}
				})
			}
			report, _, err := f.repair(t, home, serve(t, f.app), "")
			if calls := f.app.callLog(); len(calls) != 0 {
				t.Fatalf("an app that committed was asked to %v", calls)
			}
			if tc.wantErr != "" {
				if err == nil || !strings.Contains(err.Error(), tc.wantErr) {
					t.Fatalf("got %+v, %v", report, err)
				}
				if h, _, _ := f.stored(t, home); h != 0 {
					t.Fatalf("a refused repair saved state %d", h)
				}
				return
			}
			if err != nil || report.Applied != "replayed" || report.AppHash != hexBytes(after) {
				t.Fatalf("got %+v, %v", report, err)
			}
			if err = f.stockHandshake(t, home, f.app); err != nil {
				t.Fatal(err)
			}
		})
	}
}

// decidedAtTheFirstBlock is the set decided for firstHeight + 2 (one genesis key re-weighted, two
// new keys, the rest removed) and the updates that produce it.
func decidedAtTheFirstBlock(f *firstBlockFixture) (*types.ValidatorSet, []abci.ValidatorUpdate) {
	members := []*types.Validator{
		types.NewValidator(f.keys[0].PubKey(), 5),
		types.NewValidator(secp256k1eth.PrivKey(bytes.Repeat([]byte{0x55}, 32)).PubKey(), 3),
		types.NewValidator(secp256k1eth.PrivKey(bytes.Repeat([]byte{0x56}, 32)).PubKey(), 2),
	}
	var updates []abci.ValidatorUpdate
	for _, member := range members {
		updates = append(updates, types.TM2PB.ValidatorUpdate(member))
	}
	for _, key := range f.keys[1:] {
		updates = append(updates, types.TM2PB.ValidatorUpdate(types.NewValidator(key.PubKey(), 0)))
	}
	return types.NewValidatorSet(members), updates
}

// A kept response's validator updates must match the app's new result byte for byte.
func TestFirstBlockKeepsUpdates(t *testing.T) {
	for _, tc := range []struct {
		name, kept string
		committed  bool
		wantErr    bool
	}{
		{name: "executed without a kept response", kept: "none"},
		{name: "executed against an equal kept response", kept: "same"},
		{name: "kept updates with another power", kept: "other power", wantErr: true},
		{name: "kept response without updates", kept: "no updates", wantErr: true},
		{name: "replayed kept response", kept: "same", committed: true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			f := newFirstBlockFixture(t, 4, 3, "certified-envelope")
			decided, updates := decidedAtTheFirstBlock(f)
			f.app.updates = updates
			home := f.home(t, true)
			after := f.app.resultHash(f.id.Hash)
			if tc.committed {
				f.app.committed, f.app.committedHash = firstHeight, after
			}
			if tc.kept != "none" {
				kept := finalizeResponse(1, after)
				switch tc.kept {
				case "same":
					kept.ValidatorUpdates = updates
				case "other power":
					kept.ValidatorUpdates = append([]abci.ValidatorUpdate(nil), updates...)
					kept.ValidatorUpdates[1].Power++
				}
				f.withStores(t, home, func(states sm.Store, _ *bs.BlockStore) {
					if err := states.SaveFinalizeBlockResponse(firstHeight, kept); err != nil {
						t.Fatal(err)
					}
				})
			}

			report, _, err := f.repair(t, home, serve(t, f.app), "")
			if tc.wantErr {
				if !errors.Is(err, ErrFirstBlockContradiction) {
					t.Fatalf("applied a result unlike the kept one: %+v, %v", report, err)
				}
				if h, _, _ := f.stored(t, home); h != 0 {
					t.Fatal("stock saved the state after a result unlike the kept one")
				}
				if calls := strings.Join(f.app.callLog(), ","); calls != "InitChain,FinalizeBlock" {
					t.Fatalf("the app committed a result unlike the kept one: %v", calls)
				}
				return
			}
			applied, calls := "executed", "InitChain,FinalizeBlock,Commit"
			if tc.committed {
				applied, calls = "replayed", ""
			}
			if err != nil || report.Applied != applied || report.AppHash != hexBytes(after) {
				t.Fatalf("got %+v, %v", report, err)
			}
			if got := strings.Join(f.app.callLog(), ","); got != calls {
				t.Fatalf("app calls %v, want %v", got, calls)
			}
			want := finalizeResponse(1, after)
			want.ValidatorUpdates = updates
			wantBytes, err := want.Marshal()
			if err != nil {
				t.Fatal(err)
			}
			f.withStores(t, home, func(states sm.Store, _ *bs.BlockStore) {
				state, err := states.Load()
				if err != nil {
					t.Fatal(err)
				}
				if !bytes.Equal(state.Validators.Hash(), f.vals.Hash()) || !bytes.Equal(state.NextValidators.Hash(), decided.Hash()) || state.LastHeightValidatorsChanged != firstHeight+2 {
					t.Fatalf("state after the first block: validators %v, next %v, changed at %d", state.Validators, state.NextValidators, state.LastHeightValidatorsChanged)
				}
				stored, err := states.LoadValidators(firstHeight + 2)
				if err != nil || !bytes.Equal(stored.Hash(), decided.Hash()) {
					t.Fatalf("stored set for %d: %v, %v", firstHeight+2, stored, err)
				}
				kept, err := states.LoadLastFinalizeBlockResponse(firstHeight)
				if err != nil {
					t.Fatal(err)
				}
				if got, err := kept.Marshal(); err != nil || !bytes.Equal(got, wantBytes) {
					t.Fatalf("kept response %v, want %v", kept, want)
				}
			})
			if err = f.stockHandshake(t, home, f.app); err != nil {
				t.Fatal(err)
			}
		})
	}
}

// A kept response saved for another height must not be taken for an absent one.
func TestRepairRefusesAKeptResponseItCannotLoad(t *testing.T) {
	for _, committed := range []bool{false, true} {
		t.Run(fmt.Sprintf("committed %v", committed), func(t *testing.T) {
			f := newFirstBlockFixture(t, 1, 1, "certified-envelope")
			home := f.home(t, true)
			after := f.app.resultHash(f.id.Hash)
			if committed {
				f.app.committed, f.app.committedHash = firstHeight, after
			}
			f.withStores(t, home, func(states sm.Store, _ *bs.BlockStore) {
				if err := states.SaveFinalizeBlockResponse(firstHeight-1, finalizeResponse(1, after)); err != nil {
					t.Fatal(err)
				}
			})
			if _, _, err := f.repair(t, home, serve(t, f.app), ""); err == nil || !strings.Contains(err.Error(), "kept FinalizeBlock response") {
				t.Fatalf("repaired over a kept response it cannot load: %v", err)
			}
			if h, _, _ := f.stored(t, home); h != 0 || len(f.app.callLog()) != 0 {
				t.Fatal("a refused repair changed the state or called the app")
			}
			if _, err := os.Stat(filepath.Join(home, "data", StoreInstanceFile)); !errors.Is(err, os.ErrNotExist) {
				t.Fatalf("a refused repair wrote a store instance ID: %v", err)
			}
		})
	}
}

// Every validator set the checkpoint tools read has at most 128 members.
func TestSet129IsRefused(t *testing.T) {
	keys := make([]Validator, 129)
	members := make([]*types.Validator, 129)
	for i := range keys {
		key := secp256k1eth.PrivKey(bytes.Repeat([]byte{byte(7 + i)}, 32)).PubKey()
		keys[i] = Validator{Key: hexBytes(key.Bytes()), Power: 1}
		members[i] = types.NewValidator(key, 1)
	}

	t.Run("window frame and peer export validators", func(t *testing.T) {
		if set, err := validatorSet(keys[:128]); err != nil || set.Size() != 128 {
			t.Fatalf("refused 128 validators: %v", err)
		}
		if _, err := validatorSet(keys); err == nil || !strings.Contains(err.Error(), "invalid validator count") {
			t.Fatalf("accepted 129 validators: %v", err)
		}
	})

	t.Run("validator-state preimage", func(t *testing.T) {
		full := types.NewValidatorSet(members[:128])
		one := types.NewValidatorSet(members[:1])
		over := types.NewValidatorSet(members)
		if MaxValidatorStateBytes != 33024 {
			t.Fatalf("MaxValidatorStateBytes %d", MaxValidatorStateBytes)
		}
		raw := makePreimage(100, full, full, 0, 0)
		if len(raw) != MaxValidatorStateBytes {
			t.Fatalf("two 128-member sets take %d bytes", len(raw))
		}
		if _, current, next, err := DecodeValState(raw); err != nil || current.Size() != 128 || next.Size() != 128 {
			t.Fatalf("refused two 128-member sets: %v", err)
		}
		for name, raw := range map[string][]byte{
			"129 members signing s + 1": makePreimage(100, over, one, 0, 0),
			"129 members signing s + 2": makePreimage(100, one, over, 0, 0),
		} {
			if len(raw) > MaxValidatorStateBytes {
				t.Fatalf("%s: %d bytes exceed the byte bound, which would refuse it first", name, len(raw))
			}
			if _, _, _, err := DecodeValState(raw); err == nil {
				t.Fatalf("%s: accepted", name)
			}
		}
	})

	t.Run("first-block genesis validators", func(t *testing.T) {
		accepted := newFirstBlockFixture(t, 128, 86, "certified-envelope")
		home := accepted.home(t, true)
		if _, err := ExportFirstBlock(home); err != nil {
			t.Fatalf("refused to export a first block of 128 genesis validators: %v", err)
		}

		refused := newFirstBlockFixture(t, 129, 87, "certified-envelope")
		home = refused.home(t, true)
		if _, err := ExportFirstBlock(home); err == nil || !strings.Contains(err.Error(), "invalid validator count") {
			t.Fatalf("exported a first block of 129 genesis validators: %v", err)
		}
		if _, _, err := refused.repair(t, home, serve(t, refused.app), ""); err == nil || !strings.Contains(err.Error(), "invalid validator count") {
			t.Fatalf("repaired a first block of 129 genesis validators: %v", err)
		}
		if h, _, _ := refused.stored(t, home); h != 0 || len(refused.app.callLog()) != 0 {
			t.Fatal("a refused repair changed the state or called the app")
		}
	})
}

// Vector 9.t.
func TestRepairInstallsTheCertifiedBlockFromAPeerExport(t *testing.T) {
	f := newFirstBlockFixture(t, 4, 3, "certified-envelope")
	peerHome := f.home(t, true)
	item, err := ExportFirstBlock(peerHome)
	if err != nil {
		t.Fatal(err)
	}
	export := filepath.Join(t.TempDir(), "first-block.json")
	raw, _ := json.Marshal(item)
	if err = os.WriteFile(export, raw, 0o600); err != nil {
		t.Fatal(err)
	}
	home := f.home(t, false)
	if _, _, err = f.repair(t, home, serve(t, f.app), ""); err == nil || !strings.Contains(err.Error(), "holds no block") {
		t.Fatalf("repaired a store without a block or export: %v", err)
	}
	if calls := f.app.callLog(); len(calls) != 0 {
		t.Fatalf("app calls %v", calls)
	}
	report, _, err := f.repair(t, home, serve(t, f.app), export)
	if err != nil || report.Source != "peer" || report.Applied != "executed" || report.BlockID.Hash != hexBytes(f.id.Hash) {
		t.Fatalf("got %+v, %v", report, err)
	}
	f.withStores(t, home, func(_ sm.Store, blocks *bs.BlockStore) {
		if meta := blocks.LoadBlockMeta(firstHeight); meta == nil || !meta.BlockID.Equals(f.id) || !sameCommit(blocks.LoadSeenCommit(firstHeight), f.commit) {
			t.Fatal("the certified block and its commit are not in the block store")
		}
	})
	if err = f.stockHandshake(t, home, f.app); err != nil {
		t.Fatal(err)
	}
}

// damaged is commit with its first signature corrupted; it still names the same BlockID.
func damaged(commit *types.Commit) *types.Commit {
	broken := commit.Clone()
	broken.Signatures[0].Signature = append([]byte(nil), broken.Signatures[0].Signature...)
	broken.Signatures[0].Signature[3] ^= 0xff
	return broken
}

// stockLastCommit checks the seen commit as stock votesFromSeenCommit would.
func (f *firstBlockFixture) stockLastCommit(t *testing.T, home string) (err error) {
	t.Helper()
	f.withStores(t, home, func(states sm.Store, blocks *bs.BlockStore) {
		state, e := states.Load()
		if e != nil {
			t.Fatal(e)
		}
		defer func() {
			if r := recover(); r != nil {
				err = fmt.Errorf("stock LastCommit reconstruction panicked: %v", r)
			}
		}()
		seen := blocks.LoadSeenCommit(state.LastBlockHeight)
		if seen == nil {
			err = errors.New("no seen commit")
			return
		}
		if !seen.ToVoteSet(state.ChainID, state.LastValidators).HasTwoThirdsMajority() {
			err = errors.New("the seen commit has no +2/3")
		}
	})
	return err
}

func writeExport(t *testing.T, item Block) string {
	t.Helper()
	export := filepath.Join(t.TempDir(), "first-block.json")
	raw, _ := json.Marshal(item)
	if err := os.WriteFile(export, raw, 0o600); err != nil {
		t.Fatal(err)
	}
	return export
}

func TestRepairInstallsAVerifiedPeerCommitOverADamagedSeenCommit(t *testing.T) {
	f := newFirstBlockFixture(t, 4, 3, "certified-envelope")
	item, err := ExportFirstBlock(f.home(t, true))
	if err != nil {
		t.Fatal(err)
	}
	export := writeExport(t, item)
	home := f.home(t, false)
	f.withStores(t, home, func(_ sm.Store, blocks *bs.BlockStore) {
		blocks.SaveBlock(f.block, f.parts, damaged(f.commit))
	})
	if _, _, err = f.repair(t, home, serve(t, f.app), ""); err == nil || !strings.Contains(err.Error(), "does not certify") {
		t.Fatalf("applied a block whose seen commit does not certify it: %v", err)
	}
	if calls := f.app.callLog(); len(calls) != 0 {
		t.Fatalf("app calls %v", calls)
	}
	original := tree(t, filepath.Join(home, "data"))

	report, backup, err := f.repair(t, home, serve(t, f.app), export)
	if err != nil || report.Source != "peer_commit" || report.Applied != "executed" || report.BlockID.Hash != hexBytes(f.id.Hash) {
		t.Fatalf("got %+v, %v", report, err)
	}
	if got := tree(t, backup); fmt.Sprint(got) != fmt.Sprint(original) {
		t.Fatal("the backup is not the original data directory with its damaged seen commit")
	}
	f.withStores(t, home, func(_ sm.Store, blocks *bs.BlockStore) {
		if !sameCommit(blocks.LoadSeenCommit(firstHeight), f.commit) {
			t.Fatal("the seen commit is not the peer's verified commit")
		}
	})
	if err = f.stockHandshake(t, home, f.app); err != nil {
		t.Fatal(err)
	}
	if err = f.stockLastCommit(t, home); err != nil {
		t.Fatal(err)
	}
	if again, _, err := f.repair(t, home, serve(t, f.app), ""); err != nil || again.Applied != "already_repaired" || again.Source != "local" {
		t.Fatalf("rerun %+v: %v", again, err)
	}
}

func TestRepairRerunConvergesOnAnAppliedBlockWithADamagedSeenCommit(t *testing.T) {
	f := newFirstBlockFixture(t, 4, 3, "certified-envelope")
	item, err := ExportFirstBlock(f.home(t, true))
	if err != nil {
		t.Fatal(err)
	}
	home := f.home(t, true)
	if _, _, err = f.repair(t, home, serve(t, f.app), ""); err != nil {
		t.Fatal(err)
	}
	f.withStores(t, home, func(_ sm.Store, blocks *bs.BlockStore) {
		if err := blocks.SaveSeenCommit(firstHeight, damaged(f.commit)); err != nil {
			t.Fatal(err)
		}
	})
	if err = f.stockLastCommit(t, home); err == nil {
		t.Fatal("stock consensus accepts the damaged seen commit")
	}
	f.app.resetCalls()
	if _, _, err = f.repair(t, home, serve(t, f.app), ""); err == nil || !strings.Contains(err.Error(), "does not certify") {
		t.Fatalf("accepted a damaged seen commit: %v", err)
	}
	report, _, err := f.repair(t, home, serve(t, f.app), writeExport(t, item))
	if err != nil || report.Applied != "already_repaired" || report.Source != "peer_commit" {
		t.Fatalf("got %+v, %v", report, err)
	}
	if calls := f.app.callLog(); len(calls) != 0 {
		t.Fatalf("app calls %v on an applied block", calls)
	}
	if err = f.stockHandshake(t, home, f.app); err != nil {
		t.Fatal(err)
	}
	if err = f.stockLastCommit(t, home); err != nil {
		t.Fatal(err)
	}
}

func TestRepairRefusesBeforeItWritesAndConvergesAfterALaterFailure(t *testing.T) {
	f := newFirstBlockFixture(t, 4, 3, "certified-envelope")
	item, err := ExportFirstBlock(f.home(t, true))
	if err != nil {
		t.Fatal(err)
	}
	export := writeExport(t, item)
	unchanged := func(home string) {
		t.Helper()
		if h, _, store := f.stored(t, home); h != 0 || store != 0 {
			t.Fatalf("a refused repair changed the stores: state %d, block store %d", h, store)
		}
		if calls := f.app.callLog(); len(calls) != 0 {
			t.Fatalf("a refused repair called the app: %v", calls)
		}
	}
	for _, tc := range []struct {
		name      string
		committed int64
		want      string
	}{
		{"app at another height", 5, "first-block contradiction"},
		{"app committed without a kept response", firstHeight, "kept no FinalizeBlock response"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			home := f.home(t, false)
			f.app.committed, f.app.committedHash = tc.committed, bytes.Repeat([]byte{0x33}, 32)
			defer func() { f.app.committed, f.app.committedHash = 0, nil }()
			if _, _, err := f.repair(t, home, serve(t, f.app), export); err == nil || !strings.Contains(err.Error(), tc.want) {
				t.Fatalf("got %v, want %q", err, tc.want)
			}
			unchanged(home)
		})
	}
	t.Run("uncertified peer export", func(t *testing.T) {
		home := f.home(t, false)
		broken := item
		raw, _ := damaged(f.commit).ToProto().Marshal()
		broken.Commit = hexBytes(raw)
		if _, _, err := f.repair(t, home, serve(t, f.app), writeExport(t, broken)); err == nil || !strings.Contains(err.Error(), "peer export's commit does not certify") {
			t.Fatalf("applied an uncertified peer export: %v", err)
		}
		unchanged(home)
	})
	t.Run("state at the first height over an empty block store", func(t *testing.T) {
		home := f.home(t, false)
		f.withStores(t, home, func(states sm.Store, _ *bs.BlockStore) {
			state := f.state.Copy()
			state.LastBlockHeight, state.LastBlockID, state.LastValidators = firstHeight, f.id, state.Validators.Copy()
			if err := states.Save(state); err != nil {
				t.Fatal(err)
			}
		})
		if _, _, err := f.repair(t, home, serve(t, f.app), export); err == nil || !strings.Contains(err.Error(), "not the first-block failure") {
			t.Fatalf("got %v", err)
		}
		if _, _, store := f.stored(t, home); store != 0 || len(f.app.callLog()) != 0 {
			t.Fatal("a refused repair changed the block store or called the app")
		}
	})
	t.Run("the app stops after the block was saved", func(t *testing.T) {
		home := f.home(t, false)
		f.app.failInitChain = 1
		if _, _, err := f.repair(t, home, serve(t, f.app), export); err == nil || !strings.Contains(err.Error(), "InitChain") {
			t.Fatalf("got %v", err)
		}
		if h, _, store := f.stored(t, home); h != 0 || store != firstHeight {
			t.Fatalf("state %d, block store %d after the stopped app", h, store)
		}
		f.app.resetCalls()
		report, _, err := f.repair(t, home, serve(t, f.app), "")
		if err != nil || report.Source != "local" || report.Applied != "executed" {
			t.Fatalf("rerun %+v: %v", report, err)
		}
		if err = f.stockHandshake(t, home, f.app); err != nil {
			t.Fatal(err)
		}
		if err = f.stockLastCommit(t, home); err != nil {
			t.Fatal(err)
		}
	})
}

func TestRepairRefusesUncertifiedAndContradictingFirstBlocks(t *testing.T) {
	t.Run("two thirds not reached", func(t *testing.T) {
		f := newFirstBlockFixture(t, 4, 2, "certified-envelope")
		home := f.home(t, true)
		if _, _, err := f.repair(t, home, serve(t, f.app), ""); err == nil || !strings.Contains(err.Error(), "does not certify") {
			t.Fatalf("applied a block with half the power: %v", err)
		}
		if calls := f.app.callLog(); len(calls) != 0 {
			t.Fatalf("app calls %v", calls)
		}
	})
	t.Run("a different certified block", func(t *testing.T) {
		f := newFirstBlockFixture(t, 4, 3, "certified-envelope")
		home := f.home(t, true)
		other := newFirstBlockFixture(t, 4, 3, "another-envelope")
		item, err := encodeFirstBlock(other.block, other.commit, other.vals)
		if err != nil {
			t.Fatal(err)
		}
		export := filepath.Join(t.TempDir(), "first-block.json")
		raw, _ := json.Marshal(item)
		if err = os.WriteFile(export, raw, 0o600); err != nil {
			t.Fatal(err)
		}
		_, _, err = f.repair(t, home, serve(t, f.app), export)
		if !errors.Is(err, ErrFirstBlockContradiction) {
			t.Fatalf("accepted a second certified block: %v", err)
		}
		if h, _, _ := f.stored(t, home); h != 0 || len(f.app.callLog()) != 0 {
			t.Fatal("a contradiction changed the stores or the app")
		}
	})
	t.Run("a FinalizeBlock result unlike the kept one", func(t *testing.T) {
		f := newFirstBlockFixture(t, 1, 1, "certified-envelope")
		home := f.home(t, true)
		f.withStores(t, home, func(states sm.Store, _ *bs.BlockStore) {
			if err := states.SaveFinalizeBlockResponse(firstHeight, finalizeResponse(1, f.app.resultHash(f.id.Hash))); err != nil {
				t.Fatal(err)
			}
		})
		f.app.salt = "the EL now executes differently"
		_, _, err := f.repair(t, home, serve(t, f.app), "")
		if !errors.Is(err, ErrFirstBlockContradiction) {
			t.Fatalf("accepted a different result: %v", err)
		}
		if h, _, _ := f.stored(t, home); h != 0 {
			t.Fatal("stock saved the state after a different result")
		}
		if calls := strings.Join(f.app.callLog(), ","); calls != "InitChain,FinalizeBlock" {
			t.Fatalf("the app committed a different result: %v", calls)
		}
	})
}

func TestRepairRefusesARunningCometAndAnUnusableBackup(t *testing.T) {
	f := newFirstBlockFixture(t, 1, 1, "certified-envelope")
	home := f.home(t, true)
	addr := serve(t, f.app)
	db, err := dbm.NewGoLevelDB("state", filepath.Join(home, "data"))
	if err != nil {
		t.Fatal(err)
	}
	if _, backup, err := f.repair(t, home, addr, ""); err == nil || !strings.Contains(err.Error(), "is CometBFT stopped?") {
		t.Fatalf("repaired a home Comet holds: %v", err)
	} else if _, e := os.Lstat(backup); !errors.Is(e, os.ErrNotExist) {
		t.Fatalf("a refused repair wrote its backup: %v", e)
	}
	db.Close()
	existing := t.TempDir()
	for backup, message := range map[string]string{
		existing:                            "must not exist",
		filepath.Join(home, "data", "copy"): "outside the data directory",
		filepath.Join(home, "data"):         "outside the data directory",
	} {
		if _, err = RepairFirstBlock(RepairOptions{Home: home, Backup: backup, App: addr}); err == nil || !strings.Contains(err.Error(), message) {
			t.Fatalf("backup %s: %v", backup, err)
		}
	}
	if _, err = os.Stat(filepath.Join(home, "data", StoreInstanceFile)); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("a refused repair wrote a store instance ID: %v", err)
	}
	f.genesis.InitialHeight = 1
	one := filepath.Join(t.TempDir(), "comet")
	if err = os.MkdirAll(filepath.Join(one, "config"), 0o700); err != nil {
		t.Fatal(err)
	}
	if err = f.genesis.SaveAs(filepath.Join(one, "config/genesis.json")); err != nil {
		t.Fatal(err)
	}
	if _, err = RepairFirstBlock(RepairOptions{Home: one, Backup: filepath.Join(t.TempDir(), "b"), App: addr}); err == nil || !strings.Contains(err.Error(), "nothing to repair") {
		t.Fatalf("repaired a generation starting at height 1: %v", err)
	}
	if calls := f.app.callLog(); len(calls) != 0 {
		t.Fatalf("app calls %v", calls)
	}
}

func TestFirstBlockToolsRefuseStoresOutsideTheStockDefault(t *testing.T) {
	f := newFirstBlockFixture(t, 1, 1, "certified-envelope")
	for _, tc := range []struct {
		config string
		want   string
	}{
		{`db_dir = "elsewhere"`, "only the stock default db_dir"},
		{`DB_Dir = "elsewhere"`, "only the stock default db_dir"},
		{`db_dir = "/srv/comet/data"`, "only the stock default db_dir"},
		{`db_dir = ""`, "only the stock default db_dir"},
		{`db_dir = 7`, "only the stock default db_dir"},
		{"db_dir = \"data\"\nDB_DIR = \"other\"", "only the stock default db_dir"},
		{`db_backend = "pebbledb"`, "only goleveldb stores"},
		{`DB_BACKEND = "pebbledb"`, "only goleveldb stores"},
		{`db_backend = = "goleveldb"`, "config.toml"},
	} {
		t.Run(tc.config, func(t *testing.T) {
			home := f.home(t, true)
			if err := os.WriteFile(filepath.Join(home, "config/config.toml"), []byte(tc.config+"\n"), 0o600); err != nil {
				t.Fatal(err)
			}
			if _, err := ExportFirstBlock(home); err == nil || !strings.Contains(err.Error(), tc.want) {
				t.Fatalf("export: %v", err)
			}
			_, backup, err := f.repair(t, home, serve(t, f.app), "")
			if err == nil || !strings.Contains(err.Error(), tc.want) {
				t.Fatalf("repair: %v", err)
			}
			if _, e := os.Lstat(backup); !errors.Is(e, os.ErrNotExist) {
				t.Fatalf("a refused repair wrote its backup: %v", e)
			}
			if h, _, _ := f.stored(t, home); h != 0 || len(f.app.callLog()) != 0 {
				t.Fatal("a refused repair changed the stores or called the app")
			}
		})
	}
	for _, config := range []string{"", "moniker = \"a\"\n[p2p]\npex = false", `db_dir = "data"`, `db_dir = "./data"`, `db_backend = "goleveldb"`} {
		t.Run("accepted "+config, func(t *testing.T) {
			home := f.home(t, true)
			if err := os.WriteFile(filepath.Join(home, "config/config.toml"), []byte(config+"\n"), 0o600); err != nil {
				t.Fatal(err)
			}
			if _, err := ExportFirstBlock(home); err != nil {
				t.Fatal(err)
			}
		})
	}
	t.Run("absolute stock path", func(t *testing.T) {
		home := f.home(t, true)
		config := fmt.Sprintf("db_dir = %q\n", filepath.Join(home, "data"))
		if err := os.WriteFile(filepath.Join(home, "config/config.toml"), []byte(config), 0o600); err != nil {
			t.Fatal(err)
		}
		if _, err := ExportFirstBlock(home); err != nil {
			t.Fatal(err)
		}
	})
}
