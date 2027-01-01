package handler

import (
	"fmt"
	"time"

	"github.com/taikoxyz/taiko-mono/packages/taiko-client/bindings/metadata"
	"github.com/taikoxyz/taiko-mono/packages/taiko-client/pkg/rpc"
)

const proofExpirationDelay = 72 * time.Second

// provingWindowRemaining returns the whole seconds left in the proposal's proving window, negative once it has expired.
func provingWindowRemaining(rpc *rpc.Client, meta *metadata.TaikoProposalMetadataShasta) (time.Duration, error) {
	configs, err := rpc.GetProtocolConfigs(nil)
	if err != nil {
		return 0, fmt.Errorf("failed to get protocol configs: %w", err)
	}

	expiredAt := meta.GetTimestamp() + configs.ProvingWindow.Uint64()
	return time.Duration(int64(expiredAt)-time.Now().Unix()) * time.Second, nil
}
