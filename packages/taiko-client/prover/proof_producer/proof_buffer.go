package producer

import (
	"errors"
	"slices"
	"sync"
	"time"
)

var ErrBufferOverflow = errors.New("proof buffer overflow")

// ProofBuffer caches all single proof with a fixed size.
type ProofBuffer struct {
	MaxLength     uint64
	buffer        []*ProofResponse
	lastItemAt    time.Time
	isAggregating bool
	mutex         sync.RWMutex
}

func NewProofBuffer(maxLength uint64) *ProofBuffer {
	return &ProofBuffer{
		buffer:    make([]*ProofResponse, 0, maxLength),
		MaxLength: maxLength,
	}
}

func (pb *ProofBuffer) Write(item *ProofResponse) (int, error) {
	pb.mutex.Lock()
	defer pb.mutex.Unlock()

	// A duplicate counts as success, also when the buffer is full.
	for _, existingItem := range pb.buffer {
		if existingItem.BatchID.Cmp(item.BatchID) == 0 {
			return len(pb.buffer), nil
		}
	}

	if len(pb.buffer)+1 > int(pb.MaxLength) {
		return len(pb.buffer), ErrBufferOverflow
	}

	pb.buffer = append(pb.buffer, item)
	pb.lastItemAt = time.Now()
	return len(pb.buffer), nil
}

// ReadAll returns a copy of all the content in the buffer.
func (pb *ProofBuffer) ReadAll() []*ProofResponse {
	pb.mutex.RLock()
	defer pb.mutex.RUnlock()
	return slices.Clone(pb.buffer)
}

func (pb *ProofBuffer) Len() int {
	pb.mutex.RLock()
	defer pb.mutex.RUnlock()
	return len(pb.buffer)
}

func (pb *ProofBuffer) AvailableCapacity() uint64 {
	pb.mutex.RLock()
	defer pb.mutex.RUnlock()
	return pb.MaxLength - uint64(len(pb.buffer))
}

// LastItemAt returns the last successful insertion time, only makes sense when Len() is greater than 0.
func (pb *ProofBuffer) LastItemAt() time.Time {
	pb.mutex.RLock()
	defer pb.mutex.RUnlock()
	return pb.lastItemAt
}

// LastInsertID returns the batch ID of the last item, or 0 if the buffer is empty.
func (pb *ProofBuffer) LastInsertID() uint64 {
	pb.mutex.RLock()
	defer pb.mutex.RUnlock()
	if len(pb.buffer) == 0 {
		return 0
	}
	return pb.buffer[len(pb.buffer)-1].BatchID.Uint64()
}

// ClearItems removes the items with the given batch IDs and resets the aggregating mark.
func (pb *ProofBuffer) ClearItems(batchIDs ...uint64) {
	pb.mutex.Lock()
	defer pb.mutex.Unlock()

	pb.buffer = slices.DeleteFunc(pb.buffer, func(item *ProofResponse) bool {
		return slices.Contains(batchIDs, item.BatchID.Uint64())
	})
	if len(pb.buffer) == 0 {
		pb.lastItemAt = time.Time{}
	}
	pb.isAggregating = false
}

// MarkAggregatingIfNot atomically marks a nonempty buffer as aggregating.
// It returns false if the buffer is empty or already aggregating.
func (pb *ProofBuffer) MarkAggregatingIfNot() bool {
	pb.mutex.Lock()
	defer pb.mutex.Unlock()

	if pb.isAggregating || len(pb.buffer) == 0 {
		return false
	}
	pb.isAggregating = true
	return true
}

func (pb *ProofBuffer) IsAggregating() bool {
	pb.mutex.RLock()
	defer pb.mutex.RUnlock()
	return pb.isAggregating
}
