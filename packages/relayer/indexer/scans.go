package indexer

import (
	"log/slog"
	"math/big"

	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/core/types"
)

// maxScans covers more than 3 hours, at one scan every 10 seconds. If the chain replaced all of
// these scans, the indexer resumes as after a restart.
const maxScans = 1200

// scan is the last block of a finished scan, or the block that the first scan starts after.
type scan struct {
	number uint64
	hash   common.Hash
}

// scanAfter makes the first scan start after the given block.
func (i *Indexer) scanAfter(number uint64) error {
	header, err := i.sourceHeader(new(big.Int).SetUint64(number))
	if err != nil {
		return err
	}

	i.scans = []scan{{number, header.Hash()}}
	i.latestIndexedBlockNumber = number

	return nil
}

// resumeAfterReplacedScans goes back to the newest scan whose last block is still on the source
// chain, because the blocks that replaced the later ones were not scanned yet.
func (i *Indexer) resumeAfterReplacedScans(head *types.Header) error {
	// There is nothing to scan, and the node may only be behind.
	if head.Number.Uint64() < i.latestIndexedBlockNumber {
		return nil
	}

	for n := len(i.scans) - 1; n >= 0; n-- {
		header, err := i.sourceHeader(new(big.Int).SetUint64(i.scans[n].number))
		if err != nil {
			return err
		}

		if header.Hash() == i.scans[n].hash {
			i.scans = i.scans[:n+1]
			i.latestIndexedBlockNumber = i.scans[n].number

			return nil
		}

		slog.Warn("the source chain replaced a scanned block",
			"chainID", i.srcChainId, "block", i.scans[n].number, "oldHash", i.scans[n].hash, "newHash", header.Hash(),
		)
	}

	// The chain went back to before the first scan.
	start, err := i.syncStart(i.srcChainId.Uint64())
	if err != nil {
		return err
	}

	return i.scanAfter(start)
}

// addScan records that every block up to the given one was scanned.
func (i *Indexer) addScan(last *types.Header) {
	if last.Number.Uint64() <= i.scans[len(i.scans)-1].number {
		return
	}

	if len(i.scans) == maxScans {
		i.scans = append(i.scans[:0], i.scans[1:]...)
	}

	i.scans = append(i.scans, scan{last.Number.Uint64(), last.Hash()})
}
