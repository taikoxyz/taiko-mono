package main

import (
	"bytes"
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
	cs "github.com/cometbft/cometbft/consensus"
	cmtjson "github.com/cometbft/cometbft/libs/json"
	"github.com/cometbft/cometbft/libs/log"
	"github.com/cometbft/cometbft/libs/tempfile"
	"github.com/cometbft/cometbft/privval"
	rpchttp "github.com/cometbft/cometbft/rpc/client/http"
	"github.com/cometbft/cometbft/types"
	"github.com/spf13/viper"
	"golang.org/x/sys/unix"

	"github.com/taikoxyz/taiko-mono/packages/taiko-client-rs/tools/etna-comet/internal/checkpoint"
)

const (
	// pollInterval is the pause between looks at the published start and at the app's trust.
	pollInterval = 500 * time.Millisecond
	// queryTimeout bounds one trust query, in seconds.
	queryTimeout = 5
	// bootstrapTimeout bounds stock's light client at a landed checkpoint.
	bootstrapTimeout = 2 * time.Minute
	// stopGrace is how long CometBFT has to stop after SIGTERM.
	stopGrace = 15 * time.Second
)

// manifest is the part of comet-manifest.json that a start needs.
type manifest struct {
	Platforms map[string]struct {
		SHA256 string `json:"sha256"`
	} `json:"platforms"`
	Unsupported   map[string]string `json:"unsupported_platforms"`
	Configuration map[string]any    `json:"configuration"`
}

// settings are values one CometBFT start fixes over config.toml, by configuration path.
type settings map[string]any

// observer is the identity that signs for nobody: CometBFT generates its key on first use.
var observer = settings{
	"priv_validator_laddr":      "",
	"priv_validator_key_file":   "data/observer_key.json",
	"priv_validator_state_file": "data/observer_state.json",
}

// start replaces this process with stock CometBFT. A validator first runs CometBFT without its
// key until the app trusts the chain and signing can resume.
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
		// A signal before CometBFT has the key ends the start cleanly, as it ends CometBFT.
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
	node := &launch{binary: binary, home: root, fixed: settings{}}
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
	if trustRoot != nil {
		bounded, cancel := context.WithTimeout(ctx, bootstrapTimeout)
		defer cancel()
		done, err := checkpoint.Bootstrap(bounded, config, trustRoot)
		if err != nil {
			return fmt.Errorf("bootstrap CometBFT at the published checkpoint: %w", err)
		}
		if done {
			fmt.Printf("etna-comet: bootstrapped CometBFT at %s\n", trustRoot)
		}
	}
	if *key == "" {
		return node.become(config, observer)
	}
	if _, err = loadNativeKey(*key); err != nil {
		return err
	}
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
	if err = node.observe(ctx, config, func(app appStatus) string {
		switch {
		case app.Trust != "ready":
			return "the app does not trust the chain yet"
		case !mayResume(config.Consensus.WalFile(), chain.InitialHeight, last, app.Head):
			return fmt.Sprintf("the key signed height %d, which this node has neither committed nor in its WAL", last.Height)
		}
		return ""
	}); err != nil {
		return err
	}
	return node.become(config, validator)
}

// mayResume reports whether a node that committed head can sign again after its last signature.
// Past that signature's height it can. At that height it can only while CometBFT's WAL still
// replays the messages that led to the signature, which restores the node's round and lock.
func mayResume(wal string, initial int64, last privval.FilePVLastSignState, head int64) bool {
	if head != last.Height-1 {
		return head >= last.Height
	}
	marker := head
	if last.Height == initial {
		marker = 0
	}
	return walHoldsOwn(wal, marker, last.Signature)
}

// walHoldsOwn reports whether the readable WAL after #ENDHEIGHT marker holds this node's own
// message with signature. A rebuilt WAL can hold the same message from a peer, which proves
// nothing about the inputs before it.
func walHoldsOwn(path string, marker int64, signature []byte) bool {
	wal, err := cs.NewWAL(path)
	if err != nil {
		return false
	}
	wal.SetLogger(log.NewNopLogger())
	defer wal.Group().Head.Close()
	records, found, err := wal.SearchForEndHeight(marker, &cs.WALSearchOptions{IgnoreDataCorruptionErrors: true})
	if err != nil || !found {
		return false
	}
	defer records.Close()
	for decoder := cs.NewWALDecoder(records); ; {
		record, err := decoder.Decode()
		if err != nil {
			return false
		}
		message, err := cs.WALToProto(record.Msg)
		if err != nil || message.GetMsgInfo() == nil || message.GetMsgInfo().PeerID != "" {
			continue
		}
		own := message.GetMsgInfo().Msg
		if bytes.Equal(own.GetVote().GetVote().GetSignature(), signature) {
			return true
		}
		if proposal := own.GetProposal(); proposal != nil && bytes.Equal(proposal.Proposal.Signature, signature) {
			return true
		}
	}
}

// appStatus is the part of the app's /status that decides when the key may sign.
type appStatus struct {
	Head  int64  `json:"head"`
	Trust string `json:"trust_phase"`
}

// queryStatus reads the app's /status through CometBFT's own RPC.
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

// launch runs one home's CometBFT.
type launch struct {
	// binary is the checked executable.
	binary string
	// home is the absolute CometBFT home.
	home string
	// fixed are the settings of every start of this home.
	fixed settings
}

// command is the argv and environment that fix identity and the launch's settings: a flag for an
// empty or list value, which CometBFT's environment cannot set, else a CMT_* variable.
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

// config is the configuration CometBFT gets from identity's command. CometBFT ignores a CMT_*
// variable whose setting config.toml lacks, so every fixed setting must be there.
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

// become replaces this process with CometBFT under identity.
func (l *launch) become(config *cfg.Config, identity settings) error {
	if err := removeEvidence(config); err != nil {
		return err
	}
	argv, environment := l.command(identity)
	return syscall.Exec(l.binary, argv, environment)
}

// observe runs CometBFT without the validator key until blocked finds nothing in the app's status
// that keeps the key from signing, then stops it. CometBFT exiting first is an error.
func (l *launch) observe(ctx context.Context, config *cfg.Config, blocked func(appStatus) string) error {
	if err := removeEvidence(config); err != nil {
		return err
	}
	running, stop := context.WithCancel(ctx)
	defer stop()
	argv, environment := l.command(observer)
	command := exec.CommandContext(running, l.binary, argv[1:]...)
	command.Env, command.Stdout, command.Stderr = environment, os.Stdout, os.Stderr
	command.Cancel = func() error { return command.Process.Signal(syscall.SIGTERM) }
	command.WaitDelay = stopGrace
	if err := command.Start(); err != nil {
		return err
	}
	exited := make(chan error, 1)
	go func() { exited <- command.Wait() }()
	for reason := ""; ; {
		select {
		case err := <-exited:
			return fmt.Errorf("CometBFT stopped before it could use the validator key: %w", errors.Join(ctx.Err(), err))
		case <-time.After(pollInterval):
		}
		status, err := queryStatus(running, config)
		if err != nil {
			continue
		}
		now := blocked(status)
		if now == "" {
			break
		}
		if now != reason {
			reason = now
			fmt.Printf("etna-comet: CometBFT runs without the validator key: %s\n", reason)
		}
	}
	stop()
	<-exited
	fmt.Println("etna-comet: starting CometBFT with the validator key")
	return ctx.Err()
}

// loadManifest reads the deployment manifest.
func loadManifest(path string) (m manifest, err error) {
	raw, err := os.ReadFile(path)
	if err != nil {
		return m, err
	}
	return m, json.Unmarshal(raw, &m)
}

// executable resolves name and requires the digest the manifest pins for this platform.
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

// lock takes directory's etna.lock for as long as this process, and the CometBFT it becomes or
// starts, lives: one CometBFT per home and per signing state.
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

// publishedStart waits for the start the app authenticated: its genesis document and, for a start
// at a landed checkpoint, its trust root. The app replaces the directory by rename, so two reads
// of one directory belong to one start.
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
		select {
		case <-ctx.Done():
			return nil, nil, ctx.Err()
		case <-time.After(pollInterval):
		}
	}
}

// installGenesis makes the published document CometBFT's genesis file. A different document is
// replaced only while the home holds no chain, as after `cometbft init`.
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

// removeEvidence deletes the pending-evidence store of a stopped CometBFT.
func removeEvidence(config *cfg.Config) error {
	return os.RemoveAll(filepath.Join(config.DBDir(), "evidence.db"))
}

// statePath is the signing state of one key on chain.
func statePath(directory, chain string) string { return filepath.Join(directory, chain+".json") }

// loadSignState reads the last signature FilePV recorded.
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
