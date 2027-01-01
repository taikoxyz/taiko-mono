package event

import (
	"context"
	"fmt"
	"math/big"
	"net/url"
	"time"

	"github.com/ethereum/go-ethereum/accounts/abi/bind"
	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/common/hexutil"
	"github.com/ethereum/go-ethereum/core/types"
	"github.com/ethereum/go-ethereum/log"
	"github.com/ethereum/go-ethereum/params"

	"github.com/taikoxyz/taiko-mono/packages/taiko-client/bindings/encoding"
	"github.com/taikoxyz/taiko-mono/packages/taiko-client/bindings/manifest"
	"github.com/taikoxyz/taiko-mono/packages/taiko-client/bindings/metadata"
	shastaBindings "github.com/taikoxyz/taiko-mono/packages/taiko-client/bindings/shasta"
	anchorTxConstructor "github.com/taikoxyz/taiko-mono/packages/taiko-client/driver/anchor_tx_constructor"
	"github.com/taikoxyz/taiko-mono/packages/taiko-client/driver/chain_syncer/beaconsync"
	blocksInserter "github.com/taikoxyz/taiko-mono/packages/taiko-client/driver/chain_syncer/event/blocks_inserter"
	derivation "github.com/taikoxyz/taiko-mono/packages/taiko-client/driver/chain_syncer/event/derivation"
	"github.com/taikoxyz/taiko-mono/packages/taiko-client/driver/state"
	"github.com/taikoxyz/taiko-mono/packages/taiko-client/internal/metrics"
	eventIterator "github.com/taikoxyz/taiko-mono/packages/taiko-client/pkg/chain_iterator/event_iterator"
	"github.com/taikoxyz/taiko-mono/packages/taiko-client/pkg/rpc"
)

// Syncer responsible for letting the L2 execution engine catching up with protocol's latest
// pending block through deriving L1 calldata.
type Syncer struct {
	rpc             *rpc.Client
	state           *state.State
	progressTracker *beaconsync.SyncProgressTracker
	blocksInserter  blocksInserter.Inserter

	lastInsertedProposalID *big.Int
	reorgDetectedFlag      bool

	derivationSourceFetcher *derivation.DerivationSourceFetcher
}

func NewSyncer(
	client *rpc.Client,
	state *state.State,
	progressTracker *beaconsync.SyncProgressTracker,
	blobServerEndpoint *url.URL,
	latestSeenProposalCh chan *encoding.LastSeenProposal,
) *Syncer {
	blobDataSource := rpc.NewBlobDataSource(client, blobServerEndpoint)

	return &Syncer{
		rpc:             client,
		state:           state,
		progressTracker: progressTracker,
		blocksInserter: blocksInserter.NewBlocksInserter(
			client,
			anchorTxConstructor.New(client),
			latestSeenProposalCh,
		),
		derivationSourceFetcher: derivation.NewDerivationSourceFetcher(client, blobDataSource),
	}
}

// ProcessL1Blocks handles the proposals from the L1Current cursor to the L1 head, and starts again after an L1 reorg.
func (s *Syncer) ProcessL1Blocks(ctx context.Context) error {
	for {
		if err := s.processL1Blocks(ctx); err != nil {
			return fmt.Errorf("failed to process L1 blocks: %w", err)
		}

		// If the L1 chain has been reorged, we process the new L1 blocks again with
		// the new L1Current cursor.
		if s.reorgDetectedFlag {
			s.reorgDetectedFlag = false
			continue
		}

		return nil
	}
}

func (s *Syncer) processL1Blocks(ctx context.Context) error {
	var (
		l1End          = s.state.GetL1Head()
		startL1Current = s.state.GetL1Current()
	)
	// If there is a L1 reorg, sometimes this will happen.
	if startL1Current.Number.Uint64() >= l1End.Number.Uint64() && startL1Current.Hash() != l1End.Hash() {
		newL1Current, err := s.rpc.L1.HeaderByNumber(ctx, new(big.Int).Sub(l1End.Number, common.Big1))
		if err != nil {
			return fmt.Errorf("failed to fetch L1 header during reorg detection: %w", err)
		}

		log.Info(
			"Reorg detected",
			"oldL1CurrentHeight", startL1Current.Number,
			"oldL1CurrentHash", startL1Current.Hash(),
			"newL1CurrentHeight", newL1Current.Number,
			"newL1CurrentHash", newL1Current.Hash(),
			"l1Head", l1End.Number,
		)

		s.state.SetL1Current(newL1Current)
		s.lastInsertedProposalID = nil
	}

	iter, err := eventIterator.NewProposalIterator(ctx, &eventIterator.ProposalIteratorConfig{
		RpcClient:       s.rpc,
		StartHeight:     s.state.GetL1Current().Number,
		EndHeight:       l1End.Number,
		OnProposalEvent: s.onProposal,
	})
	if err != nil {
		return fmt.Errorf("failed to create event iterator: %w", err)
	}

	if err := iter.Iter(); err != nil {
		return fmt.Errorf("failed to iterate through events: %w", err)
	}

	// If there is a L1 reorg, we don't update the L1Current cursor.
	if !s.reorgDetectedFlag {
		s.state.SetL1Current(l1End)
		metrics.DriverL1CurrentHeightGauge.Set(float64(s.state.GetL1Current().Number.Uint64()))
	}

	return nil
}

func (s *Syncer) onProposal(
	ctx context.Context,
	meta *metadata.TaikoProposalMetadataShasta,
	endIter eventIterator.EndProposalEventIterFunc,
) error {
	return s.processProposal(ctx, meta, endIter)
}

func (s *Syncer) processProposal(
	ctx context.Context,
	meta *metadata.TaikoProposalMetadataShasta,
	endIter eventIterator.EndProposalEventIterFunc,
) error {
	if meta.GetEventData().Id.Cmp(common.Big0) == 0 {
		s.lastInsertedProposalID = common.Big0
		log.Debug("Ignore genesis proposal event", "proposalID", meta.GetEventData().Id)
		return nil
	}

	// Skip the check right after a P2P sync, which leaves no L1Origin to check, and for proposal 1: it has no
	// previous proposal, and checking proposal 0 would look like a reorg back to genesis.
	if id := meta.GetEventData().Id; !s.progressTracker.Triggered() && id.Cmp(common.Big1) > 0 {
		reorgCheckResult, err := s.rpc.CheckL1Reorg(ctx, new(big.Int).Sub(id, common.Big1))
		if err != nil {
			return fmt.Errorf("failed to check whether L1 chain has been reorged: %w", err)
		}

		if reorgCheckResult.IsReorged {
			log.Info(
				"Reset L1Current cursor due to L1 reorg",
				"l1CurrentHeightOld", s.state.GetL1Current().Number,
				"l1CurrentHashOld", s.state.GetL1Current().Hash(),
				"l1CurrentHeightNew", reorgCheckResult.L1CurrentToReset.Number,
				"l1CurrentHashNew", reorgCheckResult.L1CurrentToReset.Hash(),
				"lastInsertedProposalIDOld", s.lastInsertedProposalID,
				"lastInsertedProposalIDNew", reorgCheckResult.LastHandledProposalIDToReset,
			)
			s.state.SetL1Current(reorgCheckResult.L1CurrentToReset)
			s.lastInsertedProposalID = reorgCheckResult.LastHandledProposalIDToReset
			s.reorgDetectedFlag = true
			endIter()

			return nil
		}
	}

	if s.lastInsertedProposalID != nil && meta.GetEventData().Id.Cmp(s.lastInsertedProposalID) <= 0 {
		log.Debug(
			"Skip already inserted proposal",
			"proposalID", meta.GetEventData().Id,
			"lastInsertedProposalID", s.lastInsertedProposalID,
		)
		return nil
	}

	log.Info(
		"New Proposed event",
		"proposalID", meta.GetEventData().Id,
		"proposer", meta.GetEventData().Proposer,
		"derivationSources", len(meta.GetEventData().Sources),
		"l1Height", meta.GetRawBlockHeight(),
		"l1Hash", meta.GetRawBlockHash(),
	)

	// If the event's timestamp is in the future, we wait until the timestamp is reached, should
	// only happen when testing.
	if meta.GetTimestamp() > uint64(time.Now().Unix()) {
		log.Warn(
			"Future L2 block, waiting",
			"L2BlockTimestamp", meta.GetTimestamp(),
			"now", time.Now().Unix(),
		)
		time.Sleep(time.Until(time.Unix(int64(meta.GetTimestamp()), 0)))
	}

	id := meta.GetEventData().Id
	parent, err := proposalParent(ctx, id, s.rpc.L2.BlockByNumber, s.rpc.L2Engine.LastBlockIDByBatchID)
	if err != nil {
		return err
	}
	_, err = derivation.ProcessSources(s.rpc, meta, parent,
		func(index int) (*derivation.DerivationSourcePayload, error) {
			return s.derivationSourceFetcher.Fetch(ctx, meta, index)
		},
		func(parent *types.Block) (uint64, error) {
			return parentAnchorNumber(ctx, s.rpc.L2.ChainID, id, parent,
				s.rpc.GetAnchorState, s.rpc.GetSyncedL1SnippetFromAnchor)
		},
		func(_ int, payload *derivation.DerivationSourcePayload) (*types.Block, error) {
			lastID, err := s.blocksInserter.InsertBlocksWithManifest(ctx, meta, payload, endIter)
			if err != nil {
				return nil, fmt.Errorf("failed to insert proposal blocks: %w", err)
			}
			return s.rpc.WaitL2Block(ctx, lastID)
		})
	if err != nil {
		return err
	}
	metrics.DriverL1CurrentHeightGauge.Set(float64(meta.GetRawBlockHeight().Uint64()))
	s.lastInsertedProposalID = meta.GetEventData().Id

	if s.progressTracker.Triggered() {
		s.progressTracker.ClearMeta()
	}
	return nil
}

func proposalParent(ctx context.Context, id *big.Int,
	blockByNumber func(context.Context, *big.Int) (*types.Block, error),
	lastBlockID func(context.Context, *big.Int) (*hexutil.Big, error),
) (*types.Block, error) {
	if id.Cmp(common.Big1) == 0 {
		parent, err := blockByNumber(ctx, common.Big0)
		if err != nil {
			return nil, fmt.Errorf("failed to fetch genesis block: %w", err)
		}
		return parent, nil
	}
	previous := new(big.Int).Sub(id, common.Big1)
	last, err := lastBlockID(ctx, previous)
	if err != nil {
		return nil, fmt.Errorf("failed to fetch last L1 origin for proposal: %w", err)
	}
	if last == nil {
		return nil, fmt.Errorf("no last L1 origin found for proposal %s", previous)
	}
	return blockByNumber(ctx, last.ToInt())
}

func parentAnchorNumber(ctx context.Context, chainID, proposalID *big.Int, parent *types.Block,
	getState func(*bind.CallOpts) (*shastaBindings.AnchorBlockState, error),
	readTx func(*types.Transaction) (common.Hash, uint64, error),
) (uint64, error) {
	if chainID.Cmp(params.TaikoMainnetNetworkID) == 0 &&
		proposalID.Uint64() <= manifest.MainnetAnchorCheckSkipProposalOffset {
		_, n, err := readTx(parent.Transactions()[0])
		return n, err
	}
	state, err := getState(&bind.CallOpts{BlockHash: parent.Hash(), Context: ctx})
	if err != nil {
		return 0, err
	}
	if proposalID.Cmp(common.Big1) == 0 && parent.Number().Sign() != 0 {
		_, n, err := readTx(parent.Transactions()[0])
		return n, err
	}
	return state.AnchorBlockNumber.Uint64(), nil
}

func (s *Syncer) BlocksInserter() *blocksInserter.Shasta {
	return s.blocksInserter.(*blocksInserter.Shasta)
}
