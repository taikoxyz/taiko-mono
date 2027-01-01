package metadata

import (
	"math/big"

	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/core/types"

	shastaBindings "github.com/taikoxyz/taiko-mono/packages/taiko-client/bindings/shasta"
)

// Ensure TaikoProposalMetadataShasta implements TaikoBlockMetaData.
var _ TaikoProposalMetaData = (*TaikoProposalMetadataShasta)(nil)

// TaikoProposalMetadataShasta is the metadata of a Shasta Taiko proposal.
type TaikoProposalMetadataShasta struct {
	*shastaBindings.ShastaInboxClientProposed
	timestamp uint64
}

func NewTaikoProposalMetadataShasta(
	e *shastaBindings.ShastaInboxClientProposed,
	timestamp uint64,
) *TaikoProposalMetadataShasta {
	return &TaikoProposalMetadataShasta{
		ShastaInboxClientProposed: e,
		timestamp:                 timestamp,
	}
}

// Shasta implements TaikoProposalMetaData interface.
func (m *TaikoProposalMetadataShasta) Shasta() TaikoProposalMetaDataShasta {
	return m
}

// IsShasta implements TaikoProposalMetaData interface.
func (m *TaikoProposalMetadataShasta) IsShasta() bool {
	return true
}

// GetRawBlockHeight returns the raw L1 block height.
func (m *TaikoProposalMetadataShasta) GetRawBlockHeight() *big.Int {
	return new(big.Int).SetUint64(m.Raw.BlockNumber)
}

// GetRawBlockHash returns the raw L1 block hash.
func (m *TaikoProposalMetadataShasta) GetRawBlockHash() common.Hash {
	return m.Raw.BlockHash
}

// GetTxIndex returns the transaction index.
func (m *TaikoProposalMetadataShasta) GetTxIndex() uint {
	return m.Raw.TxIndex
}

// GetTxHash returns the transaction hash.
func (m *TaikoProposalMetadataShasta) GetTxHash() common.Hash {
	return m.Raw.TxHash
}

func (m *TaikoProposalMetadataShasta) GetProposer() common.Address {
	return m.Proposer
}

// GetCoinbase returns block coinbase. Sets it to common.Address{}, because we need to fetch the value from blob.
func (m *TaikoProposalMetadataShasta) GetCoinbase() common.Address {
	return common.Address{}
}

func (m *TaikoProposalMetadataShasta) GetLog() *types.Log {
	return &m.Raw
}

func (m *TaikoProposalMetadataShasta) GetBlobHashes(idx int) []common.Hash {
	var blobHashes []common.Hash
	for _, hash := range m.Sources[idx].BlobSlice.BlobHashes {
		blobHashes = append(blobHashes, hash)
	}
	return blobHashes
}

func (m *TaikoProposalMetadataShasta) GetBlobTimestamp(idx int) uint64 {
	return m.Sources[idx].BlobSlice.Timestamp.Uint64()
}

func (m *TaikoProposalMetadataShasta) GetProposalID() *big.Int {
	return m.Id
}

func (m *TaikoProposalMetadataShasta) GetEventData() *shastaBindings.ShastaInboxClientProposed {
	return m.ShastaInboxClientProposed
}

func (m *TaikoProposalMetadataShasta) GetTimestamp() uint64 {
	return m.timestamp
}
