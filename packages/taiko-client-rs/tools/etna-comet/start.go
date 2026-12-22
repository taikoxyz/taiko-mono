package main

import (
	"bytes"
	"cmp"
	"context"
	"crypto/sha256"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"os/exec"
	"os/signal"
	"path/filepath"
	"runtime"
	"slices"
	"strings"
	"syscall"
	"time"

	cfg "github.com/cometbft/cometbft/config"
	cmtjson "github.com/cometbft/cometbft/libs/json"
	cmtnet "github.com/cometbft/cometbft/libs/net"
	"github.com/cometbft/cometbft/libs/tempfile"
	"github.com/cometbft/cometbft/privval"
	rpchttp "github.com/cometbft/cometbft/rpc/client/http"
	"github.com/cometbft/cometbft/types"
	"github.com/spf13/viper"
	"golang.org/x/sys/unix"

	"github.com/taikoxyz/taiko-mono/packages/taiko-client-rs/tools/etna-comet/internal/checkpoint"
)

const (
	pollInterval     = 500 * time.Millisecond
	queryTimeout     = 5
	bootstrapTimeout = 2 * time.Minute
)

// stopGrace is how long CometBFT may take to stop. It never stops by itself when the app exits
// during a request, because its socket client then waits for the answer forever.
var stopGrace = 15 * time.Second

var (
	errAppStopped = errors.New("the app closed its connection, so CometBFT was stopped")
	errMayResume  = errors.New("the validator key may sign")
)

type manifest struct {
	Platforms map[string]struct {
		SHA256 string `json:"sha256"`
	} `json:"platforms"`
	Unsupported   map[string]string `json:"unsupported_platforms"`
	Configuration map[string]any    `json:"configuration"`
}

type settings map[string]any

// observer is the identity that signs for nobody: CometBFT generates its key on first use.
var observer = settings{
	"priv_validator_laddr":      "",
	"priv_validator_key_file":   "data/observer_key.json",
	"priv_validator_state_file": "data/observer_state.json",
}

func start(args []string) (err error) {
	flags := flag.NewFlagSet("start", flag.ContinueOnError)
	home := flags.String("home", "", "CometBFT home, with the config.toml that `cometbft init` wrote")
	store := flags.String("app-store", "", "the app's --data-dir, which publishes the start")
	comet := flags.String("comet", "cometbft", "CometBFT executable")
	manifestPath := flags.String("manifest", "/app/comet-manifest.json", "deployment manifest")
	key := flags.String("priv-key", "", "registered or fallback FilePV key; without it the node is a full node")
	states := flags.String("sign-state-dir", "", "directory of the key's <chain_id>.json signing states")
	inbound := flags.String("inbound-peers", "", "comma-separated node IDs that may connect to this validator")
	if err = flags.Parse(args); err != nil {
		return err
	}
	if flags.NArg() != 0 || *home == "" || *store == "" || (*key == "") != (*states == "") {
		return errors.New("start requires --home and --app-store; a validator also needs --priv-key with --sign-state-dir")
	}
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGTERM, syscall.SIGINT)
	defer func() {
		if ctx.Err() != nil {
			err = nil
		}
		stop()
	}()
	root, err := filepath.Abs(*home)
	if err != nil {
		return err
	}
	if err = lock(root); err != nil {
		return err
	}
	pinned, err := loadManifest(*manifestPath)
	if err != nil {
		return err
	}
	binary, err := pinned.executable(*comet)
	if err != nil {
		return err
	}
	genesis, trustRoot, err := publishedStart(ctx, *store)
	if err != nil {
		return err
	}
	node := &launch{binary: binary, home: root, fixed: settings{}, trustRoot: trustRoot}
	if *key != "" {
		for path, value := range pinned.Configuration {
			node.fixed[path] = value
		}
		node.fixed["p2p.unconditional_peer_ids"] = *inbound
	}
	config, err := node.config(observer)
	if err != nil {
		return err
	}
	chain, err := installGenesis(config, genesis)
	if err != nil {
		return err
	}
	app, stopped := context.WithCancelCause(ctx)
	defer stopped(nil)
	connected := make(chan struct{})
	go func() {
		awaitAppExit(app, config.ProxyApp, connected)
		stopped(errAppStopped)
	}()
	if *key == "" {
		return node.run(app, config, observer, nil)
	}
	signer, err := loadNativeKey(*key)
	if err != nil {
		return err
	}
	address := signer.PubKey().Address().String()
	if err = lock(*states); err != nil {
		return err
	}
	validator := settings{"priv_validator_laddr": ""}
	for path, file := range map[string]string{
		"priv_validator_key_file":   *key,
		"priv_validator_state_file": statePath(*states, chain.ChainID),
	} {
		if validator[path], err = filepath.Abs(file); err != nil {
			return err
		}
	}
	last, err := loadSignState(statePath(*states, chain.ChainID))
	if err != nil {
		return err
	}
	record := filepath.Join(filepath.Dir(config.Consensus.WalFile()), "validator-key")
	// Connect before the first readiness query, so that the exit of the app that reports ready always
	// stops the key.
	select {
	case <-connected:
	case <-app.Done():
		return context.Cause(app)
	}
	err = node.run(app, config, observer, func(status appStatus) string {
		switch resume := mayResume(record, address, last.Height, status.Head); {
		case status.Trust != "ready":
			return "the app does not trust the chain yet"
		case !resume:
			return fmt.Sprintf("the key signed height %d with other stores, and this node has not committed it", last.Height)
		}
		return ""
	})
	if !errors.Is(err, errMayResume) {
		return err
	}
	fmt.Println("etna-comet: starting CometBFT with the validator key")
	if err = os.MkdirAll(filepath.Dir(record), 0o700); err != nil {
		return err
	}
	if err = tempfile.WriteFileAtomic(record, []byte(address), 0o600); err != nil {
		return err
	}
	return node.run(app, config, validator, nil)
}

// While last is undecided, the key can sign only with the stores that it signed last with: stock
// CometBFT replays their WAL, which restores the round and the lock.
func mayResume(record, address string, last, head int64) bool {
	if head < last-1 {
		// The stores are older than the signature, as after a restore.
		os.Remove(record)
	}
	owner, err := os.ReadFile(record)
	return head >= last || head == last-1 && err == nil && string(owner) == address
}

type appStatus struct {
	Head  int64  `json:"head"`
	Trust string `json:"trust_phase"`
}

func queryStatus(ctx context.Context, config *cfg.Config) (status appStatus, err error) {
	client, err := rpchttp.NewWithTimeout(config.RPC.ListenAddress, "/websocket", queryTimeout)
	if err != nil {
		return status, err
	}
	answer, err := client.ABCIQuery(ctx, "/status", nil)
	if err != nil {
		return status, err
	}
	return status, json.Unmarshal(answer.Response.Value, &status)
}

type launch struct {
	binary string
	home   string
	fixed  settings
	// trustRoot is nil when the generation starts from its genesis.
	trustRoot []byte
}

// CometBFT's environment cannot set an empty or list value, so command passes those as flags.
func (l *launch) command(identity settings) (argv, environment []string) {
	argv = []string{l.binary, "start", "--home", l.home}
	variables := map[string]string{}
	for _, group := range []settings{l.fixed, identity} {
		for path, value := range group {
			if text := fmt.Sprint(value); text == "" || path == "p2p.unconditional_peer_ids" {
				argv = append(argv, "--"+path+"="+text)
			} else {
				variables["CMT_"+strings.ToUpper(strings.ReplaceAll(path, ".", "_"))] = text
			}
		}
	}
	for _, entry := range os.Environ() {
		name, _, _ := strings.Cut(entry, "=")
		// CometBFT prefers TMHOME to --home and CMTP2P_PEX to CMT_P2P_PEX.
		if _, fixed := variables[name]; fixed || name == "TMHOME" ||
			strings.HasPrefix(name, "CMT") && !strings.HasPrefix(name, "CMT_") {
			continue
		}
		environment = append(environment, entry)
	}
	for name, value := range variables {
		environment = append(environment, name+"="+value)
	}
	return argv, environment
}

// CometBFT ignores a CMT_* variable whose setting config.toml lacks, so every fixed setting must be
// there.
func (l *launch) config(identity settings) (*cfg.Config, error) {
	v := viper.New()
	v.SetConfigFile(filepath.Join(l.home, "config", "config.toml"))
	if err := v.ReadInConfig(); err != nil {
		return nil, err
	}
	for _, group := range []settings{l.fixed, identity} {
		for path, value := range group {
			if !v.InConfig(path) {
				return nil, fmt.Errorf("config.toml lacks %s; write it with `cometbft init`", path)
			}
			v.Set(path, value)
		}
	}
	v.SetEnvPrefix("CMT")
	v.SetEnvKeyReplacer(strings.NewReplacer(".", "_", "-", "_"))
	v.AutomaticEnv()
	config := cfg.DefaultConfig()
	if err := v.Unmarshal(config); err != nil {
		return nil, err
	}
	config.SetRoot(l.home)
	return config, config.ValidateBasic()
}

// bootstrap comes before every start, because stock CometBFT starts from bootstrapped stores only
// once until they hold a block.
func (l *launch) bootstrap(ctx context.Context, config *cfg.Config) error {
	if l.trustRoot == nil {
		return nil
	}
	bounded, cancel := context.WithTimeout(ctx, bootstrapTimeout)
	defer cancel()
	done, err := checkpoint.Bootstrap(bounded, config, l.trustRoot)
	if err != nil {
		return fmt.Errorf("bootstrap CometBFT at the published checkpoint: %w", cmp.Or(context.Cause(ctx), err))
	}
	if done {
		fmt.Printf("etna-comet: bootstrapped CometBFT at %s\n", l.trustRoot)
	}
	return nil
}

// run keeps CometBFT running as identity until it exits, ctx ends, or blocked gives no reason to go
// on without the validator key.
func (l *launch) run(ctx context.Context, config *cfg.Config, identity settings, blocked func(appStatus) string) error {
	if err := removeEvidence(config); err != nil {
		return err
	}
	if err := l.bootstrap(ctx, config); err != nil {
		return err
	}
	running, stop := context.WithCancelCause(ctx)
	defer stop(nil)
	argv, environment := l.command(identity)
	command := exec.CommandContext(running, l.binary, argv[1:]...)
	command.Env, command.Stdout, command.Stderr = environment, os.Stdout, os.Stderr
	command.Cancel = func() error { return command.Process.Signal(syscall.SIGTERM) }
	command.WaitDelay = stopGrace
	if blocked != nil {
		go func() {
			awaitUnblocked(running, config, blocked)
			stop(errMayResume)
		}()
	}
	err := command.Run()
	if cause := context.Cause(running); cause != nil {
		return cause
	}
	return fmt.Errorf("CometBFT stopped: %v", err)
}

// awaitAppExit holds an idle connection to the app, which ends when the app does.
func awaitAppExit(ctx context.Context, address string, connected chan<- struct{}) {
	for ctx.Err() == nil {
		connection, err := cmtnet.Connect(address)
		if err == nil {
			close(connected)
			defer context.AfterFunc(ctx, func() { connection.Close() })()
			_, _ = io.Copy(io.Discard, connection)
			return
		}
		pause(ctx)
	}
}

func awaitUnblocked(ctx context.Context, config *cfg.Config, blocked func(appStatus) string) {
	for last := ""; ctx.Err() == nil; pause(ctx) {
		status, err := queryStatus(ctx, config)
		if err != nil {
			continue
		}
		reason := blocked(status)
		if reason == "" {
			return
		}
		if reason != last {
			last = reason
			fmt.Printf("etna-comet: CometBFT runs without the validator key: %s\n", reason)
		}
	}
}

func pause(ctx context.Context) {
	select {
	case <-ctx.Done():
	case <-time.After(pollInterval):
	}
}

func loadManifest(path string) (m manifest, err error) {
	raw, err := os.ReadFile(path)
	if err != nil {
		return m, err
	}
	return m, json.Unmarshal(raw, &m)
}

func (m manifest) executable(name string) (string, error) {
	platform := runtime.GOOS + "/" + runtime.GOARCH
	pinned, ok := m.Platforms[platform]
	if !ok {
		return "", fmt.Errorf("the manifest names no CometBFT executable for %s: %s", platform, m.Unsupported[platform])
	}
	path, err := exec.LookPath(name)
	if err != nil {
		return "", err
	}
	file, err := os.Open(path)
	if err != nil {
		return "", err
	}
	defer file.Close()
	digest := sha256.New()
	if _, err = io.Copy(digest, file); err != nil {
		return "", err
	}
	if sum := fmt.Sprintf("%x", digest.Sum(nil)); sum != pinned.SHA256 {
		return "", fmt.Errorf("%s has sha256 %s, not the %s digest %s of the manifest", path, sum, platform, pinned.SHA256)
	}
	return filepath.Abs(path)
}

// lock takes directory's etna.lock for as long as this process or the CometBFT it starts lives: one
// CometBFT per home and per signing state.
func lock(directory string) error {
	path := filepath.Join(directory, "etna.lock")
	fd, err := unix.Open(path, unix.O_RDWR|unix.O_CREAT, 0o600)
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
func publishedStart(ctx context.Context, store string) (genesis, trustRoot []byte, err error) {
	directory := filepath.Join(store, "comet")
	for waiting := false; ; {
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
		if pause(ctx); ctx.Err() != nil {
			return nil, nil, ctx.Err()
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

func removeEvidence(config *cfg.Config) error {
	return os.RemoveAll(filepath.Join(config.DBDir(), "evidence.db"))
}

func statePath(directory, chain string) string { return filepath.Join(directory, chain+".json") }

func loadSignState(path string) (last privval.FilePVLastSignState, err error) {
	raw, err := os.ReadFile(path)
	if errors.Is(err, os.ErrNotExist) {
		return last, fmt.Errorf("%s is missing: create it once with `etna-comet init-state` for a chain this key "+
			"never signed; a lost state cannot be recreated", path)
	}
	if err != nil {
		return last, err
	}
	return last, cmtjson.Unmarshal(raw, &last)
}
