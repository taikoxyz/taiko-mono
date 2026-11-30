package blocksinserter

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"math/big"

	"github.com/ethereum/go-ethereum"
	"github.com/ethereum/go-ethereum/beacon/engine"
	"github.com/ethereum/go-ethereum/common"
	consensus "github.com/ethereum/go-ethereum/consensus/taiko"
	"github.com/ethereum/go-ethereum/core/rawdb"
	"github.com/ethereum/go-ethereum/core/types"
	"github.com/ethereum/go-ethereum/crypto"
	"github.com/ethereum/go-ethereum/log"
	"github.com/ethereum/go-ethereum/miner"
	"github.com/ethereum/go-ethereum/rlp"
	"github.com/holiman/uint256"
	"golang.org/x/sync/errgroup"

	"github.com/taikoxyz/taiko-mono/packages/taiko-client/bindings/encoding"
	"github.com/taikoxyz/taiko-mono/packages/taiko-client/bindings/metadata"
	anchorTxConstructor "github.com/taikoxyz/taiko-mono/packages/taiko-client/driver/anchor_tx_constructor"
	derivation "github.com/taikoxyz/taiko-mono/packages/taiko-client/driver/chain_syncer/event/derivation"
	"github.com/taikoxyz/taiko-mono/packages/taiko-client/internal/metrics"
	"github.com/taikoxyz/taiko-mono/packages/taiko-client/pkg/preconf"
	"github.com/taikoxyz/taiko-mono/packages/taiko-client/pkg/rpc"
	"github.com/taikoxyz/taiko-mono/packages/taiko-client/pkg/utils"
)

// errBatchNotKnown is returned when a batch is not known in the canonical chain.
var errBatchNotKnown = errors.New("batch not known in canonical chain")

// createPayloadAndSetHead tries to insert a new head block to the L2 execution engine's local
// block chain through Engine APIs.
func createPayloadAndSetHead(
	ctx context.Context,
	cli *rpc.Client,
	meta *createPayloadAndSetHeadMetaData,
	anchorTx *types.Transaction,
) (*engine.ExecutableData, error) {
	log.Debug(
		"Try to insert a new L2 head block",
		"parentNumber", meta.Parent.Number,
		"parentHash", meta.Parent.Hash(),
		"l1Origin", meta.L1Origin,
	)
	txListBytes, err := preparePayloadTransactions(meta.createExecutionPayloadsMetaData, anchorTx)
	if err != nil {
		return nil, err
	}

	// Update execution payload id for the L1 origin.
	var (
		txListHash = crypto.Keccak256Hash(txListBytes)
		args       = &miner.BuildPayloadArgs{
			Parent:       meta.ParentHash,
			Timestamp:    meta.Timestamp,
			FeeRecipient: meta.SuggestedFeeRecipient,
			Random:       meta.MixHash,
			Withdrawals:  make([]*types.Withdrawal, 0),
			Version:      engine.PayloadV2,
			TxListHash:   &txListHash,
			Extra:        meta.ExtraData,
		}
	)
	meta.L1Origin.BuildPayloadArgsID = args.Id()

	// Create a new execution payload and set the chain head.
	return createExecutionPayloadsAndSetHead(
		ctx,
		cli,
		meta.createExecutionPayloadsMetaData,
		txListBytes,
		meta.VerifiedCheckpoint,
	)
}

// preparePayloadTransactions prepends the anchor transaction and reserves its header gas.
func preparePayloadTransactions(
	meta *createExecutionPayloadsMetaData,
	anchorTx *types.Transaction,
) ([]byte, error) {
	// Insert a Anchor.anchorV4 transaction at transactions list head,
	// then encode the transactions list.
	txListBytes, err := encodeAnchoredTransactions(anchorTx, meta.Txs)
	if err != nil {
		log.Error("Encode txList error", "blockID", meta.BlockID, "error", err)
		return nil, fmt.Errorf("failed to encode transaction list for block %d: %w", meta.BlockID, err)
	}

	// Increase the gas limit for the anchor block.
	meta.GasLimit += consensus.AnchorV3V4GasLimit

	return txListBytes, nil
}

// encodeAnchoredTransactions encodes the anchor-first list without changing gas or candidates.
func encodeAnchoredTransactions(anchorTx *types.Transaction, candidates types.Transactions) ([]byte, error) {
	return rlp.EncodeToBytes(append(types.Transactions{anchorTx}, candidates...))
}

// createExecutionPayloadsAndSetHead creates a new execution payloads through Engine APIs,
// and sets the head block to the L2 execution engine's local block chain.
func createExecutionPayloadsAndSetHead(
	ctx context.Context,
	cli *rpc.Client,
	meta *createExecutionPayloadsMetaData,
	txListBytes []byte,
	safeCheckpoint *verifiedCheckpoint,
) (payloadData *engine.ExecutableData, err error) {
	// Create a new execution payload.
	payload, err := createExecutionPayloads(ctx, cli, meta, txListBytes)
	if err != nil {
		return nil, fmt.Errorf("failed to create execution payloads: %w", err)
	}

	var lastVerifiedBlockHash common.Hash
	if safeCheckpoint != nil && safeCheckpoint.BlockID != nil && meta.BlockID.Cmp(safeCheckpoint.BlockID) > 0 {
		lastVerifiedBlockHash = safeCheckpoint.BlockHash
	}

	fc := &engine.ForkchoiceStateV1{
		HeadBlockHash:      payload.BlockHash,
		SafeBlockHash:      lastVerifiedBlockHash,
		FinalizedBlockHash: lastVerifiedBlockHash,
	}

	// Update the fork choice.
	fcRes, err := cli.L2Engine.ForkchoiceUpdate(ctx, fc, nil)
	if err != nil {
		return nil, fmt.Errorf("failed to update fork choice: %w", err)
	}
	if fcRes.PayloadStatus.Status != engine.VALID {
		return nil, fmt.Errorf("unexpected ForkchoiceUpdate response status: %s", fcRes.PayloadStatus.Status)
	}

	return payload, nil
}

// createExecutionPayloads creates a new execution payloads through Engine APIs.
func createExecutionPayloads(
	ctx context.Context,
	cli *rpc.Client,
	meta *createExecutionPayloadsMetaData,
	txListBytes []byte,
) (payloadData *engine.ExecutableData, err error) {
	attributes := &engine.PayloadAttributes{
		Timestamp:             meta.Timestamp,
		Random:                meta.MixHash,
		SuggestedFeeRecipient: meta.SuggestedFeeRecipient,
		Withdrawals:           meta.Withdrawals,
		BlockMetadata: &engine.BlockMetadata{
			Beneficiary: meta.SuggestedFeeRecipient,
			GasLimit:    meta.GasLimit,
			Timestamp:   meta.Timestamp,
			TxList:      txListBytes,
			MixHash:     meta.MixHash,
			BatchID:     meta.ProposalID,
			ExtraData:   meta.ExtraData,
		},
		BaseFeePerGas: meta.BaseFee,
		L1Origin:      meta.L1Origin,
	}

	log.Debug(
		"Payload attributes",
		"blockID", meta.BlockID,
		"timestamp", attributes.Timestamp,
		"random", attributes.Random,
		"suggestedFeeRecipient", attributes.SuggestedFeeRecipient,
		"withdrawals", len(attributes.Withdrawals),
		"gasLimit", attributes.BlockMetadata.GasLimit,
		"timestamp", attributes.BlockMetadata.Timestamp,
		"mixHash", attributes.BlockMetadata.MixHash,
		"baseFee", utils.WeiToGWei(attributes.BaseFeePerGas),
		"extraData", common.Bytes2Hex(attributes.BlockMetadata.ExtraData),
		"l1OriginHeight", attributes.L1Origin.L1BlockHeight,
		"l1OriginHash", attributes.L1Origin.L1BlockHash,
		"signature", common.Bytes2Hex(attributes.L1Origin.Signature[:]),
	)

	// Preparing a payload can move the head to its parent and stores its L1 origin, so keep both
	// to restore them if the built block does not have the expected hash.
	var (
		prevHead     *types.Header
		prevL1Origin *rawdb.L1Origin
	)
	if meta.ExpectedBlockHash != nil {
		if prevHead, err = cli.L2.HeaderByNumber(ctx, nil); err != nil {
			return nil, fmt.Errorf("failed to fetch L2 head: %w", err)
		}
		if prevL1Origin, err = cli.L2.L1OriginByID(ctx, meta.BlockID); err != nil &&
			err.Error() != ethereum.NotFound.Error() {
			return nil, fmt.Errorf("failed to get L1Origin by ID %d: %w", meta.BlockID, err)
		}
	}

	// Step 1, prepare a payload
	fcRes, err := cli.L2Engine.ForkchoiceUpdate(
		ctx,
		&engine.ForkchoiceStateV1{HeadBlockHash: meta.ParentHash},
		attributes,
	)
	if err != nil {
		return nil, fmt.Errorf("failed to update fork choice: %w", err)
	}
	if fcRes.PayloadStatus.Status != engine.VALID {
		return nil, fmt.Errorf("unexpected ForkchoiceUpdate response status: %s", fcRes.PayloadStatus.Status)
	}
	if fcRes.PayloadID == nil {
		return nil, errors.New("empty payload ID")
	}

	// Step 2, get the payload
	payload, err := cli.L2Engine.GetPayload(ctx, fcRes.PayloadID)
	if err != nil {
		return nil, fmt.Errorf("failed to get payload: %w", err)
	}

	log.Debug(
		"Payload",
		"blockID", meta.BlockID,
		"baseFee", utils.WeiToGWei(payload.BaseFeePerGas),
		"number", payload.Number,
		"hash", payload.BlockHash,
		"gasLimit", payload.GasLimit,
		"gasUsed", payload.GasUsed,
		"timestamp", payload.Timestamp,
		"headerDifficulty", payload.HeaderDifficultyOrZero(),
		"withdrawalsHash", payload.WithdrawalsHash,
	)

	// When the height had no L1 origin before, the one stored while preparing the payload stays,
	// since the engine API cannot delete it. It is replaced once a block at that height is built.
	if meta.ExpectedBlockHash != nil && payload.BlockHash != *meta.ExpectedBlockHash {
		return nil, &preconf.BlockHashMismatchError{
			BlockID:    meta.BlockID.Uint64(),
			Expected:   *meta.ExpectedBlockHash,
			Actual:     payload.BlockHash,
			RestoreErr: restoreHeadAndL1Origin(ctx, cli, prevHead, prevL1Origin),
		}
	}

	// Step 3, execute the payload
	execStatus, err := cli.L2Engine.NewPayload(ctx, payload)
	if err != nil {
		return nil, fmt.Errorf("failed to create a new payload: %w", err)
	}
	if execStatus.Status != engine.VALID {
		return nil, fmt.Errorf("unexpected NewPayload response status: %s", execStatus.Status)
	}

	return payload, nil
}

// restoreHeadAndL1Origin writes back the given L1 origin, if any, and sets the head back to the
// given block after a prepared payload is discarded. Both are attempted, and their errors joined.
func restoreHeadAndL1Origin(
	ctx context.Context,
	cli *rpc.Client,
	head *types.Header,
	l1Origin *rawdb.L1Origin,
) error {
	var errs []error
	if l1Origin != nil {
		if _, err := cli.L2Engine.UpdateL1Origin(ctx, l1Origin); err != nil {
			errs = append(errs, fmt.Errorf("failed to restore L1Origin %d: %w", l1Origin.BlockID, err))
		}
	}

	fcRes, err := cli.L2Engine.ForkchoiceUpdate(ctx, &engine.ForkchoiceStateV1{HeadBlockHash: head.Hash()}, nil)
	switch {
	case err != nil:
		errs = append(errs, fmt.Errorf("failed to restore head %s: %w", head.Hash(), err))
	case fcRes.PayloadStatus.Status != engine.VALID:
		errs = append(errs, fmt.Errorf(
			"unexpected ForkchoiceUpdate response status when restoring head: %s",
			fcRes.PayloadStatus.Status,
		))
	}

	return errors.Join(errs...)
}

// isKnownCanonicalProposal checks if all blocks in the given proposal are in the canonical chain already,
// and returns the header of the last block in the proposal if it is.
func isKnownCanonicalProposal(
	ctx context.Context,
	cli *rpc.Client,
	anchorConstructor *anchorTxConstructor.AnchorTxConstructor,
	metadata metadata.TaikoProposalMetaData,
	sourcePayload *derivation.DerivationSourcePayload,
	parent *types.Header,
) (*types.Header, bool, error) {
	if !metadata.IsShasta() {
		return nil, false, fmt.Errorf("metadata is not for post-Shasta fork blocks")
	}
	var (
		headers = make([]*types.Header, len(sourcePayload.BlockPayloads))
		g       = new(errgroup.Group)
	)

	// Check each block in the proposal, and if all blocks are preconfirmed, return the header of the last block.
	for i := 0; i < len(sourcePayload.BlockPayloads); i++ {
		g.Go(func() error {
			parentHeader, err := cli.L2.HeaderByNumber(ctx, new(big.Int).SetUint64(parent.Number.Uint64()+uint64(i)))
			if err != nil {
				if err.Error() == ethereum.NotFound.Error() {
					return errBatchNotKnown
				}
				return fmt.Errorf("failed to get parent block by number %d: %w", parent.Number.Uint64()+uint64(i), err)
			}

			createExecutionPayloadsMetaData, anchorTx, err := assembleCreateExecutionPayloadMeta(
				ctx,
				cli,
				anchorConstructor,
				metadata,
				sourcePayload,
				parentHeader,
				i,
			)
			if err != nil {
				return fmt.Errorf("failed to assemble execution payload creation metadata: %w", err)
			}

			b, err := encodeAnchoredTransactions(anchorTx, createExecutionPayloadsMetaData.Txs)
			if err != nil {
				return fmt.Errorf("failed to RLP encode tx list: %w", err)
			}

			var known bool
			if headers[i], known, err = isKnownCanonicalBlock(
				ctx,
				cli,
				&createPayloadAndSetHeadMetaData{
					createExecutionPayloadsMetaData: createExecutionPayloadsMetaData,
					Parent:                          parentHeader,
				},
				b,
				anchorTx,
			); err != nil {
				return err
			}
			if !known {
				return errBatchNotKnown
			}
			return nil
		})
	}

	// Wait for all goroutines to finish, and check for errors.
	if err := g.Wait(); err != nil {
		if errors.Is(err, errBatchNotKnown) {
			return nil, false, nil
		}
		return nil, false, err
	}

	return headers[len(headers)-1], true, nil
}

// isKnownCanonicalBlock checks if the block is in canonical chain already.
func isKnownCanonicalBlock(
	ctx context.Context,
	cli *rpc.Client,
	meta *createPayloadAndSetHeadMetaData,
	txListBytes []byte,
	anchorTx *types.Transaction,
) (*types.Header, bool, error) {
	var blockID = new(big.Int).Add(meta.Parent.Number, common.Big1)
	block, err := cli.L2.BlockByNumber(ctx, blockID)
	if err != nil && err.Error() != ethereum.NotFound.Error() {
		return nil, false, fmt.Errorf("failed to get block by number %d: %w", blockID, err)
	}

	// Helper function to log unknown block reasons.
	logUnknown := func(reason string) {
		fields := []interface{}{"blockID", blockID, "reason", reason}
		if block != nil {
			fields = append(fields, "coinbase", block.Coinbase())
		}
		log.Info("Unknown block for the canonical chain", fields...)
	}

	if block == nil {
		logUnknown("block not found")
		return nil, false, nil
	}

	var (
		txListHash = crypto.Keccak256Hash(txListBytes[:])
		args       = &miner.BuildPayloadArgs{
			Parent:       meta.Parent.Hash(),
			Timestamp:    meta.Timestamp,
			FeeRecipient: meta.SuggestedFeeRecipient,
			Random:       meta.MixHash,
			Withdrawals:  make([]*types.Withdrawal, 0),
			Version:      engine.PayloadV2,
			TxListHash:   &txListHash,
			Extra:        meta.ExtraData,
		}
		id = args.Id()
	)

	log.Info(
		"Check if block is known in canonical chain",
		"blockID", blockID,
		"blockHash", block.Hash(),
		"args", args,
	)

	l1Origin, err := cli.L2.L1OriginByID(ctx, blockID)
	if err != nil && err.Error() != ethereum.NotFound.Error() {
		return nil, false, fmt.Errorf("failed to get L1Origin by ID %d: %w", blockID, err)
	}
	// If L1Origin is not found, it means this block is synced from beacon sync.
	if l1Origin == nil {
		logUnknown("L1Origin not found")
		return nil, false, nil
	}

	if block.ParentHash() != meta.Parent.Hash() {
		logUnknown(fmt.Sprintf("parent hash mismatch: %s != %s", block.ParentHash(), meta.Parent.Hash()))
		return nil, false, nil
	}
	if block.Transactions().Len() == 0 {
		logUnknown("transactions list is empty")
		return nil, false, nil
	}
	if block.Transactions()[0].Hash() != anchorTx.Hash() {
		logUnknown(fmt.Sprintf("anchor transaction mismatch: %s != %s", block.Transactions()[0].Hash(), anchorTx.Hash()))
		return nil, false, nil
	}
	if block.UncleHash() != types.EmptyUncleHash {
		logUnknown(fmt.Sprintf("uncle hash mismatch: %s != %s", block.UncleHash(), types.EmptyUncleHash))
		return nil, false, nil
	}
	if block.Coinbase() != meta.SuggestedFeeRecipient {
		logUnknown(fmt.Sprintf("coinbase mismatch: %s != %s", block.Coinbase(), meta.SuggestedFeeRecipient))
		return nil, false, nil
	}
	unzenActive := rpc.IsUnzen(cli.L2.ChainID, block.Time())
	if !unzenActive {
		if block.Difficulty().Cmp(common.Big0) != 0 {
			logUnknown(fmt.Sprintf("difficulty mismatch: %s != 0", block.Difficulty()))
			return nil, false, nil
		}
		if block.BeaconRoot() != nil {
			logUnknown(fmt.Sprintf("unexpected parent beacon root before Unzen: %s", *block.BeaconRoot()))
			return nil, false, nil
		}
		if block.RequestsHash() != nil {
			logUnknown(fmt.Sprintf("unexpected requests hash before Unzen: %s", *block.RequestsHash()))
			return nil, false, nil
		}
	} else {
		zero := common.Hash{}
		if block.Difficulty().Cmp(common.Big0) == 0 {
			logUnknown("difficulty zero during Unzen")
			return nil, false, nil
		}
		if block.BeaconRoot() == nil || *block.BeaconRoot() != zero {
			logUnknown(fmt.Sprintf("parent beacon root mismatch: %v != %v", block.BeaconRoot(), zero))
			return nil, false, nil
		}
		if block.RequestsHash() == nil || *block.RequestsHash() != types.EmptyRequestsHash {
			logUnknown(fmt.Sprintf("requests hash mismatch: %v != %s", block.RequestsHash(), types.EmptyRequestsHash))
			return nil, false, nil
		}
		if block.BlobGasUsed() == nil || *block.BlobGasUsed() != 0 {
			logUnknown(fmt.Sprintf("blob gas used mismatch: %v != 0", block.BlobGasUsed()))
			return nil, false, nil
		}
		if block.ExcessBlobGas() == nil || *block.ExcessBlobGas() != 0 {
			logUnknown(fmt.Sprintf("excess blob gas mismatch: %v != 0", block.ExcessBlobGas()))
			return nil, false, nil
		}
	}
	if block.MixDigest() != meta.MixHash {
		logUnknown(fmt.Sprintf("mixDigest mismatch: %s != %s", block.MixDigest(), meta.MixHash))
		return nil, false, nil
	}
	if block.Number().Uint64() != meta.BlockID.Uint64() {
		logUnknown(fmt.Sprintf("block number mismatch: %d != %d", block.Number(), meta.BlockID))
		return nil, false, nil
	}
	if block.GasLimit() != meta.GasLimit+consensus.AnchorV3V4GasLimit {
		logUnknown(fmt.Sprintf("gas limit mismatch: %d != %d", block.GasLimit(), meta.GasLimit+consensus.AnchorV3V4GasLimit))
		return nil, false, nil
	}
	if block.Time() != meta.Timestamp {
		logUnknown(fmt.Sprintf("timestamp mismatch: %d != %d", block.Time(), meta.Timestamp))
		return nil, false, nil
	}
	if !bytes.Equal(block.Extra(), meta.ExtraData) {
		logUnknown(fmt.Sprintf("extra data mismatch: %s != %s", block.Extra(), meta.ExtraData))
		return nil, false, nil
	}
	if block.BaseFee().Cmp(meta.BaseFee) != 0 {
		logUnknown(fmt.Sprintf("base fee mismatch: %s != %s", block.BaseFee(), meta.BaseFee))
		return nil, false, nil
	}
	if block.Withdrawals().Len() != 0 {
		logUnknown(fmt.Sprintf("withdrawals mismatch: %d != 0", block.Withdrawals().Len()))
		return nil, false, nil
	}
	// If the payload ID matches, it means this block is already in the canonical chain.
	if l1Origin.BuildPayloadArgsID != [8]byte{} && !bytes.Equal(l1Origin.BuildPayloadArgsID[:], id[:]) {
		logUnknown(fmt.Sprintf(
			"payload ID mismatch: l1Origin payload id: %s, current payload id %s, parentHash: %s, "+
				"timestamp: %d, suggestedFeeRecipient: %s, difficulty: %s, txListHash: %s",
			engine.PayloadID(l1Origin.BuildPayloadArgsID),
			id,
			meta.Parent.Hash().Hex(),
			meta.Timestamp,
			meta.SuggestedFeeRecipient.Hex(),
			meta.MixHash.Hex(),
			txListHash.Hex(),
		))
		return nil, false, nil
	}

	return block.Header(), true, nil
}

// assembleCreateExecutionPayloadMeta assembles the metadata for creating an execution payload,
// and the `ShastaAnchor.anchorV4` transaction for the given L2 block.
func assembleCreateExecutionPayloadMeta(
	ctx context.Context,
	cli *rpc.Client,
	anchorConstructor *anchorTxConstructor.AnchorTxConstructor,
	metadata metadata.TaikoProposalMetaData,
	sourcePayload *derivation.DerivationSourcePayload,
	parent *types.Header,
	blockIndex int,
) (*createExecutionPayloadsMetaData, *types.Transaction, error) {
	plan, err := assembleShastaBlockPlan(metadata, sourcePayload, parent, blockIndex)
	if err != nil {
		return nil, nil, err
	}
	var (
		meta          = metadata.Shasta()
		blockID       = plan.payload.BlockID
		anchorBlockID = plan.anchorBlockID
	)

	baseFee, err := cli.CalculateBaseFee(ctx, parent)
	if err != nil {
		return nil, nil, fmt.Errorf("failed to calculate base fee: %w", err)
	}

	log.Info("L2 baseFee", "blockID", blockID, "basefee", utils.WeiToGWei(baseFee))

	anchorBlockHeader, err := cli.L1.HeaderByNumber(ctx, anchorBlockID)
	if err != nil {
		return nil, nil, fmt.Errorf("failed to fetch anchor block: %w", err)
	}
	var (
		anchorBlockHeaderHash = anchorBlockHeader.Hash()
		anchorBlockHeaderRoot = anchorBlockHeader.Root
	)

	log.Info(
		"L2 anchor block",
		"number", anchorBlockID,
		"hash", anchorBlockHeaderHash,
		"root", anchorBlockHeaderRoot,
	)

	anchorTx, err := anchorConstructor.AssembleAnchorV4Tx(
		ctx,
		parent,
		anchorBlockID,
		anchorBlockHeaderHash,
		anchorBlockHeaderRoot,
		meta.GetEventData().EndOfSubmissionWindowTimestamp,
		blockID,
		baseFee,
	)
	if err != nil {
		return nil, nil, fmt.Errorf("failed to create ShastaAnchor.anchorV4 transaction: %w", err)
	}

	plan.payload.BaseFee = baseFee
	return plan.payload, anchorTx, nil
}

// shastaBlockPlan contains the pure metadata and L1 anchor target used by payload assembly.
type shastaBlockPlan struct {
	payload       *createExecutionPayloadsMetaData
	anchorBlockID *big.Int
}

// assembleShastaBlockPlan selects block fields before the RPC and anchor-signing boundary.
func assembleShastaBlockPlan(
	metadata metadata.TaikoProposalMetaData,
	sourcePayload *derivation.DerivationSourcePayload,
	parent *types.Header,
	blockIndex int,
) (*shastaBlockPlan, error) {
	if !metadata.IsShasta() {
		return nil, fmt.Errorf("metadata is not for post-Shasta fork blocks")
	}
	if blockIndex >= len(sourcePayload.BlockPayloads) {
		return nil, fmt.Errorf("block index %d out of bounds (%d)", blockIndex, len(sourcePayload.BlockPayloads))
	}
	var (
		meta          = metadata.Shasta()
		blockID       = new(big.Int).Add(parent.Number, common.Big1)
		blockInfo     = sourcePayload.BlockPayloads[blockIndex]
		anchorBlockID = new(big.Int).SetUint64(blockInfo.AnchorBlockNumber)
	)
	mixHash, err := encoding.CalculateShastaMixHash(parent.Difficulty, blockID)
	if err != nil {
		return nil, fmt.Errorf("failed to calculate mix hash: %w", err)
	}

	// Encode extraData with basefeeSharingPctg and proposal ID.
	extraData, err := encoding.EncodeShastaExtraData(meta.GetEventData().BasefeeSharingPctg, meta.GetEventData().Id)
	if err != nil {
		return nil, fmt.Errorf("failed to encode extraData: %w", err)
	}

	// Set proposalID only for the last block in the proposal.
	var proposalID *big.Int
	if len(sourcePayload.BlockPayloads)-1 == blockIndex {
		proposalID = meta.GetEventData().Id
	}

	payload := &createExecutionPayloadsMetaData{
		BlockID:               blockID,
		ProposalID:            proposalID,
		ExtraData:             extraData,
		SuggestedFeeRecipient: blockInfo.Coinbase,
		GasLimit:              blockInfo.GasLimit,
		MixHash:               common.BytesToHash(mixHash),
		Timestamp:             blockInfo.Timestamp,
		ParentHash:            parent.Hash(),
		L1Origin: &rawdb.L1Origin{
			BlockID:       blockID,
			L2BlockHash:   common.Hash{}, // Will be set by taiko-geth.
			L1BlockHeight: meta.GetRawBlockHeight(),
			L1BlockHash:   meta.GetRawBlockHash(),
		},
		Txs:         blockInfo.Transactions,
		Withdrawals: make([]*types.Withdrawal, 0),
	}
	return &shastaBlockPlan{payload: payload, anchorBlockID: anchorBlockID}, nil
}

// updateL1OriginForBlocks updates L1 origin for a proposal's blocks with the given parameters.
func updateL1OriginForBlocks(
	ctx context.Context,
	cli *rpc.Client,
	blockCount int,
	getBlockID func(i int) *big.Int,
	proposalID *big.Int,
	l1BlockHeight *big.Int,
	l1BlockHash common.Hash,
) error {
	g := new(errgroup.Group)

	for i := 0; i < blockCount; i++ {
		g.Go(func() error {
			blockID := getBlockID(i)

			header, err := cli.L2.HeaderByNumber(ctx, blockID)
			if err != nil {
				return fmt.Errorf("failed to get block by number %d: %w", blockID, err)
			}

			l1Origin := &rawdb.L1Origin{
				BlockID:       blockID,
				L2BlockHash:   header.Hash(),
				L1BlockHeight: l1BlockHeight,
				L1BlockHash:   l1BlockHash,
			}

			// Fetch the original L1Origin to get the BuildPayloadArgsID.
			originalL1Origin, err := cli.L2.L1OriginByID(ctx, blockID)
			if err != nil && err.Error() != ethereum.NotFound.Error() {
				return fmt.Errorf("failed to get L1Origin by ID %d: %w", blockID, err)
			}
			// If L1Origin is not found, it means this block is synced from beacon sync,
			// and we also won't set the `BuildPayloadArgsID` value and related fields.
			if originalL1Origin != nil {
				l1Origin.BuildPayloadArgsID = originalL1Origin.BuildPayloadArgsID
				l1Origin.Signature = originalL1Origin.Signature
				l1Origin.IsForcedInclusion = originalL1Origin.IsForcedInclusion
			}

			if _, err := cli.L2Engine.UpdateL1Origin(ctx, l1Origin); err != nil {
				return fmt.Errorf("failed to update L1Origin: %w", err)
			}

			// If this is the most recent block, update the HeadL1Origin.
			if i == blockCount-1 {
				log.Info(
					"Update head L1 origin",
					"blockID", blockID,
					"proposalID", proposalID,
					"L2BlockHash", l1Origin.L1BlockHash,
					"L1BlockHeight", l1Origin.L1BlockHeight,
					"L1BlockHash", l1Origin.L1BlockHash,
				)
				if _, err := cli.L2Engine.SetHeadL1Origin(ctx, l1Origin.BlockID); err != nil {
					return fmt.Errorf("failed to write head L1 origin: %w", err)
				}
				if _, err := cli.L2Engine.SetBatchToLastBlock(ctx, proposalID, blockID); err != nil {
					return fmt.Errorf("failed to write proposal to block mapping: %w", err)
				}
			}

			return nil
		})
	}
	return g.Wait()
}

// updateL1OriginForProposal updates the L1 origin for the given proposal's blocks.
func updateL1OriginForProposal(
	ctx context.Context,
	cli *rpc.Client,
	parentHeader *types.Header,
	metadata metadata.TaikoProposalMetaData,
	sourcePayload *derivation.DerivationSourcePayload,
) error {
	if !metadata.IsShasta() {
		return fmt.Errorf("metadata is not for post-Shasta fork blocks")
	}

	meta := metadata.Shasta()
	blockCount := len(sourcePayload.BlockPayloads)
	lastBlockID := parentHeader.Number.Uint64() + uint64(blockCount)

	return updateL1OriginForBlocks(
		ctx,
		cli,
		blockCount,
		func(i int) *big.Int {
			return new(big.Int).SetUint64(lastBlockID - uint64(blockCount-1-i))
		},
		meta.GetEventData().Id,
		meta.GetRawBlockHeight(),
		meta.GetRawBlockHash(),
	)
}

// InsertPreconfBlockFromEnvelope the inner method to insert a preconfirmation block from
// the given envelope.
func InsertPreconfBlockFromEnvelope(
	ctx context.Context,
	cli *rpc.Client,
	envelope *preconf.Envelope,
) (*types.Header, error) {
	var signature [65]byte
	if envelope.Signature != nil {
		signature = *envelope.Signature
	}

	log.Debug(
		"Inserting preconfirmation block from execution payload envelope",
		"blockID", uint64(envelope.Payload.BlockNumber),
		"blockHash", envelope.Payload.BlockHash,
		"parentHash", envelope.Payload.ParentHash,
		"timestamp", envelope.Payload.Timestamp,
		"feeRecipient", envelope.Payload.FeeRecipient,
		"headerDifficulty", envelope.HeaderDifficulty,
		"signature", common.Bytes2Hex(signature[:]),
	)

	// Ensure the preconfirmation block number is greater than the current head L1 origin block ID.
	headL1Origin, err := cli.L2.HeadL1Origin(ctx)
	if err != nil && err.Error() != ethereum.NotFound.Error() {
		return nil, fmt.Errorf("failed to fetch head L1 origin: %w", err)
	}

	// When the chain only has the genesis block, we shall skip this check.
	if headL1Origin != nil {
		if uint64(envelope.Payload.BlockNumber) <= headL1Origin.BlockID.Uint64() {
			return nil, fmt.Errorf(
				"preconfirmation block ID (%d, %s) is less than or equal to the current head L1 origin block ID (%d)",
				envelope.Payload.BlockNumber,
				envelope.Payload.BlockHash,
				headL1Origin.BlockID,
			)
		}

		ok, err := IsBasedOnCanonicalChain(ctx, cli, envelope, headL1Origin)
		if err != nil {
			return nil, fmt.Errorf(
				"failed to check if preconfirmation block (%d, %s) is in canonical chain: %w",
				envelope.Payload.BlockNumber,
				envelope.Payload.BlockHash,
				err,
			)
		}
		if !ok {
			return nil, fmt.Errorf(
				"preconfirmation block (%d, %s) is not in the canonical chain, head L1 origin: (%d, %s)",
				envelope.Payload.BlockNumber,
				envelope.Payload.BlockHash,
				headL1Origin.BlockID,
				headL1Origin.L2BlockHash,
			)
		}
	}

	if len(envelope.Payload.Transactions) == 0 {
		return nil, fmt.Errorf("no transactions data in the payload")
	}

	// Decompress the transactions list.
	decompressedTxs, err := utils.Decompress(envelope.Payload.Transactions[0])
	if err != nil {
		return nil, fmt.Errorf("failed to decompress transactions list bytes: %w", err)
	}
	var (
		txListHash = crypto.Keccak256Hash(decompressedTxs)
		args       = &miner.BuildPayloadArgs{
			Parent:       envelope.Payload.ParentHash,
			Timestamp:    uint64(envelope.Payload.Timestamp),
			FeeRecipient: envelope.Payload.FeeRecipient,
			Random:       common.Hash(envelope.Payload.PrevRandao),
			Withdrawals:  make([]*types.Withdrawal, 0),
			Version:      engine.PayloadV2,
			TxListHash:   &txListHash,
			Extra:        envelope.Payload.ExtraData,
		}
	)

	payloadID := args.Id()

	var (
		u256BaseFee       = uint256.Int(envelope.Payload.BaseFeePerGas)
		safeCheckpoint    *verifiedCheckpoint
		expectedBlockHash *common.Hash
	)

	// Blocks built through the preconfirmation API have no block hash yet. Any other envelope must
	// build into the block hash its payload carries.
	if !envelope.BuiltLocally {
		expectedBlockHash = &envelope.Payload.BlockHash
	}

	// The checkpoint lookup must use the rpc.Client for this L1 environment.
	// Passing a client from another L1 network would make the cached checkpoint invalid.
	if safeCheckpoint, err = getCheckpoint(ctx, cli); err != nil {
		log.Warn("Failed to get last finalized checkpoint of Shasta", "error", err)
	}

	log.Debug(
		"Payload arguments",
		"blockID", uint64(envelope.Payload.BlockNumber),
		"parent", args.Parent.Hex(),
		"timestamp", args.Timestamp,
		"feeRecipient", args.FeeRecipient.Hex(),
		"random", args.Random.Hex(),
		"txListHash", args.TxListHash.Hex(),
		"id", payloadID.String(),
		"signature", common.Bytes2Hex(signature[:]),
	)

	payload, err := createExecutionPayloadsAndSetHead(
		ctx,
		cli,
		&createExecutionPayloadsMetaData{
			BlockID:               new(big.Int).SetUint64(uint64(envelope.Payload.BlockNumber)),
			ExtraData:             envelope.Payload.ExtraData,
			SuggestedFeeRecipient: envelope.Payload.FeeRecipient,
			GasLimit:              uint64(envelope.Payload.GasLimit),
			MixHash:               common.Hash(envelope.Payload.PrevRandao),
			Timestamp:             uint64(envelope.Payload.Timestamp),
			ParentHash:            envelope.Payload.ParentHash,
			L1Origin: &rawdb.L1Origin{
				BlockID:            new(big.Int).SetUint64(uint64(envelope.Payload.BlockNumber)),
				L2BlockHash:        common.Hash{}, // Will be set by taiko-geth.
				L1BlockHeight:      nil,
				L1BlockHash:        common.Hash{},
				Signature:          signature,
				IsForcedInclusion:  envelope.IsForcedInclusion,
				BuildPayloadArgsID: payloadID,
			},
			BaseFee:           u256BaseFee.ToBig(),
			Withdrawals:       make([]*types.Withdrawal, 0),
			ExpectedBlockHash: expectedBlockHash,
		},
		decompressedTxs,
		safeCheckpoint,
	)
	if err != nil {
		return nil, fmt.Errorf("failed to create execution data: %w", err)
	}

	metrics.DriverL2PreconfHeadHeightGauge.Set(float64(envelope.Payload.BlockNumber))

	return cli.L2.HeaderByHash(ctx, payload.BlockHash)
}

// IsBasedOnCanonicalChain checks if the given executable data is based on the canonical chain.
func IsBasedOnCanonicalChain(
	ctx context.Context,
	cli *rpc.Client,
	envelope *preconf.Envelope,
	headL1Origin *rawdb.L1Origin,
) (bool, error) {
	canonicalParent, err := cli.L2.HeaderByNumber(ctx, new(big.Int).SetUint64(uint64(envelope.Payload.BlockNumber-1)))
	if err != nil && err.Error() != ethereum.NotFound.Error() {
		return false, fmt.Errorf("failed to fetch canonical parent block: %w", err)
	}
	// If the parent hash of the executable data matches the canonical parent block hash, it is in the canonical chain.
	if canonicalParent != nil && canonicalParent.Hash() == envelope.Payload.ParentHash {
		return true, nil
	}

	return false, nil
}
