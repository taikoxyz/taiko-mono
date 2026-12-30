package main

import (
	"bytes"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"path/filepath"
	"strings"
	"syscall"
	"testing"
	"time"

	dbm "github.com/cometbft/cometbft-db"
	abci "github.com/cometbft/cometbft/abci/types"
	cfg "github.com/cometbft/cometbft/config"
	"github.com/cometbft/cometbft/libs/protoio"
	"github.com/cometbft/cometbft/privval"
	proto "github.com/cometbft/cometbft/proto/tendermint/types"
	sm "github.com/cometbft/cometbft/state"
	"github.com/cometbft/cometbft/store"
	"github.com/cometbft/cometbft/types"
)

// Apply the fixture blocks to the same databases the child will open.
func (r *stockReplay) prepareHome(t *testing.T, config *cfg.Config, appStore string, head int64) {
	t.Helper()
	initial := r.state(t)
	peer := initial.Validators.Validators[0]
	genesis := types.GenesisDoc{
		ChainID: initial.ChainID, InitialHeight: 1, GenesisTime: time.Unix(1, 0),
		ConsensusParams: &initial.ConsensusParams,
		Validators:      []types.GenesisValidator{{PubKey: peer.PubKey, Power: peer.VotingPower}},
	}
	check(t, os.MkdirAll(filepath.Dir(config.GenesisFile()), 0700))
	check(t, os.MkdirAll(filepath.Join(appStore, "comet"), 0700))
	check(t, genesis.SaveAs(filepath.Join(appStore, "comet", "genesis.json")))
	check(t, os.MkdirAll(config.DBDir(), 0700))
	r.withHome(t, config, func(disk *stockReplay) {
		check(t, disk.states.Bootstrap(initial))
		if head == initial.LastBlockHeight {
			// A bootstrapped home holds the seen commit and no block bodies.
			check(t, disk.store.SaveSeenCommit(head, r.blocks[head+1].LastCommit))
			check(t, disk.states.SetOfflineStateSyncHeight(head))
			disk.info(t, head)
			return
		}
		for h := initial.LastBlockHeight + 1; h <= head; h++ {
			check(t, disk.apply(t, h, disk.Consensus()))
		}
		if disk.state(t).LastBlockHeight != head || disk.store.Height() != head {
			t.Fatal("unexpected Comet prefix")
		}
		disk.info(t, head)
	})
}

// Exercise the launcher itself on a separate home at 42. A matching marker
// from a backup must be gone before peer catch-up, even without trust.
func (c restartCase) checkStaleOwner(t *testing.T, live *stockReplay, opts options, signer *privval.FilePV) {
	t.Helper()
	config := cfg.DefaultConfig().SetRoot(t.TempDir())
	opts.timeoutCommit = 4 * time.Second
	live.prepareHome(t, config, opts.store, c.Height-2)
	record := filepath.Join(filepath.Dir(config.Consensus.WalFile()), "validator-key")
	write(t, record, []byte(signer.GetAddress().String()))
	child := c.ownerProcess(t, config, opts, false)
	child.expect(t, "boot")
	live.startup(t)
	child.resume(t)
	child.expect(t, "untrusted")
	if queries, info := live.startup(t); queries != 3 || info != 1 {
		t.Fatalf("unexpected observer startup calls: %d status, %d Info", queries, info)
	}
	if _, err := os.Lstat(record); !os.IsNotExist(err) {
		t.Fatalf("stale owner marker after handshake: %v", err)
	}
	child.kill(t)
}

// After Wait the killed launcher can briefly leave the LevelDB lock busy.
// Bound the retry to reading the fixture's files. The launcher always uses
// its original provider and still has to open the databases on its first try.
func inspectDB(t *testing.T, config *cfg.Config, id string) dbm.DB {
	t.Helper()
	deadline := time.Now().Add(time.Second)
	for {
		db, err := cfg.DefaultDBProvider(&cfg.DBContext{ID: id, Config: config})
		if err == nil {
			return db
		}
		if !errors.Is(err, syscall.EAGAIN) || !time.Now().Before(deadline) {
			t.Fatalf("opening %s for inspection: %v", id, err)
		}
		time.Sleep(10 * time.Millisecond)
	}
}

// The signing directory lock can also outlive Wait briefly. Probe the
// existing lock with one descriptor, then let the stock loader acquire
// its own lock once. The launcher keeps its descriptors until exit.
func waitSignerUnlock(t *testing.T, states string) {
	t.Helper()
	file, err := os.OpenFile(filepath.Join(states, "etna.lock"), os.O_RDWR, 0)
	check(t, err)
	defer func() { check(t, file.Close()) }()
	deadline := time.Now().Add(time.Second)
	for {
		err := syscall.Flock(int(file.Fd()), syscall.LOCK_EX|syscall.LOCK_NB)
		if err == nil {
			return
		}
		if !errors.Is(err, syscall.EWOULDBLOCK) || !time.Now().Before(deadline) {
			t.Fatalf("waiting for the stopped signer's lock: %v", err)
		}
		time.Sleep(10 * time.Millisecond)
	}
}

// Only open these databases while the launcher is stopped.
func (r *stockReplay) withHome(t *testing.T, config *cfg.Config, inspect func(*stockReplay)) {
	t.Helper()
	disk := *r
	disk.store = store.NewBlockStore(inspectDB(t, config, "blockstore"))
	defer func() { check(t, disk.store.Close()) }()
	disk.states = sm.NewStore(inspectDB(t, config, "state"), sm.StoreOptions{})
	defer func() { check(t, disk.states.Close()) }()
	inspect(&disk)
}

type replay45 struct {
	Hash, Execution                      []byte
	committed, validator, mock, complete bool
}

// SaveBlock follows the decision barrier and precedes the FinalizeBlock barrier.
func checkStored45(t *testing.T, blocks *store.BlockStore, chain string, saved privval.FilePVLastSignState, hash []byte) *types.Commit {
	t.Helper()
	block, seen := blocks.LoadBlock(6), blocks.LoadSeenCommit(6)
	if hash == nil {
		if blocks.Height() != 5 || block != nil || seen != nil {
			t.Fatal("unexpected block or seen commit before SaveBlock")
		}
		return nil
	}
	if blocks.Height() != 6 || block == nil || !bytes.Equal(block.Hash(), hash) ||
		seen == nil || !bytes.Equal(seen.BlockID.Hash, hash) || len(seen.Signatures) != 1 ||
		!bytes.Equal(seen.Signatures[0].Signature, saved.Signature) ||
		!bytes.Equal(seen.VoteSignBytes(chain, 0), saved.SignBytes) {
		t.Fatal("reopened block and commit disagree with FilePV")
	}
	return seen
}

// Compare the same block and signature before and after the restart. The
// original interruption also determines which response Comet has on disk.
func (p *replay45) checkHome(t *testing.T, r *stockReplay, config *cfg.Config, opts options, chain string) {
	t.Helper()
	r.withHome(t, config, func(disk *stockReplay) {
		saved := privval.LoadFilePV(opts.key, statePath(opts.states, chain)).LastSignState
		seen := checkStored45(t, disk.store, chain, saved, p.Hash)
		if p.complete {
			state, err := disk.states.Load()
			check(t, err)
			if state.LastBlockHeight != 6 || !state.LastBlockID.Equals(seen.BlockID) || !bytes.Equal(state.AppHash, p.Execution) {
				t.Fatal("handshake did not restore the decided block")
			}
		} else if disk.state(t).LastBlockHeight != 5 {
			t.Fatal("Comet state changed before handshake completion")
		}
		if p.committed || p.complete {
			resp, err := disk.states.LoadLastFinalizeBlockResponse(6)
			check(t, err)
			if !bytes.Equal(resp.AppHash, p.Execution) {
				t.Fatal("unexpected saved app hash at 45")
			}
		} else {
			disk.response(t) // The interruption preceded SaveFinalizeBlockResponse.
		}
	})
}

func (p *replay45) checkCalls(t *testing.T, r *stockReplay) {
	t.Helper()
	reply, err := r.client.Echo(t.Context(), "replay-calls")
	check(t, err)
	var calls []int
	check(t, json.Unmarshal([]byte(reply.Message), &calls))
	want := [2]int{}
	if !p.mock {
		want[0] = 1
		if p.complete {
			want[1] = 1
		}
	}
	if len(calls) != 2 || [2]int(calls) != want {
		t.Fatalf("replay called live FinalizeBlock and Commit %v times, want %v", calls, want)
	}
}

func readOwner(t *testing.T, record, address, other string) int {
	t.Helper()
	info, err := os.Lstat(record)
	if os.IsNotExist(err) {
		return 0
	}
	check(t, err)
	if info.IsDir() {
		return 3
	}
	if !info.Mode().IsRegular() || info.Mode().Perm() != 0600 {
		t.Fatalf("unexpected owner file mode %v", info.Mode())
	}
	raw, err := os.ReadFile(record)
	check(t, err)
	switch string(raw) {
	case address:
		return 1
	case other:
		return 2
	default:
		t.Fatal("unexpected owner content")
	}
	return -1
}

// Read and reset the Rust app's /status and Info observations. Exclude
// this driver's probes by opening a fresh window while the child is held.
func (r *stockReplay) startup(t *testing.T) (int, int) {
	t.Helper()
	res, err := r.client.Echo(t.Context(), "startup")
	check(t, err)
	var calls []int
	check(t, json.Unmarshal([]byte(res.Message), &calls))
	if len(calls) != 2 {
		t.Fatal("invalid startup observations")
	}
	return calls[0], calls[1]
}

// The stock synchronous Echo can block in Flush on EOF even with a context.
// Trigger the halt on a dedicated socket with a deadline and require EOF.
func (c restartCase) haltTrust(t *testing.T, action string) {
	t.Helper()
	conn, err := net.DialTimeout("tcp", abciEndpoint(t, c.Socket), time.Second)
	check(t, err)
	defer conn.Close()
	check(t, conn.SetDeadline(time.Now().Add(5*time.Second)))
	// The server flushes each response. A second request could be unread at exit.
	check(t, abci.WriteMessage(abci.ToRequestEcho(action), conn))
	var want bytes.Buffer
	if action == "arm-exit" {
		// The worker may exit before or after the Echo reply.
		check(t, abci.WriteMessage(abci.ToResponseEcho(action), &want))
	}
	raw, err := io.ReadAll(io.LimitReader(conn, int64(want.Len()+1)))
	check(t, err)
	if len(raw) != 0 && !bytes.Equal(raw, want.Bytes()) {
		t.Fatalf("unexpected ABCI reply before halt: %x", raw)
	}
}

// Check both the stock decision and the signed proposal hash against Rust.
// The verdict probe leaves the observation available for the later vote.
func (r *stockReplay) checkVerdict(t *testing.T, probe, hash string, accepted bool) string {
	t.Helper()
	reply, err := r.client.Echo(t.Context(), probe)
	check(t, err)
	var processed struct {
		Hash     []byte
		Accepted *bool
		Reason   string
	}
	check(t, json.Unmarshal([]byte(reply.Message), &processed))
	if len(processed.Hash) != 32 || hex.EncodeToString(processed.Hash) != hash ||
		processed.Accepted == nil || *processed.Accepted != accepted {
		t.Fatalf("%s for proposal %s disagrees with ProcessProposal %s", probe, hash, reply.Message)
	}
	return processed.Reason
}

func (r *stockReplay) ballot(t *testing.T, child *ownerChild) int {
	t.Helper()
	child.resume(t)
	kind, hash, ok := strings.Cut(child.event(t), " ")
	if !ok || (kind != "block" && kind != "nil") {
		t.Fatalf("unexpected prevote event %q", kind)
	}
	reason := r.checkVerdict(t, "ballot", hash, kind == "block")
	switch {
	case kind == "block" && reason == "":
		return 8
	case kind == "nil" && reason == "back_pressure":
		return 9
	case kind == "nil" && reason == "superseded":
		return 10
	default:
		t.Fatalf("unexpected %s prevote with preparation reason %q", kind, reason)
		return 0
	}
}

// Compare the stock logger barrier with the pending and durable Rust states
// of the same signed block. Both precommit and decision precede FinalizeBlock.
func (r *stockReplay) checkCommitStage(t *testing.T, step int, hash string) {
	t.Helper()
	reply, err := r.client.Echo(t.Context(), "commit-stage")
	check(t, err)
	var observed struct {
		Hash  []byte
		Stage *int
	}
	check(t, json.Unmarshal([]byte(reply.Message), &observed))
	if len(observed.Hash) != 32 || hex.EncodeToString(observed.Hash) != hash ||
		observed.Stage == nil || *observed.Stage != max(0, step-35) {
		t.Fatalf("step %d for proposal %s disagrees with the app %s", step, hash, reply.Message)
	}
}

// The first Echo releases the worker. Let it run between observations.
func (r *stockReplay) retryEcho(t *testing.T, action string) {
	t.Helper()
	deadline := time.Now().Add(3 * time.Second)
	for {
		reply, err := r.client.Echo(t.Context(), action)
		check(t, err)
		// An unhandled Echo simply returns action without ticking the clock.
		if reply.Message == "done-"+action {
			return
		}
		if reply.Message != "pending" || !time.Now().Before(deadline) {
			t.Fatalf("incomplete %s barrier: %q", action, reply.Message)
		}
		time.Sleep(time.Millisecond)
	}
}

// Decode the reopened record independently of the child's signing barriers.
func (c restartCase) stoppedVote(t *testing.T, signer, before *privval.FilePV, disk int, hash string) int {
	t.Helper()
	saved, pub := signer.LastSignState, before.Key.PubKey
	if !signer.Key.PubKey.Equals(pub) || saved.Round != 0 || !pub.VerifySignature(saved.SignBytes, saved.Signature) {
		t.Fatal("unexpected signer, round or signature after exit")
	}
	if saved.Step == 1 {
		var p proto.CanonicalProposal
		check(t, protoio.UnmarshalDelimited(saved.SignBytes, &p))
		if disk != 5 || p.Type != proto.ProposalType || p.ChainID != c.Chain || p.Height != saved.Height ||
			p.Height != c.Height+1 || p.Round != 0 || p.POLRound != -1 || p.BlockID == nil ||
			hex.EncodeToString(p.BlockID.Hash) != hash {
			t.Fatal("reopened proposal differs from the signed proposal")
		}
		return 36
	}
	var v proto.CanonicalVote
	check(t, protoio.UnmarshalDelimited(saved.SignBytes, &v))
	if v.ChainID != c.Chain || v.Height != saved.Height || v.Round != 0 {
		t.Fatal("unexpected chain, height or round in reopened vote")
	}
	if v.Height == c.Height {
		if disk != 2 || saved.Step != 3 || v.Type != proto.PrecommitType || v.BlockID == nil ||
			!bytes.Equal(saved.SignBytes, before.LastSignState.SignBytes) ||
			!bytes.Equal(saved.Signature, before.LastSignState.Signature) {
			t.Fatal("reopened precommit differs from the original commit")
		}
		return 35
	}
	if v.Height != c.Height+1 || (v.BlockID != nil && hex.EncodeToString(v.BlockID.Hash) != hash) {
		t.Fatal("reopened vote disagrees with the signed proposal")
	}
	switch {
	case saved.Step == 2 && v.Type == proto.PrevoteType && disk == 3:
		if v.BlockID == nil {
			return 37
		}
		return 38
	case saved.Step == 3 && v.Type == proto.PrecommitType:
		if v.BlockID == nil && disk == 4 {
			return 39
		}
		if v.BlockID != nil && disk == 6 {
			return 40
		}
	}
	t.Fatalf("unexpected reopened vote %v at step %d for disk %d", v.Type, saved.Step, disk)
	return 0
}

func (c restartCase) ownerTrace(t *testing.T, live *stockReplay, opts options, before *privval.FilePV, original []byte) [][]int {
	t.Helper()
	config := cfg.DefaultConfig().SetRoot(t.TempDir())
	opts.timeoutCommit = 4 * time.Second
	if c.voting() {
		opts.timeoutCommit = 100 * time.Millisecond
	}
	head := c.Height
	if c.Mode <= 141 {
		head--
	}
	live.prepareHome(t, config, opts.store, head)
	address := before.GetAddress().String()
	other := live.state(t).Validators.Validators[0].Address.String()
	if (address == other) != c.voting() {
		t.Fatal("unexpected fixture validator membership")
	}
	record := filepath.Join(filepath.Dir(config.Consensus.WalFile()), "validator-key")
	switch c.Mode {
	case 121:
		write(t, record, []byte(address))
	case 141, 161:
		write(t, record, []byte(other))
	case 171:
		check(t, os.MkdirAll(record, 0700)) // Force the atomic rename to fail.
	}
	var child *ownerChild
	var replay replay45
	var proposalHash string
	var storedHash []byte
	var blockPrevote bool
	var status observedStatus
	var rows [][]int
	disk := int(before.LastSignState.Step) - 1
	lastVote := original
	for _, step := range c.Steps {
		event, query, info := 0, 0, 0
		switch step {
		case 1, 3:
		case 9, 18:
			if step == 9 {
				if child != nil {
					t.Fatal("starting a second launcher")
				}
				child = c.ownerProcess(t, config, opts, false)
			} else {
				child.resume(t) // Resume the same process through unix.Exec.
			}
			child.expect(t, "boot")
			live.startup(t)
			child.resume(t)
			switch result := child.event(t); result {
			case "untrusted":
				event = 1
			case "fenced":
				event = 6
			case "written":
				event = 3
			case "write-error":
				event = 5
			default:
				t.Fatalf("unexpected boot event %q", result)
			}
			query, info = live.startup(t)
		case 12, 14:
			live.startup(t)
			child.resume(t)
			if step == 12 {
				child.expect(t, "ready")
				event = 2
			} else {
				child.expect(t, "validator")
				event = 4
			}
			query, info = live.startup(t)
		case 15, 17:
			child.kill(t)
			child = nil
			if step == 17 {
				if readOwner(t, record, address, other) != 3 {
					t.Fatal("expected a blocked marker path")
				}
				check(t, os.Remove(record))
			}
		case 19, 20, 21, 23, 24, 25, 33, 42:
			// Moving the mock L1 and asking the worker to inspect it are
			// independent. Steps 23, 24 and 33 leave the last poll unchanged.
			action := map[int]string{
				19: "missing", 20: "retry", 21: "match", 23: "land", 24: "recover", 25: "observe-land",
				33: "recover-42", 42: "match-42",
			}[step]
			reply, err := live.client.Echo(t.Context(), action)
			check(t, err)
			if reply.Message != action {
				t.Fatal("incomplete L1 barrier")
			}
			if step == 42 {
				event = 30
			}
		case 22, 26:
			c.haltTrust(t, map[int]string{22: "supersede", 26: "observe-recovery"}[step])
			child.expectDisconnect(t)
			// No /status after the halt. Keep the last observed head and target.
			event, status.phase = 7, 3
		case 27:
			live.startup(t)
			event = live.ballot(t, child)
			blockPrevote = event == 8
			query, info = live.startup(t)
			disk = 3 // The child verified the persisted prevote at 45.
		case 28:
			live.startup(t)
			child.resume(t)
			child.expect(t, "nil-precommit")
			query, info = live.startup(t)
			event, disk = 11, 4
		case 29:
			c.haltTrust(t, "arm-exit")
			if c.delayedDisconnect() {
				child.expect(t, "disconnect-held")
			}
			event, status.phase = 12, 3
		case 30:
			if c.delayedDisconnect() {
				child.resume(t) // Release the disconnect handlers, leaving consensus paused.
			}
			child.expectDisconnect(t)
			event, status.phase = 7, 3
		case 31:
			live.startup(t)
			child.resume(t)
			hash, ok := strings.CutPrefix(child.event(t), "proposal ")
			raw, err := hex.DecodeString(hash)
			if !ok || err != nil || len(raw) != 32 {
				t.Fatalf("invalid signed proposal event %q", hash)
			}
			proposalHash, disk = hash, 5
			reply, err := live.client.Echo(t.Context(), "prepared")
			check(t, err)
			switch reply.Message {
			case "superseded":
				event = 13
			case "envelope":
				event = 14
			default:
				t.Fatalf("unexpected preparation result %q", reply.Message)
			}
			query, info = live.startup(t)
		case 32:
			live.startup(t)
			child.resume(t)
			verdict := child.event(t)
			reason := live.checkVerdict(t, "verdict", proposalHash, verdict == "accept")
			switch {
			case verdict == "reject" && reason == "superseded":
				event = 15
			case verdict == "accept" && reason == "":
				event = 16
			default:
				t.Fatalf("unexpected verdict %q with preparation reason %q", verdict, reason)
			}
			query, info = live.startup(t)
		case 34, 35, 36, 37:
			live.startup(t)
			child.resume(t)
			child.expect(t, [...]string{"block-precommit", "decided", "finalized", "committed"}[step-34])
			live.checkCommitStage(t, step, proposalHash)
			if step >= 36 {
				var err error
				storedHash, err = hex.DecodeString(proposalHash)
				check(t, err)
			}
			query, info = live.startup(t)
			event, disk = 17+(step-34), 6
		case 38:
			child.kill(t)
			child = nil
			reply, err := live.client.Echo(t.Context(), "reopen-45")
			check(t, err)
			check(t, json.Unmarshal([]byte(reply.Message), &replay))
			if hex.EncodeToString(replay.Hash) != proposalHash || len(replay.Execution) != 32 {
				t.Fatal("reopened app fixture has the wrong block identity")
			}
			replay.committed = status.head == 45
			replay.checkHome(t, live, config, opts, c.Chain)
			event = 21
		case 39:
			child = c.ownerProcess(t, config, opts, true)
			child.expect(t, "boot")
			live.startup(t)
			child.resume(t)
			branch := child.event(t)
			if branch == "written" {
				replay.validator = true
				child.resume(t)
				branch = child.event(t)
			}
			if branch != "real" && branch != "mock" {
				t.Fatalf("unexpected replay branch %q", branch)
			}
			replay.mock = branch == "mock"
			if replay.mock != replay.committed {
				t.Fatal("replay branch disagrees with the original Commit")
			}
			event = 22
			if replay.mock {
				event++
			}
			if replay.validator {
				event += 2
			}
			query, info = live.startup(t)
		case 40, 41:
			live.startup(t)
			child.resume(t)
			if step == 40 {
				child.expect(t, fmt.Sprintf("replayed 6 %X", replay.Execution))
				event = 26
				if replay.mock {
					event = 27
				}
			} else {
				if replay.validator {
					child.expect(t, "validator")
					event = 29
				} else {
					child.expect(t, "untrusted")
					event = 28
				}
				replay.complete = true
			}
			replay.checkCalls(t, live)
			query, info = live.startup(t)
		case 44, 45:
			// The app is gone. Use the hash checked against ProcessProposal
			// at 32 and the child's signature and on-disk FilePV checks.
			if !c.delayedDisconnect() || status.phase != 3 || proposalHash == "" ||
				(step == 44 && disk != 5) || (step == 45 && disk != 3) {
				t.Fatalf("unexpected post-EOF vote at step %d", step)
			}
			child.resume(t)
			if step == 44 {
				child.expect(t, "block "+proposalHash)
				event, disk = 8, 3
			} else {
				child.expect(t, "block-precommit")
				event, disk = 17, 6
			}
		case 46, 47, 48:
			live.retryEcho(t, [...]string{"retry-failure", "retry-wait", "retry-match"}[step-46])
			event = 32 + (step - 46)
		case 50:
			live.retryEcho(t, "retry-record")
			event = 41
		case 49:
			child.kill(t) // Already reaped on the disconnect path.
			waitSignerUnlock(t, opts.states)
			signer, err := loadFixtureSigner(opts.key, opts.states, c.Chain)
			check(t, err)
			event = c.stoppedVote(t, signer, before, disk, proposalHash)
			if disk == 3 && (event == 38) != blockPrevote {
				t.Fatal("reopened prevote disagrees with the observed ballot")
			}
			live.withHome(t, config, func(home *stockReplay) {
				checkStored45(t, home.store, c.Chain, signer.LastSignState, storedHash)
			})
		default:
			t.Fatalf("unexpected owner action %d", step)
		}
		if status.phase != 3 && step != 49 {
			action := 1
			if step == 3 {
				action = 3
			}
			status = decodeStatus(t, live.observe(t, c.Mode, action))
		}
		current, err := os.ReadFile(statePath(opts.states, c.Chain))
		check(t, err)
		if bytes.Equal(current, lastVote) == (step == 27 || step == 28 || step == 31 || step == 34 ||
			step == 44 || step == 45) {
			t.Fatalf("unexpected signing file change at step %d", step)
		}
		lastVote = current
		owner := readOwner(t, record, address, other)
		if (step == 29 || step == 30 || step == 44 || step == 45 || step == 49 || replay.Hash != nil) && owner != 1 {
			t.Fatalf("lost validator owner at step %d", step)
		}
		rows = append(rows, []int{c.Mode, step, status.head, status.phase, status.target,
			disk, owner, event, query, info})
	}
	if replay.Hash != nil && child != nil {
		child.kill(t) // Already reaped for a fatal worker exit.
		replay.checkHome(t, live, config, opts, c.Chain)
	}
	return rows
}
