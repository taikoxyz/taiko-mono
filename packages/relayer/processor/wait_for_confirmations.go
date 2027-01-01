package processor

import (
	"context"
	"time"

	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/core/types"
	"github.com/taikoxyz/taiko-mono/packages/relayer"
)

// waitForConfirmations waits for the given transaction to reach N confs
// and returns its receipt
func (p *Processor) waitForConfirmations(ctx context.Context, txHash common.Hash) (*types.Receipt, error) {
	ctx, cancelFunc := context.WithTimeout(ctx, time.Duration(p.confTimeoutInSeconds)*time.Second)

	defer cancelFunc()

	return relayer.WaitConfirmations(ctx, p.srcEthClient, p.confirmations, txHash)
}
