package balanceMonitor

import (
	"fmt"
	"time"

	"github.com/ethereum/go-ethereum/common"
	"github.com/taikoxyz/taiko-mono/packages/balance-monitor/cmd/flags"
	"github.com/urfave/cli/v2"
)

type Config struct {
	Addresses      []common.Address
	L1RPCUrl       string
	L2RPCUrl       string
	ERC20Addresses []common.Address
	Interval       time.Duration
}

func NewConfigFromCliContext(c *cli.Context) (*Config, error) {
	addresses, err := parseAddresses(c.StringSlice(flags.Addresses.Name), flags.Addresses.Name)
	if err != nil {
		return nil, err
	}

	erc20Addresses, err := parseAddresses(c.StringSlice(flags.ERC20Addresses.Name), flags.ERC20Addresses.Name)
	if err != nil {
		return nil, err
	}

	return &Config{
		Addresses:      addresses,
		L1RPCUrl:       c.String(flags.L1RPCUrl.Name),
		L2RPCUrl:       c.String(flags.L2RPCUrl.Name),
		ERC20Addresses: erc20Addresses,
		Interval:       c.Duration(flags.Interval.Name),
	}, nil
}

func parseAddresses(values []string, flagName string) ([]common.Address, error) {
	var addresses []common.Address
	for _, value := range values {
		if !common.IsHexAddress(value) {
			return nil, fmt.Errorf("invalid Ethereum address %q for --%s", value, flagName)
		}
		addresses = append(addresses, common.HexToAddress(value))
	}
	return addresses, nil
}
