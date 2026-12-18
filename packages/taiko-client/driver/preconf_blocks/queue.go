package preconfblocks

import (
	"slices"
	"sync"

	"github.com/ethereum-optimism/optimism/op-service/eth"
	"github.com/ethereum/go-ethereum/common"

	"github.com/taikoxyz/taiko-mono/packages/taiko-client/internal/metrics"
	"github.com/taikoxyz/taiko-mono/packages/taiko-client/pkg/preconf"
)

const (
	l1SlotSeconds  = 12
	l1EpochSeconds = 32 * l1SlotSeconds
)

// maxTrackedPayloads is the maximum number of prepared envelopes the execution
// engine tracks before evicting old ones.
const maxTrackedPayloads = 768 // equal to `maxBlocksPerBatch`

// envelopeQueueItem represents an id->envelope tuple to store until it's retrieved
// or evicted.
type envelopeQueueItem struct {
	id           uint64
	envelope     *preconf.Envelope
	pendingUntil uint64
}

// envelopeQueue tracks the latest envelopes from the P2P gossip messages.
type envelopeQueue struct {
	envelopes   []*envelopeQueueItem
	totalCached uint64
	lock        sync.RWMutex
}

// newEnvelopeQueue creates a pre-initialized queue with a fixed number of slots
// all containing empty items.
func newEnvelopeQueue() *envelopeQueue {
	return &envelopeQueue{
		envelopes: make([]*envelopeQueueItem, maxTrackedPayloads),
	}
}

// put inserts a new envelope item into the queue at the given id.
func (q *envelopeQueue) put(id uint64, envelope *preconf.Envelope) {
	q.lock.Lock()
	defer q.lock.Unlock()

	copy(q.envelopes[1:], q.envelopes)
	q.envelopes[0] = &envelopeQueueItem{
		id:       id,
		envelope: envelope,
	}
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

	if item := q.findLocked(id, hash); item != nil {
		return item.envelope
	}
	return nil
}

func (q *envelopeQueue) findLocked(id uint64, hash common.Hash) *envelopeQueueItem {
	for _, item := range q.envelopes {
		if item == nil {
			return nil // no more items
		}
		if item.id == id && item.envelope.Payload.BlockHash == hash {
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
	return q.get(id, hash) != nil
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

// Only preconfBlocks authenticates the height and timestamp. A response signs just the hash.
func (q *envelopeQueue) markPending(payload *eth.ExecutionPayload, now uint64) {
	timestamp := uint64(payload.Timestamp)
	if timestamp > now+l1SlotSeconds || timestamp+l1EpochSeconds <= now {
		return
	}

	q.lock.Lock()
	defer q.lock.Unlock()
	if item := q.findLocked(uint64(payload.BlockNumber), payload.BlockHash); item != nil {
		item.pendingUntil = timestamp + l1EpochSeconds
	}
}

func (q *envelopeQueue) status(head, now uint64) (total, highest uint64) {
	q.lock.RLock()
	defer q.lock.RUnlock()
	highest = head
	for _, item := range q.envelopes {
		if item == nil {
			break
		}
		if item.pendingUntil > now {
			highest = max(highest, item.id)
		}
	}
	return q.totalCached, highest
}

func (q *envelopeQueue) clearPendingThrough(head uint64) {
	q.lock.Lock()
	defer q.lock.Unlock()
	for _, item := range q.envelopes {
		if item == nil {
			return
		}
		if item.id <= head {
			item.pendingUntil = 0
		}
	}
}
