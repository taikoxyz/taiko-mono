package remotesigner

import (
	"context"
	"testing"
	"time"

	"github.com/ethereum-optimism/optimism/op-node/p2p"
	"github.com/ethereum/go-ethereum/common"
	"github.com/stretchr/testify/require"
)

var testBlockHash = common.HexToHash("0x0102030405060708091011121314151617181920212223242526272829303132")

func setupBlockSigner(t *testing.T, server *signerServer, address common.Address, timeout time.Duration) p2p.Signer {
	t.Helper()
	certFile, keyFile := server.ca.newClientCert(t)
	setup := &BlockSignerSetup{Config: server.remoteConfig(address, certFile, keyFile), Timeout: timeout}
	signer, err := setup.SetupSigner(context.Background())
	require.NoError(t, err)
	return signer
}

func TestBlockSignerMatchesLocalKey(t *testing.T) {
	key, address := newKey(t)
	remote := setupBlockSigner(t, startSignerServer(t, newTestCA(t), &fakeSigner{key: key}), address, time.Second)

	ctx := context.Background()
	want, err := p2p.NewLocalSigner(key).Sign(ctx, p2p.SigningDomainBlocksV1, testChainID, testBlockHash[:])
	require.NoError(t, err)
	got, err := remote.Sign(ctx, p2p.SigningDomainBlocksV1, testChainID, testBlockHash[:])
	require.NoError(t, err)
	require.Equal(t, want, got)
}

func TestBlockSignerRejectsOtherSigner(t *testing.T) {
	_, address := newKey(t)
	otherKey, _ := newKey(t)
	remote := setupBlockSigner(t, startSignerServer(t, newTestCA(t), &fakeSigner{key: otherKey}), address, time.Second)

	_, err := remote.Sign(context.Background(), p2p.SigningDomainBlocksV1, testChainID, testBlockHash[:])
	require.ErrorContains(t, err, "want "+address.Hex())
}

func TestBlockSignerCallsHaveDeadline(t *testing.T) {
	key, address := newKey(t)
	server := startSignerServer(t, newTestCA(t), &fakeSigner{key: key})
	const timeout = time.Second
	remote := setupBlockSigner(t, server, address, timeout)
	server.hang.Store(true)

	err := returnsWithin(t, timeout+time.Second, func() error {
		_, err := remote.Sign(context.Background(), p2p.SigningDomainBlocksV1, testChainID, testBlockHash[:])
		return err
	})
	require.ErrorIs(t, err, context.DeadlineExceeded)
}
