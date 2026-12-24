package blocksinserter

import (
	"context"
	"math/big"
	"testing"
	"time"

	"github.com/ethereum/go-ethereum/accounts/abi/bind"
	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/common/hexutil"
	"github.com/ethereum/go-ethereum/core/types"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"

	shastaBindings "github.com/taikoxyz/taiko-mono/packages/taiko-client/bindings/shasta"
)

// The checkpoint becomes the finalized block of the L2 execution engine, so a local block that the
// protocol did not finalize must not be returned.
func TestTryLastFinalizedCheckpointRequiresProtocolHash(t *testing.T) {
	local := &types.Header{Number: big.NewInt(10)}

	for _, tt := range []struct {
		name      string
		finalized common.Hash
		want      *verifiedCheckpoint
	}{
		{"same hash", local.Hash(), &verifiedCheckpoint{BlockID: local.Number, BlockHash: local.Hash()}},
		{"different hash", common.Hash{1}, nil},
	} {
		t.Run(tt.name, func(t *testing.T) {
			checkpoint, err := tryLastFinalizedCheckpoint(
				t.Context(),
				common.Big2,
				func(*bind.CallOpts) (*shastaBindings.IInboxCoreState, error) {
					return &shastaBindings.IInboxCoreState{
						LastFinalizedProposalId: common.Big1,
						LastFinalizedBlockHash:  tt.finalized,
					}, nil
				},
				func(context.Context, *big.Int) (*hexutil.Big, error) { return (*hexutil.Big)(local.Number), nil },
				func(context.Context, *big.Int) (*types.Header, error) { return local, nil },
			)
			require.NoError(t, err)
			require.Equal(t, tt.want, checkpoint)
		})
	}
}

func TestWithoutInsertions(t *testing.T) {
	inserter := NewBlocksInserter(nil, nil, nil, nil)
	inserted := make(chan struct{})

	require.NoError(t, inserter.WithoutInsertions(func() error {
		go func() {
			defer close(inserted)
			_, err := inserter.InsertPreconfBlocksFromEnvelopes(context.Background(), nil, false)
			assert.NoError(t, err)
		}()
		select {
		case <-inserted:
			t.Error("inserted while insertions were held off")
		case <-time.After(100 * time.Millisecond):
		}
		return nil
	}))
	<-inserted
}
