// etna-comet is stock CometBFT whose `start` runs an Etna node, with commands for validator keys and
// signing states.
package main

import (
	"fmt"
	"os"

	"github.com/cometbft/cometbft/cmd/cometbft/commands"
	"github.com/cometbft/cometbft/libs/cli"
)

func run(args []string) error {
	if len(args) != 0 {
		switch args[0] {
		case "keygen":
			return keygen(args[1:], os.Stdout)
		case "pubkey":
			return pubkey(args[1:], os.Stdout)
		case "pop":
			return pop(args[1:], os.Stdout)
		case "init-state":
			return initState(args[1:])
		}
	}
	root := commands.RootCmd
	root.Use = "etna-comet"
	root.AddCommand(commands.InitFilesCmd, commands.ShowNodeIDCmd, commands.VersionCmd, startCommand())
	root.SetArgs(args)
	return cli.PrepareBaseCmd(root, "CMT", os.ExpandEnv("$HOME/.cometbft")).Execute()
}

func main() {
	if err := run(os.Args[1:]); err != nil {
		fmt.Fprintln(os.Stderr, "etna-comet:", err)
		os.Exit(1)
	}
}
