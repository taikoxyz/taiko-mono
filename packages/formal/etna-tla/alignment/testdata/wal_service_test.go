package main

import (
	"os"
	"testing"

	"github.com/cometbft/cometbft/crypto/secp256k1eth"
	"github.com/cometbft/cometbft/libs/log"
	"github.com/cometbft/cometbft/types"
	"github.com/stretchr/testify/require"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/status"
)

type walServiceLog struct {
	log.Logger
	t      *testing.T
	paused func()
}

func (l walServiceLog) Error(message string, fields ...any) {
	require.Equal(l.t, "the consensus waits for the validator key to sign", message)
	require.Len(l.t, fields, 2)
	require.Equal(l.t, codes.PermissionDenied, status.Code(fields[1].(error)))
	l.paused()
}

// TestMain routes the launcher to its local fake KMS without authentication.
// Only replay uses this service. Round zero and round one use the local FilePV.
func TestEtnaWALService(t *testing.T) {
	mode := os.Getenv("ETNA_WAL_REFUSE")
	require.Contains(t, []string{"0", "1"}, mode)
	runWAL(t, func(t *testing.T, dir, chain string, voter types.MockPV, paused func()) (types.PrivValidator, func(bool)) {
		ref, key := addKMSKey(t, voter.PrivKey.(secp256k1eth.PrivKey))
		key.refusesFirst = mode == "1"
		waits := 0
		logger := walServiceLog{log.NewNopLogger(), t, func() {
			require.EqualValues(t, 1, key.requests.Load())
			paused()
			waits++
		}}
		signer, err := loadSigner(ref, dir, chain, logger)
		require.NoError(t, err)
		require.Equal(t, voter.PrivKey.PubKey().Address(), signer.GetAddress())
		return signer, func(retained bool) {
			// Reusing a non-nil precommit still signs its extension.
			calls, pauses := 0, 0
			if retained {
				calls = 1
				if mode == "1" {
					calls, pauses = 2, 1
				}
			}
			require.EqualValues(t, calls, key.requests.Load())
			require.Equal(t, pauses, waits)
		}
	})
}
