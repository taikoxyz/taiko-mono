package producer

import (
	"math/big"
	"testing"

	"github.com/stretchr/testify/require"
)

func TestProofBuffer(t *testing.T) {
	bufferSize := 5
	b := NewProofBuffer(uint64(bufferSize))
	require.Zero(t, b.Len())
	require.False(t, b.IsAggregating())

	for i := 0; i < bufferSize; i++ {
		_, err := b.Write(&ProofResponse{BatchID: new(big.Int).SetUint64(uint64(i))})
		require.NoError(t, err)
		require.Equal(t, i+1, b.Len())
	}

	require.True(t, b.MarkAggregatingIfNot())
	require.False(t, b.MarkAggregatingIfNot())
	require.True(t, b.IsAggregating())

	blockIDs := []uint64{}
	for i := 0; i < bufferSize; i++ {
		blockIDs = append(blockIDs, uint64(i))
	}
	b.ClearItems(blockIDs...)
	require.Zero(t, b.Len())
	require.False(t, b.IsAggregating())
}

func TestProofBuffer_DuplicateBatchID(t *testing.T) {
	b := NewProofBuffer(10)

	for range 2 {
		_, err := b.Write(&ProofResponse{BatchID: big.NewInt(1)})
		require.NoError(t, err)
		require.Equal(t, 1, b.Len())
	}
}

func TestProofBuffer_DuplicateBatchID_AfterClear(t *testing.T) {
	b := NewProofBuffer(10)

	for i := 1; i <= 3; i++ {
		_, err := b.Write(&ProofResponse{BatchID: new(big.Int).SetUint64(uint64(i))})
		require.NoError(t, err)
	}
	require.Equal(t, 3, b.Len())

	b.ClearItems(2)
	require.Equal(t, 2, b.Len())

	_, err := b.Write(&ProofResponse{BatchID: new(big.Int).SetUint64(2)})
	require.NoError(t, err)
	require.Equal(t, 3, b.Len())
}

func TestProofBuffer_DuplicateWhenFull(t *testing.T) {
	b := NewProofBuffer(3)

	for i := 1; i <= 3; i++ {
		_, err := b.Write(&ProofResponse{BatchID: new(big.Int).SetUint64(uint64(i))})
		require.NoError(t, err)
	}
	require.Equal(t, 3, b.Len())

	_, err := b.Write(&ProofResponse{BatchID: new(big.Int).SetUint64(2)})
	require.NoError(t, err)
	require.Equal(t, 3, b.Len())
}

func TestProofBuffer_MarkAggregatingIfNotRejectsEmptyBuffer(t *testing.T) {
	buffer := NewProofBuffer(5)

	require.False(t, buffer.MarkAggregatingIfNot())
	require.False(t, buffer.IsAggregating())
}
