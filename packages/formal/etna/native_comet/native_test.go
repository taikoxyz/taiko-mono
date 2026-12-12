package native_comet

import (
	"bytes"
	"encoding/hex"
	"fmt"
	"maps"
	"testing"
	"time"

	abci "github.com/cometbft/cometbft/abci/types"
	"github.com/cometbft/cometbft/crypto/ed25519"
	"github.com/cometbft/cometbft/state"
	"github.com/cometbft/cometbft/types"
)

// Compressed Ed25519 public points: the base point, its negation, its double
// and the negation of its double. The fixtures use only public bytes.
const (
	pointA = "5866666666666666666666666666666666666666666666666666666666666666"
	pointB = "58666666666666666666666666666666666666666666666666666666666666e6"
	pointC = "c9a3f86aae465f0e56513864510f3997561fa2c9e85ea21dc2292309f3cd6022"
	pointD = "c9a3f86aae465f0e56513864510f3997561fa2c9e85ea21dc2292309f3cd60a2"
)

type members map[string]int64

func publicPoint(t *testing.T, encoded string) ed25519.PubKey {
	t.Helper()
	raw, err := hex.DecodeString(encoded)
	if err != nil || len(raw) != ed25519.PubKeySize {
		t.Fatalf("invalid public point %q: %v", encoded, err)
	}
	return ed25519.PubKey(raw)
}

func timestamp(seconds int64) time.Time {
	return time.Unix(seconds, 0).UTC()
}

func genesis(t *testing.T, height int64, powers members) state.State {
	t.Helper()
	var validators []types.GenesisValidator
	for point, power := range powers {
		validators = append(validators, types.GenesisValidator{
			PubKey: publicPoint(t, point),
			Power:  power,
		})
	}
	s, err := state.MakeGenesisState(&types.GenesisDoc{
		ChainID:       "etna-native-public",
		InitialHeight: height,
		GenesisTime:   timestamp(100),
		Validators:    validators,
	})
	if err != nil {
		t.Fatalf("make genesis state: %v", err)
	}
	return s
}

func transition(t *testing.T, s state.State, id types.BlockID, header *types.Header, updates members) state.State {
	t.Helper()
	var validators []*types.Validator
	for point, power := range updates {
		validators = append(validators, types.NewValidator(publicPoint(t, point), power))
	}
	next, err := state.EtnaNativeUpdateState(s, id, header, &abci.ResponseFinalizeBlock{}, validators)
	if err != nil {
		t.Fatalf("upstream updateState at height %d: %v", header.Height, err)
	}
	return next
}

func assertMembers(t *testing.T, height int64, stage string, set *types.ValidatorSet, want members) {
	t.Helper()
	got := make(members)
	for _, validator := range set.Validators {
		got[hex.EncodeToString(validator.PubKey.Bytes())] = validator.VotingPower
	}
	if len(set.Validators) != len(want) || !maps.Equal(got, want) {
		t.Fatalf("validator activation: after height %d %s got %v (%d members), want %v",
			height, stage, got, len(set.Validators), want)
	}
}

func TestValidatorUpdateDelay(t *testing.T) {
	initial := members{pointA: 3, pointB: 2}
	replaced := members{pointA: 3, pointC: 4}
	increased := members{pointA: 5, pointB: 2}
	adjacent := members{pointA: 5, pointC: 4}
	type step struct {
		height, changed     int64
		updates             members
		last, current, next members
	}
	programs := [][]step{
		{
			{1, 1, nil, initial, initial, initial},
			{2, 4, members{pointB: 0, pointC: 4}, initial, initial, replaced},
			{3, 4, nil, initial, replaced, replaced},
			{4, 4, nil, replaced, replaced, replaced},
		},
		{
			{11, 13, members{pointA: 5}, initial, initial, increased},
			{12, 14, members{pointB: 0, pointC: 4}, initial, increased, adjacent},
			{13, 14, nil, increased, adjacent, adjacent},
			{14, 14, nil, adjacent, adjacent, adjacent},
		},
	}
	for _, program := range programs {
		start := program[0].height
		s := genesis(t, start, initial)
		for _, row := range program {
			header := &types.Header{Height: row.height, Time: timestamp(101)}
			s = transition(t, s, types.BlockID{}, header, row.updates)
			if s.LastBlockHeight != row.height || s.InitialHeight != start {
				t.Fatalf("height after transition got %d (initial %d), want %d (initial %d)",
					s.LastBlockHeight, s.InitialHeight, row.height, start)
			}
			assertMembers(t, row.height, "last", s.LastValidators, row.last)
			assertMembers(t, row.height, "current", s.Validators, row.current)
			assertMembers(t, row.height, "next", s.NextValidators, row.next)
			if s.LastHeightValidatorsChanged != row.changed {
				t.Fatalf("last validator change height after %d got %d, want %d",
					row.height, s.LastHeightValidatorsChanged, row.changed)
			}
			t.Logf("height %d: last/current/next public members and powers matched, change height %d",
				row.height, s.LastHeightValidatorsChanged)
		}
	}
}

func medianState(t *testing.T, powers members) state.State {
	t.Helper()
	s := genesis(t, 1, powers)
	id := types.BlockID{
		Hash: bytes.Repeat([]byte{1}, 32),
		PartSetHeader: types.PartSetHeader{
			Total: 1,
			Hash:  bytes.Repeat([]byte{2}, 32),
		},
	}
	header := &types.Header{Height: 1, Time: timestamp(100)}
	return transition(t, s, id, header, nil)
}

func vote(t *testing.T, flag types.BlockIDFlag, point string, seconds int64) types.CommitSig {
	t.Helper()
	return types.CommitSig{
		BlockIDFlag:      flag,
		ValidatorAddress: publicPoint(t, point).Address(),
		Timestamp:        timestamp(seconds),
		// ValidateBasic requires a non-empty field. No signature is produced.
		Signature: []byte{1},
	}
}

func medianCommit(t *testing.T, s state.State, otherVotes ...types.CommitSig) *types.Commit {
	t.Helper()
	votes := []types.CommitSig{
		vote(t, types.BlockIDFlagCommit, pointA, 110),
		vote(t, types.BlockIDFlagCommit, pointB, 120),
	}
	return &types.Commit{
		Height:     1,
		BlockID:    s.LastBlockID,
		Signatures: append(votes, otherVotes...),
	}
}

func propose(t *testing.T, s state.State, commit *types.Commit) *types.Block {
	t.Helper()
	block, err := s.MakeBlock(2, nil, commit, nil, publicPoint(t, pointA).Address())
	if err != nil {
		t.Fatalf("upstream MakeBlock: %v", err)
	}
	return block
}

func assertMedianTimes(t *testing.T, s state.State, commit *types.Commit) {
	t.Helper()
	strict, err := state.MedianTime(commit, s.LastValidators)
	if err != nil || !strict.Equal(timestamp(120)) {
		t.Fatalf("strict median got %v, %v; want 120 seconds since epoch", strict, err)
	}
	legacy, err := state.MedianTimeLegacy(commit, s.LastValidators)
	if err != nil || !legacy.Equal(timestamp(110)) {
		t.Fatalf("legacy median got %v, %v; want 110 seconds since epoch", legacy, err)
	}
	t.Logf("strict median %s and legacy median %s", strict, legacy)
}

func TestStrictMedianProposal(t *testing.T) {
	s := medianState(t, members{pointA: 3, pointB: 3})
	commit := medianCommit(t, s)
	assertMedianTimes(t, s, commit)

	block := propose(t, s, commit)
	if !block.Time.Equal(timestamp(120)) {
		t.Fatalf("strict proposal median: got %v, want %v", block.Time, timestamp(120))
	}
	t.Logf("proposed time %s", block.Time)
}

func TestCompatibleMedianValidation(t *testing.T) {
	s := medianState(t, members{pointA: 3, pointB: 3})
	commit := medianCommit(t, s)

	strict := propose(t, s, commit)
	strict.Time = timestamp(120)
	if err := state.EtnaNativeValidateUnsignedBlock(s, strict); err != nil {
		t.Fatalf("strict block validation: %v", err)
	}
	legacy := propose(t, s, commit)
	legacy.Time = timestamp(110)
	if err := state.EtnaNativeValidateUnsignedBlock(s, legacy); err != nil {
		t.Fatalf("legacy block validation: %v", err)
	}
	other := propose(t, s, commit)
	other.Time = timestamp(115)
	want := fmt.Sprintf("invalid block time. Expected %v, got %v", timestamp(120), timestamp(115))
	if err := state.EtnaNativeValidateUnsignedBlock(s, other); err == nil || err.Error() != want {
		t.Fatalf("third block time validation got %v, want %q", err, want)
	}
	t.Logf("unsigned validation accepted times %s and %s, rejected %s: %s",
		strict.Time, legacy.Time, other.Time, want)
}

func TestMedianExcludesNonCommitVotes(t *testing.T) {
	s := medianState(t, members{pointA: 3, pointB: 3, pointC: 100, pointD: 101})
	commit := medianCommit(t, s, vote(t, types.BlockIDFlagNil, pointC, 105), types.NewCommitSigAbsent())
	if err := commit.ValidateBasic(); err != nil {
		t.Fatalf("invalid unsigned commit fixture: %v", err)
	}
	assertMedianTimes(t, s, commit)
}
