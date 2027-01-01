package indexer

import (
	"context"
	"log/slog"
	"math/big"

	"github.com/ethereum/go-ethereum"
	"github.com/ethereum/go-ethereum/core/types"
	"github.com/ethereum/go-ethereum/rpc"
	"github.com/pkg/errors"
	"github.com/taikoxyz/taiko-mono/packages/relayer"
)

// setInitialIndexingBlockByMode takes in a SyncMode and determines how we should
// start our indexing
func (i *Indexer) setInitialIndexingBlockByMode(
	mode SyncMode,
	chainID *big.Int,
) error {
	var (
		startingBlock uint64
		err           error
	)

	switch mode {
	case Sync:
		startingBlock, err = i.syncStart(chainID.Uint64())
	case Resync:
		startingBlock, err = i.getShastaGenesisBlockHeight()
	default:
		err = relayer.ErrInvalidMode
	}

	if err != nil {
		return err
	}

	return i.scanAfter(startingBlock)
}

// syncStart returns the block to resume after. Only an event in a finalized block proves that the
// blocks below it were scanned: the indexer may have scanned those below a later one on another fork.
func (i *Indexer) syncStart(chainID uint64) (uint64, error) {
	limit, err := i.sourceHeader(big.NewInt(rpc.FinalizedBlockNumber.Int64()))

	// A young chain has no finalized block. Some nodes answer null, and geth answers with this error.
	if errors.Is(err, ethereum.NotFound) ||
		(err != nil && errors.Cause(err).Error() == "finalized block not found") {
		slog.Warn("no finalized block, using the head instead", "chainID", chainID, "error", err)

		limit, err = i.sourceHeader(nil)
	}

	if err != nil {
		return 0, err
	}

	latest, err := i.latestCanonicalBlock(chainID, limit.Number.Uint64())
	if err != nil {
		return 0, err
	}

	if latest == 0 {
		return i.getShastaGenesisBlockHeight()
	}

	// Replay that block, because its last events may be missing.
	return latest - 1, nil
}

// latestCanonicalBlock returns the newest indexed block up to maxBlockID that the source chain
// still holds, or 0 if there is none. An Etna recovery can take the chain back by thousands of
// blocks. The events of other blocks stay stored: the chain can return to those blocks, and the
// replay can fail to save an event again.
func (i *Indexer) latestCanonicalBlock(chainID, maxBlockID uint64) (uint64, error) {
	for {
		latest, err := i.eventRepo.FindLatestBlockIDUpTo(
			i.ctx, i.eventName, chainID, i.destChainId.Uint64(), maxBlockID,
		)
		if err != nil {
			return 0, errors.Wrap(err, "eventRepo.FindLatestBlockIDUpTo")
		}

		if latest == 0 {
			return 0, nil
		}

		number := new(big.Int).SetUint64(latest)

		header, err := i.sourceHeader(number)
		if err != nil {
			return 0, err
		}

		if header.Number.Cmp(number) != 0 {
			return 0, errors.Errorf("unexpected header %d for indexed block %d", header.Number, latest)
		}

		canonical, err := i.eventRepo.HasEventInBlock(
			i.ctx, i.eventName, chainID, i.destChainId.Uint64(), latest, header.Hash(),
		)
		if err != nil {
			return 0, errors.Wrap(err, "eventRepo.HasEventInBlock")
		}

		if canonical {
			return latest, nil
		}

		slog.Warn("no stored event of this block matches the source chain", "chainID", chainID, "block", latest)

		maxBlockID = latest - 1
	}
}

// sourceHeader returns a header of the source chain, or its head if number is nil.
func (i *Indexer) sourceHeader(number *big.Int) (*types.Header, error) {
	ctx, cancel := context.WithTimeout(i.ctx, i.ethClientTimeout)
	defer cancel()

	header, err := i.srcEthClient.HeaderByNumber(ctx, number)
	if err != nil {
		return nil, errors.Wrap(err, "srcEthClient.HeaderByNumber")
	}

	if header == nil || header.Number == nil || !header.Number.IsUint64() {
		return nil, errors.Errorf("missing or invalid header for block %v", number)
	}

	return header, nil
}

// getShastaGenesisBlockHeight returns the Shasta genesis block height using the
// inbox contract. Returns 0 if no inbox contract is configured.
func (i *Indexer) getShastaGenesisBlockHeight() (uint64, error) {
	if i.shastaInbox == nil {
		return 0, nil
	}

	ts, err := i.shastaInbox.ActivationTimestamp(nil)
	if err != nil {
		return 0, errors.Wrap(err, "shastaInbox.ActivationTimestamp")
	}

	blockNum, err := i.getBlockByTimestamp(i.ctx, ts.Uint64())
	if err != nil {
		return 0, errors.Wrap(err, "getBlockByTimestamp")
	}

	return blockNum, nil
}
