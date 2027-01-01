package utils

import (
	"context"
	"os"
	"os/signal"
	"syscall"

	"github.com/ethereum/go-ethereum/core"
	"github.com/ethereum/go-ethereum/log"
	"github.com/urfave/cli/v2"

	"github.com/taikoxyz/taiko-mono/packages/taiko-client/cmd/flags"
	"github.com/taikoxyz/taiko-mono/packages/taiko-client/internal/metrics"
)

// SubcommandApplication defines the lifecycle hooks shared by Taiko client
// subcommands such as the driver, proposer, and prover.
type SubcommandApplication interface {
	InitFromCli(context.Context, *cli.Context) error
	// Name returns the application name used in logs and lifecycle messages.
	Name() string
	// Start starts the application services.
	Start()
	Close(context.Context)
}

// SubcommandAction wraps a SubcommandApplication as a urfave/cli action with
// logger setup, devnet overrides, metrics serving, and signal-based shutdown.
func SubcommandAction(app SubcommandApplication) cli.ActionFunc {
	return func(c *cli.Context) error {
		initLogger(c)

		applyDevnetUnzenTimeOverride(c)

		ctx, ctxClose := context.WithCancel(context.Background())
		defer ctxClose()

		if err := app.InitFromCli(ctx, c); err != nil {
			return err
		}

		log.Info("Starting Taiko client application", "name", app.Name())

		app.Start()

		defer func() {
			ctxClose()
			app.Close(ctx)
			log.Info("Application stopped", "name", app.Name())
		}()

		if err := metrics.Serve(
			ctx,
			c.Bool(flags.MetricsEnabled.Name),
			c.String(flags.MetricsAddr.Name),
			c.Int(flags.MetricsPort.Name),
		); err != nil {
			log.Error("Starting metrics server error", "error", err)
			return err
		}

		quitCh := make(chan os.Signal, 1)
		signal.Notify(quitCh, os.Interrupt, syscall.SIGTERM, syscall.SIGQUIT)
		<-quitCh

		return nil
	}
}

// initLogger sets the root logger from the --verbosity and --log.json flags.
func initLogger(c *cli.Context) {
	handler := log.NewGlogHandler(log.NewTerminalHandler(os.Stdout, false))
	if c.Bool(flags.LogJSON.Name) {
		handler = log.NewGlogHandler(log.JSONHandler(os.Stdout))
	}
	handler.Verbosity(log.FromLegacyLevel(c.Int(flags.Verbosity.Name)))
	log.SetDefault(log.NewLogger(handler))
}

// applyDevnetUnzenTimeOverride sets taiko-geth's core.DevnetUnzenTime, only if the flag is set. It must run before
// any chain-config or genesis lookup.
func applyDevnetUnzenTimeOverride(c *cli.Context) {
	if !c.IsSet(flags.TaikoDevnetUnzenTime.Name) {
		return
	}
	ts := c.Uint64(flags.TaikoDevnetUnzenTime.Name)
	core.DevnetUnzenTime = ts
	log.Info("Overriding devnet Unzen activation time", "timestamp", ts)
}
