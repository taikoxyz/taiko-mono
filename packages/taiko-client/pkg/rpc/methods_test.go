package rpc

import (
	"context"
	"crypto/rand"
	"math/big"
	"testing"

	"github.com/ethereum/go-ethereum/accounts/abi/bind"
	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/crypto"
	"github.com/stretchr/testify/require"

	"github.com/taikoxyz/taiko-mono/packages/taiko-client/bindings/encoding"
	shastaBindings "github.com/taikoxyz/taiko-mono/packages/taiko-client/bindings/shasta"
)

func TestGetGenesisL1Header(t *testing.T) {
	client := newTestClient(t)

	activatedAt, err := client.ShastaClients.Inbox.ActivationTimestamp(nil)
	require.Nil(t, err)

	header, err := client.GetGenesisL1Header(context.Background())

	require.Nil(t, err)
	require.Equal(t, activatedAt.Uint64(), header.Time)
}

func TestGetSyncedL1SnippetFromAnchor(t *testing.T) {
	client := newTestClient(t)

	l1StateRoot := randomHash()
	l1Height := randomHash().Big().Uint64()

	testAddrPrivKey, err := crypto.ToECDSA(common.Hex2Bytes(encoding.GoldenTouchPrivKey))
	require.Nil(t, err)

	opts, err := bind.NewKeyedTransactorWithChainID(testAddrPrivKey, client.L2.ChainID)
	require.Nil(t, err)

	opts.NoSend = true
	opts.GasLimit = 1_000_000

	tx, err := client.ShastaClients.Anchor.AnchorV4(
		opts,
		shastaBindings.ICheckpointStoreCheckpoint{
			BlockNumber: new(big.Int).SetUint64(l1Height),
			BlockHash:   randomHash(),
			StateRoot:   l1StateRoot,
		},
	)
	require.Nil(t, err)

	syncedL1StateRoot, syncedL1Height, err := client.GetSyncedL1SnippetFromAnchor(tx)
	require.Nil(t, err)
	require.Equal(t, l1StateRoot, syncedL1StateRoot)
	require.Equal(t, l1Height, syncedL1Height)
}

func TestWaitTillL2ExecutionEngineSyncedContextErr(t *testing.T) {
	client := newTestClient(t)
	ctx, cancel := context.WithCancel(context.Background())
	cancel()

	err := client.WaitTillL2ExecutionEngineSynced(ctx)
	require.ErrorContains(t, err, "context canceled")
}

func randomHash() common.Hash {
	var hash common.Hash
	if n, err := rand.Read(hash[:]); n != common.HashLength || err != nil {
		panic(err)
	}
	return hash
}
