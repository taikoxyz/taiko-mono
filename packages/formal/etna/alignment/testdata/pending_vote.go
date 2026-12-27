// Inspect a stopped fixture node's single WAL file and FilePV last sign state.
package main

import (
	"bytes"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"reflect"
	"strconv"
	"strings"

	"github.com/cometbft/cometbft/consensus"
	"github.com/cometbft/cometbft/crypto"
	"github.com/cometbft/cometbft/crypto/secp256k1eth"
	cmtjson "github.com/cometbft/cometbft/libs/json"
	"github.com/cometbft/cometbft/privval"
	cmtproto "github.com/cometbft/cometbft/proto/tendermint/types"
	"github.com/cometbft/cometbft/types"
)

type pendingVote struct {
	Height int64  `json:"height"`
	Round  int32  `json:"round"`
	Block  string `json:"block"`
	RPC    string `json:"rpc"`
}

func readPending(args []string) (pendingVote, error) {
	if len(args) != 6 {
		return pendingVote{}, errors.New("usage: formal-pending WAL_PATH STATE_PATH CHAIN_ID VALIDATOR_HEX HEIGHT LAST_END_HEIGHT")
	}
	chain := args[2]
	address, err := hex.DecodeString(strings.TrimPrefix(strings.ToLower(args[3]), "0x"))
	if err != nil || len(address) != crypto.AddressSize || chain == "" {
		return pendingVote{}, errors.New("invalid chain or validator address")
	}
	height, err := strconv.ParseInt(args[4], 10, 64)
	if err != nil || height <= 0 {
		return pendingVote{}, errors.New("invalid pending height")
	}
	end, err := strconv.ParseInt(args[5], 10, 64)
	if err != nil || (end != 0 && end != height-1) {
		return pendingVote{}, errors.New("invalid expected end height")
	}
	raw, err := os.ReadFile(args[1])
	if err != nil {
		return pendingVote{}, err
	}
	var state privval.FilePVLastSignState
	// Round zero is valid. Reject an omitted round instead of defaulting to it.
	var fields struct{ Round *int32 }
	if cmtjson.Unmarshal(raw, &state) != nil || json.Unmarshal(raw, &fields) != nil || fields.Round == nil ||
		state.Height != height || state.Step != 2 || len(state.Signature) != secp256k1eth.SignatureSize {
		return pendingVote{}, errors.New("expected a saved prevote at the pending height")
	}

	wal, err := os.Open(args[0])
	if err != nil {
		return pendingVote{}, err
	}
	defer wal.Close()
	decoder := consensus.NewWALDecoder(wal)
	marker := int64(-1)
	var last *cmtproto.Vote
	for {
		entry, err := decoder.Decode()
		if err == io.EOF {
			break
		}
		if err != nil {
			return pendingVote{}, errors.New("invalid consensus WAL entry")
		}
		if m, ok := entry.Msg.(consensus.EndHeightMessage); ok {
			if m.Height <= marker || m.Height > end {
				return pendingVote{}, errors.New("unexpected WAL end marker")
			}
			marker = m.Height
			continue
		}
		if marker != end {
			continue
		}
		// Comet's msgInfo is private. Its stock protobuf form exposes PeerID.
		msg, err := consensus.WALToProto(entry.Msg)
		if err != nil {
			return pendingVote{}, errors.New("invalid consensus WAL message")
		}
		info := msg.GetMsgInfo()
		if info == nil || info.PeerID != "" {
			continue
		}
		v := info.Msg.GetVote().GetVote()
		if v == nil {
			continue
		}
		if v.Height != height || !bytes.Equal(v.ValidatorAddress, address) {
			return pendingVote{}, errors.New("unexpected local vote height or validator")
		}
		// Earlier rounds may precede the pending prevote. A repeated local
		// vote at the same height, round and step must be an exact replay.
		if last != nil && !reflect.DeepEqual(v, last) &&
			(v.ValidatorIndex != last.ValidatorIndex || v.Round < last.Round || v.Round == last.Round && v.Type <= last.Type) {
			return pendingVote{}, errors.New("inconsistent local vote history")
		}
		last = v
	}
	if last == nil || last.Type != cmtproto.PrevoteType || last.Round != state.Round ||
		!bytes.Equal(last.Signature, state.Signature) || !bytes.Equal(types.VoteSignBytes(chain, last), state.SignBytes) {
		return pendingVote{}, errors.New("no matching local prevote after the expected end marker")
	}
	vote, err := types.VoteFromProto(last)
	if err != nil {
		return pendingVote{}, errors.New("invalid pending prevote")
	}
	return pendingVote{Height: vote.Height, Round: vote.Round, Block: vote.BlockID.Hash.String(), RPC: vote.String()}, nil
}

func main() {
	vote, err := readPending(os.Args[1:])
	if err == nil {
		err = json.NewEncoder(os.Stdout).Encode(vote)
	}
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
}
