// Execute owner calls on sibling branches, then finalize only the selected branch.
package pools

import (
	"bytes"
	"encoding/json"
	"math/big"
	"slices"
	"strings"
	"testing"

	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/common/hexutil"
	"github.com/ethereum/go-ethereum/core/types"
	"github.com/ethereum/go-ethereum/crypto"
)

type recoveryPin struct {
	rpcPin
	Time       uint64      `json:"time"`
	Generation uint64      `json:"generation"`
	Nonce      uint64      `json:"nonce"`
	Fallback   common.Hash `json:"fallback"`
	Receipt    uint64      `json:"receipt"` // 0 empty, 1 success, 2 reverted
}

type recoveryInfo struct {
	Inbox  common.Address `json:"inbox"`
	Parent recoveryPin    `json:"parent"`
	A      []recoveryPin  `json:"a"`
	B      []recoveryPin  `json:"b"`
}

const (
	recoverMethod = "recover(uint256,uint256,uint256,uint48)"
	keysMethod    = "setFallbackKeys((uint8,bytes32)[])"
)

func recoveryCall(data []byte) string {
	for _, signature := range []string{
		recoverMethod, keysMethod,
		"invalidateRecoveryNonce(uint256)",
	} {
		if bytes.HasPrefix(data, crypto.Keccak256([]byte(signature))[:4]) {
			return signature
		}
	}
	return ""
}

// The captured landing and the owner's test transactions use the same
// development account. Its transaction nonce advances even on revert.
func recoveryPlan(t *testing.T, raw json.RawMessage, m *capture, winner *types.Transaction) rpcPlan {
	var actions []*string
	must(t, json.Unmarshal(raw, &actions))
	if len(actions) != 3 || slices.Contains(actions, nil) {
		t.Fatal("expected three actions")
	}
	nonce := *m.Nonce
	signer := types.LatestSignerForChainID(winner.ChainId())
	plan := make(rpcPlan, len(actions))
	for i, action := range actions {
		if *action == "" {
			continue
		}
		if *action == "land" {
			if winner.Nonce() != nonce {
				t.Fatal("incorrect branch transaction nonce")
			}
			plan[i] = types.Transactions{winner}
			nonce++
			continue
		}
		calls := strings.Split(*action, "+")
		if len(calls) > 2 {
			t.Fatal("too many owner calls in one block")
		}
		for j, encoded := range calls {
			data, err := hexutil.Decode(encoded)
			must(t, err)
			tx := new(types.Transaction)
			must(t, tx.UnmarshalBinary(data))
			sender, err := types.Sender(signer, tx)
			must(t, err)
			method := recoveryCall(tx.Data())
			if tx.Type() != types.DynamicFeeTxType || tx.ChainId().Cmp(winner.ChainId()) != 0 ||
				sender != m.Address || tx.To() == nil || *tx.To() != m.Inbox || tx.Value().Sign() != 0 ||
				tx.Nonce() != nonce || method == "" {
				t.Fatal("expected owner call to the captured Inbox")
			}
			if len(calls) == 2 && method != [2]string{recoverMethod, keysMethod}[j] {
				t.Fatal("expected recover followed by setFallbackKeys")
			}
			plan[i] = append(plan[i], tx)
			nonce++
		}
	}
	return plan
}

func (f *rpcFork) recoveryPin(t *testing.T, block *types.Block, landed bool, plan types.Transactions) recoveryPin {
	var receipt uint64
	txs, receipts := block.Transactions(), f.chain.GetReceiptsByHash(block.Hash())
	if len(txs) != len(plan) || len(receipts) != len(plan) {
		t.Fatal("wrong number of recovery branch transactions")
	}
	for i, tx := range plan {
		r := receipts[i]
		if txs[i].Hash() != tx.Hash() || r.TxHash != tx.Hash() || r.TransactionIndex != uint(i) || r.BlockHash != block.Hash() ||
			r.BlockNumber == nil || r.BlockNumber.Cmp(block.Number()) != 0 || r.Status > 1 ||
			((len(plan) == 2 || tx.Type() == types.BlobTxType) && r.Status != types.ReceiptStatusSuccessful) {
			t.Fatal("unexpected recovery branch receipt")
		}
		receipt = 2 - r.Status
	}
	view := f.views(t, block)
	number := func(data []byte) uint64 {
		value := new(big.Int).SetBytes(data)
		if !value.IsUint64() {
			t.Fatal("expected bounded Inbox value")
		}
		return value.Uint64()
	}
	c := view("lastCheckpoint()", 64)
	pin := f.landingPin(t, block, number(c[:32]), landed, view)
	if pin.EL != common.BytesToHash(c[32:]) {
		t.Fatal("checkpoint and landing disagree")
	}
	return recoveryPin{
		rpcPin:     pin,
		Time:       block.Time(),
		Generation: number(view("recoveryGeneration()", 32)),
		Nonce:      number(view("recoveryNonce()", 32)),
		Fallback:   common.BytesToHash(view("fallbackKeysHash()", 32)),
		Receipt:    receipt,
	}
}

func TestRecoveryRPC(t *testing.T) {
	serveForks(t, func(t *testing.T, spec []byte) rpcSession {
		var input []json.RawMessage
		must(t, json.Unmarshal(spec, &input))
		if len(input) != 3 || (string(input[0]) != "0" && string(input[0]) != "2") {
			t.Fatal("expected [prefix, branch A actions, branch B actions]")
		}
		var prefix uint64
		must(t, json.Unmarshal(input[0], &prefix))
		var a, b rpcPlan
		f := buildRPC(t, schedule{prefix, 2, 3}, func(m *capture, winner *types.Transaction) (rpcPlan, rpcPlan) {
			a, b = recoveryPlan(t, input[1], m, winner), recoveryPlan(t, input[2], m, winner)
			return a, b
		})
		verify := func(branch types.Blocks, plan rpcPlan, canonical bool) []recoveryPin {
			result := make([]recoveryPin, len(plan))
			previous, landed := f.parent.Hash(), false
			for i, txs := range plan {
				block := f.storedBlock(t, branch[i], previous, i+1, canonical)
				landed = landed || (len(txs) == 1 && txs[0].Type() == types.BlobTxType)
				result[i] = f.recoveryPin(t, block, landed, txs)
				previous = block.Hash()
			}
			return result
		}
		return rpcSession{rpcFork: f, everyBlock: true, inspectPins: func(selected bool, final *types.Block) any {
			f.checkHeads(t, selected, final)
			return recoveryInfo{f.Inbox, f.recoveryPin(t, f.parent, false, nil), verify(f.a, a, !selected), verify(f.b, b, selected)}
		}}
	})
}
