package indexer

import (
	"context"
	"fmt"
	"math/big"
	"strings"
	"sync"

	"log/slog"

	"github.com/ethereum/go-ethereum/accounts/abi"
	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/core/types"
	"github.com/ethereum/go-ethereum/crypto"
	"github.com/pkg/errors"
	"github.com/taikoxyz/taiko-mono/packages/eventindexer"
	"github.com/taikoxyz/taiko-mono/packages/eventindexer/contracts/erc1155"
)

var (
	logTransferSignature        = []byte("Transfer(address,address,uint256)")
	logTransferSigHash          = crypto.Keccak256Hash(logTransferSignature)
	transferSingleSignature     = []byte("TransferSingle(address,address,address,uint256,uint256)")
	transferSingleSignatureHash = crypto.Keccak256Hash(transferSingleSignature)
	transferBatchSignature      = []byte("TransferBatch(address,address,address,uint256[],uint256[])")
	transferBatchSignatureHash  = crypto.Keccak256Hash(transferBatchSignature)
	parsedERC1155ABI            abi.ABI
	parsedERC1155ABIErr         error
	parsedERC1155ABIOnce        sync.Once
)

func getParsedERC1155ABI() (*abi.ABI, error) {
	parsedERC1155ABIOnce.Do(func() {
		parsedERC1155ABI, parsedERC1155ABIErr = abi.JSON(strings.NewReader(erc1155.ABI))
	})

	err := parsedERC1155ABIErr
	if err != nil {
		return nil, errors.Wrap(err, "abi.JSON(strings.NewReader)")
	}

	return &parsedERC1155ABI, nil
}

// indexNFTTransfers indexes from a given starting block to a given end block and parses all event logs
// to find ERC721 or ERC1155 transfer events
func (i *Indexer) indexNFTTransfers(
	ctx context.Context,
	chainID *big.Int,
	logs []types.Log,
) error {
	for _, log := range orderedTransferLogs(logs) {
		if err := ctx.Err(); err != nil {
			return err
		}

		if !i.isERC721Transfer(ctx, log) && !i.isERC1155Transfer(ctx, log) {
			continue
		}

		if err := i.saveNFTTransfer(ctx, chainID, log); err != nil {
			return errors.Wrap(err, "i.saveNFTTransfer")
		}
	}

	return nil
}

// isERC1155Transfer determines whether a given log is a valid ERC1155 transfer event
func (i *Indexer) isERC1155Transfer(_ context.Context, vLog types.Log) bool {
	// malformed event
	if len(vLog.Topics) == 0 {
		return false
	}

	// the first topic is ALWAYS the hash of the event signature.
	// this is how people are expected to look up which event is which.
	if vLog.Topics[0].Hex() != transferSingleSignatureHash.Hex() &&
		vLog.Topics[0].Hex() != transferBatchSignatureHash.Hex() {
		return false
	}

	if len(vLog.Topics) != 4 {
		warnMalformedERC1155(vLog, fmt.Sprintf("expected 4 topics, got %d", len(vLog.Topics)))
		return false
	}

	return true
}

// isERC721Transfer determines whether a given log is a valid ERC721 transfer event
func (i *Indexer) isERC721Transfer(_ context.Context, vLog types.Log) bool {
	// malformed event
	if len(vLog.Topics) == 0 {
		return false
	}

	// the first topic is ALWAYS the hash of the event signature.
	// this is how people are expected to look up which event is which.
	if vLog.Topics[0].Hex() != logTransferSigHash.Hex() {
		return false
	}

	// erc20 transfer length will be 3, nft will be 4, only way to
	// differentiate them
	if len(vLog.Topics) != 4 {
		return false
	}

	return true
}

// saveNFTTransfer parses the event logs and saves either an ERC721 or ERC1155 event, updating
// users balances
func (i *Indexer) saveNFTTransfer(ctx context.Context, chainID *big.Int, vLog types.Log) error {
	if i.isERC721Transfer(ctx, vLog) {
		return i.saveERC721Transfer(ctx, chainID, vLog)
	}

	if i.isERC1155Transfer(ctx, vLog) {
		return i.saveERC1155Transfer(ctx, chainID, vLog)
	}

	return errors.New("nftTransferVlog not ERC721 or ERC1155")
}

// saveERC721Transfer updates the user's balances on the from and to of a ERC721 transfer event
func (i *Indexer) saveERC721Transfer(ctx context.Context, chainID *big.Int, vLog types.Log) error {
	from := fmt.Sprintf("0x%v", common.Bytes2Hex(vLog.Topics[1].Bytes()[12:]))
	to := fmt.Sprintf("0x%v", common.Bytes2Hex(vLog.Topics[2].Bytes()[12:]))
	tokenID := vLog.Topics[3].Big().String()

	slog.Info(
		"erc721 transfer found",
		"from", from,
		"to", to,
		"tokenID", tokenID,
		"contractAddress", vLog.Address.Hex(),
	)

	// increment To address's balance
	// decrement From address's balance
	increaseOpts := eventindexer.UpdateNFTBalanceOpts{
		ChainID:         chainID.Int64(),
		Address:         to,
		TokenID:         tokenID,
		ContractAddress: vLog.Address.Hex(),
		ContractType:    "ERC721",
		Amount:          "1", // ERC721 is always 1
	}
	decreaseOpts := eventindexer.UpdateNFTBalanceOpts{}

	// ignore zero address since that is usually the "mint"
	if from != ZeroAddress.Hex() {
		decreaseOpts = eventindexer.UpdateNFTBalanceOpts{
			ChainID:         chainID.Int64(),
			Address:         from,
			TokenID:         tokenID,
			ContractAddress: vLog.Address.Hex(),
			ContractType:    "ERC721",
			Amount:          "1", // ERC721 is always 1
		}
	}

	_, _, err := i.nftBalanceRepo.IncreaseAndDecreaseBalancesInTx(
		ctx, nftTransferRef(chainID, vLog, 0), increaseOpts, decreaseOpts)
	if err != nil {
		return err
	}

	return nil
}

// saveERC1155Transfer parses and saves either a TransferSingle or TransferBatch event to
// the database and updates the user's balances
func (i *Indexer) saveERC1155Transfer(ctx context.Context, chainID *big.Int, vLog types.Log) error {
	if len(vLog.Topics) != 4 {
		warnMalformedERC1155(vLog, fmt.Sprintf("expected 4 topics, got %d", len(vLog.Topics)))
		return nil
	}

	from := fmt.Sprintf("0x%v", common.Bytes2Hex(vLog.Topics[2].Bytes()[12:]))
	to := fmt.Sprintf("0x%v", common.Bytes2Hex(vLog.Topics[3].Bytes()[12:]))

	slog.Info("erc1155 found")

	erc1155ABI, err := getParsedERC1155ABI()
	if err != nil {
		return err
	}

	if vLog.Topics[0].Hex() == transferSingleSignatureHash.Hex() {
		slog.Info("erc1155 transfer single")

		type TransferSingleEvent struct {
			Operator common.Address
			From     common.Address
			To       common.Address
			Id       *big.Int
			Value    *big.Int
		}

		var t TransferSingleEvent

		err = erc1155ABI.UnpackIntoInterface(&t, "TransferSingle", []byte(vLog.Data))
		if err != nil {
			warnMalformedERC1155(vLog, err.Error())
			return nil
		}

		increaseOpts := eventindexer.UpdateNFTBalanceOpts{
			ChainID:         chainID.Int64(),
			Address:         to,
			TokenID:         t.Id.String(),
			ContractAddress: vLog.Address.Hex(),
			ContractType:    "ERC1155",
			Amount:          t.Value.String(),
		}
		decreaseOpts := eventindexer.UpdateNFTBalanceOpts{}

		if from != ZeroAddress.Hex() {
			// decrement From address's balance
			decreaseOpts = eventindexer.UpdateNFTBalanceOpts{
				ChainID:         chainID.Int64(),
				Address:         from,
				TokenID:         t.Id.String(),
				ContractAddress: vLog.Address.Hex(),
				ContractType:    "ERC1155",
				Amount:          t.Value.String(),
			}
		}

		_, _, err = i.nftBalanceRepo.IncreaseAndDecreaseBalancesInTx(
			ctx, nftTransferRef(chainID, vLog, 0), increaseOpts, decreaseOpts)
		if err != nil {
			return err
		}
	} else if vLog.Topics[0].Hex() == transferBatchSignatureHash.Hex() {
		type TransferBatchEvent struct {
			Operator common.Address
			From     common.Address
			To       common.Address
			Ids      []*big.Int
			Values   []*big.Int
		}

		var t TransferBatchEvent

		err = erc1155ABI.UnpackIntoInterface(&t, "TransferBatch", []byte(vLog.Data))
		if err != nil {
			warnMalformedERC1155(vLog, err.Error())
			return nil
		}

		if len(t.Ids) != len(t.Values) {
			warnMalformedERC1155(vLog, fmt.Sprintf("ids and values lengths differ: %d != %d", len(t.Ids), len(t.Values)))
			return nil
		}

		for idx, id := range t.Ids {
			increaseOpts := eventindexer.UpdateNFTBalanceOpts{
				ChainID:         chainID.Int64(),
				Address:         to,
				TokenID:         id.String(),
				ContractAddress: vLog.Address.Hex(),
				ContractType:    "ERC1155",
				Amount:          t.Values[idx].String(),
			}
			decreaseOpts := eventindexer.UpdateNFTBalanceOpts{}

			if from != ZeroAddress.Hex() {
				// decrement From address's balance
				decreaseOpts = eventindexer.UpdateNFTBalanceOpts{
					ChainID:         chainID.Int64(),
					Address:         from,
					TokenID:         id.String(),
					ContractAddress: vLog.Address.Hex(),
					ContractType:    "ERC1155",
					Amount:          t.Values[idx].String(),
				}
			}

			_, _, err = i.nftBalanceRepo.IncreaseAndDecreaseBalancesInTx(
				ctx, nftTransferRef(chainID, vLog, uint(idx)), increaseOpts, decreaseOpts)
			if err != nil {
				return err
			}
		}
	}
	// increment To address's balance

	return nil
}

// nftTransferRef identifies one balance-mutating unit of an NFT transfer log, so a
// replayed block cannot apply the same unit twice. batchIndex is 0 for ERC721
// Transfer and ERC1155 TransferSingle, and the position within the batch for
// ERC1155 TransferBatch.
func nftTransferRef(chainID *big.Int, vLog types.Log, batchIndex uint) eventindexer.TransferLogRef {
	return eventindexer.TransferLogRef{
		ChainID:    chainID.Int64(),
		TxHash:     vLog.TxHash.Hex(),
		LogIndex:   vLog.Index,
		BatchIndex: batchIndex,
		Kind:       eventindexer.TransferKindNFT,
	}
}

// warnMalformedERC1155 identifies invalid wire logs that cannot produce balance updates.
func warnMalformedERC1155(vLog types.Log, reason string) {
	slog.Warn("skipping malformed ERC1155 transfer",
		"contractAddress", vLog.Address.Hex(),
		"blockNumber", vLog.BlockNumber,
		"txHash", vLog.TxHash.Hex(),
		"logIndex", vLog.Index,
		"reason", reason,
	)
}
