package main

import (
	"bytes"
	"encoding/json"
	"fmt"
	"maps"
	"os"
	"slices"
	"strings"
	"testing"
	"time"

	dbm "github.com/cometbft/cometbft-db"
	abcicli "github.com/cometbft/cometbft/abci/client"
	abci "github.com/cometbft/cometbft/abci/types"
	"github.com/cometbft/cometbft/crypto/secp256k1eth"
	"github.com/cometbft/cometbft/libs/log"
	"github.com/cometbft/cometbft/mempool"
	cmtstore "github.com/cometbft/cometbft/proto/tendermint/store"
	cmtproto "github.com/cometbft/cometbft/proto/tendermint/types"
	"github.com/cometbft/cometbft/proxy"
	sm "github.com/cometbft/cometbft/state"
	"github.com/cometbft/cometbft/store"
	"github.com/cometbft/cometbft/types"
)

// Independent seed-to-power maps. A candidate and the fallback list can
// produce the same validator set, so observe the source separately.
var rotationGroups = []map[byte]int64{
	{1: 1}, // prefix
	{5: 1, 6: 1, 7: 1},
	{11: 5, 12: 7},
	{13: 4, 14: 6, 15: 8},
	{5: 1, 6: 4, 11: 7},
}

func rotationKey(seed byte) secp256k1eth.PrivKey {
	return secp256k1eth.PrivKey{31: seed + 1}
}

func rotationSet(tag int64) *types.ValidatorSet {
	var vals []*types.Validator
	for seed, power := range rotationGroups[tag] {
		vals = append(vals, types.NewValidator(rotationKey(seed).PubKey(), power))
	}
	return types.NewValidatorSet(vals)
}

func rotationSeed(t *testing.T, val *types.Validator) byte {
	t.Helper()
	for _, group := range rotationGroups {
		for seed := range group {
			pub := rotationKey(seed).PubKey()
			if pub.Equals(val.PubKey) && bytes.Equal(pub.Address(), val.Address) {
				return seed
			}
		}
	}
	t.Fatalf("unknown validator %X", val.Address)
	return 0
}

func rotationPowers(t *testing.T, vals []*types.Validator) map[byte]int64 {
	t.Helper()
	powers := make(map[byte]int64)
	for _, val := range vals {
		seed := rotationSeed(t, val)
		if _, found := powers[seed]; found {
			t.Fatalf("duplicate validator %X", val.Address)
		}
		powers[seed] = val.VotingPower
	}
	return powers
}

func rotationTag(t *testing.T, vals *types.ValidatorSet) int64 {
	t.Helper()
	powers := rotationPowers(t, vals.Validators)
	for tag, group := range rotationGroups {
		if maps.Equal(group, powers) {
			return int64(tag)
		}
	}
	t.Fatalf("unexpected validator powers %v", powers)
	return -1
}

// Both families enter at model height 43. The snapshot paths use actual
// Comet heights 127..138, including the absolute staking boundary at 128.
type rotationPlan struct {
	mode, path, initial, offset, end int64
	cut, marker                      int64
	afterCommit                      bool
}

func planRotation(mode int64) rotationPlan {
	p := rotationPlan{mode: mode, path: mode, initial: 1, offset: 39, end: 49, marker: 50}
	if mode < 7 {
		if mode >= 5 {
			p.cut, p.afterCommit = 45, mode == 6
		}
		return p
	}
	// Repeat the same four snapshot paths with each Commit interruption.
	p = rotationPlan{mode: mode, path: 7 + (mode-7)%4, initial: 124, offset: -83, end: 55, marker: 59}
	switch {
	case mode >= 19:
		p.cut, p.afterCommit = 54, mode >= 23
	case mode >= 11:
		p.cut, p.afterCommit = 45, mode >= 15
	}
	return p
}

func (p rotationPlan) schedule() []int64 {
	var steps []int64
	for step := int64(44); step <= p.end; step++ {
		if step == p.cut {
			steps = append(steps, p.marker)
		}
		steps = append(steps, step)
		switch step {
		case 53:
			steps = append(steps, 56, 57, 58)
		case 54:
			steps = append(steps, 60, 61, 62)
		}
	}
	return steps
}

func (p rotationPlan) expected(height int64) int64 {
	switch {
	case height == 43:
		return 0
	case height <= 45 || p.path >= 7 && height == 46:
		return 2
	case height == 46:
		return 3
	case p.path == 2 && height >= 49:
		return 2
	case p.path == 3 && height >= 48:
		return 4
	case p.path == 8 && height >= 48, p.path == 9 && height >= 49,
		p.path == 10 && (height == 48 || height >= 50):
		return 3
	default:
		return 1
	}
}

// Sign in Comet's validator-index order. Keep adding votes after crossing
// the threshold so every signature participates in the next LastCommit.
func rotationVotes(t *testing.T, chain string, height int64, id types.BlockID, when time.Time, vals *types.ValidatorSet) (*types.ExtendedCommit, int64) {
	t.Helper()
	votes := types.NewVoteSet(chain, height, 0, cmtproto.PrecommitType, vals)
	var signed, quorum int64
	for i, val := range vals.Validators {
		if i > 0 && vals.Validators[i-1].VotingPower < val.VotingPower {
			t.Fatal("validators not ordered by descending power")
		}
		vote := &types.Vote{Type: cmtproto.PrecommitType, Height: height, BlockID: id,
			Timestamp: when, ValidatorAddress: val.Address, ValidatorIndex: int32(i)}
		key := rotationKey(rotationSeed(t, val))
		sig, err := key.Sign(types.VoteSignBytes(chain, vote.ToProto()))
		check(t, err)
		vote.Signature = sig
		added, err := votes.AddVote(vote)
		check(t, err)
		signed += val.VotingPower
		majority := votes.HasTwoThirdsMajority()
		if !added || majority != (signed*3 > vals.TotalVotingPower()*2) {
			t.Fatalf("unexpected precommit result at %d, power %d/%d", height, signed, vals.TotalVotingPower())
		}
		if majority && quorum == 0 {
			quorum = signed
		}
	}
	if !votes.HasAll() || quorum == 0 {
		t.Fatalf("incomplete vote set at %d", height)
	}
	seen := votes.MakeExtendedCommit(types.ABCIParams{})
	check(t, vals.VerifyCommit(chain, id, height, seen.ToCommit()))
	return seen, quorum
}

func (p rotationPlan) tags(t *testing.T, states sm.Store, s sm.State) [3]int64 {
	t.Helper()
	var tags [3]int64
	for i, set := range []*types.ValidatorSet{s.LastValidators, s.Validators, s.NextValidators} {
		height := s.LastBlockHeight + int64(i)
		saved, err := states.LoadValidators(height)
		check(t, err)
		tags[i] = rotationTag(t, set)
		if tags[i] != p.expected(height+p.offset) || rotationTag(t, saved) != tags[i] {
			t.Fatalf("unexpected committee for %d after block %d", height+p.offset, s.LastBlockHeight+p.offset)
		}
	}
	return tags
}

func rotationUpdates(t *testing.T, reply *abci.ResponseFinalizeBlock, next, after int64) int64 {
	t.Helper()
	// A key retained with the same power must not appear in the delta.
	before, target := rotationGroups[next], rotationGroups[after]
	delta := make(map[byte]int64)
	for seed, power := range target {
		if power != before[seed] {
			delta[seed] = power
		}
	}
	for seed := range before {
		if target[seed] == 0 {
			delta[seed] = 0
		}
	}
	updates, err := types.PB2TM.ValidatorUpdates(reply.ValidatorUpdates)
	check(t, err)
	if got := rotationPowers(t, updates); !maps.Equal(got, delta) {
		t.Fatalf("updates for groups %d -> %d: got %v, want %v", next, after, got, delta)
	}
	return int64(len(updates))
}

// Check both the indexed response and the last-response key used by the
// handshaker when the app committed before Comet saved its state.
func rotationSaved(t *testing.T, states sm.Store, height int64) (*abci.ResponseFinalizeBlock, []byte) {
	t.Helper()
	reply, err := states.LoadFinalizeBlockResponse(height)
	check(t, err)
	if len(reply.AppHash) != 32 || len(reply.TxResults) != 1 || reply.TxResults[0].Code != 0 {
		t.Fatalf("invalid saved FinalizeBlock response at %d", height)
	}
	raw, err := reply.Marshal()
	check(t, err)
	last, err := states.LoadLastFinalizeBlockResponse(height)
	check(t, err)
	data, err := last.Marshal()
	check(t, err)
	if !bytes.Equal(raw, data) {
		t.Fatalf("saved response keys disagree at %d", height)
	}
	return reply, raw
}

// Keep the two height domains separate. The ABCI app reports absolute
// heights. Compare the committed start, checkpoint and L1 pin even when
// shifting any one of them would still allow the same votes.
type rotationObservation struct {
	Source, Start, Checkpoint, Pin, Limit int64
	Included, Final, Matched              int64
}

type rotationRow [17]int64

func (p rotationPlan) fields(row rotationRow, obs rotationObservation, peer, blocked int64) []int64 {
	if p.mode < 7 {
		return row[:]
	}
	return append(row[:], obs.Included, obs.Final, obs.Matched, peer, blocked)
}

func (p rotationPlan) observe(t *testing.T, echo func(string) string) rotationObservation {
	t.Helper()
	var obs rotationObservation
	check(t, json.Unmarshal([]byte(echo("observation")), &obs))
	obs.Start += p.offset
	obs.Checkpoint += p.offset
	obs.Pin += 35
	if p.mode >= 7 {
		obs.Included += p.offset
		obs.Final += p.offset
		obs.Matched += p.offset
	}
	return obs
}

// On a pre-Commit interruption the app still uses the previous anchor,
// while the trust worker has already matched the new checkpoint.
func (p rotationPlan) checkObservation(t *testing.T, obs rotationObservation, app, decided int64) {
	t.Helper()
	source := int64(2)
	if p.expected(app+2) == 1 && !(p.mode == 4 && app >= 46) {
		source = 1
	}
	if obs.Source != source {
		t.Fatalf("wrong signer source %d at %d", obs.Source, app)
	}
	if p.mode < 7 {
		return
	}
	checkpoint, pin := int64(41), int64(101)
	switch app {
	case 54:
		checkpoint, pin = 42, 103
	case 55:
		checkpoint, pin = 43, 104
	}
	target := max(int64(41), decided-12)
	if obs.Start != 40 || obs.Limit != 12 || obs.Checkpoint != checkpoint || obs.Pin != pin ||
		obs.Included != target || obs.Final != target || obs.Matched != target {
		t.Fatalf("unexpected checkpoint at app %d, decision %d: %+v", app, decided, obs)
	}
}

// Both cuts leave the same block and validator updates on disk. Only Info
// distinguishes the real replay from Comet's local saved-response replay.
func (p rotationPlan) replay(t *testing.T, quorum int64, r *stockReplay, before sm.State, echo func(string) string) ([]int64, int64) {
	t.Helper()
	h := before.LastBlockHeight + 1
	step := h + p.offset
	reply, raw := rotationSaved(t, r.states, h)
	r.hashes[h] = reply.AppHash
	block := r.store.LoadBlock(h)
	if step != p.cut || r.store.Height() != h || block == nil || !block.HashesTo(r.ids[h].Hash) ||
		!block.LastBlockID.Equals(before.LastBlockID) || !bytes.Equal(block.AppHash, before.AppHash) ||
		!before.Equals(r.state(t)) || bytes.Equal(reply.AppHash, before.AppHash) {
		t.Fatalf("interruption must preserve state %d and block %d", h-1, h)
	}
	if echo("reopen") != "reopen" {
		t.Fatal("reopen not acknowledged")
	}
	initial, wantCalls := h-1, "1"
	if p.afterCommit {
		initial, wantCalls = h, "0"
	}
	app := r.info(t, initial) + p.offset
	obs := p.observe(t, echo)
	p.checkObservation(t, obs, app, step)
	cut := r.state(t)
	tags := p.tags(t, r.states, cut)
	updates := rotationUpdates(t, reply, tags[2], p.expected(step+2))
	row := rotationRow{p.mode, p.marker, app, cut.LastBlockHeight + p.offset, tags[0], tags[1], tags[2],
		obs.Source, updates, cut.LastHeightValidatorsChanged + p.offset, quorum, cut.Validators.TotalVotingPower(), 0,
		obs.Start, obs.Checkpoint, obs.Pin, obs.Limit}

	r.runHandshake(t, initial, 1)
	calls := echo("calls")
	if calls != wantCalls {
		t.Fatalf("expected %s FinalizeBlock calls during replay, got %q", wantCalls, calls)
	}
	_, recovered := rotationSaved(t, r.states, h)
	if !bytes.Equal(raw, recovered) || r.state(t).LastBlockHeight != h {
		t.Fatalf("handshake failed to recover height %d with the original response", h)
	}
	return p.fields(row, obs, 0, 0), int64(calls[0] - '0')
}

func TestEtnaRotation(t *testing.T) {
	path := os.Getenv("ETNA_ROTATION_INPUT")
	if path == "" {
		t.Skip("requires the Rust rotation fixture")
	}
	raw, err := os.ReadFile(path)
	check(t, err)
	var input struct {
		Mode, Time           int64
		Steps                []int64
		Chain, Socket        string
		ParentHash, ParentID []byte
		Propose128           bool
	}
	check(t, json.Unmarshal(raw, &input))
	plan := planRotation(input.Mode)
	if input.Mode < 1 || input.Mode > 26 || (input.Propose128 && input.Mode < 7) ||
		!slices.Equal(input.Steps, plan.schedule()) ||
		len(input.ParentHash) != 32 || len(input.ParentID) != 32 {
		t.Fatal("invalid rotation fixture")
	}
	client := abcicli.NewSocketClient(input.Socket, true)
	check(t, client.Start())
	defer client.Stop()
	echo := func(message string) string {
		reply, err := client.Echo(t.Context(), message)
		check(t, err)
		return reply.Message
	}
	info := func(s sm.State) int64 {
		reply, err := client.Info(t.Context(), proxy.RequestInfo)
		check(t, err)
		if reply.LastBlockHeight != s.LastBlockHeight || !bytes.Equal(reply.LastBlockAppHash, s.AppHash) {
			t.Fatalf("Info and Comet disagree at %d", s.LastBlockHeight)
		}
		return reply.LastBlockHeight + plan.offset
	}

	// Only the parent hashes are available at the cut. Use a symbolic part
	// set there, then compute every following block ID from its real parts.
	states := sm.NewStore(dbm.NewMemDB(), sm.StoreOptions{})
	defer states.Close()
	db := dbm.NewMemDB()
	parent := 43 - plan.offset
	store.SaveBlockStoreState(&cmtstore.BlockStoreState{Base: parent, Height: parent}, db)
	blocks := store.NewBlockStore(db)
	defer blocks.Close()
	params := types.DefaultConsensusParams()
	params.Validator.PubKeyTypes = []string{secp256k1eth.KeyType}
	first := time.Unix(input.Time, 0).UTC()
	vals := rotationSet(2)
	s := sm.State{
		Version: sm.InitStateVersion, ChainID: input.Chain, InitialHeight: plan.initial, LastBlockHeight: parent,
		LastBlockID:   types.BlockID{Hash: input.ParentID, PartSetHeader: types.PartSetHeader{Total: 1, Hash: make([]byte, 32)}},
		LastBlockTime: first.Add(-2 * time.Second), AppHash: input.ParentHash,
		LastResultsHash: sm.TxResultsHash([]*abci.ExecTxResult{{}}),
		LastValidators:  rotationSet(0), Validators: vals, NextValidators: vals.CopyIncrementProposerPriority(1),
		LastHeightValidatorsChanged: parent + 1, ConsensusParams: *params, LastHeightConsensusParamsChanged: parent + 1,
	}
	check(t, states.Bootstrap(s))
	info(s)
	conn := proxy.NewAppConnConsensus(client, proxy.NopMetrics())
	newExecutor := func(c proxy.AppConnConsensus) *sm.BlockExecutor {
		return sm.NewBlockExecutor(states, log.NewNopLogger(), c, &mempool.NopMempool{}, sm.EmptyEvidencePool{}, blocks)
	}
	exec := newExecutor(conn)
	last, _ := rotationVotes(t, s.ChainID, parent, s.LastBlockID, first, s.LastValidators)
	var rows [][]int64
	for step := int64(44); step <= plan.end; step++ {
		h := step - plan.offset
		proposer := s.Validators.GetProposer().Address
		var block *types.Block
		if step == 45 && !input.Propose128 {
			// Deliver an already decided peer block without a local verdict.
			var tx []byte
			check(t, json.Unmarshal([]byte(echo("cold")), &tx))
			block, err = s.MakeBlock(h, []types.Tx{tx}, last.ToCommit(), nil, proposer)
			check(t, err)
		} else {
			if step == 44 {
				empty, err := exec.CreateProposalBlock(t.Context(), h, s, last, proposer)
				check(t, err)
				if len(empty.Txs) != 0 || echo("supply") != "supply" {
					t.Fatal("expected placeholder before supplying keys")
				}
			}
			block, err = exec.CreateProposalBlock(t.Context(), h, s, last, proposer)
			check(t, err)
			accepted, err := exec.ProcessProposal(block, s)
			check(t, err)
			if !accepted {
				t.Fatalf("proposal %d rejected", step)
			}
		}
		check(t, exec.ValidateBlock(s, block))
		if len(block.Txs) != 1 || !bytes.Equal(block.ProposerAddress, proposer) ||
			!block.Time.Equal(s.LastBlockTime.Add(2*time.Second)) {
			t.Fatalf("wrong transaction count, proposer or timestamp at %d", step)
		}
		parts, err := block.MakePartSet(types.BlockPartSizeBytes)
		check(t, err)
		id := types.BlockID{Hash: block.Hash(), PartSetHeader: parts.Header()}
		seen, quorum := rotationVotes(t, s.ChainID, h, id, block.Time.Add(2*time.Second), s.Validators)
		commit := seen.ToCommit()
		if !bytes.Equal(s.LastValidators.Hash(), s.Validators.Hash()) && s.LastValidators.VerifyCommit(s.ChainID, id, h, commit) == nil {
			t.Fatalf("previous committee verified the new commit at %d", step)
		}
		blocks.SaveBlock(block, parts, commit)
		changed := s.LastHeightValidatorsChanged
		var calls int64
		if step == plan.cut {
			cut := &cutCommit{AppConnConsensus: conn, after: plan.afterCommit}
			_, applyErr := newExecutor(cut).ApplyBlock(s, id, block)
			if !cut.reached || applyErr == nil || !strings.Contains(applyErr.Error(), interruptedCommit.Error()) {
				t.Fatalf("expected interrupted Commit at %d: %v", h, applyErr)
			}
			r := &stockReplay{
				client: client, states: states, store: blocks,
				hello:  handshakeQuery{AppConnQuery: proxy.NewAppConnQuery(client, proxy.NopMetrics())},
				ids:    map[int64]types.BlockID{h - 1: s.LastBlockID, h: id},
				hashes: map[int64][]byte{h - 1: s.AppHash},
			}
			row, observed := plan.replay(t, quorum, r, s, echo)
			rows = append(rows, row)
			calls = observed
			s = r.state(t)
			exec = newExecutor(conn)
		} else {
			applied, err := exec.ApplyBlock(s, id, block)
			check(t, err)
			s, err = states.Load()
			check(t, err)
			if !applied.Equals(s) {
				t.Fatalf("stored state disagrees with ApplyBlock at %d", step)
			}
		}
		if s.LastBlockHeight != h || !s.LastBlockID.Equals(id) || blocks.Height() != h {
			t.Fatalf("unexpected stored block at %d", step)
		}
		tags := plan.tags(t, states, s)
		meta := blocks.LoadBlockMeta(h)
		if meta == nil || !meta.BlockID.Equals(id) || !bytes.Equal(meta.Header.ValidatorsHash, s.LastValidators.Hash()) ||
			!bytes.Equal(meta.Header.NextValidatorsHash, s.Validators.Hash()) {
			t.Fatalf("stored header does not match validator sets at %d", step)
		}
		check(t, s.LastValidators.VerifyCommit(s.ChainID, id, h, blocks.LoadSeenCommit(h)))
		reply, _ := rotationSaved(t, states, h)
		if !bytes.Equal(reply.AppHash, s.AppHash) || !bytes.Equal(sm.TxResultsHash(reply.TxResults), s.LastResultsHash) {
			t.Fatalf("saved response and state disagree at %d", step)
		}
		updates := rotationUpdates(t, reply, tags[1], tags[2])
		if updates > 0 {
			changed = h + 2
		}
		if s.LastHeightValidatorsChanged != changed {
			t.Fatalf("wrong validator change height at %d", step)
		}
		appHeight := info(s)
		obs := plan.observe(t, echo)
		plan.checkObservation(t, obs, appHeight, step)
		row := rotationRow{input.Mode, step, appHeight, s.LastBlockHeight + plan.offset, tags[0], tags[1], tags[2],
			obs.Source, updates, s.LastHeightValidatorsChanged + plan.offset, quorum, s.LastValidators.TotalVotingPower(), calls,
			obs.Start, obs.Checkpoint, obs.Pin, obs.Limit}
		if step == 44 {
			if echo("restart") != "restart" {
				t.Fatal("restart not acknowledged")
			}
			info(s)
		}
		last = seen
		if step < 53 {
			rows = append(rows, plan.fields(row, obs, 0, 0))
			continue
		}
		// Each checkpoint opens exactly one slot. Measure a blocked proposal
		// only at the limit and after inclusion, never between finality and match.
		want := obs
		sample := func(action string, peer int64, probe bool) {
			t.Helper()
			var blocked int64
			if probe {
				empty, err := exec.CreateProposalBlock(t.Context(), h+1, s, last, s.Validators.GetProposer().Address)
				check(t, err)
				if empty.Height != h+1 || len(empty.Txs) != 0 {
					t.Fatalf("expected an empty proposal at %d", h+1)
				}
				blocked = 1
			}
			stored, err := states.Load()
			check(t, err)
			if !s.Equals(stored) || blocks.Height() != h || info(stored) != appHeight {
				t.Fatalf("committed state changed during %s", action)
			}
			current := plan.observe(t, echo)
			if current != want {
				t.Fatalf("unexpected observation after %s: got %+v, want %+v", action, current, want)
			}
			rows = append(rows, plan.fields(row, current, peer, blocked))
		}
		sample("proposal", 0, true)
		if step >= 54 {
			fmt.Printf("APPHASH %d %x\n", h, []byte(s.AppHash))
		}
		if step == plan.end {
			continue
		}
		// Count replay calls only on the recovered block's step.
		row[12] = 0
		for i, command := range []string{"include", "finalize", "match"} {
			var peer int64
			check(t, json.Unmarshal([]byte(echo(command)), &peer))
			if peer != [...]int64{2, 1, 0}[i] {
				t.Fatalf("unexpected peer result after %s: %d", command, peer)
			}
			switch command {
			case "include":
				want.Included++
			case "finalize":
				want.Final++
			case "match":
				want.Matched++
			}
			row[1] = 56 + (step-53)*4 + int64(i)
			sample(command, peer, command == "include")
		}
	}
	output, err := json.Marshal(rows)
	check(t, err)
	fmt.Printf("ETNA %s\n", output)
}
