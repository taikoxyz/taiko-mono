package eventindexer

import (
	"context"
	"net/http"

	"github.com/morkid/paginate"
)

// NFTBalance represents a single contractAddress/tokenId pairing for a given holder
// address. TokenID and Amount are uint256 on chain and DECIMAL(65, 0) in the
// database, so they are carried as base-10 strings instead of being truncated
// to int64.
type NFTBalance struct {
	ID              int    `json:"id"`
	ChainID         int64  `json:"chainID"`
	Address         string `json:"address"`
	Amount          string `json:"amount"`
	TokenID         string `json:"tokenID"`
	ContractAddress string `json:"contractAddress"`
	ContractType    string `json:"contractType"`
}

type UpdateNFTBalanceOpts struct {
	ChainID         int64
	Address         string
	TokenID         string // base-10 uint256
	ContractAddress string
	ContractType    string
	Amount          string // base-10 uint256; empty in decrease opts means no debit
}

// NFTBalanceRepository is used to interact with nft balances in the store
type NFTBalanceRepository interface {
	IncreaseAndDecreaseBalancesInTx(
		ctx context.Context,
		ref TransferLogRef,
		increaseOpts UpdateNFTBalanceOpts,
		decreaseOpts UpdateNFTBalanceOpts,
	) (increasedBalance *NFTBalance, decreasedBalance *NFTBalance, err error)
	FindByAddress(ctx context.Context,
		req *http.Request,
		address string,
		chainID string,
	) (paginate.Page, error)
}
