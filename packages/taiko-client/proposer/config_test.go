package proposer

import (
	"os"
	"testing"
	"time"

	opsigner "github.com/ethereum-optimism/optimism/op-service/signer"
	"github.com/ethereum-optimism/optimism/op-service/txmgr"
	"github.com/ethereum/go-ethereum/common"
	"github.com/stretchr/testify/require"
	"github.com/urfave/cli/v2"

	"github.com/taikoxyz/taiko-mono/packages/taiko-client/bindings/encoding"
	"github.com/taikoxyz/taiko-mono/packages/taiko-client/cmd/flags"
)

var (
	inbox       = common.HexToAddress("0x00000000000000000000000000000000000000aa")
	taikoAnchor = common.HexToAddress("0x00000000000000000000000000000000000000bb")
)

func TestNewConfigFromCliContext(t *testing.T) {
	recipient := common.HexToAddress("0x00000000000000000000000000000000000000cc")
	key := []string{"--" + flags.L1ProposerPrivKey.Name, encoding.GoldenTouchPrivKey}

	cfg, err := newConfigFromProposerFlags(t, append(key,
		"--"+flags.L2SuggestedFeeRecipient.Name, recipient.Hex(),
		"--"+flags.ProposeInterval.Name, "10s",
		"--"+flags.RPCTimeout.Name, "5s",
	)...)
	require.NoError(t, err)
	require.Equal(t, "ws://localhost:8546", cfg.L1Endpoint)
	require.Equal(t, "ws://localhost:9546", cfg.L2Endpoint)
	require.Equal(t, inbox, cfg.InboxAddress)
	require.Equal(t, taikoAnchor, cfg.TaikoAnchorAddress)
	require.Equal(t, encoding.GoldenTouchPrivKey, cfg.TxmgrConfigs.PrivateKey)
	require.Equal(t, recipient, cfg.L2SuggestedFeeRecipient)
	require.Equal(t, 10*time.Second, cfg.ProposeInterval)
	require.Equal(t, 5*time.Second, cfg.Timeout)

	_, err = newConfigFromProposerFlags(t, append(key, "--"+flags.L2SuggestedFeeRecipient.Name, "notAnAddress")...)
	require.ErrorContains(t, err, "invalid L2 suggested fee recipient address")
}

func TestNewConfigFromCliContextL1Signer(t *testing.T) {
	const endpoint = "https://signer.example.com"
	remote := []string{
		"--" + opsigner.EndpointFlagName, endpoint,
		"--" + opsigner.AddressFlagName, "0x00000000000000000000000000000000000000cc",
	}
	key := []string{"--" + flags.L1ProposerPrivKey.Name, encoding.GoldenTouchPrivKey}

	t.Run("remote signer", func(t *testing.T) {
		cfg, err := newConfigFromProposerFlags(t, remote...)
		require.NoError(t, err)
		for _, txmgrCfg := range []*txmgr.CLIConfig{cfg.TxmgrConfigs, cfg.PrivateTxmgrConfigs} {
			require.Empty(t, txmgrCfg.PrivateKey)
			require.Equal(t, endpoint, txmgrCfg.SignerCLIConfig.Endpoint)
		}
	})

	t.Run("private key and remote signer", func(t *testing.T) {
		_, err := newConfigFromProposerFlags(t, append(key, remote...)...)
		require.ErrorContains(t, err, "cannot both be set")
	})

	t.Run("neither", func(t *testing.T) {
		_, err := newConfigFromProposerFlags(t)
		require.ErrorContains(t, err, "invalid L1 proposer private key: either")
	})

	t.Run("endpoint without address", func(t *testing.T) {
		_, err := newConfigFromProposerFlags(t, remote[:2]...)
		require.ErrorContains(t, err, "must both be set")
	})
}

// newConfigFromProposerFlags runs NewConfigFromCliContext under the proposer's full flag set.
func newConfigFromProposerFlags(t *testing.T, signerArgs ...string) (*Config, error) {
	t.Helper()

	jwtSecret := t.TempDir() + "/jwt-secret.txt"
	require.NoError(t, os.WriteFile(
		jwtSecret,
		[]byte("0x1000000000000000000000000000000000000000000000000000000000000000"),
		0o600,
	))

	var cfg *Config
	app := cli.NewApp()
	app.Flags = flags.ProposerFlags
	app.Action = func(c *cli.Context) (err error) {
		cfg, err = NewConfigFromCliContext(c)
		return err
	}
	err := app.Run(append([]string{
		"proposer",
		"--" + flags.L1WSEndpoint.Name, "ws://localhost:8546",
		"--" + flags.L2WSEndpoint.Name, "ws://localhost:9546",
		"--" + flags.L2AuthEndpoint.Name, "http://localhost:8551",
		"--" + flags.JWTSecret.Name, jwtSecret,
		"--" + flags.InboxAddress.Name, inbox.Hex(),
		"--" + flags.TaikoAnchorAddress.Name, taikoAnchor.Hex(),
		"--" + flags.L2SuggestedFeeRecipient.Name, inbox.Hex(),
	}, signerArgs...))
	return cfg, err
}
