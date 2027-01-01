package preconfblocks

import (
	"slices"
	"sync"

	"github.com/ethereum-optimism/optimism/op-service/eth"
	"github.com/ethereum/go-ethereum/common"

	"github.com/taikoxyz/taiko-mono/packages/taiko-client/internal/metrics"
	"github.com/taikoxyz/taiko-mono/packages/taiko-client/pkg/preconf"
)

// maxTrackedPayloads is the size of the envelope queue and of each of the server's LRU caches. It equals
// manifest.UnzenProposalMaxBlocks.
const maxTrackedPayloads = 768

// envelopeQueue tracks the latest envelopes from the P2P gossip messages.
type envelopeQueue struct {
	envelopes   []*preconf.Envelope
	totalCached uint64
	lock        sync.RWMutex
}

func newEnvelopeQueue() *envelopeQueue {
	return &envelopeQueue{
		envelopes: make([]*preconf.Envelope, maxTrackedPayloads),
	}
}

func (q *envelopeQueue) put(envelope *preconf.Envelope) {
	q.lock.Lock()
	defer q.lock.Unlock()

	copy(q.envelopes[1:], q.envelopes)
	q.envelopes[0] = envelope
	q.totalCached++
	metrics.DriverPreconfEnvelopeCachedCounter.Inc()
}

// remove deletes the envelope with the given id and hash from the queue, if it is tracked.
func (q *envelopeQueue) remove(id uint64, hash common.Hash) {
	q.lock.Lock()
	defer q.lock.Unlock()

	for i, item := range q.envelopes {
		if item == nil {
			return // no more items
		}
		if uint64(item.Payload.BlockNumber) == id && item.Payload.BlockHash == hash {
			copy(q.envelopes[i:], q.envelopes[i+1:])
			q.envelopes[len(q.envelopes)-1] = nil
			return
		}
	}
}

func (q *envelopeQueue) get(id uint64, hash common.Hash) *preconf.Envelope {
	q.lock.RLock()
	defer q.lock.RUnlock()

	for _, item := range q.envelopes {
		if item == nil {
			return nil // no more items
		}
		if uint64(item.Payload.BlockNumber) == id && item.Payload.BlockHash == hash {
			return item
		}
	}
	return nil
}

// getChildren retrieves the longest previously stored envelope items that are children of the
// given parent envelope.
func (q *envelopeQueue) getChildren(parentID uint64, parentHash common.Hash) []*preconf.Envelope {
	q.lock.RLock()
	defer q.lock.RUnlock()

	longestChildren := []*preconf.Envelope{}

	var searchLongestChildren func(currentPayload *preconf.Envelope, chain []*preconf.Envelope)
	searchLongestChildren = func(currentpayload *preconf.Envelope, chain []*preconf.Envelope) {
		children := []*preconf.Envelope{}
		for _, item := range q.envelopes {
			if item == nil {
				break // no more items
			}
			if item.Payload.BlockNumber == currentpayload.Payload.BlockNumber+1 &&
				item.Payload.ParentHash == currentpayload.Payload.BlockHash {
				children = append(children, item)
			}
		}
		if len(children) == 0 {
			if len(chain) > len(longestChildren) {
				longestChildren = slices.Clone(chain)
			}
			return
		}

		for _, child := range children {
			searchLongestChildren(child, append(chain, child))
		}
	}

	searchLongestChildren(&preconf.Envelope{
		Payload: &eth.ExecutionPayload{
			BlockNumber: eth.Uint64Quantity(parentID),
			BlockHash:   parentHash,
		},
	}, []*preconf.Envelope{})

	return longestChildren
}

func (q *envelopeQueue) hasExact(id uint64, hash common.Hash) bool {
	return q.get(id, hash) != nil
}

func (q *envelopeQueue) getLatestEnvelope() *preconf.Envelope {
	q.lock.RLock()
	defer q.lock.RUnlock()

	return q.envelopes[0]
}

// getTotalCached retrieves the total number of cached envelopes after the initialization of the queue.
func (q *envelopeQueue) getTotalCached() uint64 {
	q.lock.RLock()
	defer q.lock.RUnlock()

	return q.totalCached
}
