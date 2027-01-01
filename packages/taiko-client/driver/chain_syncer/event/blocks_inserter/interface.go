package blocksinserter

import (
	"context"
	"math/big"

	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/core/rawdb"
	"github.com/ethereum/go-ethereum/core/types"

	"github.com/taikoxyz/taiko-mono/packages/taiko-client/bindings/metadata"
	derivation "github.com/taikoxyz/taiko-mono/packages/taiko-client/driver/chain_syncer/event/derivation"
	eventIterator "github.com/taikoxyz/taiko-mono/packages/taiko-client/pkg/chain_iterator/event_iterator"
)

type Inserter interface {
	InsertBlocksWithManifest(
		ctx context.Context,
		metadata *metadata.TaikoProposalMetadataShasta,
		sourcePayload *derivation.DerivationSourcePayload,
		endIter eventIterator.EndProposalEventIterFunc,
	) (*big.Int, error)
}

type createExecutionPayloadsMetaData struct {
	BlockID               *big.Int
	ProposalID            *big.Int
	ExtraData             []byte
	SuggestedFeeRecipient common.Address
	GasLimit              uint64
	MixHash               common.Hash
	Timestamp             uint64
	ParentHash            common.Hash
	L1Origin              *rawdb.L1Origin
	Txs                   types.Transactions
	BaseFee               *big.Int
	// ExpectedBlockHash, when set, is the hash the built block must have before it is inserted.
	ExpectedBlockHash *common.Hash
}

// verifiedCheckpoint holds the latest verified checkpoint info used for setting Safe/Finalized hash.
type verifiedCheckpoint struct {
	BlockID   *big.Int
	BlockHash common.Hash
}
