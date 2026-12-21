package main

import (
	"errors"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"

	"github.com/cometbft/cometbft/cmd/cometbft/commands"
	cfg "github.com/cometbft/cometbft/config"
	"github.com/cometbft/cometbft/libs/cli"
	"github.com/cometbft/cometbft/libs/log"
	nm "github.com/cometbft/cometbft/node"
	"github.com/spf13/viper"
)

// errParsed stops the stock start command once it has its configuration.
var errParsed = errors.New("configuration parsed")

// stockStart is stock CometBFT's command tree as cmd/cometbft/main.go builds it, whose start
// command records its configuration instead of creating a node.
var stockStart struct {
	once   sync.Once
	config *cfg.Config
}

// stockStartConfig runs `cometbft start --home home args...` through the stock command tree,
// which reads <home>/config/config.toml and the CMT_* environment through Viper, and returns the
// configuration the node would start with.
func stockStartConfig(t *testing.T, home string, args ...string) (*cfg.Config, error) {
	t.Helper()
	stockStart.once.Do(func() {
		commands.RootCmd.AddCommand(commands.NewRunNodeCmd(func(config *cfg.Config, _ log.Logger) (*nm.Node, error) {
			stockStart.config = config
			return nil, errParsed
		}))
		cli.PrepareBaseCmd(commands.RootCmd, "CMT", home)
		commands.RootCmd.SilenceUsage, commands.RootCmd.SilenceErrors = true, true
	})
	viper.Reset()
	stockStart.config = nil
	commands.RootCmd.SetArgs(append([]string{"start", "--home", home}, args...))
	if err := commands.RootCmd.Execute(); !errors.Is(err, errParsed) {
		return nil, err
	}
	return stockStart.config, nil
}

// The launchers hand stock Comet the published trust root as CMT_STATESYNC_ENABLE, _TRUST_HEIGHT
// and _TRUST_HASH. Viper applies an environment override only to a key it already knows, and
// `cometbft start` registers no statesync flag, so each one reaches the configuration only when
// config.toml has its key; that is why the launchers refuse a state-sync join without them.
func TestStateSyncOverridesReachStockCometOnlyForKeysInConfigToml(t *testing.T) {
	hash := strings.Repeat("8F", 32)
	t.Setenv("CMT_STATESYNC_ENABLE", "true")
	t.Setenv("CMT_STATESYNC_TRUST_HEIGHT", "917")
	t.Setenv("CMT_STATESYNC_TRUST_HASH", hash)
	operator := "[statesync]\nrpc_servers = \"a:26657,b:26657\"\ntrust_period = \"168h0m0s\"\n"
	for _, tc := range []struct {
		name, keys string
		want       cfg.StateSyncConfig
	}{
		{"every key, as cometbft init writes them", "enable = false\ntrust_height = 0\ntrust_hash = \"\"\n",
			cfg.StateSyncConfig{Enable: true, TrustHeight: 917, TrustHash: hash}},
		{"no key", "", cfg.StateSyncConfig{}},
		{"no enable key", "trust_height = 1\ntrust_hash = \"\"\n", cfg.StateSyncConfig{TrustHeight: 917, TrustHash: hash}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			home := t.TempDir()
			if err := os.MkdirAll(filepath.Join(home, "config"), 0o700); err != nil {
				t.Fatal(err)
			}
			if err := os.WriteFile(filepath.Join(home, "config", "config.toml"), []byte(operator+tc.keys), 0o600); err != nil {
				t.Fatal(err)
			}
			config, err := stockStartConfig(t, home)
			if err != nil {
				t.Fatal(err)
			}
			got := config.StateSync
			if got.Enable != tc.want.Enable || got.TrustHeight != tc.want.TrustHeight || got.TrustHash != tc.want.TrustHash {
				t.Fatalf("stock state sync enable %v trust_height %d trust_hash %q, want %v %d %q",
					got.Enable, got.TrustHeight, got.TrustHash, tc.want.Enable, tc.want.TrustHeight, tc.want.TrustHash)
			}
			if len(got.RPCServers) != 2 || got.TrustPeriod.Hours() != 168 {
				t.Fatalf("operator state-sync settings %v %v", got.RPCServers, got.TrustPeriod)
			}
		})
	}
	if _, err := stockStartConfig(t, t.TempDir(), "--statesync.enable=true"); err == nil || !strings.Contains(err.Error(), "unknown flag: --statesync.enable") {
		t.Fatalf("stock start accepted a statesync flag: %v", err)
	}
}
