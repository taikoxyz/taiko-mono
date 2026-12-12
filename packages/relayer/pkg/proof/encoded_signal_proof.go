package proof

import (
	"context"
	"fmt"
	"math/big"

	"github.com/taikoxyz/taiko-mono/packages/relayer"
	"github.com/taikoxyz/taiko-mono/packages/relayer/pkg/encoding"

	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/common/hexutil"
	"github.com/ethereum/go-ethereum/rpc"
	"github.com/pkg/errors"
)

// ErrProofUnavailable asks the processor to select a fresh proof target on retry.
var ErrProofUnavailable = errors.New("signal proof unavailable")

type Target struct {
	BlockNumber uint64      // Source height for eth_getProof.
	BlockID     uint64      // Checkpoint height or Etna L2 timestamp.
	StateRoot   common.Hash // Expected source root, when supplied by the destination.
}

type SignalProofParams struct {
	ChainID              *big.Int
	SignalServiceAddress common.Address
	Key                  [32]byte
	Blocker              blocker
	Caller               relayer.Caller
	Target
}

func (p *Prover) EncodedSignalProof(ctx context.Context,
	params SignalProofParams,
) ([]byte, error) {
	pinned := params.StateRoot != (common.Hash{})

	block, err := params.Blocker.BlockByNumber(
		ctx,
		new(big.Int).SetUint64(params.BlockNumber),
	)
	if err != nil {
		if pinned {
			return nil, fmt.Errorf("%w: source block %d: %w", ErrProofUnavailable, params.BlockNumber, err)
		}

		return nil, errors.Wrap(err, "p.blockHeader")
	}

	// Pin the proof to the block we checked, even if the source reorgs between RPCs.
	var blockRef any = hexutil.EncodeUint64(params.BlockNumber)

	if pinned {
		if block.Root() != params.StateRoot {
			return nil, fmt.Errorf("%w: source root mismatch at %d", ErrProofUnavailable, params.BlockNumber)
		}

		blockRef = rpc.BlockNumberOrHashWithHash(block.Hash(), true)
	}

	var ethProof StorageProof

	err = params.Caller.CallContext(ctx, &ethProof, "eth_getProof", params.SignalServiceAddress,
		[]string{common.Bytes2Hex(params.Key[:])}, blockRef)
	if err != nil {
		// An anchor can outlive the source RPC's proof history.
		if pinned {
			return nil, fmt.Errorf("%w: eth_getProof: %w", ErrProofUnavailable, err)
		}

		return nil, errors.Wrap(err, "eth_getProof")
	}

	if len(ethProof.StorageProof) != 1 || new(big.Int).SetBytes(ethProof.StorageProof[0].Value).Sign() == 0 {
		return nil, errors.New("missing or empty signal storage proof")
	}

	encodedSignalProof, err := encoding.EncodeHopProofs([]encoding.HopProof{{
		BlockID:      params.BlockID,
		ChainID:      params.ChainID.Uint64(),
		RootHash:     block.Root(),
		CacheOption:  0,
		AccountProof: ethProof.AccountProof,
		StorageProof: ethProof.StorageProof[0].Proof,
	}})
	if err != nil {
		return nil, errors.Wrap(err, "encoding.EncodeHopProofs")
	}

	return encodedSignalProof, nil
}
