package derivation

import (
	"math/big"
	"testing"

	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/core/types"
	"github.com/ethereum/go-ethereum/params"
	"github.com/stretchr/testify/require"

	"github.com/taikoxyz/taiko-mono/packages/taiko-client/bindings/manifest"
	"github.com/taikoxyz/taiko-mono/packages/taiko-client/bindings/metadata"
	shastaBindings "github.com/taikoxyz/taiko-mono/packages/taiko-client/bindings/shasta"
)

func shastaMetaWithTimestamp(timestamp uint64) *metadata.TaikoProposalMetadataShasta {
	return metadata.NewTaikoProposalMetadataShasta(
		&shastaBindings.ShastaInboxClientProposed{
			Sources: []shastaBindings.IInboxDerivationSource{
				{
					BlobSlice: shastaBindings.LibBlobsBlobSlice{
						Offset:    big.NewInt(0),
						Timestamp: big.NewInt(0),
					},
				},
			},
		},
		timestamp,
	)
}

// Every production source that inherits metadata has one block, so no shared vector reaches the second one.
func TestApplyInheritedMetadataAdvancesTimestamp(t *testing.T) {
	proposer := common.HexToAddress("0x9999")
	payload := &DerivationSourcePayload{
		ParentBlock: types.NewBlockWithHeader(&types.Header{
			Number: common.Big1, GasLimit: 30_000_000, Time: 1_000,
		}),
		BlockPayloads: []*BlockPayload{{}, {}},
	}
	ApplyInheritedMetadata(
		payload, &shastaBindings.ShastaInboxClientProposed{Proposer: proposer}, 1_020, 900, params.TaikoInternalNetworkID,
	)
	for i, block := range payload.BlockPayloads {
		require.Equal(t, manifest.BlockManifest{
			Timestamp: 1_001 + uint64(i), Coinbase: proposer, AnchorBlockNumber: 900, GasLimit: 29_000_000,
		}, block.BlockManifest)
	}
}

// No shared vector accepts a block on a genesis parent, whose gas limit has no anchor reserve.
func TestValidateGasLimitGenesisParent(t *testing.T) {
	payload := &DerivationSourcePayload{BlockPayloads: []*BlockPayload{
		{BlockManifest: manifest.BlockManifest{GasLimit: 30_000_000}},
	}}
	require.True(t, validateGasLimit(payload, new(big.Int), 30_000_000))
}

// No shared vector has a parent older than the Shasta fork.
func TestComputeTimestampLowerBoundShastaForkFloor(t *testing.T) {
	chainID := params.TaikoHoodiNetworkID
	forkTime := manifest.ShastaForkTimeByChainID(chainID)
	require.Equal(t, forkTime, ComputeTimestampLowerBound(forkTime-2, forkTime+20, chainID))
}
