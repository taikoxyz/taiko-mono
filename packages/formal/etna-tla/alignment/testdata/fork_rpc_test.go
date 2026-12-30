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
	"github.com/ethereum/go-ethereum/core"
	"github.com/ethereum/go-ethereum/core/types"
	"github.com/ethereum/go-ethereum/core/vm"
	"github.com/ethereum/go-ethereum/crypto"
	"github.com/ethereum/go-ethereum/eth"
	"github.com/ethereum/go-ethereum/eth/ethconfig"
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
	root := os.Getenv("ETNA_POOL_FIXTURES")
	if root == "" || len(v) != 4 || slices.Contains(v, nil) || (*v[0] != 0 && *v[0] != 2) ||
		(*v[1] != 1 && *v[1] != 3) || (*v[2] != 1 && *v[2] != 3) || *v[3] > 2 ||
		(*v[3] == 2 && *v[2] != 3) {
		t.Fatal("expected fixture root and valid [prefix, depthA, depthB, landingB]")
	}
	s := schedule{*v[0], 2, *v[1]}
	m, genesis, txs := readCapture(t, filepath.Join(root, fmt.Sprintf("%d-2", s.prefix)), s)

	// Empty data directory, no RPC listeners, no peer discovery or dialing.
	stack, err := node.New(&node.Config{Name: "fork-test", P2P: p2p.Config{NoDiscovery: true, NoDial: true}})
	must(t, err)
	t.Cleanup(func() { must(t, stack.Close()) })
	cfg := ethconfig.Defaults
	cfg.Genesis, cfg.SyncMode, cfg.TxPool.NoLocals = genesis, ethconfig.FullSync, true
	backend, err := eth.New(stack, &cfg)
	must(t, err)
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
	winner := txs[slices.Index(m.Hashes, m.Receipt.TxHash)]
	stage := func(block *types.Block) {
		_, err := chain.InsertBlockWithoutSetHead(t.Context(), block, false)
		must(t, err)
	}
	build := func(depth uint64, id byte, landing uint64) types.Blocks {
		blocks, _ := core.GenerateChain(genesis.Config, parent, engine, source, int(depth), func(i int, b *core.BlockGen) {
			b.SetPoS()
			b.SetParentBeaconRoot(common.Hash{byte(i + 1 + len(prior)), id})
			// The Inbox reads BLOCKHASH. Stage earlier B blocks before
			// executing a delayed landing so its ancestry is available.
			if id == 1 && i > 0 {
				stage(b.PrevBlock(i - 1))
			}
			if uint64(i+1) == landing {
				b.AddTxWithChain(chain, winner.WithoutBlobTxSidecar())
			}
		})
		return blocks
	}
	p := &peer{capture: m, schedule: s, chain: chain, account: genesis.Alloc[m.Address]}
	bLanding := *v[3]
	if bLanding == 2 {
		bLanding = *v[2] // Keep B1 empty and land in the last block.
	}
	f := &rpcFork{p, handler, parent, build(*v[1], 0, 1), nil, bLanding}
	_, err = chain.InsertChain(f.a)
	must(t, err)
	f.b = build(*v[2], 1, bLanding)
	stage(f.b[len(f.b)-1])
	return f
}

// Read the contract directly from the named block's state, independently of RPC.
func (f *rpcFork) pin(t *testing.T, block, landing *types.Block) rpcPin {
	head := block.Header()
	tip := f.inspect(t, head, landing, f.Receipt.TxHash).tip
	state, err := f.chain.StateAt(head.Root)
	must(t, err)
	env := vm.NewEVM(core.NewEVMBlockContext(head, f.chain, &head.Coinbase), state, f.chain.Config(), vm.Config{})
	input := append(crypto.Keccak256([]byte("landings(uint256)"))[:4], new(big.Int).SetUint64(tip).FillBytes(make([]byte, 32))...)
	data, _, err := env.StaticCall(common.Address{}, f.Inbox, input, 2_000_000)
	must(t, err)
	if len(data) != 128 {
		t.Fatal("invalid landing record")
	}
	el, comet := common.BytesToHash(data[64:96]), common.BytesToHash(data[96:])
	expected, parent := *f.PriorCheckpoint, uint64(0)
	if landing != nil {
		expected, parent = f.Checkpoint, f.prefix
	}
	if el != expected || (comet == (common.Hash{})) != (tip == 0) ||
		common.BytesToHash(data[:32]) != common.BigToHash(new(big.Int).SetUint64(parent)) ||
		common.BytesToHash(data[32:64]) != (common.Hash{}) {
		t.Fatal("wrong landing hashes, generation or parent")
	}
	return rpcPin{block.NumberU64(), block.Hash(), tip, el, comet}
}

func (f *rpcFork) info(t *testing.T, selected bool, final *types.Block) rpcInfo {
	if f.chain.CurrentFinalBlock() == nil || f.chain.CurrentFinalBlock().Hash() != final.Hash() ||
		f.chain.GetCanonicalHash(f.Before) != f.parent.Hash() || f.a[0].Hash() == f.b[0].Hash() {
		t.Fatal("wrong common ancestry")
	}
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
			block := f.chain.GetBlockByHash(want.Hash())
			if block == nil || block.ParentHash() != previous || block.NumberU64() != f.Before+uint64(i)+1 ||
				(f.chain.GetCanonicalHash(block.NumberU64()) == block.Hash()) != canonical {
				t.Fatal("wrong branch or canonical block")
			}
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
			if f.chain.CurrentBlock().Hash() != head.Hash() {
				t.Fatal("incorrect canonical head")
			}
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
	case "eth_blockNumber", "eth_getBlockByNumber", "eth_call", "eth_getProof", "debug_getRawHeader":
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
	return bytes.TrimSpace(reply.Body.Bytes())
}

func TestForkRPC(t *testing.T) {
	in := bufio.NewScanner(os.Stdin)
	more := in.Scan()
	if !more {
		t.Fatal("missing fork input")
	}
	for more {
		if !t.Run("session", func(t *testing.T) {
			f := openRPC(t, in.Bytes())
			selected, final := false, f.parent
			info := f.info(t, selected, final)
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
					return
				}
				switch in.Text() {
				case `"select"`:
					if selected {
						t.Fatal("duplicate selection")
					}
					f.selectB(t)
					selected = true
				case `"finalizeFirst"`, `"finalize"`:
					next := f.b[len(f.b)-1]
					if in.Text() == `"finalizeFirst"` {
						if len(f.b) != 3 {
							t.Fatal("intermediate finality requires a three-block branch")
						}
						next = f.b[0]
					}
					if !selected || next.NumberU64() <= final.NumberU64() {
						t.Fatal("finality must advance on the selected branch")
					}
					f.chain.SetFinalized(next.Header())
					final = next
				default:
					reply(f.call(t, in.Bytes()))
					continue
				}
				if !reflect.DeepEqual(f.info(t, selected, final), info) {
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
