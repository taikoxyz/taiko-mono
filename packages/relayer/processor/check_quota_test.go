package processor

import (
	"errors"
	"math/big"
	"testing"

	"github.com/ethereum/go-ethereum/accounts/abi/bind"
	"github.com/ethereum/go-ethereum/common"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
	"github.com/taikoxyz/taiko-mono/packages/relayer"
)

// stubQuotaManager answers with whatever the test sets, which the shared mock cannot do.
type stubQuotaManager struct {
	available    *big.Int
	full         *big.Int
	availableErr error
	period       *big.Int
	periodErr    error
	tokens       []common.Address
}

func (q *stubQuotaManager) AvailableQuota(
	_ *bind.CallOpts,
	token common.Address,
	leap *big.Int,
) (*big.Int, error) {
	if q.availableErr != nil {
		return nil, q.availableErr
	}

	q.tokens = append(q.tokens, token)

	if leap.Sign() > 0 {
		return q.full, nil
	}

	return q.available, nil
}

func (q *stubQuotaManager) QuotaPeriod(_ *bind.CallOpts) (*big.Int, error) {
	if q.periodErr != nil {
		return nil, q.periodErr
	}

	return q.period, nil
}

func Test_checkQuota(t *testing.T) {
	srcVault := common.HexToAddress("0x10")
	destVault := common.HexToAddress("0x20")
	token := common.HexToAddress("0x30")
	other := common.HexToAddress("0x40")

	period := big.NewInt(3600)

	tests := []struct {
		name       string
		quota      *stubQuotaManager
		from       common.Address
		to         common.Address
		value      int64
		data       []byte
		wantErr    error
		wantErrStr string
		wantTokens []common.Address
	}{
		{
			name:       "quota above the value and the fee",
			quota:      &stubQuotaManager{available: big.NewInt(1000), period: period},
			from:       other,
			to:         other,
			value:      998,
			wantTokens: []common.Address{relayer.ZeroAddress},
		},
		{
			name:       "quota exactly equal to the value and the fee",
			quota:      &stubQuotaManager{available: big.NewInt(1000), period: period},
			from:       other,
			to:         other,
			value:      999,
			wantTokens: []common.Address{relayer.ZeroAddress},
		},
		{
			name:       "quota covers the value but not the fee",
			quota:      &stubQuotaManager{available: big.NewInt(1000), full: big.NewInt(5000), period: period},
			from:       other,
			to:         other,
			value:      1000,
			wantErr:    errOutOfQuota,
			wantTokens: []common.Address{relayer.ZeroAddress, relayer.ZeroAddress},
		},
		{
			// Waiting cannot help, and a claim that kept waiting would never leave the queue.
			name:       "value and fee above the full quota",
			quota:      &stubQuotaManager{available: big.NewInt(1000), full: big.NewInt(5000), period: period},
			from:       other,
			to:         other,
			value:      5000,
			wantErr:    errUnprocessable,
			wantTokens: []common.Address{relayer.ZeroAddress, relayer.ZeroAddress},
		},
		{
			name:       "token from the source vault to the destination vault",
			quota:      &stubQuotaManager{available: big.NewInt(1000), full: big.NewInt(5000), period: period},
			from:       srcVault,
			to:         destVault,
			data:       erc20MessageData(t, token, big.NewInt(1001)),
			wantErr:    errOutOfQuota,
			wantTokens: []common.Address{relayer.ZeroAddress, token, token},
		},
		{
			name:       "token exceeds full quota while Ether refills",
			quota:      &stubQuotaManager{available: big.NewInt(0), full: big.NewInt(1000), period: period},
			from:       srcVault,
			to:         destVault,
			data:       erc20MessageData(t, token, big.NewInt(1001)),
			wantErr:    errUnprocessable,
			wantTokens: []common.Address{relayer.ZeroAddress, relayer.ZeroAddress, token, token},
		},
		{
			name:       "token payload from another sender",
			quota:      &stubQuotaManager{available: big.NewInt(1000), period: period},
			from:       other,
			to:         destVault,
			data:       erc20MessageData(t, token, big.NewInt(1001)),
			wantTokens: []common.Address{relayer.ZeroAddress},
		},
		{
			name:       "token payload to another recipient",
			quota:      &stubQuotaManager{available: big.NewInt(1000), period: period},
			from:       srcVault,
			to:         other,
			data:       erc20MessageData(t, token, big.NewInt(1001)),
			wantTokens: []common.Address{relayer.ZeroAddress},
		},
		{
			// An unreadable quota must not be treated as "plenty": that would send a message the
			// bridge is about to reject.
			name:       "the quota read fails",
			quota:      &stubQuotaManager{availableErr: errors.New("call reverted")},
			from:       other,
			to:         other,
			wantErrStr: "call reverted",
		},
		{
			name:       "the period read fails",
			quota:      &stubQuotaManager{available: big.NewInt(0), periodErr: errors.New("no period")},
			from:       other,
			to:         other,
			wantErrStr: "no period",
			wantTokens: []common.Address{relayer.ZeroAddress},
		},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			p := newTestProcessor(false)
			p.destChainId = common.Big1
			p.cfg.SrcERC20VaultAddress = srcVault
			p.cfg.DestERC20VaultAddress = destVault
			p.destQuotaManager = tt.quota

			message := newProcessMessageEvent(1).Message
			message.DestChainId = p.destChainId.Uint64()
			message.From = tt.from
			message.To = tt.to
			message.Value = big.NewInt(tt.value)
			message.Data = tt.data

			err := p.checkQuota(t.Context(), &message)

			if tt.wantErrStr != "" {
				require.ErrorContains(t, err, tt.wantErrStr)
			} else {
				require.ErrorIs(t, err, tt.wantErr)
			}

			assert.Equal(t, tt.wantTokens, tt.quota.tokens)
		})
	}
}

type quotaVault struct {
	bridged common.Address
	err     error
}

func (v quotaVault) CanonicalToBridged(*bind.CallOpts, *big.Int, common.Address) (common.Address, error) {
	return v.bridged, v.err
}

func TestCheckQuotaBridgedToken(t *testing.T) {
	p := newTestProcessor(false)
	message := newProcessMessageEvent(1).Message
	message.SrcChainId = 1
	message.Data = erc20MessageData(t, common.HexToAddress("0x30"), big.NewInt(1001))
	p.cfg.SrcERC20VaultAddress = message.From
	p.cfg.DestERC20VaultAddress = message.To
	quota := &stubQuotaManager{available: big.NewInt(1000), full: big.NewInt(5000), period: big.NewInt(3600)}
	p.destQuotaManager = quota

	require.NoError(t, p.checkQuota(t.Context(), &message))
	require.Equal(t, []common.Address{relayer.ZeroAddress}, quota.tokens)

	bridged := common.HexToAddress("0x50")
	p.destERC20Vault = quotaVault{bridged: bridged}
	quota.tokens = nil

	require.ErrorIs(t, p.checkQuota(t.Context(), &message), errOutOfQuota)
	require.Equal(t, []common.Address{relayer.ZeroAddress, bridged, bridged}, quota.tokens)

	err := errors.New("vault offline")
	p.destERC20Vault = quotaVault{err: err}

	require.ErrorIs(t, p.checkQuota(t.Context(), &message), err)
}
