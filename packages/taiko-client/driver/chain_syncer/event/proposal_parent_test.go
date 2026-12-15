package event

import (
	"context"
	"errors"
	"math/big"
	"testing"

	"github.com/ethereum/go-ethereum/accounts/abi/bind"
	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/common/hexutil"
	"github.com/ethereum/go-ethereum/core/types"
	"github.com/ethereum/go-ethereum/params"
	"github.com/stretchr/testify/require"

	shastaBindings "github.com/taikoxyz/taiko-mono/packages/taiko-client/bindings/shasta"
)

func TestProposalParent(t *testing.T) {
	ctx := context.Background()
	genesis := func(_ context.Context, n *big.Int) (*types.Block, error) {
		require.Zero(t, n.Sign())
		return types.NewBlockWithHeader(&types.Header{Number: n}), nil
	}
	parent, err := proposalParent(ctx, common.Big1, genesis, nil)
	require.NoError(t, err)
	require.Zero(t, parent.NumberU64())

	id := big.NewInt(8)
	last := (*hexutil.Big)(big.NewInt(91))
	parent, err = proposalParent(ctx, id, func(_ context.Context, n *big.Int) (*types.Block, error) {
		require.Equal(t, last.ToInt(), n)
		return types.NewBlockWithHeader(&types.Header{Number: n}), nil
	}, func(_ context.Context, n *big.Int) (*hexutil.Big, error) {
		require.Equal(t, big.NewInt(7), n)
		return last, nil
	})
	require.NoError(t, err)
	require.EqualValues(t, 91, parent.NumberU64())
	require.EqualValues(t, 8, id.Uint64())

	_, err = proposalParent(ctx, id, nil, func(context.Context, *big.Int) (*hexutil.Big, error) { return nil, nil })
	require.ErrorContains(t, err, "no last L1 origin found")
}

func TestSourceParentAnchor(t *testing.T) {
	for _, c := range []struct {
		name       string
		chain      *big.Int
		id, height int64
		state, tx  bool
	}{
		{"mainnet historical", params.TaikoMainnetNetworkID, 7, 91, false, true},
		{"mainnet current", params.TaikoMainnetNetworkID, 8, 91, true, false},
		{"first source on genesis", big.NewInt(167001), 1, 0, true, false},
		{"later source of first proposal", big.NewInt(167001), 1, 1, true, true},
	} {
		t.Run(c.name, func(t *testing.T) {
			ctx := context.Background()
			tx := types.NewTx(&types.LegacyTx{Nonce: 3})
			parent := types.NewBlockWithHeader(&types.Header{Number: big.NewInt(c.height)}).WithBody(
				types.Body{Transactions: types.Transactions{tx}},
			)
			var readState, readTx bool
			n, err := parentAnchorNumber(ctx, c.chain, big.NewInt(c.id), parent,
				func(opts *bind.CallOpts) (*shastaBindings.AnchorBlockState, error) {
					readState = true
					require.Equal(t, parent.Hash(), opts.BlockHash)
					require.Equal(t, ctx, opts.Context)
					return &shastaBindings.AnchorBlockState{AnchorBlockNumber: big.NewInt(11)}, nil
				},
				func(actual *types.Transaction) (common.Hash, uint64, uint32, error) {
					readTx = true
					require.Equal(t, c.state, readState)
					require.Same(t, tx, actual)
					return common.Hash{}, 12, 0, nil
				})
			require.NoError(t, err)
			require.Equal(t, c.state, readState)
			require.Equal(t, c.tx, readTx)
			if c.tx {
				require.EqualValues(t, 12, n)
			} else {
				require.EqualValues(t, 11, n)
			}
		})
	}
	want := errors.New("parent state unavailable")
	parent := types.NewBlockWithHeader(&types.Header{Number: common.Big1})
	_, err := parentAnchorNumber(context.Background(), big.NewInt(167001), common.Big1, parent,
		func(*bind.CallOpts) (*shastaBindings.AnchorBlockState, error) { return nil, want }, nil)
	require.ErrorIs(t, err, want)
}
