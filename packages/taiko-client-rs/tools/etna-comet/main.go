// etna-comet runs stock CometBFT for an Etna node and creates validator keys and signing states.
package main

import (
	"errors"
	"fmt"
	"os"
)

func run(args []string) error {
	if len(args) != 0 {
		switch args[0] {
		case "start":
			return start(args[1:])
		case "keygen":
			return keygen(args[1:], os.Stdout)
		case "pop":
			return pop(args[1:], os.Stdout)
		case "init-state":
			return initState(args[1:])
		}
	}
	return errors.New("expected start, keygen, pop or init-state")
}

func main() {
	if err := run(os.Args[1:]); err != nil {
		fmt.Fprintln(os.Stderr, "etna-comet:", err)
		os.Exit(1)
	}
}
