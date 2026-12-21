// etna-comet-import exports and repairs a generation's first block after the stock handshake
// stopped on it, and marks stores that state sync left without their first block.
package main

import (
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"os"

	"github.com/cometbft/cometbft/libs/log"
	"github.com/taikoxyz/taiko-mono/packages/taiko-client-rs/tools/etna-signer/internal/checkpoint"
)

func run(args []string) error {
	if len(args) != 0 && args[0] == "export-first-block" {
		return exportFirstBlock(args[1:])
	}
	if len(args) != 0 && args[0] == "repair-first-block" {
		return repairFirstBlock(args[1:])
	}
	if len(args) != 0 && args[0] == "mark-state-sync-height" {
		return markStateSyncHeight(args[1:])
	}
	return errors.New("expected export-first-block, repair-first-block or mark-state-sync-height")
}

// markStateSyncHeight sets stock's offline state-sync height on stopped stores that state sync
// left without the block above its height, printing one JSON report line.
func markStateSyncHeight(args []string) error {
	flags := flag.NewFlagSet("mark-state-sync-height", flag.ContinueOnError)
	dbDir := flags.String("db-dir", "", "the stopped node's effective db_dir holding goleveldb state.db and blockstore.db")
	if err := flags.Parse(args); err != nil {
		return err
	}
	if flags.NArg() != 0 || *dbDir == "" {
		return errors.New("mark-state-sync-height requires only --db-dir")
	}
	mark, err := checkpoint.MarkStateSyncHeight(*dbDir)
	if err != nil {
		return err
	}
	return json.NewEncoder(os.Stdout).Encode(mark)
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
