package preconf

import (
	"fmt"
	"math/big"

	"github.com/ethereum-optimism/optimism/op-service/eth"
	"github.com/ethereum/go-ethereum/common"
)

// BlockHashMismatchError is returned when the block built from a preconfirmation payload has a
// different hash than the one the payload carries.
type BlockHashMismatchError struct {
	BlockID  uint64
	Expected common.Hash
	Actual   common.Hash
}

// Error implements the error interface.
func (e *BlockHashMismatchError) Error() string {
	return fmt.Sprintf(
		"block %d built with hash %s, payload carries %s",
		e.BlockID,
		e.Actual.Hex(),
		e.Expected.Hex(),
	)
}

// Envelope is the decoded, validated form of a preconfirmation gossip message
// used inside the driver. It is decoupled from `eth.ExecutionPayloadEnvelope`
// so ingest code can carry only the fields the driver consumes.
type Envelope struct {
	// Payload is the execution payload carried by the preconfirmation message.
	Payload *eth.ExecutionPayload
	// IsForcedInclusion signals that the block was sequenced via the
	// forced-inclusion path rather than the regular preconfirmation flow.
	IsForcedInclusion bool
	// Signature is the 65-byte secp256k1 signature covering the gossip
	// envelope bytes; nil when the envelope is synthesized locally (not
	// gossiped) or when the message is loaded from cache without signature
	// preservation.
	Signature *[65]byte
	// HeaderDifficulty is the Unzen-era `header.Difficulty` (= block zk gas
	// used) carried on the wire so receivers can reconstruct the sender's
	// block hash. Nil on Shasta-era messages, where `header.Difficulty` is
	// always zero. Copied straight off the decoded gossip envelope without
	// recomputation (see pkg/preconf/validation.go for the fork-gated
	// presence check).
	HeaderDifficulty *big.Int
}
