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
			rows := replay(t, filepath.Join(root, fmt.Sprintf("%d-%d", s.prefix, s.route)), s)
			data, err := json.Marshal(rows)
			must(t, err)
			fmt.Println("ETNA " + string(data))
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

func replay(t *testing.T, dir string, s schedule) []row {
	m, genesis, txs := readCapture(t, dir, s)
	winner := txs[slices.Index(m.Hashes, m.Receipt.TxHash)]
	pending := txs[slices.Index(m.Hashes, m.PeerHash)]
	db := rawdb.NewMemoryDatabase()
	defer db.Close()
	engine := beacon.New(ethash.NewFaker())
	defer engine.Close()
	chain, err := core.NewBlockChain(db, genesis, engine, nil)
	must(t, err)
	defer chain.Stop()
	// Generate on separate storage so that only InsertChain can advance the peer.
	source, prior, _ := core.GenerateChainWithGenesis(genesis, engine, int(m.Before), func(i int, b *core.BlockGen) {
		b.SetPoS()
		b.SetParentBeaconRoot(common.Hash{byte(i + 1)})
	})
	defer source.Close()
	_, err = chain.InsertChain(prior)
	must(t, err)
	segment, _ := core.GenerateChain(genesis.Config, prior[len(prior)-1], engine, source, int(s.depth), func(i int, b *core.BlockGen) {
		b.SetPoS()
		b.SetParentBeaconRoot(common.Hash{byte(i + 1 + len(prior))})
		if i == 0 {
			b.AddTxWithChain(chain, winner.WithoutBlobTxSidecar())
		}
	})
	if chain.CurrentBlock().Hash() != segment[0].ParentHash() {
		t.Fatal("wrong pre-import parent")
	}
	config := blobpool.DefaultConfig
	config.Datadir = t.TempDir()
	sub := blobpool.New(config, chain, func(common.Address) bool { return false })
	pool, err := txpool.New(1, chain, []txpool.SubPool{sub})
	must(t, err)
	defer pool.Close()
	// New starts the head subscription asynchronously. Wait at the common
	// parent so that InsertChain cannot outrun the first subscription.
	must(t, pool.Sync())
	p := peer{m, s, chain, pool, genesis.Alloc[m.Address]}
	must(t, pool.Add([]*types.Transaction{pending}, true)[0])
	rows := []row{p.sample(t, 1, 0)}
	_, err = chain.InsertChain(segment)
	must(t, err)
	if chain.CurrentBlock().Hash() != segment[len(segment)-1].Hash() {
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
	rows = append(rows, p.sample(t, 2, 0))
	var rejected uint64
	for i, v := range txs {
		err := pool.Add([]*types.Transaction{v}, true)[0]
		if !errors.Is(err, core.ErrNonceTooLow) {
			t.Fatalf("version %d: expected stale nonce, got %v", i+1, err)
		}
		rejected |= 1 << i
		rows = append(rows, p.sample(t, uint64(i+3), rejected))
	}
	return rows
}

func (p *peer) held(t *testing.T) uint64 {
	var held uint64
	for i, h := range p.Hashes {
		tx := p.pool.Get(h)
		switch p.pool.Status(h) {
		case txpool.TxStatusPending:
			if held != 0 || h != p.PeerHash || !p.pool.Has(h) || tx == nil || tx.Hash() != h {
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
	state, err := p.chain.StateAt(head.Root)
	must(t, err)
	held := p.held(t)
	nonce := state.GetNonce(p.Address)
	next := p.pool.PoolNonce(p.Address)
	spent := new(big.Int).Sub(p.account.Balance, state.GetBalance(p.Address).ToBig())
	version, fee := p.receipt(t)
	if p.pool.Nonce(p.Address) != nonce || next != p.account.Nonce+1 || spent.Cmp(fee) != 0 {
		t.Fatal("pool nonce, state nonce or landing fee mismatch")
	}
	env := vm.NewEVM(core.NewEVMBlockContext(head, p.chain, &head.Coinbase), state, p.chain.Config(), vm.Config{})
	result, _, err := env.StaticCall(common.Address{}, p.Inbox, crypto.Keccak256([]byte("lastCheckpoint()"))[:4], 2_000_000)
	must(t, err)
	if len(result) != 64 || !new(big.Int).SetBytes(result[:32]).IsUint64() {
		t.Fatal("invalid checkpoint result")
	}
	tip := new(big.Int).SetBytes(result[:32]).Uint64()
	if event == 1 {
		if blocks != 0 || held == 0 || version != 0 || nonce != p.account.Nonce ||
			tip != p.prefix || common.BytesToHash(result[32:]) != *p.PriorCheckpoint {
			t.Fatal("wrong peer state before import")
		}
	} else if blocks != p.depth || held != 0 || version == 0 || nonce != p.account.Nonce+1 || tip != 4 || common.BytesToHash(result[32:]) != p.Checkpoint {
		t.Fatalf("wrong peer state at event %d", event)
	}
	return row{p.prefix, p.route, p.depth, event, blocks, held, version, nonce - p.account.Nonce, next - p.account.Nonce, uint64(spent.Sign()), tip, rejected}
}

func (p *peer) receipt(t *testing.T) (uint64, *big.Int) {
	block := p.chain.GetBlockByNumber(p.Before + 1)
	if block == nil {
		return 0, new(big.Int)
	}
	txs := block.Transactions()
	receipts := p.chain.GetReceiptsByHash(block.Hash())
	if len(txs) != 1 || len(receipts) != 1 || txs[0].Hash() != p.Receipt.TxHash {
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
