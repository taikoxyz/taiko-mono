package main

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"net/netip"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	abcicli "github.com/cometbft/cometbft/abci/client"
	abci "github.com/cometbft/cometbft/abci/types"
	"github.com/cometbft/cometbft/libs/log"
	"github.com/cometbft/cometbft/privval"
	proto "github.com/cometbft/cometbft/proto/tendermint/types"
	"github.com/cometbft/cometbft/types"
)

// Forward the Rust app's actual response to the launcher's /status query.
type restartApp struct {
	abcicli.Client
	status json.RawMessage
}

func (app restartApp) Query(_ context.Context, req *abci.RequestQuery) (*abci.ResponseQuery, error) {
	if req.Path != "/status" {
		panic("unexpected query: " + req.Path)
	}
	return &abci.ResponseQuery{Value: app.status}, nil
}

// The launcher added a logger when it gained KMS support. Keep both file-key
// replays on the selected revision's own loader, including its state checks.
func loadFixtureSigner(key, states, chain string) (*privval.FilePV, error) {
	switch load := any(loadSigner).(type) {
	case func(string, string, string) (*privval.FilePV, error):
		return load(key, states, chain)
	case func(string, string, string, log.Logger) (*privval.FilePV, error):
		return load(key, states, chain, log.NewNopLogger())
	default:
		return nil, fmt.Errorf("unsupported loadSigner signature %T", load)
	}
}

// A failed post-handshake read must stop startup without treating the
// zero value of head as evidence that the original home was restored.
func TestEtnaMalformedStatusPreservesOwner(t *testing.T) {
	signer := privval.NewFilePV(fixtureValidatorKey(), "", "")
	signer.LastSignState.Height = 5
	record := filepath.Join(t.TempDir(), "validator-key")
	address := []byte(signer.GetAddress().String())
	write(t, record, address)
	app := restartApp{status: json.RawMessage(`{"head":3,`)}
	refused(t, forgetOlderStores(app, signer, record), "the app's status after the handshake")
	owner, err := os.ReadFile(record)
	check(t, err)
	if !bytes.Equal(owner, address) {
		t.Fatal("changed the owner on a failed status read")
	}
}

// All addresses come from the local Rust fixture. Raw ABCI probes use
// the host and port directly while the stock client keeps the tcp:// prefix.
func abciEndpoint(t *testing.T, socket string) string {
	t.Helper()
	address, ok := strings.CutPrefix(socket, "tcp://")
	endpoint, err := netip.ParseAddrPort(address)
	if !ok || err != nil || endpoint.Addr() != netip.AddrFrom4([4]byte{127, 0, 0, 1}) || endpoint.Port() == 0 {
		t.Fatalf("invalid local ABCI address %q", socket)
	}
	return endpoint.String()
}

type restartCase struct {
	Mode     int
	Steps    []int
	Chain    string
	Height   int64
	Block    []byte
	Statuses []json.RawMessage

	// StoreRestore drives a live socket and supplies only block inputs.
	Socket                       string
	ReplaySockets                [2]string
	ParentHash, ParentID, PubKey []byte
	Power                        int64
	Proposals                    []replayBlock
}

// At H-1 and H the launcher uses the same guard at startup and on a poll.
func admission(t *testing.T, app restartApp, signer *privval.FilePV, record string) int {
	t.Helper()
	return gateCode(t, keyMustWait(app, signer, record), signer.LastSignState.Height)
}

func gateCode(t *testing.T, reason string, last int64) int {
	t.Helper()
	switch reason {
	case "the app does not trust the chain yet":
		return 0
	case "":
		return 1
	case fmt.Sprintf("the key signed height %d with other stores, and this node has not committed it", last):
		return 2
	default:
		t.Fatalf("unexpected launcher response %q", reason)
		return -1
	}
}

// Check the file on disk after each event, including waits. Polling can
// request a restart but no longer changes the owner record itself.
func restoreGate(t *testing.T, app abcicli.Client, signer *privval.FilePV, record string, initial, polling bool) (int, int) {
	t.Helper()
	gate := 4 // No launcher query while the app is catching up during handshake.
	if initial || polling {
		reason := keyMustWait(app, signer, record)
		gate = gateCode(t, reason, signer.LastSignState.Height)
		if polling && gate == 1 && keyMustWait(app, signer, record) != "" {
			t.Fatal("successful poll did not survive a fresh launcher check")
		}
	}
	owner, err := os.ReadFile(record)
	if os.IsNotExist(err) {
		return gate, 0
	}
	check(t, err)
	if string(owner) != signer.GetAddress().String() {
		t.Fatal("unexpected owner after launch check")
	}
	return gate, 1
}

func retry(t *testing.T, chain string, signer *privval.FilePV, saved proto.Vote, action int) int {
	vote := saved
	vote.Signature, vote.ExtensionSignature = nil, nil
	vote.Timestamp = saved.Timestamp.Add(time.Second)
	switch action {
	case 5:
		check(t, signer.SignVote(chain, &vote))
		if !vote.Timestamp.Equal(saved.Timestamp) || !bytes.Equal(vote.Signature, saved.Signature) {
			t.Fatal("the matching retry did not restore the saved vote")
		}
		return 1
	case 6:
		vote.BlockID = proto.BlockID{}
		refused(t, signer.SignVote(chain, &vote), "conflicting data")
	case 7:
		vote.Type = proto.PrevoteType
		refused(t, signer.SignVote(chain, &vote), "step regression")
	default:
		t.Fatalf("unknown retry %d", action)
	}
	if len(vote.Signature) != 0 {
		t.Fatal("refusal returned a vote signature")
	}
	return 2
}

// The original home reaches 43 during the handshake, before the first poll.
// A rebuilt home completes the handshake at 42 and follows peer decisions later.
func (r *stockReplay) observe(t *testing.T, mode, action int) []byte {
	t.Helper()
	switch action {
	case 1, 9:
	case 3:
		reply, err := r.client.Echo(t.Context(), "refresh")
		check(t, err)
		if reply.Message != "refresh" {
			t.Fatal("trust refresh did not complete")
		}
	case 8:
		if mode == 61 {
			r.handshake(t, true)
		} else {
			r.deliver(t, 4)
		}
	case 10:
		if mode == 71 || mode == 81 {
			r.handshake(t, false)
		}
	case 4:
		r.deliver(t, 5)
	case 11:
		r.recoverBlock(t, mode)
	default:
		t.Fatalf("unexpected restore action %d", action)
	}
	status, err := r.client.Query(t.Context(), &abci.RequestQuery{Path: "/status"})
	check(t, err)
	if status.Code != 0 {
		t.Fatalf("status query failed: %s", status.Log)
	}
	return status.Value
}

type observedStatus struct {
	head, phase, target int
	pin                 uint64
}

func decodeStatus(t *testing.T, raw []byte) observedStatus {
	t.Helper()
	var status struct {
		Head   int
		Phase  string `json:"trust_phase"`
		Target *struct {
			Height int
			Pin    uint64 `json:"l1_number"`
		} `json:"trust_target"`
	}
	check(t, json.Unmarshal(raw, &status))
	phase, ok := map[string]int{"acquiring": 0, "catching_up": 1, "ready": 2}[status.Phase]
	if !ok {
		t.Fatalf("unknown trust phase %q", status.Phase)
	}
	got := observedStatus{head: status.Head + 39, phase: phase}
	if status.Target != nil {
		got.target = status.Target.Height + 39
		got.pin = status.Target.Pin
	}
	return got
}

func (c restartCase) voting() bool {
	return c.Mode >= 262 && c.Mode <= 732 && c.Mode%10 == 2 || c.delayedDisconnect()
}

func (c restartCase) delayedDisconnect() bool {
	return c.Mode == 742 || c.Mode == 752 || c.Mode == 762
}

func (c restartCase) replay(t *testing.T) [][]int {
	family, step := c.Mode/10, c.Mode%10
	crash := c.Mode == 91 || c.Mode == 101 || c.Mode == 111
	owner := (family >= 12 && family <= 25 && step == 1) || c.voting()
	restore := c.Mode == 61 || c.Mode == 71 || c.Mode == 81 || crash || owner
	valid := restore || (family >= 1 && family <= 5 && step >= 1 && step <= 2)
	if !valid || restore != (c.Socket != "") || (!restore && len(c.Steps) != len(c.Statuses)) ||
		len(c.Steps) == 0 || c.Steps[0] != 1 {
		t.Fatalf("bad restart inputs %d %v", c.Mode, c.Steps)
	}
	var key string
	if c.voting() {
		key = filepath.Join(t.TempDir(), "key.json")
		privval.NewFilePV(fixtureValidatorKey(), key, "").Key.Save()
	} else {
		key = newKey(t)
	}
	states := t.TempDir()
	check(t, initState([]string{"--sign-state-dir", states, "--chain-id", c.Chain}))
	path := statePath(states, c.Chain)
	before := privval.LoadFilePV(key, path)
	var live *stockReplay
	var block proto.BlockID
	if restore {
		abciEndpoint(t, c.Socket)
		client := abcicli.NewSocketClient(c.Socket, true)
		check(t, client.Start())
		defer client.Stop()
		live = makeReplay(t, client, c.Chain, c.ParentHash, c.ParentID, c.PubKey, c.Power, c.Proposals, c.voting())
		id := live.ids[c.Height]
		block = id.ToProto()
	} else {
		// The signer-only scenarios use the Rust candidate and a symbolic part set.
		block = proto.BlockID{Hash: c.Block, PartSetHeader: proto.PartSetHeader{
			Total: 1, Hash: bytes.Repeat([]byte{2}, 32),
		}}
	}
	if c.Height+39 != 44 || len(block.Hash) != 32 {
		t.Fatal("invalid application candidate")
	}
	saved := proto.Vote{Type: proto.PrevoteType, Height: c.Height, BlockID: block, Timestamp: time.Unix(1, 0).UTC()}
	if c.voting() {
		saved.Timestamp = live.seen.Signatures[0].Timestamp
	}
	check(t, before.SignVote(c.Chain, &saved))
	if step == 2 {
		saved.Type, saved.Signature = proto.PrecommitType, nil
		check(t, before.SignVote(c.Chain, &saved))
	}
	if c.voting() {
		// Resume the actual fixture validator with the very commit on disk.
		state := privval.LoadFilePV(key, path).LastSignState
		if state.Height != c.Height || state.Round != 0 || state.Step != 3 ||
			!bytes.Equal(state.Signature, live.seen.Signatures[0].Signature) ||
			!bytes.Equal(state.SignBytes, live.seen.VoteSignBytes(c.Chain, 0)) {
			t.Fatal("saved precommit disagrees with the fixture commit")
		}
	}
	original, err := os.ReadFile(path)
	check(t, err)
	if owner {
		return c.ownerTrace(t, live, options{key: key, states: states, store: t.TempDir()}, before, original)
	}
	if c.Mode == 81 {
		// Run the isolated observer control before loadSigner locks the state
		// directory for the remainder of this process.
		c.checkStaleOwner(t, live, options{key: key, states: states, store: t.TempDir()}, before)
	}

	record := filepath.Join(t.TempDir(), "validator-key")
	other := filepath.Join(t.TempDir(), "validator-key")
	if family <= 2 || family == 6 || family == 8 {
		write(t, record, []byte(before.GetAddress().String()))
	} else if family <= 4 {
		write(t, other, []byte("different owner"))
	} else if family == 5 {
		// Model a missing file without deleting or resetting the saved state.
		states = t.TempDir()
	}
	if crash {
		// The recovered observer has no owner marker. Preserve the independently
		// saved prevote across the interruption and every subsequent ABCI call.
		live.interrupt(t, c.Mode)
		reply, err := live.client.Echo(t.Context(), "restart")
		check(t, err)
		if reply.Message != "restart" {
			t.Fatal("application did not restart")
		}
	}
	signer, err := loadFixtureSigner(key, states, c.Chain)
	gate, diskStep := 0, 0
	if family == 5 {
		refused(t, err, "is missing")
		if _, err := os.Stat(statePath(states, c.Chain)); !os.IsNotExist(err) {
			t.Fatal("missing signing state must remain absent")
		}
		gate = 3
	} else {
		check(t, err)
		state := signer.LastSignState
		// Stock FilePV uses 2 for prevote and 3 for precommit.
		diskStep = int(state.Step) - 1
		if state.Height != saved.Height || state.Round != 0 || diskStep != step ||
			len(saved.Signature) == 0 || !bytes.Equal(state.Signature, saved.Signature) ||
			!bytes.Equal(state.SignBytes, types.VoteSignBytes(c.Chain, &saved)) {
			t.Fatal("reopened signer disagrees with the saved vote")
		}
	}
	var polling, waiting bool
	var rows [][]int
	for i, action := range c.Steps {
		var raw []byte
		if restore {
			beforeHandshake := live.handshakeHead == 0
			raw = live.observe(t, c.Mode, action)
			// newNode runs this once when the waiting observer's handshake
			// returns, even if trust is still pending. No block sync yet.
			if beforeHandshake && live.handshakeHead != 0 && waiting {
				check(t, forgetOlderStores(live.client, signer, record))
			}
		} else {
			raw = c.Statuses[i]
		}
		status := decodeStatus(t, raw)
		reply := 0
		if restore {
			polling = polling || action == 10
			// StoreRestore reports the owner marker in place of a vote reply.
			gate, reply = restoreGate(t, live.client, signer, record, action == 9, polling)
			if action == 9 {
				waiting = gate != 1
			}
		} else {
			app := restartApp{status: raw}
			if gate != 1 && gate != 3 {
				gate = admission(t, app, signer, record)
				if family >= 3 && gate != admission(t, app, signer, other) {
					t.Fatal("different and absent owner records must agree")
				}
			}
			if action >= 5 {
				if gate != 1 {
					t.Fatal("retry before signer admission")
				}
				reply = retry(t, c.Chain, signer, saved, action)
			}
		}
		current, err := os.ReadFile(path)
		check(t, err)
		if !bytes.Equal(current, original) {
			t.Fatal("restart or retry changed the signing file")
		}
		row := []int{c.Mode, action, status.head, status.phase, status.target, gate, diskStep, reply}
		if restore {
			row = append(row, live.handshakeHead)
		}
		if crash {
			// NBlocks also counts Comet's local replay of stored responses.
			// Read the actual post-restart call counts from the Rust handler.
			reply, err := live.client.Echo(t.Context(), "calls")
			check(t, err)
			var calls []int
			check(t, json.Unmarshal([]byte(reply.Message), &calls))
			if len(calls) != 2 {
				t.Fatalf("invalid ABCI call counts %v", calls)
			}
			row = append(row, live.stateHead(t), calls[0], calls[1])
		}
		rows = append(rows, row)
	}
	return rows
}

func TestEtnaRestart(t *testing.T) {
	path := os.Getenv("ETNA_RESTART_INPUT")
	if path == "" {
		t.Skip("no ABCI observations")
	}
	input, err := os.ReadFile(path)
	check(t, err)
	var cases []restartCase
	check(t, json.Unmarshal(input, &cases))
	for _, c := range cases {
		rows, err := json.Marshal(c.replay(t))
		check(t, err)
		fmt.Println("ETNA " + string(rows))
	}
}
