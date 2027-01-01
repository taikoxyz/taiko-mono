package indexer

import (
	"context"
	"log/slog"
	"math/big"

	"github.com/ethereum/go-ethereum/core/types"
	"github.com/pkg/errors"
	"github.com/taikoxyz/taiko-mono/packages/relayer"
)

// setInitialIndexingBlockByMode takes in a SyncMode and determines how we should
// start our indexing
func (i *Indexer) setInitialIndexingBlockByMode(
	mode SyncMode,
	chainID *big.Int,
) error {
	startingBlock, err := i.getShastaGenesisBlockHeight()
	if err != nil {
		return err
	}

	switch mode {
	case Sync:
		latest, err := i.latestCanonicalBlock(chainID.Uint64())
		if err != nil {
			return err
		}

		// Replay that block, because its last events may be missing.
		if latest != 0 {
			startingBlock = latest - 1
		}
	case Resync:
	default:
		return relayer.ErrInvalidMode
	}

	i.latestIndexedBlockNumber = startingBlock

	return nil
}

// latestCanonicalBlock returns the newest indexed block that the source chain still holds,
// or 0 if there is none. It deletes the events of each replaced block that it finds on the
// way. An Etna recovery can take the chain back by thousands of blocks, so the head can be
// below the newest indexed block. The events above the head stay, because a node that is
// only behind looks the same.
func (i *Indexer) latestCanonicalBlock(chainID uint64) (uint64, error) {
	head, err := i.sourceHeader(nil)
	if err != nil {
		return 0, err
	}

	for {
		latest, err := i.eventRepo.FindLatestBlockIDUpTo(
			i.ctx, i.eventName, chainID, i.destChainId.Uint64(), head.Number.Uint64(),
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

		deleted, err := i.eventRepo.DeleteOrphanedEvents(
			i.ctx, i.eventName, chainID, i.destChainId.Uint64(), latest, header.Hash(),
		)
		if err != nil {
			return 0, errors.Wrap(err, "eventRepo.DeleteOrphanedEvents")
		}

		if deleted == 0 {
			return latest, nil
		}

		slog.Warn("deleted events of a replaced block", "chainID", chainID, "block", latest, "events", deleted)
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

	if header == nil || header.Number == nil {
		return nil, errors.Errorf("missing header for block %v", number)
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
