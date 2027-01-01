package utils_test

import (
	"math"
	"math/big"
	"testing"

	"github.com/ethereum/go-ethereum/params"
	"github.com/stretchr/testify/require"

	"github.com/taikoxyz/taiko-mono/packages/taiko-client/internal/testutils"
	"github.com/taikoxyz/taiko-mono/packages/taiko-client/pkg/utils"
)

func TestDecompressWithLimit(t *testing.T) {
	b := testutils.RandomBytes(1024)

	compressed, err := utils.Compress(b)
	require.Nil(t, err)

	decompressed, err := utils.DecompressWithLimit(compressed, len(b))
	require.Nil(t, err)
	require.Equal(t, b, decompressed)

	_, err = utils.DecompressWithLimit(compressed, len(b)-1)
	require.ErrorContains(t, err, "exceeds")

	decompressed, err = utils.DecompressWithLimit(compressed, math.MaxInt)
	require.Nil(t, err)
	require.Equal(t, b, decompressed)

	_, err = utils.DecompressWithLimit(compressed, -1)
	require.ErrorContains(t, err, "exceeds")

	compressed, err = utils.Compress(make([]byte, 64*1024*1024))
	require.Nil(t, err)

	_, err = utils.DecompressWithLimit(compressed, 8*1024*1024)
	require.ErrorContains(t, err, "exceeds")
}

func TestWeiToEther(t *testing.T) {
	eth := utils.WeiToEther(big.NewInt(params.Ether))
	require.Equal(t, new(big.Float).SetUint64(1), eth)
}

func TestWeiToGWei(t *testing.T) {
	gwei := utils.WeiToGWei(big.NewInt(params.GWei))
	require.Equal(t, new(big.Float).SetUint64(1), gwei)
}
