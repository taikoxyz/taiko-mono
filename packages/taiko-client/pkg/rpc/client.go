package rpc

import (
	"context"
	"fmt"
	"math/big"
	"time"

	"github.com/cenkalti/backoff/v4"
	"github.com/ethereum/go-ethereum/accounts/abi/bind"
	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/log"

	shastaBindings "github.com/taikoxyz/taiko-mono/packages/taiko-client/bindings/shasta"
)

const (
	DefaultRpcTimeout = 1 * time.Minute
)

// ShastaClients contains the clients of the protocol contracts.
type ShastaClients struct {
	Inbox            *shastaBindings.ShastaInboxClient
	Anchor           *shastaBindings.ShastaAnchor
	PreconfWhitelist *shastaBindings.PreconfWhitelist
}

type Client struct {
	L1            *EthClient
	L2            *EthClient
	L2CheckPoint  *EthClient
	L2Engine      *EngineClient
	L1Beacon      *BeaconClient
	ShastaClients *ShastaClients
}

// ClientConfig contains all configs which will be used to initializing an
// RPC client. If not providing L2EngineEndpoint or JwtSecret, then the L2Engine client
// won't be initialized.
type ClientConfig struct {
	L1Endpoint         string
	L2Endpoint         string
	L1BeaconEndpoint   string
	L2CheckPoint       string
	InboxAddress       common.Address
	TaikoAnchorAddress common.Address
	L2EngineEndpoint   string
	JwtSecret          string
	Timeout            time.Duration
}

func NewClient(ctx context.Context, cfg *ClientConfig) (_ *Client, err error) {
	var c *Client

	// Retry until every endpoint answers, ctx is cancelled or 15 minutes (the default of backoff) have passed.
	if err := backoff.Retry(func() (err error) {
		ctxWithTimeout, cancel := CtxWithTimeoutOrDefault(ctx, DefaultRpcTimeout)
		defer cancel()

		attempt := new(Client)
		defer func() {
			if err != nil {
				attempt.closeRPCClients()
			}
		}()

		if attempt.L1, err = NewEthClient(ctxWithTimeout, cfg.L1Endpoint, cfg.Timeout); err != nil {
			log.Error("Failed to connect to L1 endpoint, retrying", "endpoint", cfg.L1Endpoint, "err", err)
			return err
		}

		if attempt.L2, err = NewEthClient(ctxWithTimeout, cfg.L2Endpoint, cfg.Timeout); err != nil {
			log.Error("Failed to connect to L2 endpoint, retrying", "endpoint", cfg.L2Endpoint, "err", err)
			return err
		}

		if cfg.L1BeaconEndpoint != "" {
			if attempt.L1Beacon, err = NewBeaconClient(cfg.L1BeaconEndpoint, DefaultRpcTimeout); err != nil {
				log.Error("Failed to connect to L1 beacon endpoint, retrying", "endpoint", cfg.L1BeaconEndpoint, "err", err)
				return err
			}
		}

		if cfg.L2CheckPoint != "" {
			if attempt.L2CheckPoint, err = NewEthClient(ctxWithTimeout, cfg.L2CheckPoint, cfg.Timeout); err != nil {
				log.Error("Failed to connect to L2 checkpoint endpoint, retrying", "endpoint", cfg.L2CheckPoint, "err", err)
				return err
			}
		}

		c = attempt
		return nil
	}, backoff.WithContext(backoff.NewExponentialBackOff(), ctx)); err != nil {
		return nil, err
	}
	defer func() {
		if err != nil {
			c.closeRPCClients()
		}
	}()

	if len(cfg.L2EngineEndpoint) != 0 && len(cfg.JwtSecret) != 0 {
		c.L2Engine, err = NewJWTEngineClient(cfg.L2EngineEndpoint, cfg.JwtSecret)
		if err != nil {
			return nil, err
		}
		c.L2Engine.chainID = new(big.Int).Set(c.L2.ChainID)
	}

	ctxWithTimeout, cancel := CtxWithTimeoutOrDefault(ctx, DefaultRpcTimeout)
	defer cancel()
	if err := c.initShastaClients(ctxWithTimeout, cfg); err != nil {
		return nil, fmt.Errorf("failed to initialize clients: %w", err)
	}

	return c, nil
}

func (c *Client) closeRPCClients() {
	if c.L1 != nil {
		c.L1.Close()
	}
	if c.L2 != nil {
		c.L2.Close()
	}
	if c.L2CheckPoint != nil {
		c.L2CheckPoint.Close()
	}
	if c.L2Engine != nil {
		c.L2Engine.Close()
	}
}

func (c *Client) initShastaClients(ctx context.Context, cfg *ClientConfig) error {
	inbox, err := shastaBindings.NewShastaInboxClient(cfg.InboxAddress, c.L1)
	if err != nil {
		return fmt.Errorf("failed to create new inbox client: %w", err)
	}

	anchor, err := shastaBindings.NewShastaAnchor(cfg.TaikoAnchorAddress, c.L2)
	if err != nil {
		return fmt.Errorf("failed to create new instance of AnchorClient: %w", err)
	}

	config, err := inbox.GetConfig(&bind.CallOpts{Context: ctx})
	if err != nil {
		return fmt.Errorf("failed to get inbox config: %w", err)
	}
	preconfWhitelist, err := shastaBindings.NewPreconfWhitelist(config.ProposerChecker, c.L1)
	if err != nil {
		return fmt.Errorf("failed to create new instance of PreconfWhitelist: %w", err)
	}

	c.ShastaClients = &ShastaClients{
		Inbox:            inbox,
		Anchor:           anchor,
		PreconfWhitelist: preconfWhitelist,
	}

	return nil
}
