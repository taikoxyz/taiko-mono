package processor

import (
	"context"
	"log/slog"
	"math/big"

	"github.com/ethereum/go-ethereum/accounts/abi/bind"
	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/common/hexutil"
	"github.com/ethereum/go-ethereum/crypto"
	"github.com/pkg/errors"
	"github.com/taikoxyz/taiko-mono/packages/relayer"
	"github.com/taikoxyz/taiko-mono/packages/relayer/bindings/bridge"
)

var (
	errOutOfQuota = errors.New("destination quota is not available yet")
	outOfQuota    = hexutil.Encode(crypto.Keccak256([]byte("QM_OUT_OF_QUOTA()"))[:4])
)

// quotaDebit is an amount that a claim takes from the destination QuotaManager.
type quotaDebit struct {
	token  common.Address
	amount *big.Int
}

// quotaDebits returns the Ether and destination token needed for a successful claim.
func (p *Processor) quotaDebits(opts *bind.CallOpts, message *bridge.IBridgeMessage) ([]quotaDebit, error) {
	debits := []quotaDebit{{
		token:  relayer.ZeroAddress,
		amount: new(big.Int).Add(message.Value, new(big.Int).SetUint64(message.Fee)),
	}}

	if message.From != p.cfg.SrcERC20VaultAddress || message.To != p.cfg.DestERC20VaultAddress {
		return debits, nil
	}

	eventType, token, amount, err := relayer.DecodeMessageData(message.Data, message.Value)
	if err != nil {
		return nil, err
	}

	if eventType != relayer.EventTypeSendERC20 {
		return debits, nil
	}

	addr := token.Address()

	if chainID := token.ChainID(); chainID != p.destChainId.Uint64() {
		addr, err = p.destERC20Vault.CanonicalToBridged(opts, new(big.Int).SetUint64(chainID), addr)
		if err != nil {
			return nil, err
		}

		// The vault deploys the token on first delivery. Zero is the Ether quota key.
		if addr == relayer.ZeroAddress {
			return debits, nil
		}
	}

	return append(debits, quotaDebit{token: addr, amount: amount}), nil
}

// checkQuota returns errOutOfQuota when the claim has to wait for the quota to refill, and
// errUnprocessable when it takes more than the full quota, which no wait can provide.
func (p *Processor) checkQuota(ctx context.Context, message *bridge.IBridgeMessage) error {
	opts := &bind.CallOpts{Context: ctx}

	debits, err := p.quotaDebits(opts, message)
	if err != nil {
		return err
	}

	var waitErr error

	for _, debit := range debits {
		available, err := p.destQuotaManager.AvailableQuota(opts, debit.token, common.Big0)
		if err != nil {
			return err
		}

		slog.Info("available quota",
			"tokenAddress", debit.token.Hex(),
			"available", available,
			"required", debit.amount,
		)

		if available.Cmp(debit.amount) >= 0 {
			continue
		}

		period, err := p.destQuotaManager.QuotaPeriod(opts)
		if err != nil {
			return err
		}

		// One period ahead, the quota is full again.
		full, err := p.destQuotaManager.AvailableQuota(opts, debit.token, period)
		if err != nil {
			return err
		}

		slog.Info("quota not available for token", "tokenAddress", debit.token.Hex(), "full", full)

		if full.Cmp(debit.amount) < 0 {
			return errors.Wrap(errUnprocessable, "claim exceeds the full quota")
		}

		waitErr = errOutOfQuota
	}

	return waitErr
}
