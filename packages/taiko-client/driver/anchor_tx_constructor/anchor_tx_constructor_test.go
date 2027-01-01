package anchortxconstructor

import (
	"context"
	"os"
	"testing"

	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/common/hexutil"
	"github.com/ethereum/go-ethereum/core/types"
	"github.com/stretchr/testify/require"

	"github.com/taikoxyz/taiko-mono/packages/taiko-client/bindings/encoding"
	shastaBindings "github.com/taikoxyz/taiko-mono/packages/taiko-client/bindings/shasta"
	"github.com/taikoxyz/taiko-mono/packages/taiko-client/pkg/rpc"
)

func TestAssembleAnchorV4Tx(t *testing.T) {
	client := newTestClient(t)
	l1Head, err := client.L1.HeaderByNumber(context.Background(), nil)
	require.Nil(t, err)

	c := New(client)
	head, err := client.L2.HeaderByNumber(context.Background(), nil)
	require.Nil(t, err)
	tx, err := c.AssembleAnchorV4Tx(
		context.Background(),
		head,
		l1Head.Number,
		l1Head.Hash(),
		l1Head.Root,
		common.Big256,
	)
	require.Nil(t, err)

	calldata, err := encoding.ShastaAnchorABI.Pack("anchorV4", shastaBindings.ICheckpointStoreCheckpoint{
		BlockNumber: l1Head.Number,
		BlockHash:   l1Head.Hash(),
		StateRoot:   l1Head.Root,
	})
	require.Nil(t, err)
	require.Equal(t, calldata, tx.Data())

	goldenTouchAddress, err := client.ShastaClients.Anchor.GOLDENTOUCHADDRESS(nil)
	require.Nil(t, err)
	sender, err := types.Sender(types.LatestSignerForChainID(client.L2.ChainID), tx)
	require.Nil(t, err)
	require.Equal(t, goldenTouchAddress, sender)
	require.Equal(t, common.Big256, tx.GasFeeCap())
	require.Zero(t, tx.GasTipCap().Sign())
}

func TestCancelCtxTransactOpts(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	cancel()

	client := newTestClient(t)

	head, err := client.L2.HeaderByNumber(context.Background(), nil)
	require.Nil(t, err)
	c := New(client)
	opts, err := c.transactOpts(ctx, head, common.Big256)
	require.Nil(t, opts)
	require.ErrorContains(t, err, "context canceled")
}

func TestSign(t *testing.T) {
	// Payload 1
	hash := hexutil.MustDecode("0x44943399d1507f3ce7525e9be2f987c3db9136dc759cb7f92f742154196868b9")
	signatureBytes := signatureFromRSV(
		"0x79be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798",
		"0x782a1e70872ecc1a9f740dd445664543f8b7598c94582720bca9a8c48d6a4766",
		1,
	)
	c := New(newTestClient(t))
	require.Equal(t, signatureBytes, c.signTxPayload(hash))

	// Payload 2
	hash = hexutil.MustDecode("0x663d210fa6dba171546498489de1ba024b89db49e21662f91bf83cdffe788820")
	signatureBytes = signatureFromRSV(
		"0x79be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798",
		"0x568130fab1a3a9e63261d4278a7e130588beb51f27de7c20d0258d38a85a27ff",
		1,
	)
	require.Equal(t, signatureBytes, c.signTxPayload(hash))
}

func newTestClient(t *testing.T) *rpc.Client {
	client, err := rpc.NewClient(context.Background(), &rpc.ClientConfig{
		L1Endpoint:         os.Getenv("L1_WS"),
		L2Endpoint:         os.Getenv("L2_WS"),
		InboxAddress:       common.HexToAddress(os.Getenv("INBOX")),
		TaikoAnchorAddress: common.HexToAddress(os.Getenv("TAIKO_ANCHOR")),
	})

	require.Nil(t, err)

	return client
}

// signatureFromRSV creates the signature bytes from r,s,v.
func signatureFromRSV(r, s string, v byte) []byte {
	return append(append(hexutil.MustDecode(r), hexutil.MustDecode(s)...), v)
}
