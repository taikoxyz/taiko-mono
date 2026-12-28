package main

import (
	"bufio"
	"bytes"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"reflect"
	"slices"
	"strings"
	"syscall"
	"testing"
	"time"

	cfg "github.com/cometbft/cometbft/config"
	"github.com/cometbft/cometbft/libs/log"
	"github.com/cometbft/cometbft/privval"
	proto "github.com/cometbft/cometbft/proto/tendermint/types"
	"github.com/cometbft/cometbft/store"
	"github.com/cometbft/cometbft/types"
)

// stdin and stdout survive the launcher's unix.Exec. Each event holds the
// emitting goroutine at that point until the parent replies or kills it.
func ownerPause(event string) {
	fmt.Println(event)
	var ack [1]byte
	if _, err := io.ReadFull(os.Stdin, ack[:]); err != nil || ack[0] != '+' {
		os.Exit(1)
	}
}

type ownerLog struct {
	log.Logger
	firstWait  chan string
	resumePoll chan struct{}
	ballot     *firstBallot
	replay     bool
}

func (l ownerLog) With(...any) log.Logger { return l }

// The stock consensus loop emits these messages synchronously. Hold it
// before construction and while checking signed messages on disk. The
// split schedules also stop on either verdict just before signAddVote.
type firstBallot struct {
	split         bool
	start         chan struct{}
	proposal      chan *types.Proposal
	vote          chan *types.Vote
	resume        chan struct{}
	precommitWait chan struct{}
	commit        chan string
	disconnect    *disconnectGate
}

// Only the post-EOF schedules pause both exit paths. The vote observer
// remains the sole reader of stdin and keeps consensus inside signAddVote
// while the launcher and proxy resume their normal termination paths.
type disconnectGate struct {
	proxy, release chan struct{}
	afterPrevote   bool
}

func (g *disconnectGate) finish() {
	close(g.release)
	select {}
}

func (l ownerLog) Debug(msg string, fields ...any) {
	if l.ballot == nil {
		return
	}
	switch msg {
	case "entering propose step":
		<-l.ballot.start
	case "signed proposal":
		l.ballot.proposal <- fields[len(fields)-1].(*types.Proposal)
		<-l.ballot.resume
	case "prevote step: ProposalBlock is valid":
		if l.ballot.split {
			ownerPause("accept")
		}
	case "signed and pushed vote":
		l.ballot.vote <- fields[len(fields)-1].(*types.Vote)
		<-l.ballot.resume
	case "entering precommit wait step":
		close(l.ballot.precommitWait)
	}
}

func (b *firstBallot) capture(t *testing.T, opts options, chain string, saved *privval.FilePV, blocks *store.BlockStore) {
	t.Helper()
	close(b.start)
	proposal := <-b.proposal
	pub := saved.Key.PubKey
	check(t, proposal.ValidateBasic())
	signBytes := types.ProposalSignBytes(chain, proposal.ToProto())
	if proposal.Height != saved.LastSignState.Height+1 || proposal.Round != 0 || proposal.POLRound != -1 ||
		!proposal.BlockID.IsComplete() || !pub.VerifySignature(signBytes, proposal.Signature) {
		t.Fatal("unexpected first signed proposal")
	}
	state := privval.LoadFilePV(opts.key, statePath(opts.states, chain)).LastSignState
	if state.Height != proposal.Height || state.Round != proposal.Round || state.Step != 1 ||
		!bytes.Equal(state.Signature, proposal.Signature) || !bytes.Equal(state.SignBytes, signBytes) {
		t.Fatal("persisted FilePV state differs from the signed proposal")
	}
	if b.split {
		ownerPause(fmt.Sprintf("proposal %x", []byte(proposal.BlockID.Hash)))
	}
	b.resume <- struct{}{}
	vote := <-b.vote
	verifyVote := func(v *types.Vote, want proto.SignedMsgType, step int8) {
		t.Helper()
		check(t, v.ValidateBasic())
		check(t, v.Verify(chain, pub))
		if v.Type != want || v.Height != proposal.Height || v.Round != 0 || v.ValidatorIndex != 0 {
			t.Fatalf("expected a round-zero %v for the next height, got %v", want, v)
		}
		state := privval.LoadFilePV(opts.key, statePath(opts.states, chain)).LastSignState
		if state.Height != v.Height || state.Round != v.Round || state.Step != step ||
			!bytes.Equal(state.Signature, v.Signature) ||
			!bytes.Equal(state.SignBytes, types.VoteSignBytes(chain, v.ToProto())) {
			t.Fatalf("persisted FilePV state differs from the signed %v", want)
		}
	}
	verifyVote(vote, proto.PrevoteType, 2)
	kind := "block"
	if vote.BlockID.IsZero() {
		kind = "nil"
	} else if !vote.BlockID.Equals(proposal.BlockID) {
		t.Fatal("prevote differs from the signed proposal")
	}
	ownerPause(fmt.Sprintf("%s %x", kind, []byte(proposal.BlockID.Hash)))
	if b.disconnect != nil && b.disconnect.afterPrevote {
		b.disconnect.finish()
	}

	b.resume <- struct{}{}
	precommit := <-b.vote
	verifyVote(precommit, proto.PrecommitType, 3)
	if kind == "block" {
		if !b.split || !precommit.BlockID.Equals(proposal.BlockID) {
			t.Fatal("precommit differs from the signed proposal")
		}
		// The consensus loop is still inside signAddVote. Release it to
		// consume the precommit, then stop again before SaveBlock.
		ownerPause("block-precommit")
		if b.disconnect != nil {
			b.disconnect.finish()
		}
		b.resume <- struct{}{}
		if got := <-b.commit; got != "finalizing commit of block "+proposal.BlockID.Hash.String() ||
			blocks.Height() != proposal.Height-1 {
			t.Fatalf("unexpected decision %q at store height %d", got, blocks.Height())
		}
		ownerPause("decided")
		b.resume <- struct{}{}
		if got := <-b.commit; got != fmt.Sprintf("finalized block %d", proposal.Height) {
			t.Fatalf("unexpected FinalizeBlock event %q", got)
		}
		meta, seen := blocks.LoadBlockMeta(proposal.Height), blocks.LoadSeenCommit(proposal.Height)
		if blocks.Height() != proposal.Height || meta == nil || !meta.BlockID.Equals(proposal.BlockID) ||
			seen == nil || !seen.BlockID.Equals(proposal.BlockID) || len(seen.Signatures) != 1 ||
			!bytes.Equal(seen.Signatures[0].Signature, precommit.Signature) ||
			!bytes.Equal(seen.VoteSignBytes(chain, 0), types.VoteSignBytes(chain, precommit.ToProto())) {
			t.Fatal("stored block or seen commit differs from the signed precommit")
		}
		ownerPause("finalized")
		b.resume <- struct{}{}
		if got := <-b.commit; got != fmt.Sprintf("committed state %d", proposal.Height) {
			t.Fatalf("unexpected Commit event %q", got)
		}
		ownerPause("committed")
		t.Fatal("unexpected resume after Commit")
	}
	if !precommit.BlockID.IsZero() {
		t.Fatal("expected a nil precommit")
	}
	b.resume <- struct{}{}
	<-b.precommitWait
	ownerPause("nil-precommit")
}

// At the pre-exec barrier the launcher's socket watcher and the stock
// CometBFT proxy can both notice a dropped application. Either may exit first.
func (l ownerLog) Error(msg string, fields ...any) {
	if l.ballot != nil && l.ballot.split &&
		strings.HasPrefix(msg, "prevote step: state machine rejected a proposed block;") {
		ownerPause("reject")
	}
	launcher := msg == "the app closed its connection"
	if launcher || strings.HasSuffix(msg, " connection terminated. Did the application crash? Please restart CometBFT") {
		if l.ballot != nil && l.ballot.disconnect != nil {
			g := l.ballot.disconnect
			if launcher {
				<-g.proxy
				fmt.Println("disconnect-held")
			} else {
				close(g.proxy)
			}
			// Either path can terminate first after release. Both must
			// notify the parent before returning to Kill or os.Exit.
			<-g.release
		}
		fmt.Println("disconnected")
	}
}

func (l ownerLog) Info(msg string, fields ...any) {
	if l.replay {
		// Both branches replay the retained block through BlockExecutor.
		// A saved response can stand in for the live app after Commit.
		switch msg {
		case "Replay last block using real app":
			ownerPause("real")
		case "Replay last block using mock app":
			ownerPause("mock")
		case "finalized block":
			if len(fields) != 8 || fields[0] != "height" || fields[6] != "block_app_hash" {
				panic("missing replay observation")
			}
			ownerPause(fmt.Sprintf("replayed %v %v", fields[1], fields[7]))
		}
	}
	switch msg {
	case "finalizing commit of block", "finalized block", "committed state":
		if l.ballot != nil && l.ballot.split {
			key := "height"
			if msg == "finalizing commit of block" {
				key = "hash"
			}
			if len(fields) < 2 || fields[0] != key {
				panic("missing commit observation")
			}
			l.ballot.commit <- fmt.Sprintf("%s %v", msg, fields[1])
			<-l.ballot.resume
		}
	case "the node runs without the validator key":
		// Hold the first negative poll until the driver observes the
		// reason and refreshes trust. Nothing can promote the key yet.
		if len(fields) != 2 || fields[0] != "reason" {
			panic("missing wait reason")
		}
		l.firstWait <- fields[1].(string)
		<-l.resumePoll
	case "restarting with the validator key":
		select {
		case <-l.resumePoll:
			ownerPause("ready")
		default:
			panic("launcher requested exec before the first negative poll")
		}
	case "the node starts with the validator key":
		ownerPause("written")
	}
}

func TestEtnaOwnerChild(t *testing.T) {
	args := flag.Args()
	if len(args) != 7 || !slices.Contains([]string{"owner-child", "prevote-child", "proposal-child",
		"replay-child", "exit-prevote-child", "exit-precommit-child"}, args[0]) {
		t.Skip("subprocess only")
	}
	config := cfg.DefaultConfig().SetRoot(args[1])
	config.ProxyApp = args[2]
	config.RPC.ListenAddress = ""
	config.P2P.ListenAddress = "tcp://127.0.0.1:0"
	timeout, err := time.ParseDuration(args[6])
	check(t, err)
	opts := options{store: args[3], key: args[4], states: args[5], timeoutCommit: timeout}
	logger := ownerLog{Logger: log.NewNopLogger(), firstWait: make(chan string), resumePoll: make(chan struct{})}
	logger.replay = args[0] == "replay-child"
	if !logger.replay && args[0] != "owner-child" {
		// Give the worker time to halt before round one, with consensus running.
		config.Consensus.TimeoutPrecommit = 15 * time.Second
		logger.ballot = &firstBallot{
			split: args[0] != "prevote-child",
			start: make(chan struct{}), proposal: make(chan *types.Proposal), vote: make(chan *types.Vote),
			resume: make(chan struct{}), precommitWait: make(chan struct{}), commit: make(chan string),
		}
		if args[0] == "exit-prevote-child" || args[0] == "exit-precommit-child" {
			logger.ballot.disconnect = &disconnectGate{
				proxy: make(chan struct{}), release: make(chan struct{}), afterPrevote: args[0] == "exit-prevote-child",
			}
		}
	}
	ownerPause("boot")
	n, err := newNode(config, logger, opts)
	if err != nil {
		record := filepath.Join(filepath.Dir(config.Consensus.WalFile()), "validator-key")
		var rename *os.LinkError
		info, statErr := os.Stat(record)
		if n != nil || !errors.As(err, &rename) || rename.Op != "rename" || rename.New != record ||
			!errors.Is(err, os.ErrExist) || statErr != nil || !info.IsDir() {
			t.Fatalf("unexpected newNode error: %v", err)
		}
		ownerPause("write-error")
		return
	}
	// newNode runs the handshaker. The replay fixture stops before the
	// next round can begin, even if admission already permitted FilePV.
	if !logger.replay {
		check(t, n.Start())
	}
	saved := privval.LoadFilePV(opts.key, statePath(opts.states, n.GenesisDoc().ChainID))
	pv := n.PrivValidator()
	pub, err := pv.GetPubKey()
	check(t, err)
	switch signer := pv.(type) {
	case types.MockPV:
		if saved.Key.PubKey.Equals(pub) {
			t.Fatal("observer holds the configured key")
		}
		switch gateCode(t, <-logger.firstWait, saved.LastSignState.Height) {
		case 0:
			ownerPause("untrusted")
		case 2:
			ownerPause("fenced")
		default:
			t.Fatal("expected a negative first poll")
		}
		if logger.replay {
			t.Fatal("unexpected resume after replay")
		}
		close(logger.resumePoll)
		select {} // Wait for the launcher to exec, or for the parent to kill us.
	case *privval.FilePV:
		if !saved.Key.PubKey.Equals(pub) || !reflect.DeepEqual(saved.LastSignState, signer.LastSignState) {
			t.Fatal("installed FilePV differs from the saved key or vote")
		}
		ownerPause("validator")
		if logger.ballot != nil {
			logger.ballot.capture(t, opts, n.GenesisDoc().ChainID, saved, n.BlockStore())
		}
	default:
		t.Fatalf("unexpected node identity %T", pv)
	}
}

type ownerChild struct {
	cmd    *exec.Cmd
	in     io.WriteCloser
	out    *os.File
	events *bufio.Scanner
}

func (c restartCase) ownerProcess(t *testing.T, config *cfg.Config, opts options, replay bool) *ownerChild {
	t.Helper()
	binary, err := os.Executable()
	check(t, err)
	role := "owner-child"
	if replay {
		role = "replay-child"
	} else if c.delayedDisconnect() {
		role = "exit-precommit-child"
		if c.Mode == 742 {
			role = "exit-prevote-child"
		}
	} else if slices.Contains(c.Steps, 31) {
		role = "proposal-child"
	} else if c.voting() {
		role = "prevote-child"
	}
	cmd := exec.Command(binary, "-test.run=^TestEtnaOwnerChild$", "-test.timeout=45s", "--",
		role, config.RootDir, c.Socket, opts.store, opts.key, opts.states, opts.timeoutCommit.String())
	out, writer, err := os.Pipe()
	check(t, err)
	defer writer.Close()
	child := &ownerChild{cmd: cmd, out: out, events: bufio.NewScanner(out)}
	t.Cleanup(func() { child.kill(t) })
	cmd.Stdout, cmd.Stderr = writer, os.Stderr
	child.in, err = cmd.StdinPipe()
	check(t, err)
	check(t, cmd.Start())
	return child
}

func (c *ownerChild) event(t *testing.T) string {
	t.Helper()
	check(t, c.out.SetReadDeadline(time.Now().Add(7*time.Second)))
	if !c.events.Scan() {
		t.Fatalf("no launcher event: %v", c.events.Err())
	}
	if strings.HasPrefix(c.events.Text(), "--- FAIL:") {
		// Go prints the failed assertion on the following lines.
		var details []string
		for c.events.Scan() {
			details = append(details, c.events.Text())
		}
		t.Fatalf("launcher assertion failed:\n%s", strings.Join(details, "\n"))
	}
	return c.events.Text()
}

func (c *ownerChild) expect(t *testing.T, want string) {
	t.Helper()
	if got := c.event(t); got != want {
		t.Fatalf("launcher reported %q, want %q", got, want)
	}
}

func (c *ownerChild) resume(t *testing.T) {
	t.Helper()
	_, err := c.in.Write([]byte{'+'})
	check(t, err)
}

func (c *ownerChild) expectDisconnect(t *testing.T) {
	t.Helper()
	c.expect(t, "disconnected")
	cmd := c.cmd
	c.cmd = nil
	defer c.out.Close()
	done := make(chan error, 1)
	go func() { done <- cmd.Wait() }()
	select {
	case err := <-done:
		if err == nil || cmd.ProcessState == nil || (cmd.ProcessState.ExitCode() != 1 &&
			cmd.ProcessState.Sys().(syscall.WaitStatus).Signal() != syscall.SIGTERM) {
			t.Fatalf("unexpected exit after ABCI disconnect: %v", err)
		}
	case <-time.After(5 * time.Second):
		_ = cmd.Process.Kill()
		<-done
		t.Fatal("launcher survived ABCI disconnect")
	}
}

func (c *ownerChild) kill(t *testing.T) {
	t.Helper()
	if c.cmd == nil {
		return
	}
	cmd := c.cmd
	c.cmd = nil
	defer c.out.Close()
	if cmd.Process == nil {
		return
	}
	err := cmd.Process.Kill()
	done := make(chan error, 1)
	go func() { done <- cmd.Wait() }()
	select {
	case waitErr := <-done:
		if err != nil || cmd.ProcessState == nil || cmd.ProcessState.Sys().(syscall.WaitStatus).Signal() != syscall.SIGKILL {
			t.Fatalf("expected SIGKILL, got kill=%v wait=%v", err, waitErr)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("launcher did not exit after SIGKILL")
	}
}
