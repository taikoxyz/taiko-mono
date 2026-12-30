// Serve read-only requests against the pinned geth in-process RPC handler.
package pools

import (
	"bufio"
	"bytes"
	"encoding/json"
	"fmt"
	"math/big"
	"net/http/httptest"
	"os"
	"path/filepath"
	"reflect"
	"slices"
	"testing"

	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/common/hexutil"
	"github.com/ethereum/go-ethereum/core"
	"github.com/ethereum/go-ethereum/core/types"
	"github.com/ethereum/go-ethereum/core/vm"
	"github.com/ethereum/go-ethereum/crypto"
	"github.com/ethereum/go-ethereum/eth"
	"github.com/ethereum/go-ethereum/eth/ethconfig"
	"github.com/ethereum/go-ethereum/eth/filters"
	"github.com/ethereum/go-ethereum/node"
	"github.com/ethereum/go-ethereum/p2p"
	"github.com/ethereum/go-ethereum/rpc"
)

type rpcPin struct {
	Height uint64      `json:"height"`
	Hash   common.Hash `json:"hash"`
	Tip    uint64      `json:"tip"`
	EL     common.Hash `json:"el"`
	Comet  common.Hash `json:"comet"`
}

type rpcInfo struct {
	Inbox  common.Address `json:"inbox"`
	Parent rpcPin         `json:"parent"`
	A      rpcPin         `json:"a"`
	B      rpcPin         `json:"b"`
	BFirst rpcPin         `json:"bFirst"`
	BAtA   *rpcPin        `json:"bAtA"`
}

type rpcFork struct {
	*peer
	handler  *rpc.Server
	parent   *types.Block
	a, b     types.Blocks
	bLanding uint64 // One-based block in B, zero if empty.
}

func openRPC(t *testing.T, spec []byte) *rpcFork {
	var v []*uint64
	must(t, json.Unmarshal(spec, &v))
	if len(v) != 4 || slices.Contains(v, nil) || (*v[0] != 0 && *v[0] != 2) ||
		(*v[1] != 1 && *v[1] != 3) || (*v[2] != 1 && *v[2] != 3) || *v[3] > 2 ||
		(*v[3] == 2 && *v[2] != 3) {
		t.Fatal("expected valid [prefix, depthA, depthB, landingB]")
	}
	bLanding := *v[3]
	if bLanding == 2 {
		bLanding = *v[2] // Keep B1 empty and land in the last block.
	}
	f := buildRPC(t, schedule{*v[0], 2, *v[1]}, func(_ *capture, winner *types.Transaction) (rpcPlan, rpcPlan) {
		a, b := make(rpcPlan, *v[1]), make(rpcPlan, *v[2])
		a[0] = types.Transactions{winner}
		if bLanding != 0 {
			b[bLanding-1] = types.Transactions{winner}
		}
		return a, b
	})
	f.bLanding = bLanding
	return f
}

// Each entry supplies one block's transactions in execution order.
type rpcPlan []types.Transactions

func buildRPC(t *testing.T, s schedule, plan func(*capture, *types.Transaction) (rpcPlan, rpcPlan)) *rpcFork {
	root := os.Getenv("ETNA_POOL_FIXTURES")
	if root == "" {
		t.Fatal("missing ETNA_POOL_FIXTURES")
	}
	m, genesis, txs := readCapture(t, filepath.Join(root, fmt.Sprintf("%d-2", s.prefix)), s)
	a, b := plan(m, txs[slices.Index(m.Hashes, m.Receipt.TxHash)].WithoutBlobTxSidecar())

	// Empty data directory, no RPC listeners, no peer discovery or dialing.
	stack, err := node.New(&node.Config{Name: "fork-test", P2P: p2p.Config{NoDiscovery: true, NoDial: true}})
	must(t, err)
	t.Cleanup(func() { must(t, stack.Close()) })
	cfg := ethconfig.Defaults
	cfg.Genesis, cfg.SyncMode, cfg.TxPool.NoLocals = genesis, ethconfig.FullSync, true
	backend, err := eth.New(stack, &cfg)
	must(t, err)
	// As in geth's simulated backend, eth.New leaves filter registration to the caller.
	system := filters.NewFilterSystem(backend.APIBackend, filters.Config{})
	stack.RegisterAPIs([]rpc.API{{Namespace: "eth", Service: filters.NewFilterAPI(system)}})
	must(t, stack.Start())
	handler, err := stack.RPCHandler()
	must(t, err)
	chain := backend.BlockChain()
	engine := chain.Engine()
	source, prior, _ := core.GenerateChainWithGenesis(genesis, engine, int(m.Before), func(i int, b *core.BlockGen) {
		b.SetPoS()
		b.SetParentBeaconRoot(common.Hash{byte(i + 1)})
	})
	defer source.Close()
	_, err = chain.InsertChain(prior)
	must(t, err)
	parent := prior[len(prior)-1]
	chain.SetFinalized(parent.Header())
	stage := func(block *types.Block) {
		_, err := chain.InsertBlockWithoutSetHead(t.Context(), block, false)
		must(t, err)
	}
	build := func(actions rpcPlan, id byte) types.Blocks {
		blocks, _ := core.GenerateChain(genesis.Config, parent, engine, source, len(actions), func(i int, b *core.BlockGen) {
			b.SetPoS()
			b.SetParentBeaconRoot(common.Hash{byte(i + 1 + len(prior)), id})
			// The Inbox reads BLOCKHASH. Stage earlier blocks before
			// executing a delayed landing so its ancestry is available.
			if i > 0 && (id == 1 || len(actions[0]) == 0) {
				stage(b.PrevBlock(i - 1))
			}
			for _, tx := range actions[i] {
				b.AddTxWithChain(chain, tx)
			}
		})
		return blocks
	}
	p := &peer{capture: m, schedule: s, chain: chain, account: genesis.Alloc[m.Address]}
	f := &rpcFork{peer: p, handler: handler, parent: parent, a: build(a, 0)}
	_, err = chain.InsertChain(f.a)
	must(t, err)
	f.b = build(b, 1)
	stage(f.b[len(f.b)-1])
	return f
}

// Read the contract directly from the named block's state, independently of RPC.
func (f *rpcFork) pin(t *testing.T, block, landing *types.Block) rpcPin {
	tip := f.inspect(t, block.Header(), landing, f.Receipt.TxHash).tip
	return f.landingPin(t, block, tip, landing != nil, f.views(t, block))
}

type inboxView func(string, int, ...byte) []byte

func (f *rpcFork) views(t *testing.T, block *types.Block) inboxView {
	head := block.Header()
	state, err := f.chain.StateAt(head.Root)
	must(t, err)
	env := vm.NewEVM(core.NewEVMBlockContext(head, f.chain, &head.Coinbase), state, f.chain.Config(), vm.Config{})
	return func(method string, size int, args ...byte) []byte {
		input := append(crypto.Keccak256([]byte(method))[:4], args...)
		data, _, err := env.StaticCall(common.Address{}, f.Inbox, input, 2_000_000)
		must(t, err)
		if len(data) != size {
			t.Fatalf("unexpected %s return size", method)
		}
		return data
	}
}

func (f *rpcFork) landingPin(t *testing.T, block *types.Block, tip uint64, landed bool, view inboxView) rpcPin {
	data := view("landings(uint256)", 128, new(big.Int).SetUint64(tip).FillBytes(make([]byte, 32))...)
	el, comet := common.BytesToHash(data[64:96]), common.BytesToHash(data[96:])
	expected, height, parent := *f.PriorCheckpoint, f.prefix, uint64(0)
	if landed {
		expected, height, parent = f.Checkpoint, 4, f.prefix
	}
	if tip != height || el != expected || (comet == (common.Hash{})) != (tip == 0) ||
		common.BytesToHash(data[:32]) != common.BigToHash(new(big.Int).SetUint64(parent)) ||
		common.BytesToHash(data[32:64]) != (common.Hash{}) {
		t.Fatal("wrong landing hashes, generation or parent")
	}
	return rpcPin{block.NumberU64(), block.Hash(), tip, el, comet}
}

func (f *rpcFork) checkHeads(t *testing.T, selected bool, final *types.Block) {
	current := f.a
	if selected {
		current = f.b
	}
	if f.chain.CurrentFinalBlock() == nil || f.chain.CurrentFinalBlock().Hash() != final.Hash() ||
		f.chain.CurrentBlock().Hash() != current[len(current)-1].Hash() ||
		f.chain.GetCanonicalHash(final.NumberU64()) != final.Hash() ||
		f.chain.GetCanonicalHash(f.Before) != f.parent.Hash() || f.a[0].Hash() == f.b[0].Hash() {
		t.Fatal("wrong current head, finality or common ancestry")
	}
}

func (f *rpcFork) storedBlock(t *testing.T, want *types.Block, previous common.Hash, depth int, canonical bool) *types.Block {
	block := f.chain.GetBlockByHash(want.Hash())
	if block == nil || block.ParentHash() != previous || block.NumberU64() != f.Before+uint64(depth) ||
		(f.chain.GetCanonicalHash(block.NumberU64()) == block.Hash()) != canonical {
		t.Fatal("wrong branch or canonical block")
	}
	return block
}

func (f *rpcFork) info(t *testing.T, selected bool, final *types.Block) rpcInfo {
	f.checkHeads(t, selected, final)
	var first rpcPin
	var atA *rpcPin
	verify := func(branch types.Blocks, canonical, alternate bool) rpcPin {
		previous := f.parent.Hash()
		var landing *types.Block
		position := uint64(1)
		if alternate {
			position = f.bLanding
		}
		for i, want := range branch {
			block := f.storedBlock(t, want, previous, i+1, canonical)
			if uint64(i+1) == position {
				landing = block
			} else if len(block.Transactions()) != 0 || len(f.chain.GetReceiptsByHash(block.Hash())) != 0 {
				t.Fatal("expected empty block")
			}
			if alternate && (i == 0 || i+1 == len(f.a)) {
				pin := f.pin(t, block, landing)
				if i == 0 {
					first = pin
				}
				if i+1 == len(f.a) {
					atA = &pin
				}
			}
			previous = block.Hash()
		}
		head := branch[len(branch)-1]
		if canonical {
			f.canonicalReceipt(t, landing)
		}
		return f.pin(t, head, landing)
	}
	a, b := verify(f.a, !selected, false), verify(f.b, selected, true)
	return rpcInfo{f.Inbox, f.pin(t, f.parent, nil), a, b, first, atA}
}

func (f *rpcFork) selectB(t *testing.T) {
	last := f.b[len(f.b)-1]
	hash, err := f.chain.SetCanonical(last)
	must(t, err)
	if hash != last.Hash() {
		t.Fatal("wrong selected block")
	}
}

func (f *rpcFork) call(t *testing.T, line []byte) json.RawMessage {
	var req struct {
		Version string          `json:"jsonrpc"`
		ID      *uint64         `json:"id"`
		Method  string          `json:"method"`
		Params  json.RawMessage `json:"params,omitempty"`
	}
	must(t, json.Unmarshal(line, &req))
	if req.Version != "2.0" || req.ID == nil {
		t.Fatal("expected a numbered RPC request")
	}
	switch req.Method {
	case "eth_blockNumber", "eth_getBlockByNumber", "eth_call", "eth_getProof", "debug_getRawHeader", "eth_getLogs":
	default:
		t.Fatal("unsupported RPC method")
	}
	data, err := json.Marshal(req)
	must(t, err)
	request := httptest.NewRequestWithContext(t.Context(), "POST", "/", bytes.NewReader(data))
	request.Header.Set("Content-Type", "application/json")
	reply := httptest.NewRecorder()
	f.handler.ServeHTTP(reply, request)
	if reply.Code != 200 || !json.Valid(reply.Body.Bytes()) {
		t.Fatal("invalid geth RPC reply")
	}
	if req.Method == "eth_getLogs" {
		f.checkLogs(t, req.Params, reply.Body.Bytes())
	}
	return bytes.TrimSpace(reply.Body.Bytes())
}

// Check the node's two-topic range read against receipts by canonical block
// hash. The same event on an orphaned sibling must not supply the key list.
func (f *rpcFork) checkLogs(t *testing.T, params, reply []byte) {
	var query []struct {
		Address            common.Address
		Topics             []common.Hash
		FromBlock, ToBlock *hexutil.Uint64
	}
	must(t, json.Unmarshal(params, &query))
	if len(query) != 1 || query[0].Address != f.Inbox || len(query[0].Topics) != 2 ||
		query[0].FromBlock == nil || query[0].ToBlock == nil {
		t.Fatal("expected a two-topic Inbox range filter")
	}
	q := query[0]
	from, to := uint64(*q.FromBlock), uint64(*q.ToBlock)
	if from > to || to > f.chain.CurrentBlock().Number.Uint64() {
		t.Fatal("invalid Inbox log range")
	}
	want := make([]*types.Log, 0)
	for n := from; n <= to; n++ {
		for _, receipt := range f.chain.GetReceiptsByHash(f.chain.GetCanonicalHash(n)) {
			for _, event := range receipt.Logs {
				if event.Address == f.Inbox && len(event.Topics) >= 2 && slices.Equal(event.Topics[:2], q.Topics) {
					want = append(want, event)
				}
			}
		}
	}
	var response struct{ Result []*types.Log }
	must(t, json.Unmarshal(reply, &response))
	if !reflect.DeepEqual(response.Result, want) {
		t.Fatal("log query disagrees with canonical Inbox receipts")
	}
}

func TestForkRPC(t *testing.T) {
	serveForks(t, func(t *testing.T, spec []byte) rpcSession {
		f := openRPC(t, spec)
		return rpcSession{rpcFork: f, inspectPins: func(selected bool, final *types.Block) any {
			return f.info(t, selected, final)
		}}
	})
}

type rpcSession struct {
	*rpcFork
	inspectPins func(bool, *types.Block) any
	everyBlock  bool // Require selection and finalization of each successive block on B.
}

func serveForks(t *testing.T, open func(*testing.T, []byte) rpcSession) {
	in := bufio.NewScanner(os.Stdin)
	more := in.Scan()
	if !more {
		t.Fatal("missing fork input")
	}
	for more {
		if !t.Run("session", func(t *testing.T) {
			f := open(t, in.Bytes())
			selected, final := false, f.parent
			info := f.inspectPins(selected, final)
			reply := func(v any) {
				data, err := json.Marshal(v)
				must(t, err)
				_, err = fmt.Printf("RPC %s\n", data)
				must(t, err)
			}
			reply(info)

			for {
				more = in.Scan()
				if !more || bytes.HasPrefix(in.Bytes(), []byte("[")) {
					if f.everyBlock && final.Hash() != f.b[len(f.b)-1].Hash() {
						t.Fatal("incomplete finality history")
					}
					return
				}
				switch in.Text() {
				case `"select"`:
					if selected {
						t.Fatal("duplicate selection")
					}
					f.selectB(t)
					selected = true
				case `"finalizeFirst"`, `"finalizeSecond"`, `"finalize"`:
					next := f.b[len(f.b)-1]
					switch in.Text() {
					case `"finalizeFirst"`:
						if len(f.b) != 3 {
							t.Fatal("intermediate finality requires a three-block branch")
						}
						next = f.b[0]
					case `"finalizeSecond"`:
						if !f.everyBlock || len(f.b) != 3 {
							t.Fatal("unexpected second finalization")
						}
						next = f.b[1]
					}
					if !selected || next.NumberU64() <= final.NumberU64() ||
						(f.everyBlock && next.NumberU64() != final.NumberU64()+1) {
						t.Fatal("finality must advance on the selected branch")
					}
					f.chain.SetFinalized(next.Header())
					final = next
				default:
					reply(f.call(t, in.Bytes()))
					continue
				}
				if !reflect.DeepEqual(f.inspectPins(selected, final), info) {
					t.Fatal("branch records changed")
				}
				reply(true)
			}
		}) {
			return
		}
	}
	must(t, in.Err())
}
