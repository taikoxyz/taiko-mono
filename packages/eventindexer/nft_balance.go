package eventindexer

import (
	"context"
	"encoding/json"
	"math/big"
	"net/http"

	"github.com/morkid/paginate"
)

// NFTBalance represents a single contractAddress/tokenId pairing for a given holder
// address. Amount and TokenID are uint256 on chain, so they are kept as decimal strings and
// encoded as JSON numbers.
type NFTBalance struct {
	ID              int         `json:"id"`
	ChainID         int64       `json:"chainID"`
	Address         string      `json:"address"`
	Amount          json.Number `json:"amount"`
	TokenID         json.Number `json:"tokenID"`
	ContractAddress string      `json:"contractAddress"`
	ContractType    string      `json:"contractType"`
}

type UpdateNFTBalanceOpts struct {
	ChainID         int64
	Address         string
	TokenID         *big.Int
	ContractAddress string
	ContractType    string
	Amount          *big.Int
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
