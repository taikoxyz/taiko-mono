package preconfblocks

import (
	"sync"
	"time"

	"github.com/ethereum-optimism/optimism/op-service/eth"
	"github.com/ethereum/go-ethereum/common"
)

// unattachedGossipRecord is a signed gossip block that could not be attached to the local chain.
type unattachedGossipRecord struct {
	id         uint64
	timestamp  uint64
	receivedAt time.Time
}

// unattachedGossip remembers, by block hash, when signed gossip first delivered a block that could not be
// attached to the local chain. It is kept apart from the envelope cache, whose eviction follows cache
// capacity rather than the records' TTL. The zero value is ready to use.
type unattachedGossip struct {
	records map[common.Hash]unattachedGossipRecord
	lock    sync.RWMutex
}

// record remembers the payload as received at receivedAt, unless it is remembered already or the store is
// full, and forgets the records older than unattachedPayloadTTL.
func (u *unattachedGossip) record(payload *eth.ExecutionPayload, receivedAt time.Time) {
	u.lock.Lock()
	defer u.lock.Unlock()

	for hash, record := range u.records {
		if !record.receivedAt.After(receivedAt.Add(-unattachedPayloadTTL)) {
			delete(u.records, hash)
		}
	}
	if _, ok := u.records[payload.BlockHash]; ok || len(u.records) >= maxTrackedPayloads {
		return
	}
	if u.records == nil {
		u.records = make(map[common.Hash]unattachedGossipRecord)
	}
	u.records[payload.BlockHash] = unattachedGossipRecord{
		id:         uint64(payload.BlockNumber),
		timestamp:  uint64(payload.Timestamp),
		receivedAt: receivedAt,
	}
}

// remove forgets the block with the given hash.
func (u *unattachedGossip) remove(hash common.Hash) {
	u.lock.Lock()
	defer u.lock.Unlock()

	delete(u.records, hash)
}

// highest returns the highest ID among blocks received after since with a timestamp above minTimestamp, or
// zero if there are none.
func (u *unattachedGossip) highest(since time.Time, minTimestamp uint64) uint64 {
	u.lock.RLock()
	defer u.lock.RUnlock()

	var highest uint64
	for _, record := range u.records {
		if record.receivedAt.After(since) && record.timestamp > minTimestamp {
			highest = max(highest, record.id)
		}
	}
	return highest
}
