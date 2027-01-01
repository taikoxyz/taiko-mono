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

func (e *BlockHashMismatchError) Error() string {
	return fmt.Sprintf(
		"block %d built with hash %s, payload carries %s",
		e.BlockID,
		e.Actual.Hex(),
		e.Expected.Hex(),
	)
}

// Envelope is a preconfirmation block as the driver handles it, from P2P gossip or from the preconfirmation API.
// It is decoupled from `eth.ExecutionPayloadEnvelope`.
type Envelope struct {
	Payload *eth.ExecutionPayload
	// IsForcedInclusion signals that the block was sequenced via the
	// forced-inclusion path rather than the regular preconfirmation flow.
	IsForcedInclusion bool
	// Signature is the operator's signature of the block hash. It is nil until the block is signed, for example
	// for a block that this node is building.
	Signature *[65]byte
	// HeaderDifficulty is the `header.Difficulty` that the sender reports, the block's zk gas since Unzen. It is
	// nil when the message does not carry it.
	HeaderDifficulty *big.Int
}
