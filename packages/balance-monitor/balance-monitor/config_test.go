package balanceMonitor

import (
	"slices"
	"testing"

	"github.com/ethereum/go-ethereum/common"
	"github.com/taikoxyz/taiko-mono/packages/balance-monitor/cmd/flags"
	"github.com/urfave/cli/v2"
)

func TestNewConfigFromCliContext(t *testing.T) {
	const (
		account = "0x00000000000000000000000000000000000000ab"
		token   = "0x00000000000000000000000000000000000000cd"
	)

	for _, tt := range []struct {
		name          string
		addresses     string
		erc20         string
		wantAddresses []common.Address
		wantERC20     []common.Address
		wantError     string
	}{
		{
			name:          "one address per list",
			addresses:     account,
			erc20:         token,
			wantAddresses: []common.Address{{19: 0xab}},
			wantERC20:     []common.Address{{19: 0xcd}},
		},
		{
			name:          "multiple addresses per list",
			addresses:     account + ", " + token[2:],
			erc20:         token + "," + account,
			wantAddresses: []common.Address{{19: 0xab}, {19: 0xcd}},
			wantERC20:     []common.Address{{19: 0xcd}, {19: 0xab}},
		},
		{
			name:      "short monitored address",
			addresses: "0x1234",
			erc20:     token,
			wantError: `invalid Ethereum address "0x1234" for --addresses`,
		},
		{
			name:      "long token address",
			addresses: account,
			erc20:     "0x12" + token[2:],
			wantError: `invalid Ethereum address "0x1200000000000000000000000000000000000000cd" for --erc20Addresses`,
		},
		{
			name:      "non-hex token address after a valid token address",
			addresses: account,
			erc20:     token + "," + token[:len(token)-1] + "g",
			wantError: `invalid Ethereum address "0x00000000000000000000000000000000000000cg" for --erc20Addresses`,
		},
		{
			name:      "empty monitored address",
			addresses: "",
			erc20:     token,
			wantError: `invalid Ethereum address "" for --addresses`,
		},
		{
			name:      "empty token address after a valid token address",
			addresses: account,
			erc20:     token + ",",
			wantError: `invalid Ethereum address "" for --erc20Addresses`,
		},
	} {
		t.Run(tt.name, func(t *testing.T) {
			addressesFlag, erc20Flag := *flags.Addresses, *flags.ERC20Addresses
			addressesFlag.EnvVars, erc20Flag.EnvVars = nil, nil
			var cfg *Config
			app := &cli.App{
				Flags: []cli.Flag{&addressesFlag, &erc20Flag},
				Action: func(c *cli.Context) error {
					var err error
					cfg, err = NewConfigFromCliContext(c)
					return err
				},
			}
			err := app.Run([]string{"balance-monitor", "--addresses=" + tt.addresses, "--erc20Addresses=" + tt.erc20})
			if tt.wantError != "" {
				if err == nil || err.Error() != tt.wantError || cfg != nil {
					t.Fatalf("expected nil config and error %q, got config %v and error %v", tt.wantError, cfg, err)
				}
				return
			}
			if err != nil {
				t.Fatalf("unexpected config error: %v", err)
			}
			if cfg == nil {
				t.Fatal("expected a config")
			}
			if !slices.Equal(cfg.Addresses, tt.wantAddresses) || !slices.Equal(cfg.ERC20Addresses, tt.wantERC20) {
				t.Fatalf("got addresses %v and ERC-20 addresses %v, want %v and %v", cfg.Addresses, cfg.ERC20Addresses, tt.wantAddresses, tt.wantERC20)
			}
		})
	}
}
