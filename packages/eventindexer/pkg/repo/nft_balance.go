package repo

import (
	"context"
	"encoding/json"
	"log/slog"
	"math/big"
	"net/http"
	"strconv"
	"strings"
	"time"

	"github.com/taikoxyz/taiko-mono/packages/eventindexer/pkg/db"

	"github.com/ethereum/go-ethereum/common/math"
	"github.com/morkid/paginate"
	"github.com/pkg/errors"
	"github.com/taikoxyz/taiko-mono/packages/eventindexer"
	"gorm.io/gorm"
)

type NFTBalanceRepository struct {
	db db.DB
}

func NewNFTBalanceRepository(dbHandler db.DB) (*NFTBalanceRepository, error) {
	if dbHandler == nil {
		return nil, db.ErrNoDB
	}

	return &NFTBalanceRepository{
		db: dbHandler,
	}, nil
}

// addAmount adds delta to a stored amount. A contract can emit any value, so the result is capped
// at the uint256 range: a value that the column cannot hold would block the indexer on that log.
func addAmount(amount json.Number, delta *big.Int) (json.Number, error) {
	sum := new(big.Int)

	if amount != "" {
		if _, ok := sum.SetString(amount.String(), 10); !ok {
			return "", errors.Errorf("invalid NFT balance amount %q", amount)
		}
	}

	sum.Add(sum, delta)

	if sum.CmpAbs(math.MaxBig256) > 0 {
		sum.Mul(math.MaxBig256, big.NewInt(int64(sum.Sign())))
	}

	return json.Number(sum.String()), nil
}

func (r *NFTBalanceRepository) increaseBalanceInDB(
	ctx context.Context,
	db *gorm.DB,
	opts eventindexer.UpdateNFTBalanceOpts,
) (*eventindexer.NFTBalance, error) {
	b := &eventindexer.NFTBalance{
		ContractAddress: opts.ContractAddress,
		TokenID:         json.Number(opts.TokenID.String()),
		Address:         opts.Address,
		ContractType:    opts.ContractType,
		ChainID:         opts.ChainID,
	}

	err := db.WithContext(ctx).
		Where("contract_address = ?", opts.ContractAddress).
		Where("token_id = ?", b.TokenID).
		Where("address = ?", opts.Address).
		Where("chain_id = ?", opts.ChainID).
		First(b).
		Error
	if err != nil {
		// allow to be not found, it may be first time this user has this NFT
		if err != gorm.ErrRecordNotFound {
			return nil, errors.Wrap(err, "r.db.gormDB.First")
		}
	}

	b.Amount, err = addAmount(b.Amount, opts.Amount)
	if err != nil {
		return nil, err
	}

	// update the row to reflect new balance
	if err := db.Save(b).Error; err != nil {
		return nil, errors.Wrap(err, "r.db.Save")
	}

	return b, nil
}

func (r *NFTBalanceRepository) decreaseBalanceInDB(
	ctx context.Context,
	db *gorm.DB,
	opts eventindexer.UpdateNFTBalanceOpts,
) (*eventindexer.NFTBalance, error) {
	b := &eventindexer.NFTBalance{
		ContractAddress: opts.ContractAddress,
		TokenID:         json.Number(opts.TokenID.String()),
		Address:         opts.Address,
		ContractType:    opts.ContractType,
		ChainID:         opts.ChainID,
	}

	err := db.WithContext(ctx).
		Where("contract_address = ?", opts.ContractAddress).
		Where("token_id = ?", b.TokenID).
		Where("address = ?", opts.Address).
		Where("chain_id = ?", opts.ChainID).
		First(b).
		Error
	if err != nil {
		if err != gorm.ErrRecordNotFound {
			return nil, errors.Wrap(err, "r.db.gormDB.First")
		} else {
			slog.Warn("missing NFT debit balance", "chain_id", opts.ChainID,
				"holder", opts.Address, "contract", opts.ContractAddress,
				"token_id", opts.TokenID, "amount", opts.Amount)
			// Preserve the historical skip for an absent sender row.
			return nil, nil
		}
	}

	b.Amount, err = addAmount(b.Amount, new(big.Int).Neg(opts.Amount))
	if err != nil {
		return nil, err
	}

	// we can just delete the row, this user has no more of this NFT
	if b.Amount == "0" {
		if err := db.Delete(b).Error; err != nil {
			return nil, errors.Wrap(err, "r.db.Delete")
		}
	} else {
		// update the row instead to reflect new balance
		if err := db.Save(b).Error; err != nil {
			return nil, errors.Wrap(err, "r.db.Save")
		}
	}

	return b, nil
}

func isSelfTransfer(increase, decrease eventindexer.UpdateNFTBalanceOpts) bool {
	return decrease.Amount != nil &&
		increase.ChainID == decrease.ChainID &&
		increase.Address == decrease.Address &&
		increase.ContractAddress == decrease.ContractAddress &&
		increase.TokenID.Cmp(decrease.TokenID) == 0 &&
		increase.Amount.Cmp(decrease.Amount) == 0
}

func (r *NFTBalanceRepository) IncreaseAndDecreaseBalancesInTx(
	ctx context.Context,
	ref eventindexer.TransferLogRef,
	increaseOpts eventindexer.UpdateNFTBalanceOpts,
	decreaseOpts eventindexer.UpdateNFTBalanceOpts,
) (increasedBalance *eventindexer.NFTBalance, decreasedBalance *eventindexer.NFTBalance, err error) {
	// A self transfer changes no balance. Adding first could cap the amount, and a claim without
	// any balance would stop the next start.
	if isSelfTransfer(increaseOpts, decreaseOpts) {
		return nil, nil, nil
	}

	retries := 10
	for retries > 0 {
		var replayed bool

		err = r.db.GormDB().Transaction(func(tx *gorm.DB) (err error) {
			applied, markErr := markTransferLogApplied(ctx, tx, ref)
			if markErr != nil {
				return markErr
			}

			// an earlier pass over this block already applied the log; applying it
			// again would increment the recipient a second time while the sender's
			// row is already gone.
			if !applied {
				replayed = true

				return nil
			}

			increasedBalance, err = r.increaseBalanceInDB(ctx, tx, increaseOpts)
			if err != nil {
				return err
			}

			if decreaseOpts.Amount != nil && decreaseOpts.Amount.Sign() != 0 {
				decreasedBalance, err = r.decreaseBalanceInDB(ctx, tx, decreaseOpts)
			}

			return err
		})

		if err == nil {
			if replayed {
				slog.Debug("skipping replayed nft transfer",
					"txHash", ref.TxHash,
					"logIndex", ref.LogIndex,
					"batchIndex", ref.BatchIndex,
				)

				return nil, nil, nil
			}

			break
		}

		if strings.Contains(err.Error(), "Deadlock") {
			slog.Warn("database deadlock")

			retries--

			time.Sleep(100 * time.Millisecond) // backoff before retrying

			continue
		}

		return nil, nil, errors.Wrap(err, "r.db.Transaction")
	}

	if err != nil {
		return nil, nil, err
	}

	return increasedBalance, decreasedBalance, nil
}

const maxPageSize = 500

func (r *NFTBalanceRepository) FindByAddress(ctx context.Context,
	req *http.Request,
	address string,
	chainID string,
) (paginate.Page, error) {
	pg := paginate.New(&paginate.Config{
		DefaultSize: 100,
	})

	q := r.db.GormDB().WithContext(ctx).
		Raw("SELECT * FROM nft_balances WHERE address = ? AND chain_id = ? AND amount > 0", address, chainID)

	reqCtx := pg.With(q)

	query := req.URL.Query()
	pageNumber, _ := strconv.ParseInt(query.Get("page"), 10, 64)
	pageSize, _ := strconv.ParseInt(query.Get("size"), 10, 64)

	// Take only the page and size from the request. A size of 0 means the default size.
	page := reqCtx.Request(&paginate.Request{
		Page: pageNumber,
		Size: max(0, min(pageSize, maxPageSize)),
		Sort: "id",
	}).Response(&[]eventindexer.NFTBalance{})

	return page, page.RawError
}
