// Package checkpoint repairs offline stock CometBFT stores: a generation's first block, and the
// offline state-sync height of stores that state sync left without the block above it.
package checkpoint

import (
	"bytes"
	"encoding/hex"
	"errors"
	"fmt"
	"strings"

	"github.com/cometbft/cometbft/crypto/secp256k1eth"
	pb "github.com/cometbft/cometbft/proto/tendermint/types"
	"github.com/cometbft/cometbft/types"
	secp "github.com/decred/dcrd/dcrec/secp256k1/v4"
)

// maxValidators must equal etna_core::params::MAX_SET_MEMBERS.
const maxValidators = 128

// Block is one blocks.jsonl line, the Rust WindowBlock shape.
type Block struct {
	Block      string      `json:"block"`
	Commit     string      `json:"commit"`
	Validators []Validator `json:"validators"`
}

// Validator supplies compressed SEC1 bytes and positive Comet voting power.
type Validator struct {
	Key   string `json:"key"`
	Power int64  `json:"power"`
}

// BlockID reports the full terminal identity, including the canonical part set.
type BlockID struct {
	Hash  string  `json:"hash"`
	Parts PartSet `json:"parts"`
}

// PartSet is the canonical stock block-part header.
type PartSet struct {
	Total uint32 `json:"total"`
	Hash  string `json:"hash"`
}

// blockRecord is one decoded window height.
type blockRecord struct {
	block  *types.Block
	commit *types.Commit
	set    *types.ValidatorSet
	parts  *types.PartSet
	id     types.BlockID
}

func hexBytes(b []byte) string { return "0x" + hex.EncodeToString(b) }
func decodeHex(s string, max int) ([]byte, error) {
	if !strings.HasPrefix(s, "0x") || len(s)%2 != 0 || len(s) < 2 || len(s) > 2+2*max {
		return nil, errors.New("invalid or oversized 0x bytes")
	}
	return hex.DecodeString(s[2:])
}

func validatorSet(input []Validator) (*types.ValidatorSet, error) {
	if len(input) == 0 || len(input) > maxValidators {
		return nil, errors.New("invalid validator count")
	}
	vals := make([]*types.Validator, len(input))
	seen := map[string]bool{}
	var total int64
	for i, v := range input {
		k, e := decodeHex(v.Key, 33)
		if e != nil || len(k) != 33 || (k[0] != 2 && k[0] != 3) {
			return nil, errors.New("invalid compressed key")
		}
		if _, e = secp.ParsePubKey(k); e != nil {
			return nil, e
		}
		if v.Power <= 0 || v.Power > types.MaxTotalVotingPower-total {
			return nil, errors.New("invalid voting power")
		}
		total += v.Power
		pk := secp256k1eth.PubKey(k)
		addr := string(pk.Address())
		if seen[addr] {
			return nil, errors.New("duplicate validator")
		}
		seen[addr] = true
		vals[i] = types.NewValidator(pk, v.Power)
	}
	return types.NewValidatorSet(vals), nil
}

// decodeBlock decodes one line's canonical protobufs. The caller verifies the commit;
// evidence is refused.
func decodeBlock(g *types.GenesisDoc, item Block) (*blockRecord, error) {
	bb, e := decodeHex(item.Block, int(g.ConsensusParams.Block.MaxBytes))
	if e != nil {
		return nil, e
	}
	cb, e := decodeHex(item.Commit, 16<<20)
	if e != nil {
		return nil, e
	}
	var bp pb.Block
	var cp pb.Commit
	if e = bp.Unmarshal(bb); e != nil {
		return nil, e
	}
	canonical, e := bp.Marshal()
	if e != nil || !bytes.Equal(bb, canonical) {
		return nil, errors.New("noncanonical block protobuf")
	}
	if e = cp.Unmarshal(cb); e != nil {
		return nil, e
	}
	canonical, e = cp.Marshal()
	if e != nil || !bytes.Equal(cb, canonical) {
		return nil, errors.New("noncanonical commit protobuf")
	}
	b, e := types.BlockFromProto(&bp)
	if e != nil {
		return nil, e
	}
	if len(b.Evidence.Evidence) != 0 {
		return nil, fmt.Errorf("window block %d carries evidence (CONS-3.1-10)", b.Height)
	}
	c, e := types.CommitFromProto(&cp)
	if e != nil {
		return nil, e
	}
	// Stock SaveBlock stores the converted values, so they must keep the original bytes.
	stockBlock, e := b.ToProto()
	if e != nil {
		return nil, e
	}
	stockBytes, e := stockBlock.Marshal()
	if e != nil || !bytes.Equal(stockBytes, bb) {
		return nil, errors.New("block conversion changed original bytes")
	}
	stockBytes, e = c.ToProto().Marshal()
	if e != nil || !bytes.Equal(stockBytes, cb) {
		return nil, errors.New("commit conversion changed original bytes")
	}
	set, e := validatorSet(item.Validators)
	if e != nil {
		return nil, e
	}
	parts, e := b.MakePartSet(types.BlockPartSizeBytes)
	if e != nil {
		return nil, e
	}
	return &blockRecord{block: b, commit: c, set: set, parts: parts, id: types.BlockID{Hash: b.Hash(), PartSetHeader: parts.Header()}}, nil
}
