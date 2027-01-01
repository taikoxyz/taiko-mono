package derivation

import (
	"context"
	"errors"
	"fmt"
	"math/big"

	"github.com/ethereum/go-ethereum/common"
	consensus "github.com/ethereum/go-ethereum/consensus/taiko"
	"github.com/ethereum/go-ethereum/core/types"
	"github.com/ethereum/go-ethereum/log"
	"github.com/ethereum/go-ethereum/rlp"

	"github.com/taikoxyz/taiko-mono/packages/taiko-client/bindings/manifest"
	"github.com/taikoxyz/taiko-mono/packages/taiko-client/bindings/metadata"
	shastaBindings "github.com/taikoxyz/taiko-mono/packages/taiko-client/bindings/shasta"
	"github.com/taikoxyz/taiko-mono/packages/taiko-client/pkg/rpc"
	"github.com/taikoxyz/taiko-mono/packages/taiko-client/pkg/utils"
)

type BlockPayload struct {
	manifest.BlockManifest
}

type DerivationSourcePayload struct {
	BlockPayloads []*BlockPayload
	Default       bool
	ParentBlock   *types.Block
}

type DerivationSourceFetcher struct {
	cli        *rpc.Client
	dataSource *rpc.BlobDataSource
}

func NewDerivationSourceFetcher(cli *rpc.Client, dataSource *rpc.BlobDataSource) *DerivationSourceFetcher {
	return &DerivationSourceFetcher{
		cli:        cli,
		dataSource: dataSource,
	}
}

func (f *DerivationSourceFetcher) Fetch(
	ctx context.Context,
	meta *metadata.TaikoProposalMetadataShasta,
	derivationIdx int,
) (*DerivationSourcePayload, error) {
	blobHashes := meta.GetBlobHashes(derivationIdx)
	if len(blobHashes) == 0 ||
		meta.GetEventData().Sources[derivationIdx].BlobSlice.Offset.Uint64() >
			uint64(manifest.BlobBytes-64) {
		return &DerivationSourcePayload{Default: true}, nil
	}

	blobBytes, err := f.dataSource.GetBlobBytes(ctx, meta.GetBlobTimestamp(derivationIdx), blobHashes)
	if err != nil {
		if errors.Is(err, rpc.ErrInvalidBlobBytes) {
			return &DerivationSourcePayload{Default: true}, nil
		}
		return nil, fmt.Errorf("failed to fetch blobs: %w", err)
	}
	log.Info(
		"Fetch sidecars",
		"proposalID", meta.GetEventData().Id,
		"l1Height", meta.GetRawBlockHeight(),
		"sidecars", len(blobHashes),
	)

	return f.manifestFromBlobBytes(
		blobBytes,
		meta,
		derivationIdx,
	)
}

func (f *DerivationSourceFetcher) manifestFromBlobBytes(
	b []byte,
	meta *metadata.TaikoProposalMetadataShasta,
	derivationIdx int,
) (*DerivationSourcePayload, error) {
	var (
		offset                   = int(meta.GetEventData().Sources[derivationIdx].BlobSlice.Offset.Uint64())
		defaultPayload           = &DerivationSourcePayload{Default: true}
		derivationSourceManifest = new(manifest.DerivationSourceManifest)
	)
	version, size, err := ExtractVersionAndSize(b, offset)
	if err != nil {
		log.Warn("Failed to extract version or size in blob bytes, use default payload instead", "err", err)
		return defaultPayload, nil
	}

	if version != manifest.ShastaPayloadVersion {
		log.Warn("Unsupported manifest version, use default payload instead", "version", version)
		return defaultPayload, nil
	}

	log.Info("Extracted manifest version and size from blobs", "version", version, "size", size)

	// Ensure the blob slice [offset+64, offset+64+size) is within bounds before slicing.
	start := offset + 64
	if start > len(b) || uint64(len(b)-start) < size {
		log.Warn(
			"Invalid manifest bounds in blob bytes, use default payload instead",
			"version", version,
			"offset", offset,
			"size", size,
			"blobLen", len(b),
		)
		return defaultPayload, nil
	}
	encoded, err := utils.Decompress(b[start : start+int(size)])
	// Decompress the manifest bytes.
	if err != nil {
		log.Warn(
			"Failed to decompress manifest bytes, use default payload instead",
			"version", version,
			"offset", offset,
			"size", size,
			"error", err,
		)
		return defaultPayload, nil
	}

	if err = rlp.DecodeBytes(encoded, derivationSourceManifest); err != nil {
		log.Warn("Failed to decode derivation source manifest bytes, use default payload instead", "error", err)
		return defaultPayload, nil
	}
	if err = validateManifestTransactions(derivationSourceManifest); err != nil {
		log.Warn("Invalid manifest transaction encoding, use default payload instead", "error", err)
		return defaultPayload, nil
	}

	// A forced-inclusion source must contain exactly one block. This is keyed on the source's
	// isForcedInclusion flag (not its position in the array) to match the derivation spec and the
	// Rust client.
	if meta.GetEventData().Sources[derivationIdx].IsForcedInclusion &&
		len(derivationSourceManifest.Blocks) != 1 {
		log.Warn(
			"Invalid blocks count in forced-inclusion source manifest, use default payload instead",
			"blobs", len(meta.GetEventData().Sources[derivationIdx].BlobSlice.BlobHashes),
			"blocks", len(derivationSourceManifest.Blocks),
		)
		return defaultPayload, nil
	}

	maxBlocks := rpc.DerivationSourceMaxBlocks(f.cli.L2.ChainID, meta.GetTimestamp())
	if len(derivationSourceManifest.Blocks) > maxBlocks {
		log.Warn(
			"Too many blocks in the manifest, use default payload instead",
			"blocks", len(derivationSourceManifest.Blocks),
			"max", maxBlocks,
		)
		return defaultPayload, nil
	}

	payload := &DerivationSourcePayload{
		BlockPayloads: make([]*BlockPayload, len(derivationSourceManifest.Blocks)),
	}
	for i, block := range derivationSourceManifest.Blocks {
		payload.BlockPayloads[i] = &BlockPayload{BlockManifest: *block}
	}

	return payload, nil
}

// ExtractVersionAndSize reads the version and size words at offset. A version above uint64 is an error, and a smaller
// one counts by its low 32 bits. The size counts by its low 64 bits. All derivation clients do the same.
func ExtractVersionAndSize(data []byte, offset int) (uint32, uint64, error) {
	if len(data) < offset+32 {
		return 0, 0, fmt.Errorf("insufficient data: need at least %d bytes, got %d", offset+32, len(data))
	}
	version := new(big.Int).SetBytes(data[offset : offset+32])
	if !version.IsUint64() {
		return 0, 0, fmt.Errorf("version number %d too large", version)
	}
	if len(data) < offset+64 {
		return 0, 0, fmt.Errorf("insufficient data: need at least %d bytes, got %d", offset+64, len(data))
	}
	size := new(big.Int).SetBytes(data[offset+32 : offset+64])

	return uint32(version.Uint64()), size.Uint64(), nil
}

// ValidateMetadata validates block-level metadata according to protocol rules, return true if validation passes.
func ValidateMetadata(
	rpc *rpc.Client,
	sourcePayload *DerivationSourcePayload,
	event *shastaBindings.ShastaInboxClientProposed,
	proposalTimestamp uint64,
	originBlockNumber uint64,
	parentAnchorBlockNumber uint64,
	isForcedInclusion bool,
) bool {
	return !sourcePayload.Default &&
		validateMetadataTimestamp(sourcePayload, proposalTimestamp, rpc.L2.ChainID) &&
		validateAnchorBlockNumber(
			sourcePayload, originBlockNumber, parentAnchorBlockNumber, event, isForcedInclusion, rpc.L2.ChainID,
		) &&
		validateGasLimit(sourcePayload, sourcePayload.ParentBlock.Number(), sourcePayload.ParentBlock.GasLimit())
}

func validateMetadataTimestamp(
	sourcePayload *DerivationSourcePayload,
	proposalTimestamp uint64,
	chainID *big.Int,
) bool {
	parentTimestamp := sourcePayload.ParentBlock.Time()

	for i := range sourcePayload.BlockPayloads {
		lowerBound := ComputeTimestampLowerBound(parentTimestamp, proposalTimestamp, chainID)
		blockTimestamp := sourcePayload.BlockPayloads[i].Timestamp
		if blockTimestamp < lowerBound || blockTimestamp > proposalTimestamp {
			log.Info(
				"Invalid block timestamp",
				"blockIndex", i,
				"timestamp", blockTimestamp,
				"lowerBound", lowerBound,
				"upperBound", proposalTimestamp,
			)
			return false
		}

		parentTimestamp = blockTimestamp
	}

	return true
}

// ComputeTimestampLowerBound calculates the minimum allowed timestamp for the next block.
//
// The lower bound is determined by taking the maximum of three constraints:
//  1. parent_timestamp + 1: Blocks must progress forward in time.
//  2. proposal_timestamp - TIMESTAMP_MAX_OFFSET: Blocks cannot be too far in the past relative
//     to the proposal.
//  3. SHASTA_FORK_TIME: No block may predate the chain's Shasta fork activation timestamp.
func ComputeTimestampLowerBound(parentTimestamp, proposalTimestamp uint64, chainID *big.Int) uint64 {
	timestampMaxOffset := manifest.TimestampMaxOffsetByChainID(chainID)

	lowerBound := parentTimestamp + 1
	if proposalTimestamp > timestampMaxOffset {
		lowerBound = max(lowerBound, proposalTimestamp-timestampMaxOffset)
	}

	return max(lowerBound, manifest.ShastaForkTimeByChainID(chainID))
}

func validateAnchorBlockNumber(
	sourcePayload *DerivationSourcePayload,
	originBlockNumber uint64,
	parentAnchorBlockNumber uint64,
	event *shastaBindings.ShastaInboxClientProposed,
	isForcedInclusion bool,
	chainID *big.Int,
) bool {
	var (
		originalParentAnchorNumber = parentAnchorBlockNumber
		anchorMaxOffset            = manifest.AnchorMaxOffsetByChainID(chainID)
	)
	for i := range sourcePayload.BlockPayloads {
		anchorBlockNumber := sourcePayload.BlockPayloads[i].AnchorBlockNumber

		if anchorBlockNumber < parentAnchorBlockNumber {
			log.Info(
				"Invalid anchor block number: non-monotonic progression",
				"proposal", event.Id,
				"blockIndex", i,
				"anchorBlockNumber", anchorBlockNumber,
				"parentAnchorBlockNumber", parentAnchorBlockNumber,
			)
			return false
		}

		if anchorBlockNumber > originBlockNumber {
			log.Info(
				"Invalid anchor block number: cannot be newer than origin block",
				"proposal", event.Id,
				"blockIndex", i,
				"anchorBlockNumber", anchorBlockNumber,
				"originBlockNumber", originBlockNumber,
			)
			return false
		}

		if originBlockNumber > anchorMaxOffset &&
			anchorBlockNumber < originBlockNumber-anchorMaxOffset {
			log.Info(
				"Invalid anchor block number: excessive lag",
				"proposal", event.Id,
				"blockIndex", i,
				"anchorBlockNumber", anchorBlockNumber,
				"minRequired", originBlockNumber-anchorMaxOffset,
			)
			return false
		}

		parentAnchorBlockNumber = anchorBlockNumber
	}

	// Forced inclusion protection: For non-forced proposals, if no blocks have valid anchor numbers greater than its
	// parent's, the entire payload is replaced with the default payload, penalizing proposals that fail to provide
	// proper L1 anchoring.
	if !isForcedInclusion && parentAnchorBlockNumber == originalParentAnchorNumber {
		log.Info(
			"Invalid anchor block numbers: no valid anchor numbers greater than parent's",
			"proposal", event.Id,
			"parentAnchorBlockNumber", originalParentAnchorNumber,
		)
		return false
	}

	return true
}

func validateGasLimit(
	sourcePayload *DerivationSourcePayload,
	parentBlockNumber *big.Int,
	parentGasLimit uint64,
) bool {
	// NOTE: When the parent block is not the genesis block, its gas limit always contains the
	// legacy or post-Shasta anchor transaction gas limit, which always equals consensus.AnchorV3V4GasLimit.
	// Therefore, we need to subtract consensus.AnchorV3V4GasLimit from the parent gas limit to get
	// the real gas limit from parent block metadata.
	if parentBlockNumber.Cmp(common.Big0) != 0 {
		parentGasLimit = parentGasLimit - consensus.AnchorV3V4GasLimit
	}
	for i := range sourcePayload.BlockPayloads {
		upperGasBound := min(
			parentGasLimit*(manifest.GasLimitChangeDenominator+manifest.MaxBlockGasLimitMaxChange)/
				manifest.GasLimitChangeDenominator,
			manifest.MaxBlockGasLimit,
		)
		lowerGasBound := min(max(
			parentGasLimit*(manifest.GasLimitChangeDenominator-manifest.MaxBlockGasLimitMaxChange)/
				manifest.GasLimitChangeDenominator,
			manifest.MinBlockGasLimit,
		), upperGasBound)

		if sourcePayload.BlockPayloads[i].GasLimit < lowerGasBound ||
			sourcePayload.BlockPayloads[i].GasLimit > upperGasBound {
			log.Info(
				"Invalid gas limit",
				"blockIndex", i,
				"gasLimit", sourcePayload.BlockPayloads[i].GasLimit,
				"lowerBound", lowerGasBound,
				"upperBound", upperGasBound,
			)
			return false
		}

		parentGasLimit = sourcePayload.BlockPayloads[i].GasLimit
	}

	return true
}

// ApplyInheritedMetadata assigns proposer, anchor, gas limit, and timestamp values to each block by inheriting
// from the parent block metadata.
func ApplyInheritedMetadata(
	sourcePayload *DerivationSourcePayload,
	event *shastaBindings.ShastaInboxClientProposed,
	timestamp uint64,
	anchorBlockNumber uint64,
	chainID *big.Int,
) {
	var (
		parentTimestamp = sourcePayload.ParentBlock.Time()
		parentGasLimit  = sourcePayload.ParentBlock.GasLimit()
	)
	if sourcePayload.ParentBlock.Number().Cmp(common.Big0) != 0 {
		parentGasLimit -= consensus.AnchorV3V4GasLimit
	}

	for i := range sourcePayload.BlockPayloads {
		lowerBound := ComputeTimestampLowerBound(parentTimestamp, timestamp, chainID)

		sourcePayload.BlockPayloads[i].Timestamp = lowerBound
		sourcePayload.BlockPayloads[i].Coinbase = event.Proposer
		sourcePayload.BlockPayloads[i].AnchorBlockNumber = anchorBlockNumber
		sourcePayload.BlockPayloads[i].GasLimit = parentGasLimit

		parentTimestamp = lowerBound
	}
}
