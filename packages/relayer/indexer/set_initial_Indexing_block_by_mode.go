package indexer

import (
	"context"
	"math/big"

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
		// get most recently processed block height from the DB
		latest, err := i.eventRepo.FindLatestBlockID(
			i.ctx,
			i.eventName,
			chainID.Uint64(),
			i.destChainId.Uint64(),
		)
		if err != nil {
			return errors.Wrap(err, "svc.eventRepo.FindLatestBlockID")
		}

		if latest != 0 {
			// Sync replays the last indexed block. Check its hash even if the
			// replacement block no longer emits any messages.
			ctx, cancel := context.WithTimeout(i.ctx, i.ethClientTimeout)
			defer cancel()

			number := new(big.Int).SetUint64(latest)

			header, err := i.srcEthClient.HeaderByNumber(ctx, number)
			if err != nil {
				return errors.Wrap(err, "srcEthClient.HeaderByNumber")
			}

			if header == nil || header.Number == nil || header.Number.Cmp(number) != 0 {
				return errors.Errorf("missing or unexpected header for indexed block %d", latest)
			}

			if err := i.eventRepo.DeleteOrphanedEvents(
				i.ctx, i.eventName, chainID.Uint64(), i.destChainId.Uint64(), latest, header.Hash(),
			); err != nil {
				return errors.Wrap(err, "eventRepo.DeleteOrphanedEvents")
			}

			startingBlock = latest - 1
		}
	case Resync:
	default:
		return relayer.ErrInvalidMode
	}

	i.latestIndexedBlockNumber = startingBlock

	return nil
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
