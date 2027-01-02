// Read the stopped four-validator fixture's WAL without opening a live consensus service.
package main

import (
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"reflect"
	"strings"

	"github.com/cometbft/cometbft/consensus"
	"github.com/cometbft/cometbft/crypto/secp256k1eth"
	cmtproto "github.com/cometbft/cometbft/proto/tendermint/types"
	"github.com/cometbft/cometbft/types"
)

type viewVote struct {
	Height int64         `json:"height"`
	Round  int32         `json:"round"`
	Kind   string        `json:"kind"`
	Block  types.BlockID `json:"block"`
	Index  int32         `json:"index"`
	After  int64         `json:"after"`
}

type viewHistory struct {
	End   int64      `json:"end"`
	Votes []viewVote `json:"votes"`
}

func readViewVotes(args []string) (*viewHistory, error) {
	if len(args) != 3 || args[1] == "" || !strings.HasPrefix(args[2], "0x") {
		return nil, errors.New("usage: view-votes WAL_PATH CHAIN_ID 0xCOMPRESSED_PUBLIC_KEY")
	}
	raw, err := hex.DecodeString(args[2][2:])
	if err != nil {
		return nil, errors.New("invalid public key hex")
	}
	pub, err := secp256k1eth.NewPubKeyFromBytes(raw)
	if err != nil {
		return nil, errors.New("invalid validator public key")
	}
	wal, err := os.Open(args[0])
	if err != nil {
		return nil, err
	}
	defer wal.Close()
	decoder := consensus.NewWALDecoder(wal)
	previous, end := int64(-1), int64(-1)
	seen := make(map[[3]int64]*cmtproto.Vote)
	indices := make(map[int64]int32)
	rows := []viewVote{}
	for {
		entry, err := decoder.Decode()
		if err == io.EOF {
			if end < 0 {
				return nil, errors.New("missing WAL end height")
			}
			return &viewHistory{end, rows}, nil
		}
		if err != nil {
			return nil, errors.New("invalid consensus WAL entry")
		}
		if m, ok := entry.Msg.(consensus.EndHeightMessage); ok {
			if m.Height <= end {
				return nil, errors.New("non-increasing WAL end height")
			}
			previous, end = end, m.Height
			continue
		}
		// Only the internal consensus queue uses an empty PeerID.
		msg, err := consensus.WALToProto(entry.Msg)
		if err != nil {
			return nil, errors.New("invalid consensus WAL message")
		}
		info := msg.GetMsgInfo()
		if info == nil || info.PeerID != "" {
			continue
		}
		v := info.Msg.GetVote().GetVote()
		if v == nil || v.Height < 9 || v.Height > 11 {
			continue
		}
		// A peer quorum can finish h before the receiver drains its own
		// signed vote for h. In either order we must have seen end h-1.
		if end != v.Height-1 && !(end == v.Height && previous == v.Height-1) {
			return nil, fmt.Errorf("local vote at %d after WAL end height %d", v.Height, end)
		}
		vote, err := types.VoteFromProto(v)
		if err != nil || vote.ValidateBasic() != nil || vote.Verify(args[1], pub) != nil {
			return nil, fmt.Errorf("invalid local vote at %d", v.Height)
		}
		// CometBFT sorts validators by power and then address. The same
		// key can move between heights. Rust also checks each index against
		// the RPC validator list for the height of the vote.
		priorIndex, known := indices[v.Height]
		if v.ValidatorIndex < 0 || v.ValidatorIndex >= 4 || (known && priorIndex != v.ValidatorIndex) {
			return nil, fmt.Errorf("inconsistent local validator index at %d", v.Height)
		}
		indices[v.Height] = v.ValidatorIndex
		slot := [3]int64{v.Height, int64(v.Round), int64(v.Type)}
		if prior := seen[slot]; prior != nil {
			if !reflect.DeepEqual(prior, v) {
				return nil, fmt.Errorf("conflicting local votes at %d round %d", v.Height, v.Round)
			}
			continue
		}
		seen[slot] = v
		kind := "prevote"
		if v.Type == cmtproto.PrecommitType {
			kind = "precommit"
		}
		rows = append(rows, viewVote{v.Height, v.Round, kind, vote.BlockID, v.ValidatorIndex, end})
	}
}

func runViewVotes(args []string, out io.Writer) error {
	history, err := readViewVotes(args)
	if err != nil {
		return err
	}
	return json.NewEncoder(out).Encode(history)
}

func main() {
	if err := runViewVotes(os.Args[1:], os.Stdout); err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
}
