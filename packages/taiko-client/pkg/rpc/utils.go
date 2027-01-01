package rpc

import (
	"context"
	"time"

	"github.com/ethereum/go-ethereum/params"
)

var BlockMaxTxListBytes uint64 = (params.BlobTxBytesPerFieldElement - 1) * params.BlobTxFieldElementsPerBlob

// CtxWithTimeoutOrDefault returns ctx unchanged if it already has a deadline, and otherwise a child
// context with the given timeout. Callers must defer the returned cancel func.
func CtxWithTimeoutOrDefault(ctx context.Context, defaultTimeout time.Duration) (context.Context, context.CancelFunc) {
	if ctx == nil {
		return context.WithTimeout(context.Background(), defaultTimeout)
	}
	if _, ok := ctx.Deadline(); !ok {
		return context.WithTimeout(ctx, defaultTimeout)
	}

	return ctx, func() {}
}
