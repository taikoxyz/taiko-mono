package driver

import (
	"context"
	"errors"
	"fmt"
	"net/url"
	"time"

	p2pFlags "github.com/ethereum-optimism/optimism/op-node/flags"
	"github.com/ethereum-optimism/optimism/op-node/p2p"
	p2pCli "github.com/ethereum-optimism/optimism/op-node/p2p/cli"
	"github.com/ethereum-optimism/optimism/op-node/rollup"
	opsigner "github.com/ethereum-optimism/optimism/op-service/signer"
	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/log"
	"github.com/urfave/cli/v2"

	"github.com/taikoxyz/taiko-mono/packages/taiko-client/cmd/flags"
	pkgFlags "github.com/taikoxyz/taiko-mono/packages/taiko-client/pkg/flags"
	"github.com/taikoxyz/taiko-mono/packages/taiko-client/pkg/jwt"
	"github.com/taikoxyz/taiko-mono/packages/taiko-client/pkg/remotesigner"
	"github.com/taikoxyz/taiko-mono/packages/taiko-client/pkg/rpc"
)

var (
	errEndpointMissing = errors.New("must provide one of the WS / HTTP endpoint flags")
)

// resolveEndpoints picks the endpoint URL for one network: prefer the WS flag,
// fall back to HTTP.
func resolveEndpoints(ws, http string) (string, error) {
	if ws == "" && http == "" {
		return "", errEndpointMissing
	}
	if ws != "" {
		return ws, nil
	}
	return http, nil
}

// Config contains the configurations to initialize a Taiko driver.
type Config struct {
	*rpc.ClientConfig
	P2PSync                       bool
	RetryInterval                 time.Duration
	BlobServerEndpoint            *url.URL
	PreconfBlockServerPort        uint64
	PreconfBlockServerJWTSecret   []byte
	PreconfBlockServerCORSOrigins string
	HandoverSkipSlots             uint64
	P2PConfigs                    *p2p.Config
	P2PSignerConfigs              p2p.SignerSetup
	PreconfOperatorAddress        common.Address
}

// NewConfigFromCliContext creates a new config instance from
// the command line inputs.
func NewConfigFromCliContext(c *cli.Context) (*Config, error) {
	jwtSecret, err := jwt.ParseSecretFromFile(c.String(flags.JWTSecret.Name))
	if err != nil {
		return nil, fmt.Errorf("invalid JWT secret file: %w", err)
	}

	var (
		p2pSync      = c.Bool(flags.P2PSync.Name)
		l2CheckPoint = c.String(flags.CheckPointSyncURL.Name)
	)

	if p2pSync && len(l2CheckPoint) == 0 {
		return nil, errors.New("empty L2 check point URL")
	}

	var beaconEndpoint string
	if c.IsSet(flags.L1BeaconEndpoint.Name) {
		beaconEndpoint = c.String(flags.L1BeaconEndpoint.Name)
	}

	var blobServerEndpoint *url.URL
	if c.IsSet(flags.BlobServerEndpoint.Name) {
		if blobServerEndpoint, err = url.Parse(
			c.String(flags.BlobServerEndpoint.Name),
		); err != nil {
			return nil, fmt.Errorf("failed to create blob data source: %w", err)
		}
	}

	if beaconEndpoint == "" && blobServerEndpoint == nil {
		return nil, errors.New("empty L1 beacon endpoint, blob server and Social Scan endpoint")
	}

	var preconfBlockServerJWTSecret []byte
	if c.String(flags.PreconfBlockServerJWTSecret.Name) != "" {
		if preconfBlockServerJWTSecret, err = jwt.ParseSecretFromFile(
			c.String(flags.PreconfBlockServerJWTSecret.Name),
		); err != nil {
			return nil, fmt.Errorf("invalid JWT secret file: %w", err)
		}
	}
	if c.Uint64(flags.PreconfBlockServerPort.Name) > 0 && len(preconfBlockServerJWTSecret) == 0 {
		return nil, errors.New("preconfirmation.jwtSecret is required when preconfirmation.serverPort is enabled")
	}

	signerConfigs, preconfOperatorAddress, err := newBlockSigner(c)
	if err != nil {
		return nil, fmt.Errorf("invalid preconfirmation block signer: %w", err)
	}

	// Resolve L1 / L2 endpoints (WS preferred, HTTP fallback).
	l1Endpoint, err := resolveEndpoints(
		c.String(flags.L1WSEndpoint.Name),
		c.String(flags.L1HTTPEndpoint.Name),
	)
	if err != nil {
		return nil, fmt.Errorf("L1 endpoint: %w", err)
	}
	l2Endpoint, err := resolveEndpoints(
		c.String(flags.L2WSEndpoint.Name),
		c.String(flags.L2HTTPEndpoint.Name),
	)
	if err != nil {
		return nil, fmt.Errorf("L2 endpoint: %w", err)
	}

	// Check P2P network flags and create the P2P configurations.
	var (
		clientConfig = &rpc.ClientConfig{
			L1Endpoint:         l1Endpoint,
			L1BeaconEndpoint:   beaconEndpoint,
			L2Endpoint:         l2Endpoint,
			L2CheckPoint:       l2CheckPoint,
			InboxAddress:       common.HexToAddress(c.String(flags.InboxAddress.Name)),
			TaikoAnchorAddress: common.HexToAddress(c.String(flags.TaikoAnchorAddress.Name)),
			L2EngineEndpoint:   c.String(flags.L2AuthEndpoint.Name),
			JwtSecret:          string(jwtSecret),
			Timeout:            c.Duration(flags.RPCTimeout.Name),
		}
		p2pConfigs *p2p.Config
	)

	// Create a new RPC client to get the chain IDs.
	rpc, err := rpc.NewClient(context.Background(), clientConfig)
	if err != nil {
		return nil, fmt.Errorf("failed to create RPC client: %w", err)
	}
	// Create a new P2P config.
	if p2pConfigs, err = p2pCli.NewConfig(c, &rollup.Config{
		L1ChainID: rpc.L1.ChainID,
		L2ChainID: rpc.L2.ChainID,
		Taiko:     true,
	}); err != nil {
		return nil, fmt.Errorf("failed to create P2P config: %w", err)
	}

	return &Config{
		ClientConfig:                  clientConfig,
		RetryInterval:                 c.Duration(flags.BackOffRetryInterval.Name),
		P2PSync:                       p2pSync,
		BlobServerEndpoint:            blobServerEndpoint,
		PreconfBlockServerPort:        c.Uint64(flags.PreconfBlockServerPort.Name),
		PreconfBlockServerJWTSecret:   preconfBlockServerJWTSecret,
		PreconfBlockServerCORSOrigins: c.String(flags.PreconfBlockServerCORSOrigins.Name),
		HandoverSkipSlots:             c.Uint64(flags.PreconfHandoverSkipSlots.Name),
		P2PConfigs:                    p2pConfigs,
		P2PSignerConfigs:              signerConfigs,
		PreconfOperatorAddress:        preconfOperatorAddress,
	}, nil
}

// newBlockSigner returns the setup of the signer of this driver's preconfirmation blocks and the
// address it signs as, the preconfirmation operator. The signer is the sequencer P2P key or a remote
// signer. A driver with neither gets a nil setup and signs nothing.
func newBlockSigner(c *cli.Context) (p2p.SignerSetup, common.Address, error) {
	key, address, err := pkgFlags.ReadSigner(c, p2pFlags.SequencerP2PKeyName)
	switch {
	case err != nil:
		return nil, common.Address{}, err
	case key != nil:
		// op-node rejects a malformed key, which ReadSigner can take for a different one.
		setup, err := p2pCli.LoadSignerSetup(c, log.Root())
		return setup, address, err
	case address != (common.Address{}):
		return &remotesigner.BlockSignerSetup{
			Config:  opsigner.ReadCLIConfig(c),
			Timeout: c.Duration(flags.RPCTimeout.Name),
		}, address, nil
	case c.IsSet(p2pFlags.SequencerP2PKeyName):
		return nil, common.Address{}, fmt.Errorf("--%s is set but empty", p2pFlags.SequencerP2PKeyName)
	}
	return nil, common.Address{}, nil
}
