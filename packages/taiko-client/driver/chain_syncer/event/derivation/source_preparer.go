package derivation

import (
	"fmt"

	"github.com/ethereum/go-ethereum/core/types"
	"github.com/ethereum/go-ethereum/log"

	"github.com/taikoxyz/taiko-mono/packages/taiko-client/bindings/manifest"
	"github.com/taikoxyz/taiko-mono/packages/taiko-client/bindings/metadata"
	"github.com/taikoxyz/taiko-mono/packages/taiko-client/pkg/rpc"
)

// PrepareSourcePayload applies forced metadata before validation and replaces invalid sources
// wholesale with one empty block inheriting metadata from the actual parent.
func PrepareSourcePayload(
	cli *rpc.Client,
	sourcePayload *DerivationSourcePayload,
	parent *types.Block,
	meta *metadata.TaikoProposalMetadataShasta,
	parentAnchorBlockNumber uint64,
	isForcedInclusion bool,
) {
	sourcePayload.ParentBlock = parent
	// Forced sources retain their candidates while inheriting metadata before validation.
	if isForcedInclusion {
		ApplyInheritedMetadata(
			sourcePayload,
			meta.GetEventData(),
			meta.GetTimestamp(),
			parentAnchorBlockNumber,
			cli.L2.ChainID,
		)
	}

	if !ValidateMetadata(
		cli,
		sourcePayload,
		meta.GetEventData(),
		meta.GetTimestamp(),
		meta.GetRawBlockHeight().Uint64()-1,
		parentAnchorBlockNumber,
		isForcedInclusion,
	) {
		sourcePayload.Default = true
		sourcePayload.BlockPayloads = []*BlockPayload{
			{BlockManifest: manifest.BlockManifest{Transactions: types.Transactions{}}},
		}
		ApplyInheritedMetadata(
			sourcePayload,
			meta.GetEventData(),
			meta.GetTimestamp(),
			parentAnchorBlockNumber,
			cli.L2.ChainID,
		)
		log.Info(
			"Use default derivation payload",
			"proposalID", meta.GetEventData().Id,
			"proposer", meta.GetEventData().Proposer,
			"anchorBlockNumber", parentAnchorBlockNumber,
		)
	}
}

// ProcessSources fetches every source before insertion and prepares each against the parent
// returned by the previous insertion. The callbacks supply blob data and execution-chain state.
func ProcessSources(
	cli *rpc.Client, meta *metadata.TaikoProposalMetadataShasta, parent *types.Block,
	fetch func(int) (*DerivationSourcePayload, error),
	anchorAt func(*types.Block) (uint64, error),
	insert func(int, *DerivationSourcePayload) (*types.Block, error),
) (*types.Block, error) {
	sources := meta.GetEventData().Sources
	payloads := make([]*DerivationSourcePayload, len(sources))
	for i := range sources {
		payload, err := fetch(i)
		if err != nil {
			return nil, fmt.Errorf("failed to fetch derivation payload for index %d: %w", i, err)
		}
		payloads[i] = payload
	}
	for i, payload := range payloads {
		if payload == nil {
			return nil, fmt.Errorf("missing derivation payload for index %d", i)
		}
		log.Info("Processing derivation source", "proposalID", meta.GetEventData().Id,
			"proposer", meta.GetEventData().Proposer, "l1Height", meta.GetRawBlockHeight(), "l1Hash", meta.GetRawBlockHash(),
			"index", i, "blocks", len(payload.BlockPayloads), "parentBlockID", parent.Number(),
			"parentHash", parent.Hash(), "parentGasLimit", parent.GasLimit(), "parentTimestamp", parent.Time())
		anchor, err := anchorAt(parent)
		if err != nil {
			return nil, err
		}
		PrepareSourcePayload(cli, payload, parent, meta, anchor, sources[i].IsForcedInclusion)
		parent, err = insert(i, payload)
		if err != nil {
			return nil, err
		}
	}
	return parent, nil
}
