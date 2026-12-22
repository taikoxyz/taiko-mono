// etna-comet-import exports and repairs a generation's first block after the stock handshake
// stopped on it, and bootstraps a home at a landed checkpoint.
package main

import (
	"context"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"

	cfg "github.com/cometbft/cometbft/config"
	"github.com/cometbft/cometbft/libs/log"
	"github.com/spf13/viper"
	"github.com/taikoxyz/taiko-mono/packages/taiko-client-rs/tools/etna-signer/internal/checkpoint"
)

func run(args []string) error {
	if len(args) != 0 && args[0] == "export-first-block" {
		return exportFirstBlock(args[1:])
	}
	if len(args) != 0 && args[0] == "repair-first-block" {
		return repairFirstBlock(args[1:])
	}
	if len(args) != 0 && args[0] == "bootstrap" {
		return bootstrapHome(args[1:])
	}
	return errors.New("expected export-first-block, repair-first-block or bootstrap")
}

// bootstrapHome bootstraps a stopped home from the published start on stdin (see
// checkpoint.Bootstrap).
func bootstrapHome(args []string) error {
	flags := flag.NewFlagSet("bootstrap", flag.ContinueOnError)
	home := flags.String("home", "", "stopped stock home, with its config.toml and the published genesis document")
	if err := flags.Parse(args); err != nil {
		return err
	}
	if flags.NArg() != 0 || *home == "" {
		return errors.New("bootstrap requires only --home")
	}
	config, err := stockConfig(*home)
	if err != nil {
		return err
	}
	start, err := io.ReadAll(os.Stdin)
	if err != nil {
		return err
	}
	done, err := checkpoint.Bootstrap(context.Background(), config, start)
	if err == nil && done {
		fmt.Println("bootstrapped the CometBFT state")
	}
	return err
}

// stockConfig is the configuration `cometbft start --home home` would run with: config.toml under
// the CMT_* overrides.
func stockConfig(home string) (*cfg.Config, error) {
	v := viper.New()
	v.SetEnvPrefix("CMT")
	v.SetEnvKeyReplacer(strings.NewReplacer(".", "_", "-", "_"))
	v.AutomaticEnv()
	v.SetConfigFile(filepath.Join(home, "config", "config.toml"))
	config := cfg.DefaultConfig()
	if err := errors.Join(v.ReadInConfig(), v.Unmarshal(config)); err != nil {
		return nil, err
	}
	return config.SetRoot(home), nil
}

// exportFirstBlock prints a stopped node's certified first generation block as a blocks.jsonl line.
func exportFirstBlock(args []string) error {
	flags := flag.NewFlagSet("export-first-block", flag.ContinueOnError)
	home := flags.String("home", "", "stopped stock home holding the generation's first block")
	if err := flags.Parse(args); err != nil {
		return err
	}
	if flags.NArg() != 0 || *home == "" {
		return errors.New("export-first-block requires only --home")
	}
	item, err := checkpoint.ExportFirstBlock(*home)
	if err != nil {
		return err
	}
	return json.NewEncoder(os.Stdout).Encode(item)
}

// repairFirstBlock repairs a stopped home whose stock handshake stops on the generation's first
// block, printing one JSON report line.
func repairFirstBlock(args []string) error {
	flags := flag.NewFlagSet("repair-first-block", flag.ContinueOnError)
	home := flags.String("home", "", "stopped stock home whose handshake stops on the first block")
	backup := flags.String("backup", "", "absent directory, outside <home>/data, receiving a copy of <home>/data")
	app := flags.String("app", "", "the running app's ABCI address (tcp://host:port or unix://path)")
	peer := flags.String("peer-export", "", "optional export-first-block output of a peer of the same genesis")
	if err := flags.Parse(args); err != nil {
		return err
	}
	if flags.NArg() != 0 || *home == "" || *backup == "" || *app == "" {
		return errors.New("repair-first-block requires --home, --backup and --app")
	}
	report, err := checkpoint.RepairFirstBlock(checkpoint.RepairOptions{
		Home: *home, Backup: *backup, App: *app, PeerExport: *peer,
		Logger: log.NewTMLogger(log.NewSyncWriter(os.Stderr)),
	})
	if err != nil {
		return err
	}
	return json.NewEncoder(os.Stdout).Encode(report)
}

func main() {
	if err := run(os.Args[1:]); err != nil {
		fmt.Fprintln(os.Stderr, err)
		if errors.Is(err, checkpoint.ErrFirstBlockContradiction) {
			os.Exit(2)
		}
		os.Exit(1)
	}
}
