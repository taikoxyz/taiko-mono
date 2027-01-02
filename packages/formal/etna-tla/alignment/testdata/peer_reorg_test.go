// Select two distinct L1 branches from the same parent in the pinned geth.
package pools

import (
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"reflect"
	"slices"
	"testing"
	"time"

	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/core/txpool"
	"github.com/ethereum/go-ethereum/core/types"
)

type forkCase [4]uint64
type forkRow [16]uint64

func TestPeerReorg(t *testing.T) {
	root := os.Getenv("ETNA_POOL_FIXTURES")
	if root == "" {
		t.Fatal("missing ETNA_POOL_FIXTURES")
	}
	cases := []forkCase{
		{0, 2, 1, 1}, {0, 2, 3, 0}, {0, 2, 3, 2},
		{0, 3, 1, 0}, {0, 3, 1, 2}, {0, 3, 3, 1},
		{0, 4, 1, 1}, {0, 4, 3, 0}, {0, 4, 3, 2},
		{2, 2, 1, 0}, {2, 2, 1, 2}, {2, 2, 3, 1},
		{2, 3, 1, 1}, {2, 3, 3, 0}, {2, 3, 3, 2},
		{2, 4, 1, 0}, {2, 4, 1, 2}, {2, 4, 3, 1},
	}
	if raw, ok := os.LookupEnv("ETNA_REORG_INPUTS"); ok {
		var inputs [][]*uint64
		must(t, json.Unmarshal([]byte(raw), &inputs))
		if len(inputs) == 0 {
			t.Fatal("empty reorg schedules")
		}
		cases = nil
		for _, v := range inputs {
			if len(v) != 4 || slices.Contains(v, nil) {
				t.Fatal("expected four integer inputs")
			}
			c := forkCase{*v[0], *v[1], *v[2], *v[3]}
			if (c[0] != 0 && c[0] != 2) || c[1] < 2 || c[1] > 4 || (c[2] != 1 && c[2] != 3) || c[3] > 2 || slices.Contains(cases, c) {
				t.Fatalf("invalid or duplicate reorg schedule: %v", c)
			}
			cases = append(cases, c)
		}
	}
	for _, c := range cases {
		t.Run(fmt.Sprintf("prefix%d_route%d_depth%d_branch%d", c[0], c[1], c[2], c[3]), func(t *testing.T) {
			dir := filepath.Join(root, fmt.Sprintf("%d-%d", c[0], c[1]))
			rows := reorganize(t, dir, c)
			data, err := json.Marshal(rows)
			must(t, err)
			fmt.Println("ETNA_REORG " + string(data))
		})
	}
}

func TestReorgBranchIdentity(t *testing.T) {
	first, second := common.Hash{1}, common.Hash{2}
	for i, hash := range []common.Hash{{}, first, second} {
		if branchOf(hash, first, second) != uint64(i) {
			t.Fatal("wrong branch")
		}
	}
	for _, pair := range [][2]common.Hash{{first, first}, {second, second}, {{3}, {4}}} {
		if branchOf(first, pair[0], pair[1]) <= 2 {
			t.Fatal("accepted ambiguous or unknown hash")
		}
	}
}

// A transaction can appear at the same height in both branches. Resolve
// the block hash to 0 (absent), 1 (A), 2 (B), or 3 (invalid).
func branchOf(hash, first, second common.Hash) uint64 {
	switch {
	case first == second || first == (common.Hash{}) || second == (common.Hash{}):
		return 3
	case hash == (common.Hash{}):
		return 0
	case hash == first:
		return 1
	case hash == second:
		return 2
	default:
		return 3
	}
}

// Wait for the real blob pool reset even when neither the nonce nor the
// pending transactions distinguish the two heads.
type observedPool struct {
	txpool.SubPool
	done chan [2]common.Hash
}

func (p *observedPool) Reset(old, head *types.Header) {
	p.SubPool.Reset(old, head)
	p.done <- [2]common.Hash{old.Hash(), head.Hash()}
}

func (p *observedPool) await(t *testing.T, old, head common.Hash) {
	t.Helper()
	select {
	case got := <-p.done:
		if got != [2]common.Hash{old, head} {
			t.Fatal("pool reset on the wrong transition")
		}
	case <-time.After(5 * time.Second):
		t.Fatal("timed out waiting for the pool reset")
	}
}

type fork struct {
	*peer
	a, b   types.Blocks
	bTx    common.Hash
	txs    [2]*types.Transaction
	branch uint64
}

func reorganize(t *testing.T, dir string, c forkCase) []forkRow {
	observer := &observedPool{done: make(chan [2]common.Hash, 3)}
	p, txs, build := newPeer(t, dir, schedule{c[0], c[1], c[2]}, func(real txpool.SubPool) txpool.SubPool {
		observer.SubPool = real
		return observer
	})
	i := slices.Index(p.Hashes, p.Receipt.TxHash)
	winner := txs[i]
	// B is empty, repeats the exact landing, or includes the other fee version.
	other := []*types.Transaction{nil, winner, txs[1-i]}[c[3]]
	f := fork{peer: p, a: build(winner, 0), b: build(other, 1), txs: txs, branch: c[3]}
	if other != nil {
		f.bTx = other.Hash()
	}
	parent := p.chain.CurrentBlock().Hash()
	observer.await(t, parent, parent)
	for i := range f.a {
		if f.a[i].Hash() == f.b[i].Hash() || f.a[i].NumberU64() != f.b[i].NumberU64() {
			t.Fatal("branches must compete at every height")
		}
	}
	rows := []forkRow{f.observe(t, 1, 0)}
	_, err := p.chain.InsertChain(f.a)
	must(t, err)
	first := f.a[len(f.a)-1].Hash()
	observer.await(t, parent, first)
	rows = append(rows, f.observe(t, 2, 0))
	for _, b := range f.b {
		_, err := p.chain.InsertBlockWithoutSetHead(t.Context(), b, false)
		must(t, err)
	}
	rows = append(rows, f.observe(t, 3, 0))
	last := f.b[len(f.b)-1]
	selected, err := p.chain.SetCanonical(last)
	must(t, err)
	if selected != last.Hash() {
		t.Fatal("did not select the competing tip")
	}
	observer.await(t, first, selected)
	rows = append(rows, f.observe(t, 4, 0))
	if other == nil {
		present := p.pool.Has(winner.Hash())
		err := p.pool.Add([]*types.Transaction{winner}, true)[0]
		var result uint64
		switch {
		case err == nil && !present:
			result = 1
		case errors.Is(err, txpool.ErrAlreadyKnown) && present:
			result = 2
		default:
			t.Fatalf("unexpected re-entry response: %v", err)
		}
		rows = append(rows, f.observe(t, 5, result))
	}
	return rows
}

// Read each executed branch by hash, including A after the switch. Check
// the entire path back to the common parent against the canonical index.
func (f *fork) read(t *testing.T, blocks types.Blocks, expected common.Hash, executed, selected bool) uint64 {
	parent := f.chain.GetCanonicalHash(f.Before)
	var landing, last *types.Block
	for i, want := range blocks {
		b := f.chain.GetBlockByHash(want.Hash())
		if !executed {
			if b != nil || len(f.chain.GetReceiptsByHash(want.Hash())) != 0 {
				t.Fatal("branch visible before import")
			}
			continue
		}
		if b == nil || b.Hash() != want.Hash() || b.ParentHash() != parent || b.NumberU64() != f.Before+1+uint64(i) ||
			(f.chain.GetCanonicalHash(b.NumberU64()) == b.Hash()) != selected {
			t.Fatal("wrong branch ancestry or canonical mapping")
		}
		if i == 0 && expected != (common.Hash{}) {
			landing = b
		} else if len(b.Transactions()) != 0 || len(f.chain.GetReceiptsByHash(b.Hash())) != 0 {
			t.Fatal("expected an empty block")
		}
		parent, last = b.Hash(), b
	}
	if last == nil {
		return 0
	}
	return f.inspect(t, last.Header(), landing, expected).version
}

func (f *fork) observe(t *testing.T, event, submit uint64) forkRow {
	header := f.chain.CurrentBlock()
	parent := f.a[0].ParentHash()
	if f.chain.GetCanonicalHash(f.Before) != parent {
		t.Fatal("common parent changed")
	}
	var head uint64
	if header.Hash() != parent {
		head = branchOf(header.Hash(), f.a[len(f.a)-1].Hash(), f.b[len(f.b)-1].Hash())
	}
	if head != []uint64{0, 0, 1, 1, 2, 2}[event] {
		t.Fatalf("wrong canonical head at event %d", event)
	}
	if head != 0 && header.Number.Uint64() != f.Before+f.depth {
		t.Fatal("wrong selected height for requested branch depth")
	}
	storedA := f.read(t, f.a, f.Receipt.TxHash, event >= 2, head == 1)
	storedB := f.read(t, f.b, f.bTx, event >= 3, head == 2)
	landing := f.chain.GetBlockByNumber(f.Before + 1)
	if (landing == nil) != (head == 0) {
		t.Fatal("missing or unexpected canonical block")
	}
	if landing != nil && len(landing.Transactions()) == 0 {
		landing = nil
	}
	block := f.canonicalReceipt(t, landing)
	location := branchOf(block, f.a[0].Hash(), f.b[0].Hash())
	var expected common.Hash
	version := []uint64{0, storedA, storedB}[head]
	if version != 0 {
		expected = f.Hashes[version-1]
	}
	state := f.inspect(t, header, landing, expected)
	if state.version != version || (version == 0 && location != 0) || (version != 0 && location != head) {
		t.Fatal("canonical transaction lookup disagrees with stored branch")
	}
	held := f.held(t)
	next := f.pool.PoolNonce(f.Address)
	if f.pool.Nonce(f.Address) != state.nonce {
		t.Fatal("pool and canonical nonces differ")
	}
	if held != 0 {
		tx := f.txs[held-1]
		pending := f.pool.Get(tx.Hash())
		if pending == nil || !reflect.DeepEqual(pending.BlobTxSidecar(), tx.BlobTxSidecar()) || next != state.nonce+1 || version != 0 {
			t.Fatal("wrong pending sidecar or nonce")
		}
	} else if next != state.nonce {
		t.Fatal("wrong empty pool nonce")
	}
	if event == 1 && (held == 0 || f.Hashes[held-1] != f.PeerHash) || event == 5 && held != storedA {
		t.Fatal("wrong version after submission")
	}
	return forkRow{f.prefix, f.route, f.depth, f.branch, event, head, held, state.version, location,
		state.nonce - f.account.Nonce, next - f.account.Nonce, state.paid, state.tip, storedA, storedB, submit}
}
