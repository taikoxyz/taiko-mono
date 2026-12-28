package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"os/signal"
	"path/filepath"
	"slices"
	"time"

	abcicli "github.com/cometbft/cometbft/abci/client"
	abci "github.com/cometbft/cometbft/abci/types"
	"github.com/cometbft/cometbft/cmd/cometbft/commands"
	cfg "github.com/cometbft/cometbft/config"
	"github.com/cometbft/cometbft/crypto"
	cmtjson "github.com/cometbft/cometbft/libs/json"
	"github.com/cometbft/cometbft/libs/log"
	"github.com/cometbft/cometbft/libs/tempfile"
	"github.com/cometbft/cometbft/node"
	"github.com/cometbft/cometbft/p2p"
	"github.com/cometbft/cometbft/privval"
	"github.com/cometbft/cometbft/proxy"
	"github.com/cometbft/cometbft/types"
	"github.com/prometheus/client_golang/prometheus"
	"github.com/prometheus/client_golang/prometheus/promauto"
	"github.com/spf13/cobra"
	"golang.org/x/sys/unix"

	"github.com/taikoxyz/taiko-mono/packages/taiko-client-rs/tools/etna-comet/internal/checkpoint"
)

const (
	pollInterval     = 500 * time.Millisecond
	bootstrapTimeout = 2 * time.Minute
	stopGrace        = 15 * time.Second
)

type options struct {
	store, key, states string
	timeoutCommit      time.Duration
}

func startCommand() *cobra.Command {
	var o options
	start := commands.NewRunNodeCmd(func(config *cfg.Config, logger log.Logger) (*node.Node, error) {
		return newNode(config, logger, o)
	})
	flags := start.Flags()
	flags.StringVar(&o.store, "app-store", "", "the app's --data-dir, which publishes the start")
	flags.StringVar(&o.key, "priv-key", "", "registered or fallback key, "+keyUsage+"; without it the node is a full node")
	flags.StringVar(&o.states, "sign-state-dir", "", "directory of the key's <chain_id>.json signing states")
	flags.DurationVar(&o.timeoutCommit, "timeout-commit", 4*time.Second, "a validator's consensus.timeout_commit; tests only")
	return start
}

func newNode(config *cfg.Config, logger log.Logger, o options) (*node.Node, error) {
	if o.store == "" || (o.key == "") != (o.states == "") {
		return nil, errors.New("start requires --app-store; a validator also needs --priv-key with --sign-state-dir")
	}
	if err := lock(config.RootDir); err != nil {
		return nil, err
	}
	// Stock would sign with the remote signer at this address, whatever identity it is given.
	config.PrivValidatorListenAddr = ""
	genesis, trustRoot, err := publishedStart(o.store)
	if err != nil {
		return nil, err
	}
	chain, err := installGenesis(config, genesis)
	if err != nil {
		return nil, err
	}
	app := abcicli.NewSocketClient(config.ProxyApp, false)
	app.SetLogger(logger)
	if err = app.Start(); err != nil {
		return nil, err
	}
	go func() {
		<-app.Quit()
		// Stopping the node could hang: its own ABCI clients may wait for the app's answer forever.
		logger.Error("the app closed its connection", "err", app.Error())
		os.Exit(1)
	}()
	stop, keyReady := make(chan os.Signal, 1), make(chan struct{})
	signal.Notify(stop, unix.SIGINT, unix.SIGTERM)
	go func() {
		select {
		case <-stop:
		case <-keyReady:
			// From here on a signal ends the process at once, so none is lost in the restart.
			signal.Reset(unix.SIGINT, unix.SIGTERM)
			if len(stop) == 0 {
				// Stopping the node instead could hang on the app. CometBFT recovers as from a crash.
				logger.Info("restarting with the validator key")
				self, err := os.Executable()
				if err == nil {
					err = unix.Exec(self, os.Args, os.Environ())
				}
				logger.Error("restart", "err", err)
				os.Exit(1)
			}
		}
		// Stock CometBFT traps signals only once it has started, so repeat the signal. It stops only
		// after the app has answered the request that it holds.
		for range stopGrace / pollInterval {
			time.Sleep(pollInterval)
			unix.Kill(unix.Getpid(), unix.SIGTERM)
		}
		logger.Error("the node did not stop in time")
		os.Exit(1)
	}()
	if err = os.RemoveAll(filepath.Join(config.DBDir(), "evidence.db")); err != nil {
		return nil, err
	}
	if trustRoot != nil {
		ctx, cancel := context.WithTimeout(context.Background(), bootstrapTimeout)
		defer cancel()
		if _, err = checkpoint.Bootstrap(ctx, config, trustRoot); err != nil {
			return nil, fmt.Errorf("bootstrap CometBFT at the published checkpoint: %w", err)
		}
	}
	var identity types.PrivValidator = types.NewMockPV()
	var signer *privval.FilePV
	var record string
	waiting := false
	if o.key != "" {
		fixValidatorSettings(config, o.timeoutCommit)
		keyLoaded := promauto.NewGauge(prometheus.GaugeOpts{
			Name: "etna_comet_validator_key_loaded",
			Help: "1 while the node runs with the validator key, 0 while it waits without it",
		})
		if signer, err = loadSigner(o.key, o.states, chain.ChainID, logger); err != nil {
			return nil, err
		}
		record = filepath.Join(filepath.Dir(config.Consensus.WalFile()), "validator-key")
		if waiting = keyMustWait(app, signer, record) != ""; !waiting {
			if err = os.MkdirAll(filepath.Dir(record), 0o700); err != nil {
				return nil, err
			}
			if err = tempfile.WriteFileAtomic(record, []byte(signer.GetAddress().String()), 0o600); err != nil {
				return nil, err
			}
			logger.Info("the node starts with the validator key")
			identity = signer
			keyLoaded.Set(1)
		}
	}
	nodeKey, err := p2p.LoadOrGenNodeKey(config.NodeKeyFile())
	if err != nil {
		return nil, err
	}
	n, err := node.NewNode(config, identity, nodeKey,
		proxy.DefaultClientCreator(config.ProxyApp, config.ABCI, config.DBDir()), node.DefaultGenesisDocProviderFunc(config),
		cfg.DefaultDBProvider, node.DefaultMetricsProvider(config.Instrumentation), logger)
	if err != nil || !waiting {
		return n, err
	}
	// The handshake has replayed CometBFT's stores into the app, and block sync starts with the node.
	if err = forgetOlderStores(app, signer, record); err != nil {
		return nil, err
	}
	go func() {
		for last := ""; ; time.Sleep(pollInterval) {
			reason := keyMustWait(app, signer, record)
			if reason == "" {
				close(keyReady)
				return
			}
			if reason != last {
				last = reason
				logger.Info("the node runs without the validator key", "reason", reason)
			}
		}
	}()
	return n, nil
}

// fixValidatorSettings sets what START-10-6 requires over config.toml and the environment.
func fixValidatorSettings(config *cfg.Config, timeoutCommit time.Duration) {
	config.BlockSync.AdaptiveSync = false
	config.Consensus.DoubleSignCheckHeight = 0
	config.Consensus.BlockTimeTolerance = time.Minute
	config.Consensus.TimeoutCommit = timeoutCommit
	config.Consensus.SkipTimeoutCommit = false
	config.P2P.PexReactor = false
	config.P2P.Seeds = ""
	config.P2P.SeedMode = false
	config.P2P.LibP2PConfig.Enabled = false
	config.P2P.MaxNumInboundPeers = 0
	config.RPC.Unsafe = false
}

type appStatus struct {
	Head  int64  `json:"head"`
	Trust string `json:"trust_phase"`
}

func queryStatus(app abcicli.Client) (status appStatus, err error) {
	answer, err := app.Query(context.Background(), &abci.RequestQuery{Path: "/status"})
	if err == nil {
		err = json.Unmarshal(answer.Value, &status)
	}
	return status, err
}

func keyMustWait(app abcicli.Client, signer *privval.FilePV, record string) string {
	status, err := queryStatus(app)
	if err != nil || status.Trust != "ready" {
		return "the app does not trust the chain yet"
	}
	last := signer.LastSignState.Height
	if !mayResume(record, signer.GetAddress().String(), last, status.Head) {
		return fmt.Sprintf("the key signed height %d with other stores, and this node has not committed it", last)
	}
	return ""
}

// While last is undecided, the key can sign only with the stores that it signed last with: stock
// CometBFT replays their WAL, which restores the round and the lock.
func mayResume(record, address string, last, head int64) bool {
	owner, err := os.ReadFile(record)
	return head >= last || head == last-1 && err == nil && string(owner) == address
}

// forgetOlderStores removes the record from stores that end before the key's last signature, as after
// a restore. Block sync then brings them to the height below it, but not to its lock.
func forgetOlderStores(app abcicli.Client, signer *privval.FilePV, record string) error {
	status, err := queryStatus(app)
	if err != nil {
		return fmt.Errorf("the app's status after the handshake: %w", err)
	}
	if status.Head < signer.LastSignState.Height-1 {
		return os.RemoveAll(record)
	}
	return nil
}

// lock takes directory's etna.lock for as long as this process lives.
func lock(directory string) error {
	path := filepath.Join(directory, "etna.lock")
	fd, err := unix.Open(path, unix.O_RDWR|unix.O_CREAT|unix.O_CLOEXEC, 0o600)
	if err != nil {
		return fmt.Errorf("%s: %w", path, err)
	}
	if err = unix.Flock(fd, unix.LOCK_EX|unix.LOCK_NB); err != nil {
		return fmt.Errorf("another CometBFT uses %s: %w", directory, err)
	}
	return nil
}

// publishedStart waits for the app's start. The app replaces the whole directory, so two files that
// it read from one directory belong to one start.
func publishedStart(store string) (genesis, trustRoot []byte, err error) {
	directory := filepath.Join(store, "comet")
	for waiting := false; ; time.Sleep(pollInterval) {
		before, err := os.Stat(directory)
		if err == nil {
			genesis, err = os.ReadFile(filepath.Join(directory, "genesis.json"))
		}
		if err == nil {
			trustRoot, err = os.ReadFile(filepath.Join(directory, "bootstrap.json"))
			if errors.Is(err, os.ErrNotExist) {
				trustRoot, err = nil, nil
			}
		}
		if err == nil {
			after, err := os.Stat(directory)
			if err == nil && os.SameFile(before, after) {
				return genesis, trustRoot, nil
			}
		} else if !errors.Is(err, os.ErrNotExist) {
			return nil, nil, err
		}
		if !waiting {
			fmt.Printf("etna-comet: waiting for the app's start in %s\n", directory)
			waiting = true
		}
	}
}

func installGenesis(config *cfg.Config, genesis []byte) (*types.GenesisDoc, error) {
	document, err := types.GenesisDocFromJSON(genesis)
	if err != nil {
		return nil, fmt.Errorf("the published genesis document: %w", err)
	}
	path := config.GenesisFile()
	current, err := os.ReadFile(path)
	if err != nil && !errors.Is(err, os.ErrNotExist) {
		return nil, err
	}
	if err == nil && bytes.Equal(current, genesis) {
		return document, nil
	}
	if err == nil && slices.ContainsFunc([]string{"blockstore.db", "state.db"}, func(name string) bool {
		_, err := os.Stat(filepath.Join(config.DBDir(), name))
		return err == nil
	}) {
		return nil, fmt.Errorf("%s differs from the app's genesis document and %s holds the chain it started: "+
			"move CometBFT's data directory aside before starting another chain", path, config.DBDir())
	}
	return document, tempfile.WriteFileAtomic(path, genesis, 0o644)
}

func statePath(directory, chain string) string { return filepath.Join(directory, chain+".json") }

// retryingKey signs for the consensus, which never asks again for a vote that it could not sign. If a
// third of the voting power lost its votes this way, the chain would stay at that height even after KMS
// signs again.
type retryingKey struct {
	crypto.PrivKey
	logger log.Logger
}

func (k retryingKey) Sign(message []byte) ([]byte, error) {
	for ; ; time.Sleep(pollInterval) {
		signature, err := k.PrivKey.Sign(message)
		if err == nil {
			return signature, nil
		}
		k.logger.Error("the consensus waits for the validator key to sign", "err", err)
	}
}

func loadSigner(ref, states, chain string, logger log.Logger) (*privval.FilePV, error) {
	key, err := loadKey(ref)
	if err != nil {
		return nil, err
	}
	if err = lock(states); err != nil {
		return nil, err
	}
	path := statePath(states, chain)
	raw, err := os.ReadFile(path)
	if errors.Is(err, os.ErrNotExist) {
		return nil, fmt.Errorf("%s is missing: create it once with `etna-comet init-state` for a chain this key "+
			"never signed; a lost state cannot be recreated", path)
	}
	if err != nil {
		return nil, err
	}
	signer := privval.NewFilePV(retryingKey{key, logger}, "", path)
	if err = cmtjson.Unmarshal(raw, &signer.LastSignState); err != nil {
		return nil, err
	}
	return signer, nil
}
