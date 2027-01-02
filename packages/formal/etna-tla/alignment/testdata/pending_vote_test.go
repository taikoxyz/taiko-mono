package main

import (
	"bytes"
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/cometbft/cometbft/consensus"
	cstypes "github.com/cometbft/cometbft/consensus/types"
	"github.com/cometbft/cometbft/crypto/secp256k1eth"
	"github.com/cometbft/cometbft/privval"
	walproto "github.com/cometbft/cometbft/proto/tendermint/consensus"
	cmtproto "github.com/cometbft/cometbft/proto/tendermint/types"
	"github.com/cometbft/cometbft/types"
)

func TestPendingVote(t *testing.T) {
	for _, tc := range []struct {
		name  string
		valid bool
	}{
		{"block", true}, {"nil", true}, {"initial", true}, {"replayed", true}, {"next round", true},
		{"wrong chain", false}, {"wrong marker", false}, {"later marker", false},
		{"peer only", false}, {"wrong validator", false}, {"wrong round", false},
		{"changed signature", false}, {"changed timestamp", false}, {"conflict", false},
		{"missing state", false}, {"corrupt state", false}, {"truncated WAL", false},
		{"precommit", false}, {"missing round", false}, {"before marker", false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			check := func(err error) {
				t.Helper()
				if err != nil {
					t.Fatal(err)
				}
			}
			dir := t.TempDir()
			path, state := filepath.Join(dir, "wal"), filepath.Join(dir, "state.json")
			// Sign with an in-memory test key. Only the last sign state goes to disk.
			pv := privval.NewFilePV(secp256k1eth.PrivKey{31: 3}, "", state)
			args := []string{path, state, "test-chain", pv.GetAddress().String(), "128", "127"}
			now := time.Unix(10, 0).UTC()
			vote := cmtproto.Vote{Height: 128, Type: cmtproto.PrevoteType, Timestamp: now, ValidatorAddress: pv.GetAddress()}
			want := pendingVote{Height: 128}
			if tc.name != "nil" {
				vote.BlockID = cmtproto.BlockID{Hash: bytes.Repeat([]byte{0xab}, 32),
					PartSetHeader: cmtproto.PartSetHeader{Total: 1, Hash: bytes.Repeat([]byte{0xcd}, 32)}}
				want.Block = strings.Repeat("AB", 32)
			}
			if tc.name == "precommit" {
				vote.Type = cmtproto.PrecommitType
			}
			check(pv.SignVote(args[2], &vote))
			var buf bytes.Buffer
			enc := consensus.NewWALEncoder(&buf)
			write := func(msg consensus.WALMessage) {
				check(enc.Encode(&consensus.TimedWALMessage{Time: now, Msg: msg}))
			}
			writeVote := func(peer string) {
				message := walproto.Message{Sum: &walproto.Message_Vote{Vote: &walproto.Vote{Vote: &vote}}}
				msg, err := consensus.WALFromProto(&walproto.WALMessage{Sum: &walproto.WALMessage_MsgInfo{
					MsgInfo: &walproto.MsgInfo{PeerID: peer, Msg: message},
				}})
				check(err)
				write(msg)
			}
			write(consensus.EndHeightMessage{Height: 0})
			if tc.name == "before marker" {
				writeVote("")
			}
			if tc.name == "initial" {
				args[5] = "0"
			} else if tc.name != "wrong marker" {
				write(consensus.EndHeightMessage{Height: 127})
			}
			writeVote("peer")
			switch tc.name {
			case "next round":
				writeVote("")
				vote.Round++
				want.Round = vote.Round
				check(pv.SignVote(args[2], &vote))
			case "missing round":
				raw, err := os.ReadFile(state)
				check(err)
				check(os.WriteFile(state, bytes.Replace(raw, []byte(`"round": 0,`), nil, 1), 0600))
			case "wrong chain":
				args[2] = "other-chain"
			case "wrong validator":
				args[3] = strings.Repeat("00", 20)
			case "wrong round":
				vote.Round++
			case "changed signature":
				vote.Signature[0] ^= 1
			case "changed timestamp":
				vote.Timestamp = now.Add(time.Second)
			case "conflict":
				vote.ValidatorIndex++
				writeVote("")
				vote.ValidatorIndex--
			case "missing state":
				args[1] = filepath.Join(dir, "missing")
			case "corrupt state":
				check(os.WriteFile(state, []byte("{"), 0600))
			case "replayed":
				writeVote("")
			}
			if tc.name != "peer only" && tc.name != "before marker" {
				writeVote("")
			}
			if tc.name == "later marker" {
				write(consensus.EndHeightMessage{Height: 128})
			}
			if tc.name == "truncated WAL" {
				buf.Truncate(buf.Len() - 1)
			}
			check(os.WriteFile(path, buf.Bytes(), 0600))
			if tc.valid {
				// Compare with the prevotes serialized for consensus_state.
				vals := types.NewValidatorSet([]*types.Validator{types.NewValidator(pv.Key.PubKey, 1)})
				votes := cstypes.NewHeightVoteSet(args[2], vote.Height, vals)
				votes.SetRound(vote.Round)
				local, err := types.VoteFromProto(&vote)
				check(err)
				added, err := votes.AddVote(local, "", false)
				check(err)
				if !added {
					t.Fatal("missing test prevote")
				}
				raw, err := votes.MarshalJSON()
				check(err)
				var rounds []struct{ Prevotes []string }
				check(json.Unmarshal(raw, &rounds))
				want.RPC = rounds[vote.Round].Prevotes[vote.ValidatorIndex]
			}
			got, err := readPending(args)
			if (err == nil) != tc.valid || tc.valid && got != want {
				t.Fatalf("unexpected result %+v, err %v", got, err)
			}
		})
	}
}
