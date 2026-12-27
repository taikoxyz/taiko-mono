package repo

import (
	"context"
	"encoding/json"
	"fmt"
	"math/big"
	"net/http"
	"net/url"
	"testing"

	"github.com/ethereum/go-ethereum/common/math"
	"github.com/pressly/goose/v3"
	"github.com/stretchr/testify/assert"

	"github.com/taikoxyz/taiko-mono/packages/eventindexer"
	"github.com/taikoxyz/taiko-mono/packages/eventindexer/pkg/db"
)

func Test_NewNFTBalanceRepo(t *testing.T) {
	tests := []struct {
		name    string
		db      db.DB
		wantErr error
	}{
		{
			"success",
			&db.Database{},
			nil,
		},
		{
			"noDb",
			nil,
			db.ErrNoDB,
		},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			_, err := NewNFTBalanceRepository(tt.db)
			if err != tt.wantErr {
				t.Errorf("NewNFTBalanceRepository() error = %v, wantErr %v", err, tt.wantErr)
				return
			}
		})
	}
}

func TestIntegration_NFTBalance_Increase_And_Decrease(t *testing.T) {
	db, close, err := testMysql(t)
	assert.Equal(t, nil, err)

	defer close()

	nftBalanceRepo, err := NewNFTBalanceRepository(db)
	assert.Equal(t, nil, err)

	bal1, _, err := nftBalanceRepo.IncreaseAndDecreaseBalancesInTx(context.Background(),
		testRef(eventindexer.TransferKindNFT, 1),
		eventindexer.UpdateNFTBalanceOpts{
			ChainID:         1,
			Address:         "0x123",
			TokenID:         big.NewInt(1),
			ContractAddress: "0x123",
			ContractType:    "ERC721",
			Amount:          big.NewInt(1),
		}, eventindexer.UpdateNFTBalanceOpts{})
	assert.Equal(t, nil, err)
	assert.NotNil(t, bal1)

	bal2, _, err := nftBalanceRepo.IncreaseAndDecreaseBalancesInTx(context.Background(),
		testRef(eventindexer.TransferKindNFT, 2),
		eventindexer.UpdateNFTBalanceOpts{
			ChainID:         1,
			Address:         "0x123",
			TokenID:         big.NewInt(1),
			ContractAddress: "0x123456",
			ContractType:    "ERC721",
			Amount:          big.NewInt(2),
		}, eventindexer.UpdateNFTBalanceOpts{})
	assert.Equal(t, nil, err)
	assert.NotNil(t, bal2)

	tests := []struct {
		name         string
		increaseOpts eventindexer.UpdateNFTBalanceOpts
		decreaseOpts eventindexer.UpdateNFTBalanceOpts
		wantErr      error
	}{
		{
			"success",
			eventindexer.UpdateNFTBalanceOpts{
				ChainID:         1,
				Address:         "0x123",
				TokenID:         big.NewInt(1),
				ContractAddress: "0x123456789",
				ContractType:    "ERC721",
				Amount:          big.NewInt(1),
			},
			eventindexer.UpdateNFTBalanceOpts{
				ChainID:         1,
				Address:         "0x123",
				TokenID:         big.NewInt(1),
				ContractAddress: "0x123",
				ContractType:    "ERC721",
				Amount:          big.NewInt(1),
			},
			nil,
		},
		{
			"one left",
			eventindexer.UpdateNFTBalanceOpts{
				ChainID:         1,
				Address:         "0x123",
				TokenID:         big.NewInt(1),
				ContractAddress: "0x123456789",
				ContractType:    "ERC721",
				Amount:          big.NewInt(1),
			},
			eventindexer.UpdateNFTBalanceOpts{
				ChainID:         1,
				Address:         "0x123",
				TokenID:         big.NewInt(1),
				ContractAddress: "0x123456",
				ContractType:    "ERC721",
				Amount:          big.NewInt(1),
			},
			nil,
		},
	}

	for i, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			_, _, err := nftBalanceRepo.IncreaseAndDecreaseBalancesInTx(context.Background(),
				testRef(eventindexer.TransferKindNFT, uint(10+i)), tt.increaseOpts, tt.decreaseOpts)
			assert.Equal(t, tt.wantErr, err)
		})
	}
}

func TestIntegration_NFTBalance_FindByAddress(t *testing.T) {
	db, close, err := testMysql(t)
	assert.Equal(t, nil, err)

	defer close()

	nftBalanceRepo, err := NewNFTBalanceRepository(db)
	assert.Equal(t, nil, err)

	tests := []struct {
		name    string
		address string
		chainID string
		wantErr error
	}{
		{
			"success",
			"0x123",
			"1",
			nil,
		},
	}

	get, err := http.NewRequest("GET", "/", nil)
	assert.Equal(t, nil, err)

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			_, err := nftBalanceRepo.FindByAddress(
				context.Background(),
				get,
				tt.address,
				tt.chainID)
			assert.Equal(t, tt.wantErr, err)
		})
	}
}

func TestIntegration_NFTBalance_FindByAddress_QueryParams(t *testing.T) {
	db, close, err := testMysql(t)
	assert.NoError(t, err)

	defer close()

	nftBalanceRepo, err := NewNFTBalanceRepository(db)
	assert.NoError(t, err)

	for tokenID := int64(1); tokenID <= 501; tokenID++ {
		_, _, err = nftBalanceRepo.IncreaseAndDecreaseBalancesInTx(context.Background(),
			testRef(eventindexer.TransferKindNFT, uint(tokenID)),
			eventindexer.UpdateNFTBalanceOpts{
				ChainID:         1,
				Address:         "0x123",
				TokenID:         big.NewInt(tokenID),
				ContractAddress: "0x123",
				ContractType:    "ERC721",
				Amount:          big.NewInt(1),
			}, eventindexer.UpdateNFTBalanceOpts{})
		assert.NoError(t, err)
	}

	tests := []struct {
		name      string
		query     url.Values
		wantPage  int64
		wantItems int
	}{
		{"page and size", url.Values{"page": {"1"}, "size": {"1"}}, 1, 1},
		{"other parameters", url.Values{"filters": {`["token_id",1]`}, "sort": {"no_such_column"}}, 0, 100},
		{"size above the maximum", url.Values{"size": {"501"}}, 0, 500},
		{"negative size", url.Values{"size": {"-1"}}, 0, 100},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			req, err := http.NewRequest(http.MethodGet, "/nftsByAddress?"+tt.query.Encode(), nil)
			assert.NoError(t, err)

			page, err := nftBalanceRepo.FindByAddress(context.Background(), req, "0x123", "1")
			assert.NoError(t, err)
			assert.Equal(t, tt.wantPage, page.Page)
			assert.Len(t, *page.Items.(*[]eventindexer.NFTBalance), tt.wantItems)
			assert.EqualValues(t, 501, page.Total)
		})
	}

	ctx, cancel := context.WithCancel(context.Background())
	cancel()

	req, err := http.NewRequest(http.MethodGet, "/nftsByAddress", nil)
	assert.NoError(t, err)

	_, err = nftBalanceRepo.FindByAddress(ctx, req, "0x123", "1")
	assert.ErrorIs(t, err, context.Canceled)
}

func TestIntegration_NFTBalance_Uint256(t *testing.T) {
	database, close, err := testMysql(t)
	assert.NoError(t, err)

	defer close()

	nftBalanceRepo, err := NewNFTBalanceRepository(database)
	assert.NoError(t, err)

	var ref uint

	opts := func(address string, tokenID, amount *big.Int) eventindexer.UpdateNFTBalanceOpts {
		return eventindexer.UpdateNFTBalanceOpts{
			ChainID:         1,
			Address:         address,
			TokenID:         tokenID,
			ContractAddress: "0x1155",
			ContractType:    "ERC1155",
			Amount:          amount,
		}
	}

	transfer := func(increase, decrease eventindexer.UpdateNFTBalanceOpts) {
		ref++

		_, _, err := nftBalanceRepo.IncreaseAndDecreaseBalancesInTx(context.Background(),
			testRef(eventindexer.TransferKindNFT, ref), increase, decrease)
		assert.NoError(t, err)
	}

	// Token IDs that are equal in their low 64 bits are different tokens.
	small := big.NewInt(7)
	large := new(big.Int).Add(new(big.Int).Lsh(big.NewInt(1), 64), small)
	ether20 := new(big.Int).Mul(big.NewInt(20), big.NewInt(1e18))

	transfer(opts("0xalice", small, big.NewInt(1)), eventindexer.UpdateNFTBalanceOpts{})
	transfer(opts("0xalice", large, ether20), eventindexer.UpdateNFTBalanceOpts{})
	transfer(opts("0xbob", large, big.NewInt(1)), opts("0xalice", large, big.NewInt(1)))

	// Amounts outside the uint256 range stay storable, so they cannot block the indexer.
	transfer(opts("0xalice", math.MaxBig256, math.MaxBig256), eventindexer.UpdateNFTBalanceOpts{})
	transfer(opts("0xalice", math.MaxBig256, math.MaxBig256), opts("0xbob", large, math.MaxBig256))
	transfer(opts("0xcarol", small, big.NewInt(1)), opts("0xbob", large, math.MaxBig256))

	req, err := http.NewRequest(http.MethodGet, "/nftsByAddress", nil)
	assert.NoError(t, err)

	page, err := nftBalanceRepo.FindByAddress(context.Background(), req, "0xalice", "1")
	assert.NoError(t, err)

	body, err := json.Marshal(page.Items)
	assert.NoError(t, err)

	assert.Equal(t, `[{"id":1,"chainID":1,"address":"0xalice","amount":1,"tokenID":7,`+
		`"contractAddress":"0x1155","contractType":"ERC1155"},`+
		`{"id":2,"chainID":1,"address":"0xalice","amount":19999999999999999999,"tokenID":18446744073709551623,`+
		`"contractAddress":"0x1155","contractType":"ERC1155"},`+
		`{"id":4,"chainID":1,"address":"0xalice","amount":`+math.MaxBig256.String()+`,"tokenID":`+math.MaxBig256.String()+`,`+
		`"contractAddress":"0x1155","contractType":"ERC1155"}]`, string(body))
}

func TestIntegration_NFTBalance_SelfTransfer(t *testing.T) {
	database, close, err := testMysql(t)
	assert.NoError(t, err)

	defer close()

	nftBalanceRepo, err := NewNFTBalanceRepository(database)
	assert.NoError(t, err)

	tests := []struct {
		name            string
		balance, amount *big.Int
	}{
		{"small", big.NewInt(10), big.NewInt(1)},
		{"part of the maximum", math.MaxBig256, big.NewInt(1)},
		{"all of the maximum", math.MaxBig256, math.MaxBig256},
	}

	for i, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			address := fmt.Sprintf("0x%d", i)
			opts := func(amount *big.Int) eventindexer.UpdateNFTBalanceOpts {
				return eventindexer.UpdateNFTBalanceOpts{
					ChainID:         1,
					Address:         address,
					TokenID:         big.NewInt(1),
					ContractAddress: "0x1155",
					ContractType:    "ERC1155",
					Amount:          amount,
				}
			}

			mint := testRef(eventindexer.TransferKindNFT, uint(2*i))
			_, _, err := nftBalanceRepo.IncreaseAndDecreaseBalancesInTx(
				context.Background(), mint, opts(tt.balance), eventindexer.UpdateNFTBalanceOpts{})
			assert.NoError(t, err)

			self := testRef(eventindexer.TransferKindNFT, uint(2*i+1))

			for _, pass := range []string{"first pass", "replay"} {
				_, _, err = nftBalanceRepo.IncreaseAndDecreaseBalancesInTx(
					context.Background(), self, opts(tt.amount), opts(tt.amount))
				assert.NoError(t, err, pass)

				var rows []eventindexer.NFTBalance

				assert.NoError(t, database.GormDB().Where("address = ?", address).Find(&rows).Error)
				assert.Len(t, rows, 1, pass)

				for _, row := range rows {
					assert.Equal(t, tt.balance.String(), row.Amount.String(), pass)
				}
			}
		})
	}
}

func TestIntegration_NFTBalance_MigrationDownKeepsLargeValues(t *testing.T) {
	database, close, err := testMysql(t, "sql_mode=''")
	assert.NoError(t, err)

	defer close()

	sqlDB, err := database.DB()
	assert.NoError(t, err)

	insert := "INSERT INTO nft_balances (chain_id, address, contract_address, contract_type, token_id, amount) VALUES "
	assert.NoError(t, database.GormDB().Exec(insert+"(1, '0xa', '0xc', 'ERC721', ?, 1)", math.MaxBig256.String()).Error)

	assert.ErrorContains(t, goose.DownTo(sqlDB, "../../migrations", 20270906208858), "Out of range value")

	var row eventindexer.NFTBalance

	assert.NoError(t, database.GormDB().First(&row).Error)
	assert.Equal(t, math.MaxBig256.String(), row.TokenID.String())

	assert.NoError(t, database.GormDB().Delete(&row).Error)
	assert.NoError(t, goose.DownTo(sqlDB, "../../migrations", 20270906208858))
}

func TestIntegration_NFTBalance_MigrationMergesDuplicates(t *testing.T) {
	database, close, err := testMysql(t)
	assert.NoError(t, err)

	defer close()

	sqlDB, err := database.DB()
	assert.NoError(t, err)

	assert.NoError(t, goose.DownTo(sqlDB, "../../migrations", 20270906208858))

	insert := "INSERT INTO nft_balances (chain_id, address, contract_address, contract_type, token_id, amount) VALUES "
	assert.NoError(t, database.GormDB().Exec(insert+
		"(1, '0xa', '0xc', 'ERC1155', 5, 3), (1, '0xa', '0xc', 'ERC1155', 5, 1), (1, '0xb', '0xc', 'ERC1155', 5, 2), "+
		"(1, '0xa', '0xc', 'ERC1155', 5, 1), (2, '0xa', '0xc', 'ERC1155', 5, 7), (1, '0xa', '0xc', 'ERC1155', 6, 9)").Error)

	assert.NoError(t, goose.Up(sqlDB, "../../migrations"))

	var rows []eventindexer.NFTBalance

	assert.NoError(t, database.GormDB().Order("id").Find(&rows).Error)

	got := make([]string, len(rows))
	for i, r := range rows {
		got[i] = fmt.Sprintf("%d %d %s #%s x%s", r.ID, r.ChainID, r.Address, r.TokenID, r.Amount)
	}

	assert.Equal(t, []string{"1 1 0xa #5 x5", "3 1 0xb #5 x2", "5 2 0xa #5 x7", "6 1 0xa #6 x9"}, got)
	assert.ErrorContains(t, database.GormDB().Exec(insert+"(1, '0xa', '0xc', 'ERC1155', 5, 1)").Error, "Duplicate entry")
}

func TestIntegration_NFTBalance_RestartReplayDoesNotDoubleCount(t *testing.T) {
	database, close, err := testMysql(t)
	assert.Equal(t, nil, err)

	defer close()

	nftBalanceRepo, err := NewNFTBalanceRepository(database)
	assert.Equal(t, nil, err)

	const (
		contract = "0xnftcontract"
		alice    = "0xalice"
		bob      = "0xbob"
		carol    = "0xcarol"
	)

	opts := func(address string) eventindexer.UpdateNFTBalanceOpts {
		return eventindexer.UpdateNFTBalanceOpts{
			ChainID:         1,
			Address:         address,
			TokenID:         big.NewInt(1),
			ContractAddress: contract,
			ContractType:    "ERC721",
			Amount:          big.NewInt(1),
		}
	}

	amountOf := func(address string) (json.Number, bool) {
		var b eventindexer.NFTBalance

		if err := database.GormDB().
			Where("address = ?", address).
			Where("token_id = ?", 1).
			Where("contract_address = ?", contract).
			First(&b).Error; err != nil {
			return "", false
		}

		return b.Amount, true
	}

	// mint to alice
	_, _, err = nftBalanceRepo.IncreaseAndDecreaseBalancesInTx(context.Background(),
		testRef(eventindexer.TransferKindNFT, 1), opts(alice), eventindexer.UpdateNFTBalanceOpts{})
	assert.Equal(t, nil, err)

	// alice -> bob
	transferRef := testRef(eventindexer.TransferKindNFT, 2)

	_, _, err = nftBalanceRepo.IncreaseAndDecreaseBalancesInTx(context.Background(),
		transferRef, opts(bob), opts(alice))
	assert.Equal(t, nil, err)

	amount, ok := amountOf(bob)
	assert.True(t, ok)
	assert.Equal(t, json.Number("1"), amount)

	_, aliceHasRow := amountOf(alice)
	assert.False(t, aliceHasRow)

	// The indexer restarts and re-processes the block holding alice -> bob.
	// Without the processed_transfer_logs claim this incremented bob to 2 and
	// could not decrement alice's already-deleted row.
	increased, decreased, err := nftBalanceRepo.IncreaseAndDecreaseBalancesInTx(context.Background(),
		transferRef, opts(bob), opts(alice))
	assert.Equal(t, nil, err)
	assert.Nil(t, increased)
	assert.Nil(t, decreased)

	amount, ok = amountOf(bob)
	assert.True(t, ok)
	assert.Equal(t, json.Number("1"), amount)

	// A genuinely new log for the same token must still be applied, so the claim
	// cannot be over-blocking.
	_, _, err = nftBalanceRepo.IncreaseAndDecreaseBalancesInTx(context.Background(),
		testRef(eventindexer.TransferKindNFT, 3), opts(carol), opts(bob))
	assert.Equal(t, nil, err)

	amount, ok = amountOf(carol)
	assert.True(t, ok)
	assert.Equal(t, json.Number("1"), amount)

	_, bobHasRow := amountOf(bob)
	assert.False(t, bobHasRow)
}

func TestIntegration_NFTBalance_BatchIndexSeparatesUnitsOfOneLog(t *testing.T) {
	database, close, err := testMysql(t)
	assert.Equal(t, nil, err)

	defer close()

	nftBalanceRepo, err := NewNFTBalanceRepository(database)
	assert.Equal(t, nil, err)

	// One ERC1155 TransferBatch log carries several token ids. They share a
	// (txHash, logIndex) and are told apart only by BatchIndex, so all of them
	// must still be applied.
	ref := func(batchIndex uint) eventindexer.TransferLogRef {
		return eventindexer.TransferLogRef{
			ChainID:    1,
			TxHash:     "0xbatch",
			LogIndex:   7,
			BatchIndex: batchIndex,
			Kind:       eventindexer.TransferKindNFT,
		}
	}

	opts := func(tokenID int64) eventindexer.UpdateNFTBalanceOpts {
		return eventindexer.UpdateNFTBalanceOpts{
			ChainID:         1,
			Address:         "0xholder",
			TokenID:         big.NewInt(tokenID),
			ContractAddress: "0x1155",
			ContractType:    "ERC1155",
			Amount:          big.NewInt(3),
		}
	}

	for i := range 2 {
		bal, _, err := nftBalanceRepo.IncreaseAndDecreaseBalancesInTx(context.Background(),
			ref(uint(i)), opts(int64(i+1)), eventindexer.UpdateNFTBalanceOpts{})
		assert.Equal(t, nil, err)
		assert.NotNil(t, bal)
		assert.Equal(t, json.Number("3"), bal.Amount)
	}

	// replaying the whole log leaves both units untouched
	for i := range 2 {
		increased, _, err := nftBalanceRepo.IncreaseAndDecreaseBalancesInTx(context.Background(),
			ref(uint(i)), opts(int64(i+1)), eventindexer.UpdateNFTBalanceOpts{})
		assert.Equal(t, nil, err)
		assert.Nil(t, increased)
	}

	var balances []eventindexer.NFTBalance

	err = database.GormDB().Where("address = ?", "0xholder").Find(&balances).Error
	assert.Equal(t, nil, err)
	assert.Equal(t, 2, len(balances))

	for _, b := range balances {
		assert.Equal(t, json.Number("3"), b.Amount)
	}
}
