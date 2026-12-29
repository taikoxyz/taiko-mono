package main

import (
	"bytes"
	"encoding/json"
	"fmt"
	"maps"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	dbm "github.com/cometbft/cometbft-db"
	abcicli "github.com/cometbft/cometbft/abci/client"
	"github.com/cometbft/cometbft/consensus"
	cmtjson "github.com/cometbft/cometbft/libs/json"
	"github.com/cometbft/cometbft/libs/log"
	"github.com/cometbft/cometbft/libs/protoio"
	"github.com/cometbft/cometbft/mempool"
	"github.com/cometbft/cometbft/privval"
	cmtproto "github.com/cometbft/cometbft/proto/tendermint/types"
	"github.com/cometbft/cometbft/proxy"
	sm "github.com/cometbft/cometbft/state"
	"github.com/cometbft/cometbft/store"
	"github.com/cometbft/cometbft/types"
)

func generationSeed(t *testing.T, v *types.Validator) byte {
	t.Helper()
	for seed := byte(1); seed <= 6; seed++ {
		pub := rotationKey(seed).PubKey()
		if pub.Equals(v.PubKey) && bytes.Equal(pub.Address(), v.Address) {
			return seed
		}
	}
	t.Fatalf("unknown generation validator %X", v.Address)
	return 0
}

func generationPowers(t *testing.T, vals []*types.Validator) map[byte]int64 {
	t.Helper()
	powers := make(map[byte]int64)
	for _, val := range vals {
		powers[generationSeed(t, val)] = val.VotingPower
	}
	if len(powers) != len(vals) {
		t.Fatal("duplicate generation validator")
	}
	return powers
}

func generationTag(t *testing.T, set *types.ValidatorSet) int64 {
	t.Helper()
	p := generationPowers(t, set.Validators)
	if maps.Equal(p, map[byte]int64{1: 1, 2: 1}) {
		return 1
	}
	if maps.Equal(p, map[byte]int64{2: 1, 6: 1}) {
		return 2
	}
	if (p[5] != 200 && p[5] != 300 && p[5] != 350) ||
		!maps.Equal(p, map[byte]int64{2: 250, 3: 250, 4: 250, 5: p[5]}) {
		t.Fatalf("unexpected generation roster %v", p)
	}
	return p[5]
}

type generationInput struct {
	Mode, Generation                int64
	Socket, Genesis, Home, Previous string
	Unready, Catching               json.RawMessage
}

type generationSigner struct {
	*privval.FilePV
	active, previous string
	original         []byte
}

func readSignState(t *testing.T, path string) (privval.FilePVLastSignState, []byte) {
	t.Helper()
	raw, err := os.ReadFile(path)
	check(t, err)
	var state privval.FilePVLastSignState
	check(t, cmtjson.Unmarshal(raw, &state))
	return state, raw
}

// Each generation runs in a separate process. Only the test key and the
// signing directory survive. The active chain always starts with fresh stores.
func (in generationInput) openSigner(t *testing.T, r *stockReplay, doc *types.GenesisDoc) (*generationSigner, int64, int64, int64) {
	t.Helper()
	dir := filepath.Join(in.Home, "signer")
	states, key := filepath.Join(dir, "states"), filepath.Join(dir, "key.json")
	record := filepath.Join(dir, "validator-key")
	pv := &generationSigner{active: statePath(states, doc.ChainID)}
	head := doc.InitialHeight - 1
	pub := rotationKey(2).PubKey()
	if in.Generation == 0 {
		check(t, os.Mkdir(dir, 0700))
		check(t, os.Mkdir(states, 0700))
		privval.NewFilePV(rotationKey(2), key, "").Key.Save()
	} else {
		// Inspect the old prevote without loading a second signer.
		pv.previous = statePath(states, in.Previous)
		old, raw := readSignState(t, pv.previous)
		var vote cmtproto.CanonicalVote
		check(t, protoio.UnmarshalDelimited(old.SignBytes, &vote))
		if old.Height != head+1 || old.Round != 0 || old.Step != 2 ||
			vote.ChainID != in.Previous || vote.Height != old.Height || vote.Round != 0 ||
			vote.Type != cmtproto.PrevoteType || vote.BlockID == nil ||
			!pub.VerifySignature(old.SignBytes, old.Signature) ||
			mayResume(record, pub.Address().String(), old.Height, head) {
			t.Fatal("expected an undecided old-chain prevote without its owner")
		}
		pv.original = raw
	}
	check(t, initState([]string{"--sign-state-dir", states, "--chain-id", doc.ChainID}))
	signer, err := loadFixtureSigner(key, states, doc.ChainID)
	check(t, err)
	pv.FilePV = signer
	if !signer.Key.PubKey.Equals(pub) || signer.LastSignState.Height != 0 || signer.LastSignState.Step != 0 {
		t.Fatal("unexpected key or nonempty signing state")
	}
	checkStatus := func(raw []byte, phase string) {
		t.Helper()
		var status struct {
			appStatus
			Generation int64
		}
		check(t, json.Unmarshal(raw, &status))
		if status.Head != head || status.Generation != in.Generation || status.Trust != phase {
			t.Fatalf("unexpected pre-handshake status %+v", status)
		}
	}
	checkStatus(in.Unready, "acquiring")
	waiting := admission(t, restartApp{status: in.Unready}, signer, record)
	checkStatus(in.Catching, "catching_up")
	catching := admission(t, restartApp{status: in.Catching}, signer, record)
	checkStatus(r.observe(t, 0, 1), "ready")
	ready := gateCode(t, keyMustWait(r.client, signer, record), signer.LastSignState.Height)
	if waiting != 0 || catching != 0 || ready != 1 || readOwner(t, record, signer.GetAddress().String(), "") != 0 {
		t.Fatalf("unexpected signer admission %d -> %d -> %d", waiting, catching, ready)
	}
	return pv, int64(waiting), int64(catching), int64(ready)
}

func (pv *generationSigner) oldHeight(t *testing.T) int64 {
	t.Helper()
	if pv.previous == "" {
		return 0
	}
	old, raw := readSignState(t, pv.previous)
	if !bytes.Equal(raw, pv.original) {
		t.Fatal("previous generation's signing state changed")
	}
	return old.Height
}

func (pv *generationSigner) sign(t *testing.T, chain string, vote *types.Vote) int64 {
	t.Helper()
	when := vote.Timestamp
	// Use the same FilePV.SignVote adapter as stock consensus with extensions off.
	_, err := types.SignAndCheckVote(vote, pv.FilePV, chain, false)
	check(t, err)
	check(t, vote.Verify(chain, pv.Key.PubKey))
	saved, _ := readSignState(t, pv.active)
	step := int8(3)
	if vote.Type == cmtproto.PrevoteType {
		step = 2
	}
	if saved.Height != vote.Height || saved.Round != 0 || saved.Step != step || !vote.Timestamp.Equal(when) ||
		!bytes.Equal(saved.Signature, vote.Signature) || !bytes.Equal(saved.SignBytes, types.VoteSignBytes(chain, vote.ToProto())) {
		t.Fatalf("saved vote disagrees at height %d step %d", vote.Height, step)
	}
	return saved.Height
}

// A nil precommit has a signature for the empty block ID. An absent vote
// never enters the vote set. Neither contributes power to the decided block.
func generationVotes(t *testing.T, pv *generationSigner, s sm.State, block *types.Block, id types.BlockID, tracked types.BlockIDFlag) *types.ExtendedCommit {
	t.Helper()
	h := block.Height
	votes := types.NewVoteSet(s.ChainID, h, 0, cmtproto.PrecommitType, s.Validators)
	var signed int64
	for i, val := range s.Validators.Validators {
		seed := generationSeed(t, val)
		vote := &types.Vote{Type: cmtproto.PrecommitType, Height: h, BlockID: id,
			Timestamp: block.Time.Add(2 * time.Second), ValidatorIndex: int32(i), ValidatorAddress: val.Address}
		switch {
		case seed == 5 && tracked == types.BlockIDFlagAbsent:
			continue
		case seed == 5 && tracked == types.BlockIDFlagNil:
			vote.BlockID = types.BlockID{}
		default:
			signed += val.VotingPower
		}
		if seed == 2 {
			pv.sign(t, s.ChainID, vote)
		} else {
			sig, err := rotationKey(seed).Sign(types.VoteSignBytes(s.ChainID, vote.ToProto()))
			check(t, err)
			vote.Signature = sig
		}
		added, err := votes.AddVote(vote)
		check(t, err)
		if !added || votes.HasTwoThirdsMajority() != (3*signed > 2*s.Validators.TotalVotingPower()) {
			t.Fatalf("unexpected quorum at %d with power %d", h, signed)
		}
	}
	if majority, ok := votes.TwoThirdsMajority(); !ok || !majority.Equals(id) {
		t.Fatalf("missing block quorum at %d", h)
	}
	seen := votes.MakeExtendedCommit(s.ConsensusParams.ABCI)
	for i, sig := range seen.ExtendedSignatures {
		want := types.BlockIDFlagCommit
		if generationSeed(t, s.Validators.Validators[i]) == 5 {
			want = tracked
		}
		if sig.BlockIDFlag != want {
			t.Fatalf("wrong commit flag for validator %d at %d", i, h)
		}
	}
	return seen
}

func TestEtnaGeneration(t *testing.T) {
	path := os.Getenv("ETNA_GENERATION_INPUT")
	if path == "" {
		t.Skip("requires the Rust generation fixture")
	}
	var input generationInput
	raw, err := os.ReadFile(path)
	check(t, err)
	check(t, json.Unmarshal(raw, &input))
	doc, err := types.GenesisDocFromFile(input.Genesis)
	check(t, err)
	cut := 125 + input.Mode
	if input.Mode == 4 {
		cut = 127
	}
	first, end := int64(121), cut
	if input.Generation == 1 {
		first, end = cut+1, 132
	}
	if input.Mode < 1 || input.Mode > 4 || input.Generation < 0 || input.Generation > 1 ||
		input.Home == "" || (input.Previous == "") != (input.Generation == 0) ||
		input.Previous == doc.ChainID || (input.Previous != "" && filepath.Base(input.Previous) != input.Previous) ||
		doc.InitialHeight != first || len(doc.AppHash) != 32 || !strings.HasPrefix(input.Socket, "unix://") {
		t.Fatal("invalid generation fixture")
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
	pv, waiting, catching, ready := input.openSigner(t, r, doc)
	genesis, err := sm.MakeGenesisState(doc)
	check(t, err)
	hs := consensus.NewHandshaker(r.states, genesis, r.store, doc)
	check(t, hs.HandshakeWithContext(t.Context(), r))
	r.checkInfo(t, r.hello.initial, 0)
	r.hashes[0] = doc.AppHash
	s := r.state(t)
	initial, leaving := int64(1), byte(1)
	if cut == 127 && input.Generation == 1 {
		initial, leaving = 2, 6
	}
	if hs.NBlocks() != 0 || s.LastBlockHeight != 0 || s.InitialHeight != first ||
		s.ChainID != doc.ChainID || !s.LastBlockTime.Equal(doc.GenesisTime) ||
		generationTag(t, s.Validators) != initial || generationTag(t, s.NextValidators) != initial {
		t.Fatal("unexpected generation start")
	}

	exec := sm.NewBlockExecutor(r.states, log.NewNopLogger(), r.Consensus(), &mempool.NopMempool{}, sm.EmptyEvidencePool{}, r.store)
	last := &types.ExtendedCommit{}
	propose := func(h int64) (*types.Block, *types.PartSet, types.BlockID) {
		t.Helper()
		proposer := s.Validators.GetProposer().Address
		block, err := exec.CreateProposalBlock(t.Context(), h, s, last, proposer)
		check(t, err)
		if len(block.Txs) != 1 || (block.LastCommit.Size() == 0) != (h == first) ||
			!block.Time.Equal(doc.GenesisTime.Add(time.Duration(h-first)*2*time.Second)) {
			t.Fatalf("unexpected proposal at %d", h)
		}
		accepted, err := exec.ProcessProposal(block, s)
		check(t, err)
		if !accepted {
			t.Fatalf("proposal rejected at %d", h)
		}
		check(t, exec.ValidateBlock(s, block))
		parts, err := block.MakePartSet(types.BlockPartSizeBytes)
		check(t, err)
		id := types.BlockID{Hash: block.Hash(), PartSetHeader: parts.Header()}
		return block, parts, id
	}
	prevote := func(block *types.Block, id types.BlockID) int64 {
		t.Helper()
		index, val := s.Validators.GetByAddress(pv.GetAddress())
		if val == nil {
			t.Fatal("shared validator absent at the cut")
		}
		return pv.sign(t, s.ChainID, &types.Vote{Type: cmtproto.PrevoteType, Height: block.Height,
			BlockID: id, Timestamp: block.Time, ValidatorAddress: val.Address, ValidatorIndex: index})
	}
	var rows [][]int64
	for h := first; h <= end; h++ {
		state, _ := readSignState(t, pv.active)
		before := state.Height
		if before != s.LastBlockHeight {
			t.Fatalf("unexpected signing height %d before %d", before, h)
		}
		block, parts, id := propose(h)
		if input.Generation == 1 && h == first {
			// Both files must hold a round-zero prevote at c+1 before
			// this generation advances to the precommit.
			prevote(block, id)
			current, _ := readSignState(t, pv.active)
			if current.Height != h || current.Round != 0 || current.Step != 2 || pv.oldHeight(t) != h {
				t.Fatal("expected a prevote in each generation at the same height and round")
			}
		}
		flag := types.BlockIDFlagCommit
		switch h {
		case cut - 2, cut - 1:
			flag = types.BlockIDFlagAbsent
		case cut + 3:
			flag = types.BlockIDFlagAbsent
			if cut == 127 {
				flag = types.BlockIDFlagNil
			}
		}
		last = generationVotes(t, pv, s, block, id, flag)
		r.store.SaveBlock(block, parts, last.ToCommit())
		applied, err := exec.ApplyBlock(s, id, block)
		check(t, err)
		reply, _ := rotationSaved(t, r.states, h)
		r.ids[h], r.hashes[h] = id, reply.AppHash
		s = r.state(t)
		if !s.Equals(applied) || s.LastBlockHeight != h || r.store.Height() != h ||
			!bytes.Equal(sm.TxResultsHash(reply.TxResults), s.LastResultsHash) {
			t.Fatalf("inconsistent committed state at %d", h)
		}
		r.info(t, h)
		commit := r.store.LoadSeenCommit(h)
		check(t, s.LastValidators.VerifyCommit(s.ChainID, id, h, commit))
		index, _ := s.LastValidators.GetByAddress(pv.GetAddress())
		saved, _ := readSignState(t, pv.active)
		if index < 0 || saved.Height != h || !bytes.Equal(commit.Signatures[index].Signature, saved.Signature) ||
			!bytes.Equal(commit.VoteSignBytes(s.ChainID, index), saved.SignBytes) {
			t.Fatalf("stored commit missing the shared validator's precommit at %d", h)
		}

		row := []int64{h}
		for i, set := range []*types.ValidatorSet{s.LastValidators, s.Validators, s.NextValidators} {
			height := h + int64(i)
			saved, err := r.states.LoadValidators(height)
			check(t, err)
			want := int64(200)
			switch {
			case height < first+2:
				want = initial
			case input.Generation == 1 && input.Mode == 4:
				want = 1
			case input.Generation == 1 && input.Mode == 1 && height >= 130:
				want = 350
			case input.Generation == 1:
				want = 300
			}
			tag := generationTag(t, saved)
			if tag != want || generationTag(t, set) != tag {
				t.Fatalf("wrong validator set for %d after %d", height, h)
			}
			row = append(row, tag)
		}
		updates, err := types.PB2TM.ValidatorUpdates(reply.ValidatorUpdates)
		check(t, err)
		want := map[byte]int64{}
		if input.Mode == 4 && input.Generation == 1 && h == first {
			// Only the non-overlapping fallback key changes.
			want = map[byte]int64{6: 0, 1: 1}
		} else if row[2] == initial {
			// Seed 2 stays in the set, with a new weight.
			want = map[byte]int64{leaving: 0, 2: 250, 3: 250, 4: 250, 5: row[3]}
		} else if row[2] != row[3] {
			want[5] = row[3]
		}
		if got := generationPowers(t, updates); !maps.Equal(got, want) {
			t.Fatalf("validator updates at %d: got %v, want %v", h, got, want)
		}
		after := saved.Height
		if h == cut {
			// Leave a real proposal undecided on the old chain at the same
			// height as the new generation's first block.
			next, _, proposal := propose(h + 1)
			after = prevote(next, proposal)
			r.info(t, h)
			if !s.Equals(r.state(t)) || r.store.Height() != h {
				t.Fatal("prevote advanced committed state")
			}
		}
		old := pv.oldHeight(t)
		rows = append(rows, append(row, int64(len(updates)), waiting, catching, ready, before, after, old))
		waiting, catching, ready = 4, 4, 4
	}
	output, err := json.Marshal(rows)
	check(t, err)
	fmt.Printf("COMET %s\n", output)
}
