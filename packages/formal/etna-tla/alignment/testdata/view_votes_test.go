package main

import (
	"bytes"
	"encoding/hex"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/cometbft/cometbft/consensus"
	"github.com/cometbft/cometbft/crypto/secp256k1eth"
	walproto "github.com/cometbft/cometbft/proto/tendermint/consensus"
	cmtproto "github.com/cometbft/cometbft/proto/tendermint/types"
	"github.com/cometbft/cometbft/types"
)

func TestViewVotes(t *testing.T) {
	const chain = "test-chain"
	key := secp256k1eth.GenPrivKey()
	pub := key.PubKey()
	now := time.Unix(10, 0).UTC()
	check := func(err error) {
		t.Helper()
		if err != nil {
			t.Fatal(err)
		}
	}
	var buf bytes.Buffer
	enc := consensus.NewWALEncoder(&buf)
	end := func(h int64) {
		check(enc.Encode(&consensus.TimedWALMessage{Time: now, Msg: consensus.EndHeightMessage{Height: h}}))
	}
	vote := func(peer string, v cmtproto.Vote) {
		message := walproto.Message{Sum: &walproto.Message_Vote{Vote: &walproto.Vote{Vote: &v}}}
		msg, err := consensus.WALFromProto(&walproto.WALMessage{Sum: &walproto.WALMessage_MsgInfo{
			MsgInfo: &walproto.MsgInfo{PeerID: peer, Msg: message},
		}})
		check(err)
		check(enc.Encode(&consensus.TimedWALMessage{Time: now, Msg: msg}))
	}
	sign := func(v cmtproto.Vote) cmtproto.Vote {
		var err error
		v.Signature, err = key.Sign(types.VoteSignBytes(chain, &v))
		check(err)
		return v
	}
	v := sign(cmtproto.Vote{Height: 9, Round: 3, Type: cmtproto.PrevoteType, Timestamp: now,
		ValidatorAddress: pub.Address(), ValidatorIndex: 2})
	block := v
	block.Type = cmtproto.PrecommitType
	block.BlockID = cmtproto.BlockID{Hash: bytes.Repeat([]byte{0xab}, 32),
		PartSetHeader: cmtproto.PartSetHeader{Total: 1, Hash: bytes.Repeat([]byte{0xcd}, 32)}}
	block = sign(block)
	path := filepath.Join(t.TempDir(), "wal")
	args := [3]string{path, chain, "0x" + hex.EncodeToString(pub.Bytes())}
	run := func(want string) {
		t.Helper()
		check(os.WriteFile(path, buf.Bytes(), 0600))
		var got bytes.Buffer
		err := runViewVotes(args[:], &got)
		if want == "" {
			if err == nil || got.Len() > 0 {
				t.Fatalf("expected rejection, got %s", got.String())
			}
			return
		}
		check(err)
		if got.String() != want+"\n" {
			t.Fatalf("got %s, want %s", got.String(), want)
		}
	}
	run("") // No durable marker.
	end(0)
	end(7)
	other := v
	other.Height = 8
	vote("", sign(other))
	vote("peer", v)
	run(`{"end":7,"votes":[]}`)
	n := buf.Len()
	vote("", v)
	run("") // No end marker for 8 yet.
	buf.Truncate(n)
	end(9)
	vote("", v)
	run("") // End 9 cannot substitute for a missing end 8.
	buf.Truncate(n)
	end(8)
	n = buf.Len()
	other = v
	other.ValidatorIndex = 4
	vote("", other)
	run("") // Index is not covered by the vote signature.
	buf.Truncate(n)
	vote("peer", block)
	vote("", v)
	vote("", block)
	vote("", v) // Exact replay.
	n = buf.Len()
	valid := args
	reject := func() {
		t.Helper()
		run("")
		buf.Truncate(n)
		args = valid
	}
	args[1] = "other-chain"
	reject()
	args[2] = "0x" + strings.Repeat("00", 33)
	reject()
	next := v
	next.Round++
	vote("", next)
	reject() // Old signature on a new round.
	next = sign(next)
	bad := next
	bad.ValidatorAddress = make([]byte, 20)
	vote("", bad)
	reject()
	next.ValidatorIndex++
	vote("", next)
	reject() // A new round at the same height must keep the index.
	other = v
	other.BlockID = block.BlockID
	vote("", sign(other))
	reject() // A second signed prevote for the same round.
	different := block
	different.BlockID.PartSetHeader = cmtproto.PartSetHeader{Total: 2, Hash: bytes.Repeat([]byte{0xef}, 32)}
	vote("", sign(different))
	reject() // Same block hash, conflicting parts in the same slot.
	end(7)
	reject()
	end(9)
	buf.Bytes()[n] ^= 1 // Bad checksum after good votes.
	reject()
	end(9)
	buf.Truncate(buf.Len() - 1)
	reject()
	end(9)
	end(10)
	vote("", v)
	reject() // Even a replay is stale two markers later.
	other = v
	other.Height = 10
	end(10)
	vote("", sign(other))
	reject() // Missing the preceding marker inside the observed range.
	different.Round++
	vote("", sign(different)) // A distinct slot preserves its own part set.
	end(9)
	vote("", v) // Across the marker, keep the first observation only.
	const nilID = `{"hash":"","parts":{"total":0,"hash":""}}`
	hash := strings.Repeat("AB", 32)
	first := `{"hash":"` + hash + `","parts":{"total":1,"hash":"` + strings.Repeat("CD", 32) + `"}}`
	second := `{"hash":"` + hash + `","parts":{"total":2,"hash":"` + strings.Repeat("EF", 32) + `"}}`
	nine := `{"height":9,"round":3,"kind":"prevote","block":` + nilID + `,"index":2,"after":8},` +
		`{"height":9,"round":3,"kind":"precommit","block":` + first + `,"index":2,"after":8},` +
		`{"height":9,"round":4,"kind":"precommit","block":` + second + `,"index":2,"after":8}`
	run(`{"end":9,"votes":[` + nine + `]}`)
	end(10)
	vote("", sign(other)) // A queued self-vote can reach the WAL after end 10.
	// A change in voting power can reorder the same keys at 11.
	moved := other
	moved.Height = 11
	moved.ValidatorIndex = 0
	vote("", sign(moved))
	n = buf.Len()
	late := other
	late.Round++
	late.ValidatorIndex = moved.ValidatorIndex
	vote("", sign(late))
	reject() // A late vote still uses the index at 10.
	end(11)
	moved.Height = 12
	vote("", sign(moved))
	end(12)
	run(`{"end":12,"votes":[` + nine + `,` +
		`{"height":10,"round":3,"kind":"prevote","block":` + nilID + `,"index":2,"after":10},` +
		`{"height":11,"round":3,"kind":"prevote","block":` + nilID + `,"index":0,"after":10}]}`)
}
