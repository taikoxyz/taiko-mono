package preconfblocks

import (
	"slices"
	"sync"
	"time"

	"github.com/ethereum-optimism/optimism/op-service/eth"
	"github.com/ethereum/go-ethereum/common"

	"github.com/taikoxyz/taiko-mono/packages/taiko-client/internal/metrics"
	"github.com/taikoxyz/taiko-mono/packages/taiko-client/pkg/preconf"
)

// maxTrackedPayloads is the maximum number of prepared envelopes the execution
// engine tracks before evicting old ones.
const maxTrackedPayloads = 768 // equal to `maxBlocksPerBatch`

// envelopeQueueItem represents an id->envelope tuple to store until it's retrieved
// or evicted.
type envelopeQueueItem struct {
	id       uint64
	envelope *preconf.Envelope
	// unattachedAt is when signed gossip delivered this envelope while it could not be attached to the
	// local chain, and zero for envelopes cached for any other reason.
	unattachedAt time.Time
	// touched orders items for eviction. It is set when the block is cached and again when gossip records
	// it as unattached.
	touched uint64
}

// envelopeQueue tracks the latest envelopes from the P2P gossip messages.
type envelopeQueue struct {
	envelopes   []*envelopeQueueItem
	totalCached uint64
	touches     uint64
	lock        sync.RWMutex
}

// newEnvelopeQueue creates a pre-initialized queue with a fixed number of slots
// all containing empty items.
func newEnvelopeQueue() *envelopeQueue {
	return &envelopeQueue{
		envelopes: make([]*envelopeQueueItem, maxTrackedPayloads),
	}
}

// put inserts the envelope at the front of the queue unless the queue already tracks the block, and
// reports whether the queue changed. A full queue evicts the item touched longest ago. unattachedAt is zero
// unless signed gossip delivered the envelope. The first such gossip of a tracked block without an
// unattachedAt replaces the tracked envelope in place, since its payload may have come from a response
// that only signs the block hash, and touches it so that eviction cannot cut its record short.
func (q *envelopeQueue) put(id uint64, envelope *preconf.Envelope, unattachedAt time.Time) bool {
	q.lock.Lock()
	defer q.lock.Unlock()

	for _, item := range q.envelopes {
		if item == nil {
			break // no more items
		}
		if item.id == id && item.envelope.Payload.BlockHash == envelope.Payload.BlockHash {
			if unattachedAt.IsZero() || !item.unattachedAt.IsZero() {
				return false
			}
			q.touches++
			item.envelope, item.unattachedAt, item.touched = envelope, unattachedAt, q.touches
			return true
		}
	}

	vacated := len(q.envelopes) - 1 // free unless the queue is full
	if q.envelopes[vacated] != nil {
		for i, item := range q.envelopes {
			if item.touched < q.envelopes[vacated].touched {
				vacated = i
			}
		}
	}
	copy(q.envelopes[1:vacated+1], q.envelopes[:vacated])
	q.touches++
	q.envelopes[0] = &envelopeQueueItem{id: id, envelope: envelope, unattachedAt: unattachedAt, touched: q.touches}
	q.totalCached++
	metrics.DriverPreconfEnvelopeCachedCounter.Inc()
	return true
}

// highestUnattached returns the highest ID among envelopes that arrived unattached after since and carry
// a payload timestamp above minTimestamp, or zero if there are none.
func (q *envelopeQueue) highestUnattached(since time.Time, minTimestamp uint64) uint64 {
	q.lock.RLock()
	defer q.lock.RUnlock()

	var highest uint64
	for _, item := range q.envelopes {
		if item == nil {
			break // no more items
		}
		if item.unattachedAt.After(since) && uint64(item.envelope.Payload.Timestamp) > minTimestamp {
			highest = max(highest, item.id)
		}
	}
	return highest
}

// remove deletes the envelope with the given id and hash from the queue, if it is tracked.
func (q *envelopeQueue) remove(id uint64, hash common.Hash) {
	q.lock.Lock()
	defer q.lock.Unlock()

	for i, item := range q.envelopes {
		if item == nil {
			return // no more items
		}
		if item.id == id && item.envelope.Payload.BlockHash == hash {
			copy(q.envelopes[i:], q.envelopes[i+1:])
			q.envelopes[len(q.envelopes)-1] = nil
			return
		}
	}
}

// get retrieves a previously stored envelope item or nil if it does not exist.
func (q *envelopeQueue) get(id uint64, hash common.Hash) *preconf.Envelope {
	q.lock.RLock()
	defer q.lock.RUnlock()

	for _, item := range q.envelopes {
		if item == nil {
			return nil // no more items
		}
		if item.id == id && item.envelope.Payload.BlockHash == hash {
			return item.envelope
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
			if item.id == uint64(currentpayload.Payload.BlockNumber)+1 &&
				item.envelope.Payload.ParentHash == currentpayload.Payload.BlockHash {
				children = append(children, item.envelope)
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

// hasExact checks if a particular envelope (by id and hash) is already tracked.
func (q *envelopeQueue) hasExact(id uint64, hash common.Hash) bool {
	q.lock.RLock()
	defer q.lock.RUnlock()

	for _, item := range q.envelopes {
		if item == nil {
			return false
		}
		if item.id == id && item.envelope.Payload.BlockHash == hash {
			return true
		}
	}
	return false
}

// getLatestEnvelope retrieves the latest envelope stored in the queue.
func (q *envelopeQueue) getLatestEnvelope() *preconf.Envelope {
	q.lock.RLock()
	defer q.lock.RUnlock()

	if q.envelopes[0] == nil {
		return nil
	}

	return q.envelopes[0].envelope
}

// getTotalCached retrieves the total number of cached envelopes after the initialization of the queue.
func (q *envelopeQueue) getTotalCached() uint64 {
	q.lock.RLock()
	defer q.lock.RUnlock()

	return q.totalCached
}
