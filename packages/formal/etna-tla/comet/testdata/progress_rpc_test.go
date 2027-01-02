package consensus_test

import (
	"testing"

	"github.com/cometbft/cometbft/consensus"
	"github.com/cometbft/cometbft/rpc/core"
	"github.com/cometbft/cometbft/rpc/core/types"
	sm "github.com/cometbft/cometbft/state"
)

// Keep rpc/core outside the consensus package to avoid an import cycle.
func TestEtnaLateWire(t *testing.T) {
	consensus.RunEtnaLateWire(t, func(store sm.BlockStore, height int64) (*coretypes.ResultCommit, error) {
		env := core.Environment{BlockStore: store}
		return env.Commit(nil, &height)
	})
}
