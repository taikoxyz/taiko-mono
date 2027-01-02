// Exercise the pinned geth blob pool on an independently reconstructed L1.
// The signed publications and pre-landing accounts come from the Rust fixture.
package pools

import (
	"bytes"
	"compress/gzip"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"math/big"
	"os"
	"path/filepath"
	"reflect"
	"slices"
	"testing"
	"time"

	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/common/hexutil"
	"github.com/ethereum/go-ethereum/consensus/beacon"
	"github.com/ethereum/go-ethereum/consensus/ethash"
	"github.com/ethereum/go-ethereum/core"
	"github.com/ethereum/go-ethereum/core/rawdb"
	"github.com/ethereum/go-ethereum/core/txpool"
	"github.com/ethereum/go-ethereum/core/txpool/blobpool"
	"github.com/ethereum/go-ethereum/core/types"
	"github.com/ethereum/go-ethereum/core/vm"
	"github.com/ethereum/go-ethereum/crypto"
	"github.com/ethereum/go-ethereum/params"
)

type schedule struct{ prefix, route, depth uint64 }
type row [12]uint64

func TestPeerPool(t *testing.T) {
	root := os.Getenv("ETNA_POOL_FIXTURES")
	if root == "" {
		t.Fatal("missing ETNA_POOL_FIXTURES")
	}
	cases := []schedule{{0, 2, 3}, {0, 3, 1}, {0, 4, 3}, {2, 2, 1}, {2, 3, 3}, {2, 4, 1}}
	if raw, ok := os.LookupEnv("ETNA_IMPORT_INPUTS"); ok {
		var inputs [][]*uint64
		must(t, json.Unmarshal([]byte(raw), &inputs))
		if len(inputs) == 0 {
			t.Fatal("empty import schedules")
		}
		cases = nil
		for _, values := range inputs {
			if len(values) != 3 || slices.Contains(values, nil) {
				t.Fatal("expected three integer inputs")
			}
			s := schedule{*values[0], *values[1], *values[2]}
			if (s.prefix != 0 && s.prefix != 2) || s.route < 2 || s.route > 4 || (s.depth != 1 && s.depth != 3) || slices.Contains(cases, s) {
				t.Fatalf("invalid or duplicate import schedule: %v", s)
			}
			cases = append(cases, s)
		}
	}
	for _, s := range cases {
		t.Run(fmt.Sprintf("prefix%d_route%d_depth%d", s.prefix, s.route, s.depth), func(t *testing.T) {
			dir := filepath.Join(root, fmt.Sprintf("%d-%d", s.prefix, s.route))
			direct, err := json.Marshal(replay(t, dir, s, false))
			must(t, err)
			staged, err := json.Marshal(replay(t, dir, s, true))
			must(t, err)
			fmt.Println("ETNA " + string(direct))
			fmt.Println("ETNA_HEAD " + string(staged))
		})
	}
}

func must(t *testing.T, err error) {
	t.Helper()
	if err != nil {
		t.Fatal(err)
	}
}

type capture struct {
	Before, ChainID      uint64
	PriorCheckpoint      *common.Hash
	Balance              *hexutil.Big
	Nonce                *uint64
	Address, Inbox       common.Address
	Checkpoint, PeerHash common.Hash
	Hashes               []common.Hash
	Schedule             []uint64
	Receipt              types.Receipt
}

func readCapture(t *testing.T, dir string, s schedule) (*capture, *core.Genesis, [2]*types.Transaction) {
	read := func(name string) []byte {
		data, err := os.ReadFile(filepath.Join(dir, name))
		must(t, err)
		return data
	}
	var m capture
	must(t, json.Unmarshal(read("meta.json"), &m))
	var dump struct {
		Accounts types.GenesisAlloc
		Block    struct {
			Number, Timestamp hexutil.Uint64
			Gas               uint64 `json:"gas_limit"`
		}
	}
	gz, err := gzip.NewReader(bytes.NewReader(read("before.gz")))
	must(t, err)
	data, err := io.ReadAll(gz)
	must(t, err)
	must(t, gz.Close())
	must(t, json.Unmarshal(data, &dump))
	if len(m.Schedule) != 3 || m.Schedule[0] != s.prefix || m.Schedule[1] != 0 || m.Schedule[2] != s.route ||
		m.ChainID != 31337 || m.Before < 1 || m.Before > 256 || m.PriorCheckpoint == nil ||
		uint64(dump.Block.Number) != m.Before || uint64(dump.Block.Timestamp) < 10*m.Before ||
		dump.Block.Gas == 0 || dump.Accounts[m.Address].Balance == nil || len(dump.Accounts[m.Inbox].Code) == 0 ||
		m.Balance == nil || dump.Accounts[m.Address].Balance.Cmp(m.Balance.ToInt()) != 0 ||
		m.Nonce == nil || dump.Accounts[m.Address].Nonce != *m.Nonce ||
		m.Checkpoint == (common.Hash{}) || len(m.Hashes) != 2 || m.Hashes[0] == m.Hashes[1] ||
		!slices.Contains(m.Hashes, m.PeerHash) || !slices.Contains(m.Hashes, m.Receipt.TxHash) ||
		m.Receipt.Type != types.BlobTxType || m.Receipt.Status != types.ReceiptStatusSuccessful ||
		m.Receipt.TransactionIndex != 0 || m.Receipt.BlockHash == (common.Hash{}) ||
		m.Receipt.BlockNumber == nil || !m.Receipt.BlockNumber.IsUint64() || m.Receipt.BlockNumber.Uint64() != m.Before+1 {
		t.Fatal("inconsistent capture metadata or pre-landing state")
	}
	// The two versions can emit identical payloads. Bind the captured logs
	// to their original receipt before executing either transaction.
	for i, log := range m.Receipt.Logs {
		if log == nil || log.Removed || log.TxHash != m.Receipt.TxHash || log.TxIndex != m.Receipt.TransactionIndex ||
			log.BlockHash != m.Receipt.BlockHash || log.BlockNumber != m.Before+1 || log.Index != uint(i) {
			t.Fatalf("event %d does not belong to the captured receipt", i)
		}
	}
	// GenerateChain advances time by ten seconds per block. Recreate the
	// captured height and timestamp without claiming identical L1 headers.
	config := *params.AllDevChainProtocolChanges
	config.ChainID = new(big.Int).SetUint64(m.ChainID)
	genesis := &core.Genesis{Config: &config, Alloc: dump.Accounts, GasLimit: dump.Block.Gas,
		Timestamp: uint64(dump.Block.Timestamp) - 10*m.Before, Difficulty: big.NewInt(0), BaseFee: big.NewInt(params.InitialBaseFee)}
	var txs [2]*types.Transaction
	for i := range txs {
		v := new(types.Transaction)
		must(t, v.UnmarshalBinary(read(fmt.Sprintf("send-%d.bin", i+1))))
		sender, err := types.Sender(types.LatestSigner(&config), v)
		must(t, err)
		if v.Type() != types.BlobTxType || v.Hash() != m.Hashes[i] || v.ChainId().Cmp(config.ChainID) != 0 ||
			sender != m.Address || v.Nonce() != dump.Accounts[m.Address].Nonce || v.To() == nil || *v.To() != m.Inbox ||
			v.Value().Sign() != 0 || len(v.Data()) < 4 || len(v.BlobHashes()) == 0 || v.BlobTxSidecar() == nil {
			t.Fatalf("invalid signed publication %d", i+1)
		}
		txs[i] = v
	}
	a, b := txs[0], txs[1]
	if !bytes.Equal(a.Data(), b.Data()) || !slices.Equal(a.BlobHashes(), b.BlobHashes()) ||
		!reflect.DeepEqual(a.BlobTxSidecar(), b.BlobTxSidecar()) ||
		b.Gas() < a.Gas() || b.GasTipCapCmp(a) <= 0 || b.GasFeeCapCmp(a) <= 0 || b.BlobGasFeeCapCmp(a) <= 0 {
		t.Fatal("expected the same publication with higher fee caps")
	}
	return &m, genesis, txs
}

type peer struct {
	*capture
	schedule
	chain   *core.BlockChain
	pool    *txpool.TxPool
	account types.Account
}

type buildBranch func(*types.Transaction, byte) types.Blocks

func newPeer(t *testing.T, dir string, s schedule, wrap func(txpool.SubPool) txpool.SubPool) (*peer, [2]*types.Transaction, buildBranch) {
	m, genesis, txs := readCapture(t, dir, s)
	pending := txs[slices.Index(m.Hashes, m.PeerHash)]
	db := rawdb.NewMemoryDatabase()
	t.Cleanup(func() { db.Close() })
	engine := beacon.New(ethash.NewFaker())
	t.Cleanup(func() { engine.Close() })
	chain, err := core.NewBlockChain(db, genesis, engine, nil)
	must(t, err)
	t.Cleanup(chain.Stop)
	// Generate on separate storage so building the segment cannot advance the peer.
	source, prior, _ := core.GenerateChainWithGenesis(genesis, engine, int(m.Before), func(i int, b *core.BlockGen) {
		b.SetPoS()
		b.SetParentBeaconRoot(common.Hash{byte(i + 1)})
	})
	t.Cleanup(func() { source.Close() })
	_, err = chain.InsertChain(prior)
	must(t, err)
	build := func(tx *types.Transaction, id byte) types.Blocks {
		segment, _ := core.GenerateChain(genesis.Config, prior[len(prior)-1], engine, source, int(s.depth), func(i int, b *core.BlockGen) {
			b.SetPoS()
			b.SetParentBeaconRoot(common.Hash{byte(i + 1 + len(prior)), id})
			if i == 0 && tx != nil {
				b.AddTxWithChain(chain, tx.WithoutBlobTxSidecar())
			}
		})
		if chain.CurrentBlock().Hash() != segment[0].ParentHash() {
			t.Fatal("wrong pre-import parent")
		}
		return segment
	}
	config := blobpool.DefaultConfig
	config.Datadir = t.TempDir()
	var sub txpool.SubPool = blobpool.New(config, chain, func(common.Address) bool { return false })
	if wrap != nil {
		sub = wrap(sub)
	}
	pool, err := txpool.New(1, chain, []txpool.SubPool{sub})
	must(t, err)
	t.Cleanup(func() { pool.Close() })
	// New starts the head subscription asynchronously. Wait at the common
	// parent so that head selection cannot outrun the first subscription.
	must(t, pool.Sync())
	p := peer{m, s, chain, pool, genesis.Alloc[m.Address]}
	must(t, pool.Add([]*types.Transaction{pending}, true)[0])
	return &p, txs, build
}

func replay(t *testing.T, dir string, s schedule, staged bool) [][]uint64 {
	p, txs, build := newPeer(t, dir, s, nil)
	chain, pool, m := p.chain, p.pool, p.capture
	segment := build(txs[slices.Index(m.Hashes, m.Receipt.TxHash)], 0)
	var rows [][]uint64
	var executed uint64
	observe := func(event, rejected uint64) {
		canonical := p.sample(t, event, rejected)
		values := canonical[:]
		if staged {
			stored := p.stored(t, segment)
			if stored[0] != executed {
				t.Fatalf("read back %d blocks after executing %d", stored[0], executed)
			}
			values = append(values, stored[:]...)
		}
		rows = append(rows, values)
	}
	observe(1, 0)
	last := segment[len(segment)-1]
	if staged {
		for _, block := range segment {
			_, err := chain.InsertBlockWithoutSetHead(t.Context(), block, false)
			must(t, err)
			executed++
			observe(5, 0)
		}
		selected, err := chain.SetCanonical(last)
		must(t, err)
		if selected != last.Hash() {
			t.Fatal("selected the wrong block")
		}
	} else {
		_, err := chain.InsertChain(segment)
		must(t, err)
	}
	if chain.CurrentBlock().Hash() != last.Hash() {
		t.Fatal("wrong imported tip")
	}
	// After import, rely only on the head notification to reset the pool.
	deadline := time.Now().Add(5 * time.Second)
	for pool.Nonce(m.Address) != p.account.Nonce+1 || pool.Has(m.PeerHash) {
		if time.Now().After(deadline) {
			t.Fatal("blob pool did not follow the imported head")
		}
		time.Sleep(time.Millisecond)
	}
	observe(2, 0)
	var rejected uint64
	for i, v := range txs {
		err := pool.Add([]*types.Transaction{v}, true)[0]
		if !errors.Is(err, core.ErrNonceTooLow) {
			t.Fatalf("version %d: expected stale nonce, got %v", i+1, err)
		}
		rejected |= 1 << i
		observe(uint64(i+3), rejected)
	}
	return rows
}

func (p *peer) held(t *testing.T) uint64 {
	var held uint64
	for i, h := range p.Hashes {
		tx := p.pool.Get(h)
		switch p.pool.Status(h) {
		case txpool.TxStatusPending:
			if held != 0 || !p.pool.Has(h) || tx == nil || tx.Hash() != h {
				t.Fatal("unexpected pending publication")
			}
			held = uint64(i + 1)
		case txpool.TxStatusUnknown:
			if p.pool.Has(h) || tx != nil {
				t.Fatal("unreported pool entry")
			}
		default:
			t.Fatal("publication still queued")
		}
	}
	pending, queued := p.pool.Stats()
	if queued != 0 || pending > 1 || (pending == 1) != (held != 0) {
		t.Fatal("unexpected pool counts")
	}
	return held
}

func (p *peer) sample(t *testing.T, event, rejected uint64) row {
	head := p.chain.CurrentBlock()
	blocks := head.Number.Uint64() - p.Before
	landing := p.chain.GetBlockByNumber(p.Before + 1)
	p.canonicalReceipt(t, landing)
	state := p.inspect(t, head, landing, p.Receipt.TxHash)
	held := p.held(t)
	next := p.pool.PoolNonce(p.Address)
	if p.pool.Nonce(p.Address) != state.nonce || next != p.account.Nonce+1 {
		t.Fatal("pool nonce disagrees with canonical state or pending transaction")
	}
	if event == 1 || event == 5 {
		if blocks != 0 || held == 0 || p.Hashes[held-1] != p.PeerHash || state.version != 0 {
			t.Fatal("canonical state changed before head selection")
		}
	} else if blocks != p.depth || held != 0 || state.version == 0 {
		t.Fatalf("wrong peer state at event %d", event)
	}
	return row{p.prefix, p.route, p.depth, event, blocks, held, state.version,
		state.nonce - p.account.Nonce, next - p.account.Nonce, state.paid, state.tip, rejected}
}

// The receipt RPC starts with the transaction hash. Compare this lookup
// with the landing at the canonical height, even while a stored candidate
// already has a receipt available by block hash.
func (p *peer) canonicalReceipt(t *testing.T, landing *types.Block) common.Hash {
	t.Helper()
	var location common.Hash
	for _, hash := range p.Hashes {
		lookup, tx := p.chain.GetCanonicalTransaction(hash)
		if landing == nil || len(landing.Transactions()) != 1 || hash != landing.Transactions()[0].Hash() {
			if lookup != nil || tx != nil {
				t.Fatal("unexpected transaction in the canonical index")
			}
			continue
		}
		if lookup == nil || tx == nil || tx.Hash() != hash || lookup.BlockHash != landing.Hash() ||
			lookup.BlockIndex != landing.NumberU64() || lookup.Index != 0 {
			t.Fatal("wrong canonical transaction location")
		}
		r, err := p.chain.GetCanonicalReceipt(tx, lookup.BlockHash, lookup.BlockIndex, lookup.Index)
		must(t, err)
		if r == nil || r.TxHash != hash || r.Status != types.ReceiptStatusSuccessful ||
			r.BlockHash != landing.Hash() || r.BlockNumber == nil || r.BlockNumber.Cmp(landing.Number()) != 0 ||
			r.TransactionIndex != 0 || r.GasUsed != p.Receipt.GasUsed || r.BlobGasUsed != p.Receipt.BlobGasUsed {
			t.Fatal("wrong receipt from canonical transaction lookup")
		}
		location = r.BlockHash
	}
	return location
}

// Discover the executed prefix by hash, independently of canonical number lookups.
// The first block carries the landing. Any later blocks must be empty.
func (p *peer) stored(t *testing.T, segment types.Blocks) [4]uint64 {
	head := p.chain.CurrentBlock().Hash()
	var first, last *types.Block
	var count uint64
	for _, want := range segment {
		block := p.chain.GetBlockByHash(want.Hash())
		canonical := p.chain.GetBlockByNumber(want.NumberU64())
		if head == segment[0].ParentHash() {
			if canonical != nil {
				t.Fatal("candidate was canonical before selection")
			}
		} else if canonical == nil || canonical.Hash() != want.Hash() {
			t.Fatal("canonical chain skipped a candidate")
		}
		if block == nil {
			continue
		}
		if block.Hash() != want.Hash() || block.NumberU64() != p.Before+count+1 {
			t.Fatal("wrong candidate or gap in executed segment")
		}
		if first == nil {
			first = block
		} else if len(block.Transactions()) != 0 || len(p.chain.GetReceiptsByHash(block.Hash())) != 0 {
			t.Fatal("nonempty successor")
		}
		last = block
		count++
	}
	if last == nil {
		return [4]uint64{}
	}
	state := p.inspect(t, last.Header(), first, p.Receipt.TxHash)
	return [4]uint64{count, state.version, state.nonce - p.account.Nonce, state.tip}
}

type execution struct{ version, nonce, paid, tip uint64 }

// Apply identical receipt, balance and contract checks to both views.
func (p *peer) inspect(t *testing.T, head *types.Header, landing *types.Block, expected common.Hash) execution {
	state, err := p.chain.StateAt(head.Root)
	must(t, err)
	nonce := state.GetNonce(p.Address)
	spent := new(big.Int).Sub(p.account.Balance, state.GetBalance(p.Address).ToBig())
	version, fee := p.receipt(t, landing, expected)
	if spent.Cmp(fee) != 0 {
		t.Fatal("landing fee mismatch")
	}
	env := vm.NewEVM(core.NewEVMBlockContext(head, p.chain, &head.Coinbase), state, p.chain.Config(), vm.Config{})
	result, _, err := env.StaticCall(common.Address{}, p.Inbox, crypto.Keccak256([]byte("lastCheckpoint()"))[:4], 2_000_000)
	must(t, err)
	if len(result) != 64 || !new(big.Int).SetBytes(result[:32]).IsUint64() {
		t.Fatal("invalid checkpoint result")
	}
	tip := new(big.Int).SetBytes(result[:32]).Uint64()
	hash := common.BytesToHash(result[32:])
	if landing == nil {
		if nonce != p.account.Nonce || tip != p.prefix || hash != *p.PriorCheckpoint {
			t.Fatal("wrong state at common parent")
		}
	} else if version == 0 || nonce != p.account.Nonce+1 || tip != 4 || hash != p.Checkpoint {
		t.Fatal("wrong state after landing")
	}
	return execution{version, nonce, uint64(spent.Sign()), tip}
}

func (p *peer) receipt(t *testing.T, block *types.Block, expected common.Hash) (uint64, *big.Int) {
	if block == nil {
		return 0, new(big.Int)
	}
	txs := block.Transactions()
	receipts := p.chain.GetReceiptsByHash(block.Hash())
	if len(txs) != 1 || len(receipts) != 1 || txs[0].Hash() != expected {
		t.Fatal("wrong landing block")
	}
	r := receipts[0]
	if r.TxHash != txs[0].Hash() || r.TransactionIndex != 0 || r.BlockHash != block.Hash() ||
		r.BlockNumber == nil || r.BlockNumber.Cmp(block.Number()) != 0 || r.Status != types.ReceiptStatusSuccessful ||
		r.GasUsed != p.Receipt.GasUsed || r.BlobGasUsed != p.Receipt.BlobGasUsed || r.BlobGasUsed != txs[0].BlobGas() ||
		r.EffectiveGasPrice == nil || r.BlobGasPrice == nil || len(r.Logs) != len(p.Receipt.Logs) {
		t.Fatal("unexpected receipt or gas usage")
	}
	landed := 0
	for i, log := range r.Logs {
		original := p.Receipt.Logs[i]
		if log == nil || log.Removed || log.TxHash != r.TxHash || log.TxIndex != 0 ||
			log.BlockHash != block.Hash() || log.BlockNumber != block.NumberU64() || log.Index != uint(i) ||
			original.Address != log.Address || !slices.Equal(original.Topics, log.Topics) || !bytes.Equal(original.Data, log.Data) {
			t.Fatalf("event %d differs from captured receipt", i)
		}
		if log.Address == p.Inbox && len(log.Topics) == 4 && log.Topics[0] == crypto.Keccak256Hash([]byte("Landed(uint256,uint256,uint256)")) {
			if log.Topics[1] != (common.Hash{}) || log.Topics[2] != common.BigToHash(new(big.Int).SetUint64(p.prefix)) || log.Topics[3] != common.BigToHash(big.NewInt(4)) {
				t.Fatal("wrong Landed range")
			}
			landed++
		}
	}
	if landed != 1 {
		t.Fatal("expected one Landed event")
	}
	// The reconstructed history has its own base fee. Charge the imported
	// receipt's execution and blob prices.
	fee := new(big.Int).Mul(r.EffectiveGasPrice, new(big.Int).SetUint64(r.GasUsed))
	fee.Add(fee, new(big.Int).Mul(r.BlobGasPrice, new(big.Int).SetUint64(r.BlobGasUsed)))
	if fee.Sign() <= 0 {
		t.Fatal("missing landing fee")
	}
	return uint64(1 + slices.Index(p.Hashes, r.TxHash)), fee
}
