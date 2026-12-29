package main

import (
	"bytes"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"

	dbm "github.com/cometbft/cometbft-db"
	abcicli "github.com/cometbft/cometbft/abci/client"
	"github.com/cometbft/cometbft/consensus"
	"github.com/cometbft/cometbft/libs/log"
	"github.com/cometbft/cometbft/mempool"
	"github.com/cometbft/cometbft/privval"
	cmtproto "github.com/cometbft/cometbft/proto/tendermint/types"
	"github.com/cometbft/cometbft/proxy"
	sm "github.com/cometbft/cometbft/state"
	"github.com/cometbft/cometbft/store"
	"github.com/cometbft/cometbft/types"
)

// Keep Comet and FilePV alive over the ABCI app restart. Query the launcher
// against live status, and record signed votes separately from key admission.
func TestEtnaUnzenStart(t *testing.T) {
	path := os.Getenv("ETNA_UNZEN_INPUT")
	if path == "" {
		t.Skip("requires the Rust switch fixture")
	}
	var input generationInput
	raw, err := os.ReadFile(path)
	check(t, err)
	check(t, json.Unmarshal(raw, &input))
	doc, err := types.GenesisDocFromFile(input.Genesis)
	check(t, err)
	first := doc.InitialHeight
	if first != 121 || len(doc.AppHash) != 32 || !strings.HasPrefix(input.Socket, "unix://") {
		t.Fatal("invalid switch fixture")
	}
	client := abcicli.NewSocketClient(input.Socket, true)
	check(t, client.Start())
	defer client.Stop()
	r := &stockReplay{
		client: client, hello: handshakeQuery{AppConnQuery: proxy.NewAppConnQuery(client, proxy.NopMetrics())},
		states: sm.NewStore(dbm.NewMemDB(), sm.StoreOptions{}), store: store.NewBlockStore(dbm.NewMemDB()),
		hashes: make(map[int64][]byte), ids: make(map[int64]types.BlockID),
	}
	defer r.states.Close()
	defer r.store.Close()

	dir, states := t.TempDir(), t.TempDir()
	record, key := filepath.Join(dir, "validator-key"), filepath.Join(dir, "key.json")
	privval.NewFilePV(rotationKey(2), key, "").Key.Save()
	check(t, initState([]string{"--sign-state-dir", states, "--chain-id", doc.ChainID}))
	signer, err := loadFixtureSigner(key, states, doc.ChainID)
	check(t, err)
	pv := &generationSigner{FilePV: signer, active: statePath(states, doc.ChainID)}

	var rows [][]int64
	var confirmed int64
	sample := func(event int64, command string) int64 {
		t.Helper()
		reply, err := client.Echo(t.Context(), command)
		check(t, err)
		var app []int64
		check(t, json.Unmarshal([]byte(reply.Message), &app))
		status, err := queryStatus(client)
		check(t, err)
		if len(app) != 8 || status.Head != app[2] || (status.Trust == "ready") != (app[6] == 1) {
			t.Fatalf("inconsistent app observation at step %d: %v %+v", event, app, status)
		}
		gate := int64(0)
		if event <= 4 || event >= 9 {
			gate = 1 + int64(gateCode(t, keyMustWait(client, signer, record), signer.LastSignState.Height))
		}
		saved, _ := readSignState(t, pv.active)
		if r.store.Height() > 0 {
			r.info(t, r.store.Height())
		}
		row := append([]int64{event}, app[:7]...)
		rows = append(rows, append(row, gate, app[7], r.store.Height(), saved.Height, int64(saved.Step), confirmed))
		return gate
	}
	sample(2, "sample")
	sample(3, "missing")
	if sample(4, "retry") != 2 {
		t.Fatal("signer still waiting after both implementation reads")
	}

	genesis, err := sm.MakeGenesisState(doc)
	check(t, err)
	hs := consensus.NewHandshaker(r.states, genesis, r.store, doc)
	check(t, hs.HandshakeWithContext(t.Context(), r))
	r.checkInfo(t, r.hello.initial, 0)
	// Before the first Commit, Info reports no app hash. The handshaker
	// saves InitChain's hash of S at the same Comet height zero.
	r.hashes[0] = doc.AppHash
	s := r.state(t)
	if hs.NBlocks() != 0 || s.LastBlockHeight != 0 || s.InitialHeight != first ||
		s.ChainID != doc.ChainID || !s.LastBlockTime.Equal(doc.GenesisTime) ||
		generationTag(t, s.Validators) != 1 || generationTag(t, s.NextValidators) != 1 {
		t.Fatal("unexpected switch InitChain")
	}
	sample(5, "sample")

	exec := sm.NewBlockExecutor(r.states, log.NewNopLogger(), r.Consensus(), &mempool.NopMempool{}, sm.EmptyEvidencePool{}, r.store)
	last := &types.ExtendedCommit{}
	var firstSaved privval.FilePVLastSignState
	var firstID types.BlockID
	firstValidators := s.Validators.Copy()
	for h := first; h <= first+1; h++ {
		block, err := exec.CreateProposalBlock(t.Context(), h, s, last, s.Validators.GetProposer().Address)
		check(t, err)
		accepted, err := exec.ProcessProposal(block, s)
		check(t, err)
		if !accepted || len(block.Txs) != 1 || (block.LastCommit.Size() == 0) != (h == first) {
			t.Fatalf("unexpected switch proposal at %d", h)
		}
		check(t, exec.ValidateBlock(s, block))
		parts, err := block.MakePartSet(types.BlockPartSizeBytes)
		check(t, err)
		id := types.BlockID{Hash: block.Hash(), PartSetHeader: parts.Header()}
		if h == first {
			index, val := firstValidators.GetByAddress(pv.GetAddress())
			if val == nil {
				t.Fatal("switch signer absent")
			}
			pv.sign(t, s.ChainID, &types.Vote{Type: cmtproto.PrevoteType, Height: h,
				BlockID: id, Timestamp: block.Time, ValidatorAddress: val.Address, ValidatorIndex: index})
			sample(6, "sample")
		}
		last = generationVotes(t, pv, s, block, id, types.BlockIDFlagCommit)
		r.store.SaveBlock(block, parts, last.ToCommit())
		applied, err := exec.ApplyBlock(s, id, block)
		check(t, err)
		reply, _ := rotationSaved(t, r.states, h)
		r.ids[h], r.hashes[h] = id, reply.AppHash
		s = r.state(t)
		if !s.Equals(applied) || s.LastBlockHeight != h || r.store.Height() != h ||
			!bytes.Equal(sm.TxResultsHash(reply.TxResults), s.LastResultsHash) {
			t.Fatalf("inconsistent switch commit at %d", h)
		}
		if h == first {
			firstID = id
			firstSaved, _ = readSignState(t, pv.active)
			sample(7, "sample")
		} else {
			// A seen commit can differ from the one in the successor.
			// Count the first precommit only after the successor is applied.
			commit := r.store.LoadBlock(h).LastCommit
			check(t, firstValidators.VerifyCommit(s.ChainID, firstID, first, commit))
			index, _ := firstValidators.GetByAddress(pv.GetAddress())
			if !bytes.Equal(commit.Signatures[index].Signature, firstSaved.Signature) ||
				!bytes.Equal(commit.VoteSignBytes(s.ChainID, index), firstSaved.SignBytes) {
				t.Fatal("successor does not carry the saved first precommit")
			}
			confirmed = commit.Height
			sample(8, "sample")
		}
	}
	sample(9, "reopen")
	sample(10, "refresh")
	out, err := json.Marshal(rows)
	check(t, err)
	fmt.Printf("COMET %s\n", out)
}
