package chainiterator

import (
	"context"
	"errors"
	"fmt"
	"math/big"
	"strings"
	"time"

	"github.com/cenkalti/backoff/v4"
	"github.com/ethereum/go-ethereum"
	"github.com/ethereum/go-ethereum/core/types"
	"github.com/ethereum/go-ethereum/log"

	"github.com/taikoxyz/taiko-mono/packages/taiko-client/pkg/rpc"
)

const (
	DefaultBlocksReadPerEpoch = 1000
	DefaultRetryInterval      = 12 * time.Second
	BackOffMaxRetries         = 5
	StateSyncRetryInterval    = 30 * time.Second
	StateSyncMaxRetries       = 12 // 6 minutes total for state sync issues
)

var (
	ErrEOF      = errors.New("end of blockBatchIterator batch")
	errContinue = errors.New("continue")
)

// OnBlocksFunc is called for each batch of blocks.
type OnBlocksFunc func(
	ctx context.Context,
	start, end *types.Header,
	updateCurrentFunc UpdateCurrentFunc,
	endIterFunc EndIterFunc,
) error

type UpdateCurrentFunc func(*types.Header)

type EndIterFunc func()

// BlockBatchIterator iterates the blocks in batches between the given start and end heights,
// with the awareness of reorganization.
type BlockBatchIterator struct {
	ctx                context.Context
	client             *rpc.EthClient
	blocksReadPerEpoch uint64
	startHeight        uint64
	endHeight          *uint64
	current            *types.Header
	onBlocks           OnBlocksFunc
	isEnd              bool
	blockConfirmations uint64
}

type BlockBatchIteratorConfig struct {
	Client                *rpc.EthClient
	MaxBlocksReadPerEpoch *uint64
	StartHeight           *big.Int
	EndHeight             *big.Int
	OnBlocks              OnBlocksFunc
	BlockConfirmations    uint64
}

func NewBlockBatchIterator(ctx context.Context, cfg *BlockBatchIteratorConfig) (*BlockBatchIterator, error) {
	if cfg.Client == nil {
		return nil, errors.New("invalid RPC client")
	}

	if cfg.OnBlocks == nil {
		return nil, errors.New("invalid callback")
	}

	if cfg.StartHeight == nil {
		return nil, errors.New("invalid start height")
	}

	if cfg.EndHeight != nil && cfg.StartHeight.Cmp(cfg.EndHeight) > 0 {
		return nil, fmt.Errorf("start height (%d) > end height (%d)", cfg.StartHeight, cfg.EndHeight)
	}

	startHeader, err := cfg.Client.HeaderByNumber(ctx, cfg.StartHeight)
	if err != nil {
		return nil, fmt.Errorf("failed to get start header, height: %s, error: %w", cfg.StartHeight, err)
	}

	if _, err = cfg.Client.HeaderByNumber(ctx, cfg.EndHeight); err != nil {
		return nil, fmt.Errorf("failed to get end header, height: %s, error: %w", cfg.EndHeight, err)
	}

	iterator := &BlockBatchIterator{
		ctx:                ctx,
		client:             cfg.Client,
		startHeight:        cfg.StartHeight.Uint64(),
		onBlocks:           cfg.OnBlocks,
		current:            startHeader,
		blockConfirmations: cfg.BlockConfirmations,
	}

	if cfg.MaxBlocksReadPerEpoch != nil {
		iterator.blocksReadPerEpoch = *cfg.MaxBlocksReadPerEpoch
	} else {
		iterator.blocksReadPerEpoch = DefaultBlocksReadPerEpoch
	}

	if cfg.EndHeight != nil {
		endHeightUint64 := cfg.EndHeight.Uint64()
		iterator.endHeight = &endHeightUint64
	}

	return iterator, nil
}

// isMissingTrieNodeError checks if the error is a missing trie node error
// that indicates the state is not yet available for the requested block.
func isMissingTrieNodeError(err error) bool {
	if err == nil {
		return false
	}

	errStr := strings.ToLower(err.Error())
	return strings.Contains(errStr, "missing trie node") &&
		strings.Contains(errStr, "state") &&
		strings.Contains(errStr, "not available")
}

func (i *BlockBatchIterator) smartRetry(operation func() error) error {
	// First, try once to detect error type
	err := operation()
	if err == nil {
		return nil
	}

	if isMissingTrieNodeError(err) {
		log.Warn(
			"Detected missing trie node error - using extended retry for state sync",
			"error", err.Error(),
		)

		stateSyncBackoff := backoff.NewExponentialBackOff()
		stateSyncBackoff.InitialInterval = StateSyncRetryInterval
		stateSyncBackoff.MaxInterval = 2 * time.Minute
		stateSyncBackoff.MaxElapsedTime = 10 * time.Minute
		stateSyncBackoff.Multiplier = 1.5

		log.Info(
			"Starting state-sync aware retry",
			"initialInterval", stateSyncBackoff.InitialInterval,
			"maxElapsedTime", stateSyncBackoff.MaxElapsedTime,
		)

		return backoff.Retry(operation, backoff.WithContext(stateSyncBackoff, i.ctx))
	}

	log.Debug("Using standard retry for non-state-sync error", "error", err.Error())
	return backoff.Retry(
		operation,
		backoff.WithMaxRetries(
			backoff.WithContext(backoff.NewConstantBackOff(DefaultRetryInterval), i.ctx),
			BackOffMaxRetries,
		),
	)
}

// Iter iterates the given chain between the given start and end heights,
// will call the callback when a batch of blocks in chain are iterated.
func (i *BlockBatchIterator) Iter() error {
	iterOp := func() error {
		for {
			if i.ctx.Err() != nil {
				log.Warn(
					"Block batch iterator closed",
					"error", i.ctx.Err(),
					"start", i.startHeight,
					"end", i.endHeight,
					"current", i.current.Number,
				)
				break
			}
			if err := i.iter(); err != nil {
				if errors.Is(err, ErrEOF) {
					log.Debug(
						"Block batch iterator finished",
						"start", i.startHeight,
						"end", i.endHeight,
						"current", i.current.Number,
					)
					break
				}
				if errors.Is(err, errContinue) {
					log.Debug("Block batch iterator continues", "current", i.current.Number)
					continue
				}
				log.Error("Block batch iterator callback error", "error", err)
				return err
			}
		}
		return nil
	}

	if err := i.smartRetry(iterOp); err != nil {
		return err
	}

	return i.ctx.Err()
}

func (i *BlockBatchIterator) iter() (err error) {
	if err := i.ensureCurrentNotReorged(); err != nil {
		return fmt.Errorf("failed to check whether iterator.current cursor has been reorged: %w", err)
	}

	var (
		endHeight   uint64
		endHeader   *types.Header
		destHeight  uint64
		isLastEpoch bool
	)

	if i.endHeight != nil {
		destHeight = *i.endHeight
	} else {
		destHeight, err = i.client.BlockNumber(i.ctx)
		if err != nil {
			return err
		}
		if destHeight > i.blockConfirmations {
			destHeight -= i.blockConfirmations
		} else {
			destHeight = 0
		}
	}

	if i.current.Number.Uint64() >= destHeight {
		return ErrEOF
	}

	endHeight = i.current.Number.Uint64() + i.blocksReadPerEpoch

	if endHeight >= destHeight {
		endHeight = destHeight
		isLastEpoch = true
	}

	if endHeader, err = i.client.HeaderByNumber(i.ctx, new(big.Int).SetUint64(endHeight)); err != nil {
		return err
	}

	log.Debug("Iterating blocks", "start", i.current.Number, "end", endHeader.Number)

	if err := i.onBlocks(i.ctx, i.current, endHeader, i.updateCurrent, i.end); err != nil {
		return err
	}

	if i.isEnd {
		return ErrEOF
	}

	i.current = endHeader

	if !isLastEpoch && !i.isEnd {
		return errContinue
	}

	return ErrEOF
}

func (i *BlockBatchIterator) updateCurrent(current *types.Header) {
	if current == nil {
		log.Warn("Receive a nil header as iterator.current cursor")
		return
	}

	i.current = current
}

func (i *BlockBatchIterator) end() {
	i.isEnd = true
}

// ensureCurrentNotReorged checks whether the L1 node still knows the block of the iterator.current cursor.
// If it does not, the iteration restarts from the canonical chain.
func (i *BlockBatchIterator) ensureCurrentNotReorged() error {
	current, err := i.client.HeaderByHash(i.ctx, i.current.Hash())
	if err != nil && err.Error() != ethereum.NotFound.Error() {
		return err
	}

	if current != nil {
		return nil
	}

	return i.rewindOnReorgDetected()
}

// rewindOnReorgDetected moves i.current to the canonical block at the same height, or to the L1 head
// if the chain is shorter now.
func (i *BlockBatchIterator) rewindOnReorgDetected() error {
	head, err := i.client.BlockNumber(i.ctx)
	if err != nil {
		return err
	}

	newCurrentHeight := min(i.current.Number.Uint64(), head)

	current, err := i.client.HeaderByNumber(i.ctx, new(big.Int).SetUint64(newCurrentHeight))
	if err != nil {
		return err
	}

	log.Debug("Rewind on reorg detected", "oldCurrent", i.current.Number, "newCurrent", current.Number)

	i.current = current
	return nil
}
