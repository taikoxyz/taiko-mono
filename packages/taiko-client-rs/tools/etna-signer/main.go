// etna-signer is a remote signer for one chain_id with stock FilePV HRS rules, authorizing each
// signature against the app trust session and the supervisor's continuity checks (RECOV-8.2-2).
package main

import (
	"errors"
	"flag"
	"fmt"
	"math"
	"os"
	"os/signal"
	"path/filepath"
	"syscall"
	"time"

	"github.com/cometbft/cometbft/libs/log"
	"github.com/cometbft/cometbft/privval"
	pv "github.com/cometbft/cometbft/proto/tendermint/privval"
	"github.com/cometbft/cometbft/types"
)

// existingFile resolves symlinks: writes replace the state path, so an alias would fork HRS.
func existingFile(path string) (string, error) {
	absolute, err := filepath.Abs(path)
	if err != nil {
		return "", err
	}
	canonical, err := filepath.EvalSymlinks(absolute)
	if err != nil {
		return "", err
	}
	info, err := os.Stat(canonical)
	if err != nil {
		return "", err
	}
	if !info.Mode().IsRegular() {
		return "", errors.New("signing file must be regular")
	}
	return canonical, nil
}

// singleLinkState refuses hard links, which atomic replacement would split.
func singleLinkState(path string) error {
	info, err := os.Stat(path)
	if err != nil {
		return err
	}
	stat, ok := info.Sys().(*syscall.Stat_t)
	if !ok || stat.Nlink != 1 {
		return errors.New("signing state must have exactly one filesystem link")
	}
	return nil
}

// validTrustTimeout bounds each trust query, so a hung app cannot hold a round longer
// (SYNC-9-11).
func validTrustTimeout(d time.Duration) bool {
	return d > 0 && d <= 2*time.Second
}

func run() error {
	if len(os.Args) > 1 {
		switch os.Args[1] {
		case "keygen":
			return keygen(os.Args[2:], os.Stdout)
		case "pop":
			return pop(os.Args[2:], os.Stdout)
		case "init-domains-log":
			return initDomainsLogCommand(os.Args[2:])
		case "init-state":
			return initStateCommand(os.Args[2:])
		case "transport-keygen":
			return transportKeygen(os.Args[2:], os.Stdout)
		case "wal-binding":
			return walBindingCommand(os.Args[2:], os.Stdout)
		case "wal-preflight":
			return walPreflightCommand(os.Args[2:], os.Stdout)
		case "comet-head":
			return cometHeadCommand(os.Args[2:], os.Stdout)
		}
	}
	addr := flag.String("comet-signer-addr", "", "Comet's signer listener: unix://<path> or noise://<comet-node-peer-id>@<ip>:<port>; bare tcp:// is refused")
	transportKey := flag.String("transport-key", "", "the signer's persistent Ed25519 Noise transport key (transport-keygen), required for noise:// and refused for unix://")
	control := flag.String("trust-socket", "", "private <app-store>/checkpoint-trust.sock")
	supervisorSocket := flag.String("supervisor-socket", "", "the supervisor's private channel socket; only the process that started this signer may serve it")
	chain := flag.String("chain-id", "", "verified full Comet chain ID; the signer serves only this signing domain")
	key := flag.String("priv-key", "", "existing registered or fallback Comet FilePV private key")
	state := flag.String("priv-state", "", "existing <state-dir>/<chain-id>.json HRS that init-state created (never reset)")
	domains := flag.String("domains-log", "", "existing domains log listing every initialized chain ID, outside the state directory")
	denial := flag.String("denial-file", "", "private atomic refusal event file for the local supervisor")
	timeout := flag.Duration("trust-timeout", time.Second, "per-query private control deadline (0 < timeout <= 2s); a signing request's whole trust decision takes at most 3.5s")
	flag.Parse()
	if flag.NArg() != 0 || *addr == "" || *control == "" || *supervisorSocket == "" || *chain == "" || *key == "" || *state == "" || *domains == "" || !validTrustTimeout(*timeout) {
		return errors.New("all addresses and sockets, chain ID, existing key/state paths and the domains log are required; timeout must be in (0,2s]")
	}
	signer, release, err := openSigningState(*chain, *key, *state, *domains)
	if err != nil {
		return err
	}
	defer release()
	dial, err := cometDialer(*addr, *transportKey)
	if err != nil {
		return err
	}
	logger := log.NewTMLogger(log.NewSyncWriter(os.Stderr))
	signer.logger = logger
	gate := newGate(*control, *timeout)
	// Only the parent at start is trusted, never a later one after it died.
	gate.supervisor = newSupervisorChannel(*supervisorSocket, os.Getppid())
	gate.hold = signingHold
	gate.denialPath = *denial
	gate.authorized = func(r *trustResponse) {
		logger.Info("checkpoint_trust_authorized", "session", r.SessionID)
	}
	gate.unavailable = func(err error) {
		logger.Info("checkpoint_trust_session_deferred", "err", err)
	}
	endpoint := privval.NewSignerDialerEndpoint(logger, gate.dialer(dial), privval.SignerDialerEndpointConnRetries(math.MaxInt), privval.SignerDialerEndpointRetryWaitInterval(250*time.Millisecond))
	server := privval.NewSignerServer(endpoint, *chain, signer)
	server.SetRequestHandler(gate.handle)
	if err := server.Start(); err != nil {
		return err
	}
	go gate.pollStop(signer, 250*time.Millisecond)
	signals := make(chan os.Signal, 1)
	signal.Notify(signals, syscall.SIGINT, syscall.SIGTERM)
	defer signal.Stop(signals)
	return awaitSignerShutdown(server, gate, signals)
}

// awaitSignerShutdown fences the stock request handler before deciding the exit status, so
// uncertainty found during shutdown is not lost.
func awaitSignerShutdown(server *privval.SignerServer, gate *gate, signals <-chan os.Signal) error {
	var terminal error
	select {
	case <-signals:
	case terminal = <-gate.terminal:
	}
	gate.closeTransports()
	stopErr := server.Stop()
	// SetRequestHandler waits for an active request and fences already-decoded ones.
	server.SetRequestHandler(func(types.PrivValidator, pv.Message, string) (pv.Message, error) {
		return pv.Message{}, errors.New("signer stopped")
	})
	gate.session.Store(nil)
	select {
	case err := <-gate.terminal:
		terminal = errors.Join(terminal, err)
	default:
	}
	return errors.Join(terminal, stopErr)
}
func main() {
	if err := run(); err != nil {
		fmt.Fprintln(os.Stderr, err)
		if errors.Is(err, errSigningStateUnsafe) {
			os.Exit(exitSigningStateUnsafe)
		}
		os.Exit(1)
	}
}
