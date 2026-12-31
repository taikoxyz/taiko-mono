package preconfblocks

import (
	"context"
	"crypto/sha256"
	"encoding/binary"
	"fmt"
	"math/big"
	"time"

	"github.com/ethereum-optimism/optimism/op-service/eth"
	"github.com/ethereum/go-ethereum"
	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/common/hexutil"
	"github.com/ethereum/go-ethereum/core/rawdb"
	"github.com/ethereum/go-ethereum/core/types"
	"github.com/holiman/uint256"
	"github.com/libp2p/go-libp2p/core/peer"

	"github.com/taikoxyz/taiko-mono/packages/taiko-client/pkg/utils"
)

// headerToEnvelope converts a sealed header to an ExecutionPayloadEnvelope. It keeps the state root,
// receipts root and logs bloom, so that peers can check the envelope against its block hash.
func headerToEnvelope(
	header *types.Header,
	txs []eth.Data,
	endOfSequencing *bool,
	isForcedInclusion *bool,
	signature *[65]byte,
) (*eth.ExecutionPayloadEnvelope, error) {
	// If the base fee is too large to fit in a uint256, we should return an error instead of silently truncating it.
	var u256 uint256.Int
	if overflow := u256.SetFromBig(header.BaseFee); overflow {
		return nil, fmt.Errorf("failed to convert base fee to uint256: %v", overflow)
	}

	envelope := &eth.ExecutionPayloadEnvelope{
		ExecutionPayload: &eth.ExecutionPayload{
			BaseFeePerGas: eth.Uint256Quantity(u256),
			ParentHash:    header.ParentHash,
			FeeRecipient:  header.Coinbase,
			StateRoot:     eth.Bytes32(header.Root),
			ReceiptsRoot:  eth.Bytes32(header.ReceiptHash),
			LogsBloom:     eth.Bytes256(header.Bloom),
			ExtraData:     header.Extra,
			PrevRandao:    eth.Bytes32(header.MixDigest),
			BlockNumber:   eth.Uint64Quantity(header.Number.Uint64()),
			GasLimit:      eth.Uint64Quantity(header.GasLimit),
			GasUsed:       eth.Uint64Quantity(header.GasUsed),
			Timestamp:     eth.Uint64Quantity(header.Time),
			BlockHash:     header.Hash(),
			Transactions:  txs,
		},
		EndOfSequencing:   endOfSequencing,
		IsForcedInclusion: isForcedInclusion,
		Signature:         signature,
	}
	if header.Difficulty != nil && header.Difficulty.Cmp(common.Big0) > 0 {
		envelope.HeaderDifficulty = new(big.Int).Set(header.Difficulty)
	}
	return envelope, nil
}

// blockToEnvelope converts a block to an ExecutionPayloadEnvelope.
func blockToEnvelope(
	block *types.Block,
	endOfSequencing *bool,
	isForcedInclusion *bool,
	signature *[65]byte,
) (*eth.ExecutionPayloadEnvelope, error) {
	txs, err := utils.EncodeAndCompressTxList(block.Transactions())
	if err != nil {
		return nil, fmt.Errorf("failed to encode and compress transaction list: %w", err)
	}

	return headerToEnvelope(
		block.Header(),
		[]eth.Data{hexutil.Bytes(txs)},
		endOfSequencing,
		isForcedInclusion,
		signature,
	)
}

// checkMessageBlockNumber checks if the block number of the message is greater than the
// current head L1 origin block ID, if there is no head L1 origin stored in L2 EE, it returns nil.
// It also retires pending gossip that the head L1 origin confirms.
func (s *PreconfBlockAPIServer) checkMessageBlockNumber(
	ctx context.Context,
	msg *eth.ExecutionPayloadEnvelope,
) (*rawdb.L1Origin, error) {
	headL1Origin, err := s.rpc.L2.HeadL1Origin(ctx)
	if err != nil && err.Error() != ethereum.NotFound.Error() {
		return nil, fmt.Errorf("failed to fetch head L1 origin: %w", err)
	}
	if headL1Origin == nil {
		return nil, nil
	}
	s.retireConfirmedGossip(ctx, headL1Origin.BlockID.Uint64())

	if uint64(msg.ExecutionPayload.BlockNumber) <= headL1Origin.BlockID.Uint64() {
		return nil, fmt.Errorf(
			"preconfirmation block ID (%d) is less than or equal to the current head L1 origin block ID (%d)",
			msg.ExecutionPayload.BlockNumber,
			headL1Origin.BlockID,
		)
	}

	return headL1Origin, nil
}

// tooOldToRequest reports whether a block is so far behind the given confirmed tip that this node does
// not request it from its peers.
func tooOldToRequest(blockID, tip uint64) bool {
	return tip >= requestSyncMargin && blockID <= tip-requestSyncMargin
}

// deterministicJitter returns a deterministic jitter based on the peer ID and block hash,
// such that we dont immediately reply to messages.
func deterministicJitter(self peer.ID, h common.Hash, max time.Duration) time.Duration {
	b := append([]byte(self), h.Bytes()...)
	sum := sha256.Sum256(b)
	v := binary.LittleEndian.Uint64(sum[:8])
	return time.Duration(v % uint64(max))
}
