package proposer

import (
	"os"
	"testing"
	"time"

	opsigner "github.com/ethereum-optimism/optimism/op-service/signer"
	"github.com/ethereum-optimism/optimism/op-service/txmgr"
	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/crypto"
	"github.com/stretchr/testify/require"
	"github.com/urfave/cli/v2"

	"github.com/taikoxyz/taiko-mono/packages/taiko-client/bindings/encoding"
	"github.com/taikoxyz/taiko-mono/packages/taiko-client/cmd/flags"
)

var (
	l1Endpoint      = "http://localhost:8545"
	l2Endpoint      = "http://localhost:9545"
	inbox           = common.HexToAddress("0x00000000000000000000000000000000000000aa")
	taikoAnchor     = common.HexToAddress("0x00000000000000000000000000000000000000bb")
	proposeInterval = "10s"
	rpcTimeout      = "5s"
)

func (s *ProposerTestSuite) TestProposerConfigShastaOnlySurface() {
	goldenTouchKey, err := crypto.ToECDSA(common.FromHex(encoding.GoldenTouchPrivKey))
	s.Nil(err)
	goldenTouchAddress := crypto.PubkeyToAddress(goldenTouchKey.PublicKey)

	app := cli.NewApp()
	app.Flags = []cli.Flag{
		&cli.StringFlag{Name: flags.L1WSEndpoint.Name},
		&cli.StringFlag{Name: flags.L2WSEndpoint.Name},
		&cli.StringFlag{Name: flags.InboxAddress.Name},
		&cli.StringFlag{Name: flags.TaikoAnchorAddress.Name},
		&cli.StringFlag{Name: flags.L1ProposerPrivKey.Name},
		&cli.StringFlag{Name: flags.L2SuggestedFeeRecipient.Name},
		&cli.DurationFlag{Name: flags.MinProposingInternal.Name},
		&cli.DurationFlag{Name: flags.ProposeInterval.Name},
		&cli.DurationFlag{Name: flags.RPCTimeout.Name},
	}
	app.Flags = append(app.Flags, flags.TxmgrFlags...)

	app.Action = func(cliCtx *cli.Context) error {
		c, err := NewConfigFromCliContext(cliCtx)
		s.Nil(err)
		s.Equal(l1Endpoint, c.L1Endpoint)
		s.Equal(l2Endpoint, c.L2Endpoint)
		s.Equal(inbox.String(), c.InboxAddress.String())
		s.Equal(taikoAnchor.String(), c.TaikoAnchorAddress.String())
		s.Equal(goldenTouchAddress, crypto.PubkeyToAddress(c.L1ProposerPrivKey.PublicKey))
		s.Equal(goldenTouchAddress, c.L2SuggestedFeeRecipient)
		s.Equal(float64(10), c.ProposeInterval.Seconds())
		s.Equal(5*time.Second, c.Timeout)
		return nil
	}

	s.Nil(app.Run([]string{
		"TestProposerConfigShastaOnlySurface",
		"--" + flags.L1WSEndpoint.Name, l1Endpoint,
		"--" + flags.L2WSEndpoint.Name, l2Endpoint,
		"--" + flags.InboxAddress.Name, inbox.Hex(),
		"--" + flags.TaikoAnchorAddress.Name, taikoAnchor.Hex(),
		"--" + flags.L1ProposerPrivKey.Name, encoding.GoldenTouchPrivKey,
		"--" + flags.L2SuggestedFeeRecipient.Name, goldenTouchAddress.Hex(),
		"--" + flags.ProposeInterval.Name, proposeInterval,
		"--" + flags.RPCTimeout.Name, rpcTimeout,
		"--" + flags.TxGasLimit.Name, "100000",
	}))
}

func (s *ProposerTestSuite) TestNewConfigFromCliContextPrivKeyErr() {
	app := s.SetupApp()

	s.ErrorContains(app.Run([]string{
		"TestNewConfigFromCliContextPrivKeyErr",
		"--" + flags.L1ProposerPrivKey.Name, string(common.FromHex("0x")),
	}), "invalid L1 proposer private key")
}

func (s *ProposerTestSuite) TestNewConfigFromCliContextL2RecipErr() {
	app := s.SetupApp()

	s.ErrorContains(app.Run([]string{
		"TestNewConfigFromCliContextL2RecipErr",
		"--" + flags.L1ProposerPrivKey.Name, encoding.GoldenTouchPrivKey,
		"--" + flags.ProposeInterval.Name, proposeInterval,
		"--" + flags.MinProposingInternal.Name, proposeInterval,
		"--" + flags.L2SuggestedFeeRecipient.Name, "notAnAddress",
	}), "invalid L2 suggested fee recipient address")
}

func (s *ProposerTestSuite) SetupApp() *cli.App {
	app := cli.NewApp()
	app.Flags = []cli.Flag{
		&cli.StringFlag{Name: flags.L1WSEndpoint.Name},
		&cli.StringFlag{Name: flags.L2WSEndpoint.Name},
		&cli.StringFlag{Name: flags.InboxAddress.Name},
		&cli.StringFlag{Name: flags.TaikoAnchorAddress.Name},
		&cli.StringFlag{Name: flags.L1ProposerPrivKey.Name},
		&cli.StringFlag{Name: flags.L2SuggestedFeeRecipient.Name},
		&cli.DurationFlag{Name: flags.MinProposingInternal.Name},
		&cli.DurationFlag{Name: flags.ProposeInterval.Name},
		&cli.DurationFlag{Name: flags.RPCTimeout.Name},
	}
	app.Flags = append(app.Flags, flags.TxmgrFlags...)
	app.Action = func(ctx *cli.Context) error {
		_, err := NewConfigFromCliContext(ctx)
		return err
	}
	return app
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
		require.Nil(t, cfg.L1ProposerPrivKey)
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
		require.ErrorContains(t, err, "must be set")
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
