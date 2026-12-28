package main

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"math"
	"slices"
	"strconv"
	"strings"
	"testing"

	abcicli "github.com/cometbft/cometbft/abci/client"
	abci "github.com/cometbft/cometbft/abci/types"
	cfg "github.com/cometbft/cometbft/config"
	"github.com/cometbft/cometbft/proxy"
	sm "github.com/cometbft/cometbft/state"

	"github.com/taikoxyz/taiko-mono/packages/taiko-client-rs/tools/etna-comet/internal/checkpoint"
)

const ancestorFloor = baseHeight - 2

// The launcher keeps its start until the app reopens, even as commits advance.
func (c syncCase) publication(t *testing.T, p stoppedPeer, opened int64) ([]byte, []byte, checkpoint.Start) {
	t.Helper()
	genesis, raw, err := publishedStart(c.Store)
	check(t, err)
	if !bytes.Equal(bytes.TrimSpace(genesis), bytes.TrimSpace([]byte(c.Genesis))) {
		t.Fatal("published genesis differs from the peer's")
	}
	var root checkpoint.Start
	if (raw != nil) != (opened == ancestorFloor) {
		t.Fatalf("wrong publication for a launch at %d", opened)
	}
	if raw != nil {
		check(t, json.Unmarshal(raw, &root))
		if root.Height != ancestorFloor || root.TrustHeight != baseHeight ||
			root.AppHash != fmt.Sprintf("%X", p.hashes[ancestorFloor]) ||
			root.TrustHash != p.blocks.LoadSeenCommit(baseHeight).BlockID.Hash.String() {
			t.Fatal("published root disagrees with the signed prefix")
		}
	}
	return genesis, raw, root
}

func (c syncCase) launchAncestor(t *testing.T, p stoppedPeer, config *cfg.Config, head int64, fresh bool) {
	t.Helper()
	genesis, raw, root := c.publication(t, p, head)
	_, err := installGenesis(config, genesis)
	check(t, err)
	if raw == nil {
		return
	}
	done, err := checkpoint.Bootstrap(t.Context(), config, raw)
	check(t, err)
	if done != fresh {
		t.Fatalf("bootstrap installed=%t, fresh home=%t", done, fresh)
	}
	if fresh {
		offline, installed := p.readBack(t, config, head, false)
		if installed != 2 || offline != head || config.StateSync.TrustPeriod != math.MaxInt64 ||
			config.StateSync.TrustHeight != root.TrustHeight || config.StateSync.TrustHash != root.TrustHash {
			t.Fatal("missing offline bootstrap or incorrect trust settings")
		}
		syncStartup(t, config)
		// The first saved decision can be applied by the handshaker or interrupted at Commit.
		p.deliver(t, config, nil, head+1)
	}
	if offline, installed := p.readBack(t, config, head, true); offline != 0 || installed != 2 {
		t.Fatal("expected a consumed offline marker and a pending first block")
	}
}

func (c syncCase) ancestorTarget(t *testing.T, p stoppedPeer, got observedStatus, raw []byte) (target, record, pin int64) {
	t.Helper()
	if got.target == 0 {
		return 0, 0, 0
	}
	target = int64(got.target - 39)
	if (target != baseHeight && target != tipHeight) || got.pin < c.BasePin || got.pin-c.BasePin > 1 {
		t.Fatalf("unexpected target %d at L1 %d", target, got.pin)
	}
	var status struct {
		Target struct {
			Hash  string
			Comet *string `json:"comet_hash"`
		} `json:"trust_target"`
	}
	check(t, json.Unmarshal(raw, &status))
	if !strings.EqualFold(status.Target.Hash, fmt.Sprintf("0x%x", p.hashes[target])) {
		t.Fatalf("unexpected EL target hash at %d", target)
	}
	if id := status.Target.Comet; id != nil {
		if !strings.EqualFold(*id, "0x"+p.blocks.LoadSeenCommit(target).BlockID.Hash.String()) {
			t.Fatalf("unexpected Comet target hash at %d", target)
		}
		record = 1
	}
	return target, record, 100 + int64(got.pin-c.BasePin)
}

// In either interruption the block and its FinalizeBlock response are
// durable, while Comet state still describes the parent. Only Info can
// distinguish which side of the app's Commit the interruption reached.
func (p stoppedPeer) savedResponse(t *testing.T, config *cfg.Config, h int64) []byte {
	t.Helper()
	st, _, closeStores := syncStores(t, config, config)
	defer closeStores()
	return p.checkResponse(t, st, h)
}

func (p stoppedPeer) checkResponse(t *testing.T, st sm.Store, h int64) []byte {
	t.Helper()
	reply, err := st.LoadLastFinalizeBlockResponse(h)
	check(t, err)
	if !bytes.Equal(reply.AppHash, p.hashes[h]) || len(reply.TxResults) != 1 || reply.TxResults[0].Code != 0 {
		t.Fatalf("wrong saved result for %d", h)
	}
	raw, err := reply.Marshal()
	check(t, err)
	return raw
}

func (p stoppedPeer) interruptApply(t *testing.T, config *cfg.Config, app abcicli.Client, h int64, after bool) {
	t.Helper()
	if h > ancestorFloor+1 {
		p.deliver(t, config, nil, h)
	}
	st, blocks, closeStores := syncStores(t, config, config)
	defer closeStores()
	previous, err := st.Load()
	check(t, err)
	cut := &cutCommit{AppConnConsensus: proxy.NewAppConnConsensus(app, proxy.NopMetrics()), after: after}
	err = applyStored(t, st, blocks, cut, h)
	if !cut.reached || err == nil || !strings.Contains(err.Error(), interruptedCommit.Error()) {
		t.Fatalf("did not interrupt Commit at %d: %v", h, err)
	}
	current, err := st.Load()
	check(t, err)
	if previous.LastBlockHeight != h-1 || !previous.Equals(current) || blocks.Height() != h {
		t.Fatal("interruption changed the Comet prefix")
	}
}

// Observe ApplyBlock after Comet has saved the response, before the app commits.
type observeCommit struct {
	proxy.AppConnConsensus
	before func()
}

func (c observeCommit) Commit(ctx context.Context) (*abci.ResponseCommit, error) {
	c.before()
	return c.AppConnConsensus.Commit(ctx)
}

func (p stoppedPeer) splitApply(t *testing.T, config *cfg.Config, app abcicli.Client, h int64, steps []int, sample func(int)) {
	t.Helper()
	if h > ancestorFloor+1 {
		p.deliver(t, config, nil, h)
	}
	st, blocks, closeStores := syncStores(t, config, config)
	defer closeStores()
	parent, err := st.Load()
	check(t, err)
	var saved []byte
	before := func() {
		if saved != nil {
			t.Fatal("duplicate Commit")
		}
		saved = p.checkResponse(t, st, h)
		for _, step := range steps {
			sample(step)
			state, offline := p.checkStores(t, st, blocks, h-1, true)
			if !parent.Equals(state) || offline != 0 || !bytes.Equal(saved, p.checkResponse(t, st, h)) {
				t.Fatalf("Comet state or saved result changed before Commit at %d during step %d", h, step)
			}
		}
	}
	conn := observeCommit{proxy.NewAppConnConsensus(app, proxy.NopMetrics()), before}
	check(t, applyStored(t, st, blocks, conn, h))
	if saved == nil || !bytes.Equal(saved, p.checkResponse(t, st, h)) {
		t.Fatalf("missing Commit or changed response at %d", h)
	}
}

func TestEtnaAncestor(t *testing.T) {
	c := readSyncCase(t)
	if c.BasePin == 0 || len(c.Steps) == 0 || c.Steps[0] != 1 {
		t.Fatal("missing initial pin or start")
	}
	peer := c.peer(t, ancestorFloor)
	config, app, echo := c.connect(t, peer)
	var ids []string
	for h := ancestorFloor; h <= tipHeight; h++ {
		ids = append(ids, peer.blocks.LoadSeenCommit(h).BlockID.Hash.String())
	}
	start, err := json.Marshal(ids)
	check(t, err)
	head, opened := ancestorFloor, ancestorFloor
	installed := false
	// Paired schedules cover each height from 7 through 10, first
	// before app Commit and then after it but before Comet saves state.
	var at int64
	if c.Mode >= 77 && c.Mode <= 84 {
		at = ancestorFloor + 1 + int64((c.Mode-77)%4)
	}
	after := c.Mode >= 81 && c.Mode <= 84
	var saved []byte
	recovered := false
	recoverBlock := func() {
		syncStartup(t, config)
		if !bytes.Equal(saved, peer.savedResponse(t, config, at)) {
			t.Fatalf("recovery changed the saved response at %d", at)
		}
		saved = nil
		recovered = true
	}
	var original checkpoint.Start
	var rows [][]int64
	sample := func(step int) {
		actual, got, raw := peer.observe(t, app)
		if actual != head {
			t.Fatalf("app head %d, want %d at step %d", actual, head, step)
		}
		_, _, root := c.publication(t, peer, opened)
		if step == 1 {
			original = root
		}
		target, record, pin := c.ancestorTarget(t, peer, got, raw)
		rows = append(rows, []int64{int64(c.Mode), int64(step), actual, original.Height, original.TrustHeight, int64(got.phase), target, record, pin, root.TrustHeight})
	}
	for i := 0; i < len(c.Steps); i++ {
		step := c.Steps[i]
		if !installed && (step == 2 || step == 11 || step == 14) {
			c.launchAncestor(t, peer, config, head, true)
			installed = true
		}
		switch step {
		case 1:
			if i != 0 {
				t.Fatal("duplicate start")
			}
			echo(string(start))
		case 2, 14:
			switch {
			case saved != nil:
				if after || step != 2 || head+1 != at {
					t.Fatal("expected the pending decision at the reopened head")
				}
				recoverBlock()
			case head+1 == at:
				if (step == 2) != after {
					t.Fatal("unexpected app commit boundary")
				}
				peer.interruptApply(t, config, app, at, after)
				saved = peer.savedResponse(t, config, at)
			case step == 14:
				n := slices.Index(c.Steps[i:], 15)
				if c.Mode < 67 || c.Mode > 76 || n < 1 || slices.Contains(c.Steps[i+1:i+n], 14) {
					t.Fatal("unexpected split request")
				}
				peer.splitApply(t, config, app, head+1, c.Steps[i:i+n], func(pending int) {
					switch pending {
					case 14:
					case 3, 4, 5, 6, 12:
						echo(strconv.Itoa(pending))
					default:
						t.Fatalf("bad pending step %d", pending)
					}
					sample(pending)
				})
				i += n
				step = c.Steps[i]
			case head == ancestorFloor:
				syncStartup(t, config)
			default:
				peer.deliver(t, config, app, head+1)
			}
			if step == 2 || step == 15 {
				head++
			}
		case 3, 4, 5, 6, 7, 8, 9, 10, 12, 13:
			echo(strconv.Itoa(step))
		case 11:
			echo("11")
			opened = head
			servers := config.StateSync.RPCServers
			config = cfg.DefaultConfig().SetRoot(config.RootDir)
			config.ProxyApp = c.Socket
			config.StateSync.RPCServers = servers
			c.launchAncestor(t, peer, config, head, false)
			if saved != nil && after {
				// Comet uses its saved response without invoking the app again.
				recoverBlock()
			} else if saved == nil && head > ancestorFloor {
				syncStartup(t, config)
			}
		default:
			t.Fatalf("bad ancestor step %d", step)
		}
		sample(step)
		if installed {
			comet := head
			if saved != nil {
				comet = at - 1
				if !bytes.Equal(saved, peer.savedResponse(t, config, at)) {
					t.Fatalf("lost the saved response for %d", at)
				}
			}
			if offline, paths := peer.readBack(t, config, comet, saved != nil || comet == ancestorFloor); offline != 0 || paths != 2 {
				t.Fatal("unexpected offline marker or incomplete stores")
			}
		} else {
			checkEmptyHome(t, config)
		}
	}
	if (at != 0) != recovered || saved != nil {
		t.Fatal("incomplete Commit interruption and handshake")
	}
	if head != tipHeight {
		t.Fatal("incomplete peer replay")
	}
	result, err := json.Marshal(rows)
	check(t, err)
	fmt.Println("ETNA " + string(result))
}
