package driver

import (
	"context"
	"net/http"
	"net/http/httptest"
	"os"
	"slices"
	"strings"
	"testing"

	"github.com/ethereum/go-ethereum/common"
	"github.com/stretchr/testify/require"
	"github.com/urfave/cli/v2"

	p2pFlags "github.com/ethereum-optimism/optimism/op-node/flags"
	"github.com/ethereum-optimism/optimism/op-node/p2p"
	opsigner "github.com/ethereum-optimism/optimism/op-service/signer"

	"github.com/taikoxyz/taiko-mono/packages/taiko-client/cmd/flags"
	"github.com/taikoxyz/taiko-mono/packages/taiko-client/internal/testutils"
)

var (
	l1Endpoint = os.Getenv("L1_WS")
	// Answers every beacon request that a starting driver makes.
	l1BeaconEndpoint = httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		_, _ = w.Write([]byte(`{"data":{"genesis_time":"0","SECONDS_PER_SLOT":"12","SLOTS_PER_EPOCH":"32"}}`))
	})).URL
	l2Endpoint       = os.Getenv("L2_WS")
	l2CheckPoint     = os.Getenv("L2_HTTP")
	l2EngineEndpoint = os.Getenv("L2_AUTH")
	inbox            = os.Getenv("INBOX")
	taikoAnchor      = os.Getenv("TAIKO_ANCHOR")
)

// devnetArgs are the flags that point the driver at the test network.
var devnetArgs = []string{
	"--" + flags.L1WSEndpoint.Name, l1Endpoint,
	"--" + flags.L1BeaconEndpoint.Name, l1BeaconEndpoint,
	"--" + flags.L2WSEndpoint.Name, l2Endpoint,
	"--" + flags.L2AuthEndpoint.Name, l2EngineEndpoint,
	"--" + flags.InboxAddress.Name, inbox,
	"--" + flags.TaikoAnchorAddress.Name, taikoAnchor,
	"--" + flags.JWTSecret.Name, os.Getenv("JWT_SECRET"),
}

func (s *DriverTestSuite) TestNewConfigFromCliContext() {
	app := s.SetupApp()

	app.Action = func(ctx *cli.Context) error {
		c, err := NewConfigFromCliContext(ctx)
		s.Nil(err)
		s.Equal(l1Endpoint, c.L1Endpoint)
		s.Equal(l1BeaconEndpoint, c.L1BeaconEndpoint)
		s.Equal(l2Endpoint, c.L2Endpoint)
		s.Equal(l2EngineEndpoint, c.L2EngineEndpoint)
		s.Equal(inbox, c.InboxAddress.String())
		s.Equal(taikoAnchor, c.TaikoAnchorAddress.String())
		s.Equal(uint64(8), c.HandoverSkipSlots)
		s.NotEmpty(c.JwtSecret)
		s.True(c.P2PSync)
		s.Equal(l2CheckPoint, c.L2CheckPoint)
		s.Nil(new(Driver).InitFromCli(context.Background(), ctx))

		return err
	}

	s.Nil(app.Run(append([]string{
		"TestNewConfigFromCliContext",
		"--" + flags.RPCTimeout.Name, "5s",
		"--" + flags.P2PSync.Name,
		"--" + flags.CheckPointSyncURL.Name, l2CheckPoint,
		"--" + p2pFlags.P2PPrivPathName, os.Getenv("JWT_SECRET"),
		"--" + p2pFlags.DiscoveryPathName, "memory",
		"--" + p2pFlags.PeerstorePathName, "memory",
		"--" + p2pFlags.SequencerP2PKeyName, os.Getenv("L1_PROPOSER_PRIVATE_KEY"),
	}, devnetArgs...)))
}

// remoteBlockSignerEnv configures only the remote preconfirmation block signer, the way a deployment
// does: through the PRECONFIRMATION_SIGNER_* variables and no sequencer P2P key.
func remoteBlockSignerEnv(t *testing.T, address string) {
	t.Setenv("PRECONFIRMATION_SIGNER_ENDPOINT", "https://signer.example.com")
	t.Setenv("PRECONFIRMATION_SIGNER_ADDRESS", address)
}

// runDriverConfig runs NewConfigFromCliContext under the driver's full flag set.
func runDriverConfig(args ...string) (*Config, error) {
	var cfg *Config
	app := cli.NewApp()
	app.Flags = flags.DriverFlags
	app.Action = func(c *cli.Context) (err error) {
		cfg, err = NewConfigFromCliContext(c)
		return err
	}
	return cfg, app.Run(append([]string{"driver"}, args...))
}

func (s *DriverTestSuite) TestNewConfigFromCliContextRemoteBlockSigner() {
	const signer = "0x00000000000000000000000000000000000000Cc"
	remoteBlockSignerEnv(s.T(), signer)

	c, err := runDriverConfig(append(devnetArgs,
		"--"+p2pFlags.P2PPrivRawName, testutils.RandomHash().Hex(),
		"--"+p2pFlags.DiscoveryPathName, "memory",
		"--"+p2pFlags.PeerstorePathName, "memory",
	)...)
	s.Require().NoError(err)
	s.Equal(common.HexToAddress(signer), c.PreconfOperatorAddress)
	s.Equal(l1Endpoint, c.L1Endpoint)
	s.Equal(l2Endpoint, c.L2Endpoint)
	s.NotNil(c.P2PSignerConfigs)
}

func (s *DriverTestSuite) TestNewConfigFromCliContextWithoutWSEndpoints() {
	remoteBlockSignerEnv(s.T(), "0x00000000000000000000000000000000000000cc")
	run := func(l1HTTP, l2HTTP string) (*Config, error) {
		return runDriverConfig(append(devnetArgs,
			"--"+flags.L1WSEndpoint.Name, "",
			"--"+flags.L1HTTPEndpoint.Name, l1HTTP,
			"--"+flags.L2WSEndpoint.Name, "",
			"--"+flags.L2HTTPEndpoint.Name, l2HTTP,
			"--"+p2pFlags.P2PPrivRawName, testutils.RandomHash().Hex(),
			"--"+p2pFlags.DiscoveryPathName, "memory",
			"--"+p2pFlags.PeerstorePathName, "memory",
		)...)
	}
	l1HTTP, l2HTTP := os.Getenv("L1_HTTP"), os.Getenv("L2_HTTP")

	c, err := run(l1HTTP, l2HTTP)
	s.Require().NoError(err)
	s.Equal(l1HTTP, c.L1Endpoint)
	s.Equal(l2HTTP, c.L2Endpoint)

	_, err = run("", l2HTTP)
	s.ErrorContains(err, "L1 endpoint: must provide one of the WS / HTTP endpoint flags")
	_, err = run(l1HTTP, "")
	s.ErrorContains(err, "L2 endpoint: must provide one of the WS / HTTP endpoint flags")
}

func TestNewConfigFromCliContextRejectsBadBlockSigner(t *testing.T) {
	jwtFile := t.TempDir() + "/jwt.hex"
	require.NoError(t, os.WriteFile(jwtFile, []byte(strings.Repeat("11", 32)), 0o600))
	required := []string{
		"--" + flags.L1WSEndpoint.Name, "ws://localhost:8546",
		"--" + flags.L1BeaconEndpoint.Name, "http://localhost:5052",
		"--" + flags.L2WSEndpoint.Name, "ws://localhost:9546",
		"--" + flags.L2AuthEndpoint.Name, "http://localhost:8551",
		"--" + flags.InboxAddress.Name, "0x00000000000000000000000000000000000000aa",
		"--" + flags.TaikoAnchorAddress.Name, "0x00000000000000000000000000000000000000bb",
		"--" + flags.JWTSecret.Name, jwtFile,
	}

	t.Run("sequencer key and remote signer", func(t *testing.T) {
		remoteBlockSignerEnv(t, "0x00000000000000000000000000000000000000cc")
		_, err := runDriverConfig(append(required, "--"+p2pFlags.SequencerP2PKeyName, testutils.RandomHash().Hex())...)
		require.ErrorContains(t, err, "cannot both be set")
	})

	t.Run("zero signer address", func(t *testing.T) {
		remoteBlockSignerEnv(t, "0x0000000000000000000000000000000000000000")
		_, err := runDriverConfig(required...)
		require.ErrorContains(t, err, "invalid --signer.address")
	})

	t.Run("endpoint without address", func(t *testing.T) {
		remoteBlockSignerEnv(t, "")
		_, err := runDriverConfig(required...)
		require.ErrorContains(t, err, "must both be set")
	})

	for name, tc := range map[string]struct{ key, wantErr string }{
		"sequencer key with a trailing newline": {strings.Repeat("11", 32) + "\n", "invalid hex character"},
		"sequencer key with a missing digit":    {strings.Repeat("1", 63), "invalid hex data"},
		"empty sequencer key":                   {"", "is set but empty"},
	} {
		t.Run(name, func(t *testing.T) {
			// The flags are global and keep the environment of earlier cases, so unset the remote signer.
			_, err := runDriverConfig(append(required,
				"--"+opsigner.EndpointFlagName, "",
				"--"+opsigner.AddressFlagName, "",
				"--"+p2pFlags.SequencerP2PKeyName, tc.key,
			)...)
			require.ErrorContains(t, err, tc.wantErr)
		})
	}
}

func (s *DriverTestSuite) TestNewConfigFromCliContextJWTError() {
	app := s.SetupApp()
	s.ErrorContains(app.Run([]string{
		"TestNewConfigFromCliContext",
		"--" + flags.JWTSecret.Name, "wrongsecretfile.txt",
	}), "invalid JWT secret file")
}

func (s *DriverTestSuite) TestNewConfigFromCliContextEmptyL2CheckPoint() {
	app := s.SetupApp()
	s.ErrorContains(app.Run([]string{
		"TestNewConfigFromCliContext",
		"--" + flags.JWTSecret.Name, os.Getenv("JWT_SECRET"),
		"--" + flags.P2PSync.Name,
		"--" + flags.L2WSEndpoint.Name, "",
	}), "empty L2 check point URL")
}

func (s *DriverTestSuite) TestNewConfigFromCliContextPreconfServerRequiresJWTSecret() {
	jwtFile := s.T().TempDir() + "/jwt.hex"
	s.Require().NoError(os.WriteFile(jwtFile, []byte(strings.Repeat("11", 32)), 0o600))

	app := s.SetupApp()

	s.ErrorContains(app.Run([]string{
		"TestNewConfigFromCliContextPreconfServerRequiresJWTSecret",
		"--" + flags.JWTSecret.Name, jwtFile,
		"--" + flags.L1BeaconEndpoint.Name, "http://localhost:5052",
		"--" + flags.PreconfBlockServerPort.Name, "9871",
	}), "preconfirmation.jwtSecret is required when preconfirmation.serverPort is enabled")
}

func (s *DriverTestSuite) SetupApp() *cli.App {
	app := cli.NewApp()
	app.Flags = slices.Concat([]cli.Flag{
		&cli.StringFlag{Name: flags.L1WSEndpoint.Name},
		&cli.StringFlag{Name: flags.L1BeaconEndpoint.Name},
		&cli.StringFlag{Name: flags.L2WSEndpoint.Name},
		&cli.StringFlag{Name: flags.L2AuthEndpoint.Name},
		&cli.StringFlag{Name: flags.InboxAddress.Name},
		&cli.StringFlag{Name: flags.TaikoAnchorAddress.Name},
		flags.PreconfHandoverSkipSlots,
		&cli.Uint64Flag{Name: flags.PreconfBlockServerPort.Name},
		&cli.StringFlag{Name: flags.PreconfBlockServerJWTSecret.Name},
		&cli.StringFlag{Name: flags.JWTSecret.Name},
		&cli.BoolFlag{Name: flags.P2PSync.Name},
		&cli.DurationFlag{Name: flags.RPCTimeout.Name},
		&cli.StringFlag{Name: flags.CheckPointSyncURL.Name},
	}, p2pFlags.P2PFlags("PRECONFIRMATION"))
	app.Action = func(ctx *cli.Context) error {
		_, err := NewConfigFromCliContext(ctx)
		return err
	}
	return app
}

func (s *DriverTestSuite) defaultCliP2PConfigs() (p2pConfig *p2p.Config, signerSetup p2p.SignerSetup) {
	app := s.SetupApp()
	app.Action = func(ctx *cli.Context) error {
		c, err := NewConfigFromCliContext(ctx)
		s.Nil(err)
		s.NotNil(c.P2PConfigs)
		s.NotNil(c.P2PSignerConfigs)
		p2pConfig, signerSetup = c.P2PConfigs, c.P2PSignerConfigs
		return nil
	}

	s.Nil(app.Run(append([]string{
		"GetDefaultP2PConfig",
		"--" + flags.RPCTimeout.Name, "5s",
		"--" + flags.P2PSync.Name,
		"--" + flags.CheckPointSyncURL.Name, l2CheckPoint,
		"--" + p2pFlags.P2PPrivRawName, testutils.RandomHash().Hex(),
		"--" + p2pFlags.DiscoveryPathName, "memory",
		"--" + p2pFlags.PeerstorePathName, "memory",
		"--" + p2pFlags.SequencerP2PKeyName, os.Getenv("L1_PROPOSER_PRIVATE_KEY"),
		"--" + p2pFlags.ListenTCPPortName, "0",
		"--" + p2pFlags.ListenUDPPortName, "0",
		"--" + p2pFlags.ListenIPName, "127.0.0.1",
		"--" + p2pFlags.NoDiscoveryName,
	}, devnetArgs...)))

	return p2pConfig, signerSetup
}
