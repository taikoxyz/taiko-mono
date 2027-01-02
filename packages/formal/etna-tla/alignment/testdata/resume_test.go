package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"os"
	"os/exec"
	"strings"
	"syscall"
	"testing"
	"time"

	abcicli "github.com/cometbft/cometbft/abci/client"
	abci "github.com/cometbft/cometbft/abci/types"
	cfg "github.com/cometbft/cometbft/config"
	"github.com/cometbft/cometbft/consensus"
	"github.com/cometbft/cometbft/libs/log"
	"github.com/cometbft/cometbft/mempool"
	"github.com/cometbft/cometbft/proxy"
	sm "github.com/cometbft/cometbft/state"
	"github.com/cometbft/cometbft/types"
)

// The app supplies the envelope. The real Comet header hash keys the verdict
// and the same block, including its LastCommit, must survive in the store.
func (r *stockReplay) acceptDecision(t *testing.T) {
	t.Helper()
	reply, err := r.client.Echo(t.Context(), "next")
	check(t, err)
	var p replayBlock
	check(t, json.Unmarshal([]byte(reply.Message), &p))
	state := r.state(t)
	b, err := state.MakeBlock(6, []types.Tx{p.Tx}, r.seen, nil, p.Proposer)
	check(t, err)
	if p.Height != 6 || len(p.AppHash) != 32 || !b.Time.Equal(time.Unix(p.Time, 0)) ||
		!bytes.Equal(b.NextValidatorsHash, p.Next) {
		t.Fatal("unexpected block 45 proposal")
	}
	exec := sm.NewBlockExecutor(r.states, log.NewNopLogger(), r.Consensus(), &mempool.NopMempool{}, sm.EmptyEvidencePool{}, r.store)
	check(t, exec.ValidateBlock(state, b))
	accepted, err := exec.ProcessProposal(b, state)
	check(t, err)
	if !accepted {
		t.Fatal("app rejected block 45")
	}
	parts, err := b.MakePartSet(types.BlockPartSizeBytes)
	check(t, err)
	r.blocks[6], r.hashes[6] = b, p.AppHash
	r.ids[6] = types.BlockID{Hash: b.Hash(), PartSetHeader: parts.Header()}
	r.seen = fixtureCommit(t, state.ChainID, 6, r.ids[6], b.Time, state.Validators.Validators[0])
}

func (r *stockReplay) loseParent(t *testing.T) {
	t.Helper()
	state := r.state(t)
	r.acceptDecision(t)
	saved := r.response(t)
	// Rust checks the exact ExecutionLost error. Here the ABCI client sees
	// the worker disconnect while Comet still has the response for 44.
	if err := r.apply(t, 6, r.Consensus()); err == nil || r.client.Error() == nil {
		t.Fatalf("expected a disconnect during FinalizeBlock at 45, got %v", err)
	}
	if r.store.Height() != 6 || state.LastBlockHeight != 5 || !state.Equals(r.state(t)) ||
		!bytes.Equal(r.response(t), saved) {
		t.Fatal("expected block 45 in the store with state and last response at 44")
	}
}

// Observe only calls to the real application. A replay using Comet's saved
// response still counts one block but never uses this consensus connection.
type resumeConns struct {
	proxy.AppConns
	cutCommit
	target, height     int64
	finalized, commits int
}

func (c *resumeConns) Consensus() proxy.AppConnConsensus { return c }

func (c *resumeConns) FinalizeBlock(ctx context.Context, req *abci.RequestFinalizeBlock) (*abci.ResponseFinalizeBlock, error) {
	c.height = req.Height
	c.finalized++
	return c.AppConnConsensus.FinalizeBlock(ctx, req)
}

func (c *resumeConns) Commit(ctx context.Context) (*abci.ResponseCommit, error) {
	c.commits++
	if c.target != 0 && c.height == c.target {
		return c.cutCommit.Commit(ctx)
	}
	return c.AppConnConsensus.Commit(ctx)
}

func (r *stockReplay) resumeResponse(t *testing.T) []byte {
	t.Helper()
	reply, err := r.states.LoadLastFinalizeBlockResponse(6)
	check(t, err)
	if !bytes.Equal(reply.AppHash, r.hashes[6]) || len(reply.TxResults) != 1 || reply.TxResults[0].Code != 0 {
		t.Fatal("unexpected persisted FinalizeBlock response at 45")
	}
	raw, err := reply.Marshal()
	check(t, err)
	return raw
}

func (r *stockReplay) resumeHandshake(t *testing.T, target int64, after bool) (int64, int, []byte) {
	t.Helper()
	state := r.state(t)
	var prefix []byte
	if target != 0 {
		prefix = r.response(t)
	}
	genesis := &types.GenesisDoc{ChainID: state.ChainID, InitialHeight: state.InitialHeight}
	hs := consensus.NewHandshaker(r.states, state, r.store, genesis)
	app := &resumeConns{AppConns: r, cutCommit: cutCommit{AppConnConsensus: r.Consensus(), after: after}, target: target}
	r.hello.initial = nil
	err := hs.HandshakeWithContext(t.Context(), app)
	if target != 0 {
		// Both handshaker and block executor format the error without wrapping it.
		if !app.reached || err == nil || !strings.Contains(err.Error(), interruptedCommit.Error()) {
			t.Fatalf("did not interrupt replay at %d: %v", target+39, err)
		}
		r.checkInfo(t, r.hello.initial, 3)
		if hs.NBlocks() != int(target-4) || r.store.Height() != 6 || state.LastBlockHeight != 5 || !state.Equals(r.state(t)) {
			t.Fatalf("unexpected stores or completed count %d at interruption", hs.NBlocks())
		}
		// ExecCommitBlock does not update the response store. The last
		// block goes through ApplyBlock, which saves its response first.
		var saved []byte
		if target == 6 {
			saved = r.resumeResponse(t)
		} else {
			saved = r.response(t)
			if !bytes.Equal(prefix, saved) {
				t.Fatal("prefix replay changed Comet's persisted response at 44")
			}
		}
		return r.hello.initial.LastBlockHeight, hs.NBlocks(), saved
	}
	check(t, err)
	if r.hello.initial == nil {
		t.Fatal("handshake skipped Info")
	}
	initial := r.hello.initial.LastBlockHeight
	r.checkInfo(t, r.hello.initial, initial)
	r.info(t, 6)
	if r.stateHead(t) != 45 || r.store.Height() != 6 {
		t.Fatal("handshake did not restore Comet state at 45")
	}
	if want := int(6 - initial); app.finalized != want || app.commits != want {
		t.Fatalf("real FinalizeBlock/Commit calls %d/%d from %d, want %d each", app.finalized, app.commits, initial, want)
	}
	return initial, hs.NBlocks(), r.resumeResponse(t)
}

func (r *stockReplay) reconnect(t *testing.T, socket string) {
	t.Helper()
	r.client = abcicli.NewSocketClient(socket, true)
	deadline := time.Now().Add(5 * time.Second)
	for {
		err := r.client.Start()
		if err == nil {
			break
		}
		if time.Now().After(deadline) || !errors.Is(err, syscall.ECONNREFUSED) {
			t.Fatalf("reconnecting to ABCI: %v", err)
		}
		time.Sleep(5 * time.Millisecond)
	}
	r.hello = handshakeQuery{AppConnQuery: proxy.NewAppConnQuery(r.client, proxy.NopMetrics())}
}

// Bootstrap the symbolic prefix once. Every handshaker must load its own
// state and blocks from the resulting Comet home.
func (r *stockReplay) seedResume(t *testing.T, config *cfg.Config) {
	t.Helper()
	check(t, os.MkdirAll(config.DBDir(), 0700))
	initial := r.state(t)
	r.withHome(t, config, func(disk *stockReplay) {
		check(t, disk.states.Bootstrap(initial))
		for h := int64(4); h <= 5; h++ {
			check(t, disk.apply(t, h, disk.Consensus()))
			disk.info(t, h)
		}
		disk.loseParent(t)
		r.seen = disk.seen
	})
}

// The maps are assertion inputs only. No state, block or ABCI response
// from an earlier process is passed to the new handshaker.
type resumeInput struct {
	Root, Socket string
	IDs          map[int64]types.BlockID
	Hashes       map[int64][]byte
	Target       int64
	After        bool
}

type resumeResult struct {
	Initial         int64
	Count           int
	State, Response []byte
	head            int
}

const replayCutExit = 73

func TestEtnaResumeChild(t *testing.T) {
	if args := flag.Args(); len(args) != 1 || args[0] != "resume-child" {
		t.Skip("subprocess only")
	}
	var input resumeInput
	check(t, json.NewDecoder(os.Stdin).Decode(&input))
	r := &stockReplay{ids: input.IDs, hashes: input.Hashes}
	r.reconnect(t, input.Socket)
	defer r.client.Stop()
	r.withHome(t, cfg.DefaultConfig().SetRoot(input.Root), func(disk *stockReplay) {
		initial, count, response := disk.resumeHandshake(t, input.Target, input.After)
		check(t, json.NewEncoder(os.Stdout).Encode(resumeResult{
			Initial: initial, Count: count, State: disk.state(t).Bytes(), Response: response,
		}))
		if input.Target != 0 {
			// Bypass the deferred DB closes after the controlled Commit error.
			os.Exit(replayCutExit)
		}
	})
}

func (r *stockReplay) checkDecision(t *testing.T) {
	t.Helper()
	block, seen := r.store.LoadBlock(6), r.store.LoadSeenCommit(6)
	if r.store.Height() != 6 || block == nil || !bytes.Equal(block.Hash(), r.ids[6].Hash) ||
		seen == nil || seen.Height != 6 || seen.Round != r.seen.Round ||
		!seen.BlockID.Equals(r.ids[6]) || !bytes.Equal(seen.Hash(), r.seen.Hash()) {
		t.Fatal("reopened home lost the original block or seen commit at 45")
	}
}

func (r *stockReplay) resumeProcess(t *testing.T, config *cfg.Config, socket string, target int64, after bool) resumeResult {
	t.Helper()
	binary, err := os.Executable()
	check(t, err)
	input, err := json.Marshal(resumeInput{
		Root: config.RootDir, Socket: socket, IDs: r.ids, Hashes: r.hashes, Target: target, After: after,
	})
	check(t, err)
	ctx, cancel := context.WithTimeout(t.Context(), 10*time.Second)
	defer cancel()
	cmd := exec.CommandContext(ctx, binary, "-test.run=^TestEtnaResumeChild$", "-test.timeout=9s", "--", "resume-child")
	cmd.Stdin = bytes.NewReader(input)
	out, err := cmd.CombinedOutput()
	var exit *exec.ExitError
	if target != 0 && errors.As(err, &exit) && exit.ExitCode() == replayCutExit {
		err = nil
	} else if target != 0 && err == nil {
		t.Fatal("interrupted child closed the databases normally")
	}
	if err != nil {
		t.Fatalf("handshaker subprocess: %v\n%s", err, out)
	}
	var result resumeResult
	check(t, json.NewDecoder(bytes.NewReader(out)).Decode(&result))
	// Wait for exit and reopen both databases independently of the child.
	r.withHome(t, config, func(disk *stockReplay) {
		disk.checkDecision(t)
		var saved []byte
		if target == 4 || target == 5 {
			saved = disk.response(t)
		} else {
			saved = disk.resumeResponse(t)
		}
		state := disk.state(t)
		if !bytes.Equal(state.Bytes(), result.State) || !bytes.Equal(saved, result.Response) {
			t.Fatal("reopened state or response differs from the child's observation")
		}
		result.head = int(state.LastBlockHeight) + 39
	})
	return result
}

func (r *stockReplay) interruptResume(t *testing.T, config *cfg.Config, c restartCase) []byte {
	t.Helper()
	steps := c.Steps
	if len(steps) != 2 || steps[0] < 43 || steps[0] > 45 || (steps[1] != 0 && steps[1] != 1) {
		t.Fatalf("invalid replay interruption: %v", steps)
	}
	socket := c.ReplaySockets[0]
	cut := r.resumeProcess(t, config, socket, int64(steps[0]-39), steps[1] == 1)
	row, err := json.Marshal([]int{int(cut.Initial) + 39, cut.head, cut.Count})
	check(t, err)
	fmt.Println("CUT " + string(row))
	r.reconnect(t, socket)
	defer r.client.Stop()
	reply, err := r.client.Echo(t.Context(), "restart")
	check(t, err)
	if reply.Message != "restart" {
		t.Fatal("missing restart acknowledgement")
	}
	if steps[0] == 45 {
		return cut.Response
	}
	return nil
}

func readResumeCase(t *testing.T) restartCase {
	t.Helper()
	path := os.Getenv("ETNA_RESTART_INPUT")
	if path == "" {
		t.Skip("no ABCI observations")
	}
	input, err := os.ReadFile(path)
	check(t, err)
	var cases []restartCase
	check(t, json.Unmarshal(input, &cases))
	if len(cases) != 1 {
		t.Fatalf("expected a single resume case, got %d", len(cases))
	}
	return cases[0]
}

func TestEtnaResume(t *testing.T) {
	c := readResumeCase(t)
	used := make(map[string]bool)
	for _, socket := range []string{c.Socket, c.ReplaySockets[0], c.ReplaySockets[1]} {
		addr := abciEndpoint(t, socket)
		if used[addr] {
			t.Fatalf("duplicate ABCI address %q", socket)
		}
		used[addr] = true
	}
	client := abcicli.NewSocketClient(c.Socket, true)
	check(t, client.Start())
	defer client.Stop()
	r := makeReplay(t, client, c.Chain, c.ParentHash, c.ParentID, c.PubKey, c.Power, c.Proposals, true)
	config := cfg.DefaultConfig().SetRoot(t.TempDir())
	r.seedResume(t, config)
	socket := c.ReplaySockets[0]
	var saved45 []byte
	if len(c.Steps) != 0 {
		saved45 = r.interruptResume(t, config, c)
		socket = c.ReplaySockets[1]
	}
	first := r.resumeProcess(t, config, socket, 0, false)
	if first.Initial < 3 || first.Initial > 6 || first.Count != max(1, int(6-first.Initial)) {
		t.Fatalf("replayed %d blocks from %d", first.Count, first.Initial)
	}
	if first.Initial == 6 && (saved45 == nil || c.Steps[1] != 1) {
		t.Fatal("Info reported 45 without an acknowledged Commit at 45")
	}
	if saved45 != nil && !bytes.Equal(first.Response, saved45) {
		t.Fatal("recovery changed the interrupted FinalizeBlock response at 45")
	}
	second := r.resumeProcess(t, config, socket, 0, false)
	if second.Initial != 6 || second.Count != 0 || !bytes.Equal(first.State, second.State) ||
		!bytes.Equal(first.Response, second.Response) {
		t.Fatal("second handshake changed replay result at 45")
	}
	row, err := json.Marshal([]int{int(first.Initial) + 39, first.Count, first.head, second.Count})
	check(t, err)
	fmt.Println("RESUME " + string(row))
}
