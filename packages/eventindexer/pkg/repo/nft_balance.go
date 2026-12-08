package repo

import (
	"context"
	"log/slog"
	"math/big"
	"net/http"
	"strings"
	"time"

	"github.com/taikoxyz/taiko-mono/packages/eventindexer/pkg/db"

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

func (r *NFTBalanceRepository) increaseBalanceInDB(
	ctx context.Context,
	db *gorm.DB,
	opts eventindexer.UpdateNFTBalanceOpts,
) (*eventindexer.NFTBalance, error) {
	b := &eventindexer.NFTBalance{
		ContractAddress: opts.ContractAddress,
		TokenID:         opts.TokenID,
		Address:         opts.Address,
		ContractType:    opts.ContractType,
		ChainID:         opts.ChainID,
	}

	err := db.WithContext(ctx).
		Where("contract_address = ?", opts.ContractAddress).
		Where("token_id = ?", opts.TokenID).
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

	b.Amount, err = addAmount(b.Amount, opts.Amount, false)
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
		TokenID:         opts.TokenID,
		Address:         opts.Address,
		ContractType:    opts.ContractType,
		ChainID:         opts.ChainID,
	}

	err := db.WithContext(ctx).
		Where("contract_address = ?", opts.ContractAddress).
		Where("token_id = ?", opts.TokenID).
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

	b.Amount, err = addAmount(b.Amount, opts.Amount, true)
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

// addAmount adds (or, with negate, subtracts) delta to balance. Both are
// base-10 DECIMAL(65, 0) values; an empty balance is a row that does not exist
// yet. big.Int keeps uint256 ERC1155 amounts from overflowing int64.
func addAmount(balance, delta string, negate bool) (string, error) {
	if balance == "" {
		balance = "0"
	}

	sum, ok := new(big.Int).SetString(balance, 10)
	if !ok {
		return "", errors.Errorf("invalid nft balance %q", balance)
	}

	d, ok := new(big.Int).SetString(delta, 10)
	if !ok {
		return "", errors.Errorf("invalid nft amount %q", delta)
	}

	if negate {
		d.Neg(d)
	}

	return sum.Add(sum, d).String(), nil
}

func (r *NFTBalanceRepository) IncreaseAndDecreaseBalancesInTx(
	ctx context.Context,
	ref eventindexer.TransferLogRef,
	increaseOpts eventindexer.UpdateNFTBalanceOpts,
	decreaseOpts eventindexer.UpdateNFTBalanceOpts,
) (increasedBalance *eventindexer.NFTBalance, decreasedBalance *eventindexer.NFTBalance, err error) {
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

			// a zero-value opts (mint) or a zero-amount transfer has nothing to debit
			if decreaseOpts.Amount != "" && decreaseOpts.Amount != "0" {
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

func (r *NFTBalanceRepository) FindByAddress(ctx context.Context,
	req *http.Request,
	address string,
	chainID string,
) (paginate.Page, error) {
	pg := paginate.New(&paginate.Config{
		DefaultSize: 100,
	})

	q := r.db.GormDB().
		Raw("SELECT * FROM nft_balances WHERE address = ? AND chain_id = ? AND amount > 0", address, chainID)

	reqCtx := pg.With(q)

	page := reqCtx.Request(req).Response(&[]eventindexer.NFTBalance{})

	return page, nil
}
