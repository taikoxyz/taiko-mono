package flags

import (
	"crypto/ecdsa"
	"testing"

	opsigner "github.com/ethereum-optimism/optimism/op-service/signer"
	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/crypto"
	"github.com/stretchr/testify/require"
	"github.com/urfave/cli/v2"

	"github.com/taikoxyz/taiko-mono/packages/taiko-client/bindings/encoding"
)

func TestReadSigner(t *testing.T) {
	signer := common.HexToAddress("0x00000000000000000000000000000000000000cc")
	localKey, err := crypto.ToECDSA(common.FromHex(encoding.GoldenTouchPrivKey))
	require.NoError(t, err)
	key := []string{"--key", encoding.GoldenTouchPrivKey}
	endpoint := []string{"--" + opsigner.EndpointFlagName, "https://signer.example.com"}
	address := []string{"--" + opsigner.AddressFlagName, signer.Hex()}
	remote := append(append([]string{}, endpoint...), address...)
	with := func(args ...[]string) []string {
		var all []string
		for _, a := range args {
			all = append(all, a...)
		}
		return all
	}

	for _, tc := range []struct {
		name        string
		args        []string
		wantKey     *ecdsa.PrivateKey
		wantAddress common.Address
		wantErr     string
	}{
		{name: "neither"},
		{name: "local key", args: key, wantKey: localKey, wantAddress: crypto.PubkeyToAddress(localKey.PublicKey)},
		{
			name:        "local key and an empty TLS file of the unused remote signer",
			args:        with(key, []string{"--signer.tls.ca", ""}),
			wantKey:     localKey,
			wantAddress: crypto.PubkeyToAddress(localKey.PublicKey),
		},
		{name: "remote signer", args: remote, wantAddress: signer},
		{name: "both", args: with(key, remote), wantErr: "cannot both be set"},
		{name: "endpoint without address", args: endpoint, wantErr: "must both be set"},
		{name: "address without endpoint", args: address, wantErr: "must both be set"},
		{
			name:    "zero address",
			args:    with(endpoint, []string{"--" + opsigner.AddressFlagName, "0x0000000000000000000000000000000000000000"}),
			wantErr: "invalid --signer.address",
		},
		{
			name:    "invalid address",
			args:    with(endpoint, []string{"--" + opsigner.AddressFlagName, "0x1234"}),
			wantErr: "invalid --signer.address",
		},
		{
			name:    "http endpoint",
			args:    with([]string{"--" + opsigner.EndpointFlagName, "http://signer.example.com"}, address),
			wantErr: "needs an https",
		},
		{name: "TLS disabled", args: with(remote, []string{"--signer.tls.enabled=false"}), wantErr: "needs an https"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			var (
				gotKey     *ecdsa.PrivateKey
				gotAddress common.Address
			)
			app := cli.NewApp()
			app.Flags = append(opsigner.CLIFlags("TEST", ""), &cli.StringFlag{Name: "key"})
			app.Action = func(c *cli.Context) (err error) {
				gotKey, gotAddress, err = ReadSigner(c, "key")
				return err
			}
			err := app.Run(append([]string{"test"}, tc.args...))
			if tc.wantErr != "" {
				require.ErrorContains(t, err, tc.wantErr)
				return
			}
			require.NoError(t, err)
			require.Equal(t, tc.wantKey, gotKey)
			require.Equal(t, tc.wantAddress, gotAddress)
		})
	}
}
