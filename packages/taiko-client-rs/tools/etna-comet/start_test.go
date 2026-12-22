package main

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"os/signal"
	"path/filepath"
	"reflect"
	"runtime"
	"strings"
	"syscall"
	"testing"
	"time"

	"github.com/cometbft/cometbft/cmd/cometbft/commands"
	cfg "github.com/cometbft/cometbft/config"
	"github.com/cometbft/cometbft/crypto/secp256k1eth"
	"github.com/cometbft/cometbft/libs/cli"
	"github.com/cometbft/cometbft/privval"
	cmtproto "github.com/cometbft/cometbft/proto/tendermint/types"
	"github.com/cometbft/cometbft/types"
	"github.com/spf13/cobra"
)

func check(t *testing.T, err error) {
	t.Helper()
	if err != nil {
		t.Fatal(err)
	}
}

func refused(t *testing.T, err error, want string) {
	t.Helper()
	if err == nil || !strings.Contains(err.Error(), want) {
		t.Fatalf("got %v, want an error naming %q", err, want)
	}
}

func write(t *testing.T, path string, content []byte) {
	t.Helper()
	check(t, os.MkdirAll(filepath.Dir(path), 0o700))
	check(t, os.WriteFile(path, content, 0o600))
}

func genesisJSON(t *testing.T, chain string) []byte {
	t.Helper()
	path := filepath.Join(t.TempDir(), "genesis.json")
	document := types.GenesisDoc{ChainID: chain, InitialHeight: 1, GenesisTime: time.Unix(1, 0),
		Validators: []types.GenesisValidator{{PubKey: secp256k1eth.GenPrivKey().PubKey(), Power: 1}}}
	check(t, document.SaveAs(path))
	raw, err := os.ReadFile(path)
	check(t, err)
	return raw
}

func TestStockCometBFTReadsTheFixedSettings(t *testing.T) {
	pinned, err := loadManifest("../../comet-manifest.json")
	check(t, err)
	home := t.TempDir()
	other := cfg.DefaultConfig()
	other.PrivValidatorListenAddr = "tcp://127.0.0.1:1"
	other.BlockSync.AdaptiveSync = true
	other.Consensus.DoubleSignCheckHeight = 9
	other.Consensus.BlockTimeTolerance = time.Hour
	other.Consensus.TimeoutCommit = time.Hour
	other.P2P.Seeds = "0123456789012345678901234567890123456789@127.0.0.1:1"
	other.P2P.UnconditionalPeerIDs = "0123456789012345678901234567890123456789"
	other.P2P.SeedMode = true
	other.RPC.Unsafe = true
	check(t, os.Mkdir(filepath.Join(home, "config"), 0o700))
	cfg.WriteConfigFile(filepath.Join(home, "config/config.toml"), other)

	inbound := strings.Repeat("ab", 20)
	node := &launch{binary: "cometbft", home: home, fixed: settings{"p2p.unconditional_peer_ids": inbound}}
	for path, value := range pinned.Configuration {
		node.fixed[path] = value
	}
	validator := settings{
		"priv_validator_laddr":      "",
		"priv_validator_key_file":   "/keys/key.json",
		"priv_validator_state_file": "/keys/states/chain.json",
	}
	t.Setenv("CMTP2P_PEX", "true")
	t.Setenv("CMT_P2P_PEX", "true")
	t.Setenv("TMHOME", t.TempDir())
	want, err := node.config(validator)
	check(t, err)
	argv, environment := node.command(validator)

	os.Clearenv()
	for _, entry := range environment {
		name, value, _ := strings.Cut(entry, "=")
		if _, twice := os.LookupEnv(name); twice {
			t.Fatalf("CometBFT gets %s twice and reads the first", name)
		}
		t.Setenv(name, value)
	}
	var got *cfg.Config
	start := &cobra.Command{Use: "start", RunE: func(command *cobra.Command, _ []string) (err error) {
		got, err = commands.ParseConfig(command)
		return err
	}}
	commands.AddNodeFlags(start)
	root := &cobra.Command{Use: "cometbft"}
	root.AddCommand(start)
	root.SetArgs(argv[1:])
	check(t, cli.PrepareBaseCmd(root, "CMT", home).Execute())
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("stock reads\n%+v\nwant\n%+v", got, want)
	}
	if got.PrivValidatorKeyFile() != "/keys/key.json" || got.PrivValidatorStateFile() != "/keys/states/chain.json" || got.PrivValidatorListenAddr != "" {
		t.Fatalf("validator identity: %+v", got.BaseConfig)
	}
	if got.BlockSync.AdaptiveSync || got.Consensus.DoubleSignCheckHeight != 0 || got.Consensus.BlockTimeTolerance != time.Minute ||
		got.Consensus.TimeoutCommit != 4*time.Second || got.RPC.Unsafe {
		t.Fatalf("pinned settings: %+v %+v", got.Consensus, got.RPC)
	}
	if got.P2P.PexReactor || got.P2P.Seeds != "" || got.P2P.SeedMode || got.P2P.MaxNumInboundPeers != 0 || got.P2P.UnconditionalPeerIDs != inbound {
		t.Fatalf("pinned P2P settings: %+v", got.P2P)
	}
}

func TestConfigRefusesAMissingFixedSetting(t *testing.T) {
	home := t.TempDir()
	write(t, filepath.Join(home, "config/config.toml"), []byte("proxy_app = \"tcp://127.0.0.1:1\"\n"))
	_, err := (&launch{home: home, fixed: settings{"rpc.unsafe": false}}).config(settings{})
	refused(t, err, "config.toml lacks rpc.unsafe")
}

func TestExecutableMustHaveThePinnedDigest(t *testing.T) {
	pinned, err := loadManifest("../../comet-manifest.json")
	check(t, err)
	binary := filepath.Join(t.TempDir(), "cometbft")
	check(t, os.WriteFile(binary, []byte("another build"), 0o700))
	if _, err = pinned.executable(binary); err == nil {
		t.Fatal("an executable without the pinned digest was accepted")
	}
}

func TestLockIsExclusive(t *testing.T) {
	directory := t.TempDir()
	check(t, lock(directory))
	refused(t, lock(directory), "another CometBFT uses")
}

func TestPublishedStartWaitsForTheApp(t *testing.T) {
	store := t.TempDir()
	cancelled, cancel := context.WithCancel(t.Context())
	cancel()
	_, _, err := publishedStart(cancelled, store)
	refused(t, err, "canceled")

	go func() {
		time.Sleep(20 * time.Millisecond)
		next := filepath.Join(store, "next")
		_ = os.Mkdir(next, 0o700)
		_ = os.WriteFile(filepath.Join(next, "genesis.json"), []byte("genesis"), 0o600)
		_ = os.WriteFile(filepath.Join(next, "bootstrap.json"), []byte("root"), 0o600)
		_ = os.Rename(next, filepath.Join(store, "comet"))
	}()
	genesis, trustRoot, err := publishedStart(t.Context(), store)
	check(t, err)
	if string(genesis) != "genesis" || string(trustRoot) != "root" {
		t.Fatalf("read %q and %q", genesis, trustRoot)
	}
	check(t, os.Remove(filepath.Join(store, "comet/bootstrap.json")))
	if _, trustRoot, err = publishedStart(t.Context(), store); err != nil || trustRoot != nil {
		t.Fatalf("a start at genesis has no trust root: %q %v", trustRoot, err)
	}
}

func TestInstallGenesisNeverChangesTheChainOfAUsedHome(t *testing.T) {
	config := cfg.DefaultConfig().SetRoot(t.TempDir())
	check(t, os.Mkdir(filepath.Join(config.RootDir, "config"), 0o700))
	first, second := genesisJSON(t, "first"), genesisJSON(t, "second")
	install := func(document []byte, chain string) {
		t.Helper()
		installed, err := installGenesis(config, document)
		check(t, err)
		stored, err := os.ReadFile(config.GenesisFile())
		check(t, err)
		if installed.ChainID != chain || !bytes.Equal(stored, document) {
			t.Fatalf("installed %s: %s", installed.ChainID, stored)
		}
	}
	install(first, "first")
	install(second, "second")
	write(t, filepath.Join(config.DBDir(), "blockstore.db/CURRENT"), nil)
	install(second, "second")
	_, err := installGenesis(config, first)
	refused(t, err, "move CometBFT's data directory aside")
	_, err = installGenesis(config, []byte("{}"))
	refused(t, err, "published genesis document")
}

func TestInitStateCreatesOneStockStatePerChain(t *testing.T) {
	directory := t.TempDir()
	_, err := loadSignState(statePath(directory, "etna"))
	refused(t, err, "init-state")
	args := []string{"--sign-state-dir", directory, "--chain-id", "etna"}
	check(t, initState(args))
	last, err := loadSignState(statePath(directory, "etna"))
	check(t, err)
	if last.Height != 0 || last.Signature != nil {
		t.Fatalf("a new state holds %+v", last)
	}
	validator := privval.LoadFilePV(newKey(t), statePath(directory, "etna"))
	vote := &cmtproto.Vote{Type: cmtproto.PrevoteType, Height: 7}
	check(t, validator.SignVote("etna", vote))
	if last, err = loadSignState(statePath(directory, "etna")); err != nil || last.Height != 7 || !bytes.Equal(last.Signature, vote.Signature) {
		t.Fatalf("loaded %+v: %v", last, err)
	}
	refused(t, initState(args), "exists")
	refused(t, initState([]string{"--sign-state-dir", directory, "--chain-id", "../etna"}), "requires")
}

func TestTheKeyResumesAtAnUndecidedHeightOnlyWithTheStoresItSignedWith(t *testing.T) {
	record := filepath.Join(t.TempDir(), "validator-key")
	resumes := func(last, head int64, want bool) {
		t.Helper()
		if got := mayResume(record, "key", last, head); got != want {
			t.Fatalf("last signature at %d, committed %d: %v", last, head, got)
		}
	}
	resumes(0, 0, true)
	resumes(5, 4, false)
	resumes(5, 5, true)
	write(t, record, []byte("another key"))
	resumes(5, 4, false)
	write(t, record, []byte("key"))
	resumes(5, 4, true)
	resumes(5, 3, false)
	resumes(5, 4, false)
	resumes(5, 5, true)
}

func TestStartRequiresAKeyWithItsStates(t *testing.T) {
	for _, args := range [][]string{{}, {"--home", "h"}, {"--home", "h", "--app-store", "a", "--priv-key", "k"}, {"--home", "h", "--app-store", "a", "--sign-state-dir", "s"}} {
		refused(t, run(append([]string{"start"}, args...)), "start requires")
	}
}

func TestASignalEndsAWaitingStartCleanly(t *testing.T) {
	home := t.TempDir()
	comet, manifest := filepath.Join(home, "cometbft"), filepath.Join(home, "manifest.json")
	check(t, os.WriteFile(comet, nil, 0o700))
	write(t, manifest, fmt.Appendf(nil, `{"platforms":{"%s/%s":{"sha256":"%x"}}}`, runtime.GOOS, runtime.GOARCH, sha256.Sum256(nil)))
	// Keep a signal that arrives before start listens from ending the test.
	signals := make(chan os.Signal, 1)
	signal.Notify(signals, syscall.SIGTERM)
	defer signal.Stop(signals)
	done := make(chan error, 1)
	go func() {
		done <- start([]string{"--home", home, "--app-store", t.TempDir(), "--comet", comet, "--manifest", manifest})
	}()
	for {
		check(t, syscall.Kill(os.Getpid(), syscall.SIGTERM))
		select {
		case err := <-done:
			check(t, err)
			return
		case <-time.After(10 * time.Millisecond):
		}
	}
}

// fakeNode is what start needs, with a shell script as CometBFT, a listener as the app and a CometBFT
// RPC that reports a ready app once the script has written the file launches.
type fakeNode struct {
	directory string
	app       net.Listener
	args      []string
}

// newFakeNode runs script, which finds the node's directory in $1, as CometBFT.
func newFakeNode(t *testing.T, script string) *fakeNode {
	t.Helper()
	directory := t.TempDir()
	app, err := net.Listen("tcp", "127.0.0.1:0")
	check(t, err)
	t.Cleanup(func() { app.Close() })
	rpc := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var request struct{ ID json.RawMessage }
		_ = json.NewDecoder(r.Body).Decode(&request)
		phase := "catching_up"
		if _, err := os.Stat(filepath.Join(directory, "launches")); err == nil {
			phase = "ready"
		}
		status := base64.StdEncoding.EncodeToString(fmt.Appendf(nil, `{"head":0,"trust_phase":%q}`, phase))
		fmt.Fprintf(w, `{"jsonrpc":"2.0","id":%s,"result":{"response":{"value":%q}}}`, request.ID, status)
	}))
	t.Cleanup(rpc.Close)
	config := cfg.DefaultConfig()
	config.ProxyApp = "tcp://" + app.Addr().String()
	config.RPC.ListenAddress = "tcp://" + rpc.Listener.Addr().String()
	home, store := filepath.Join(directory, "home"), filepath.Join(directory, "app")
	check(t, os.MkdirAll(filepath.Join(home, "config"), 0o700))
	cfg.WriteConfigFile(filepath.Join(home, "config/config.toml"), config)
	write(t, filepath.Join(store, "comet/genesis.json"), genesisJSON(t, "etna"))
	comet, manifest := filepath.Join(directory, "cometbft"), filepath.Join(directory, "manifest.json")
	binary := fmt.Appendf(nil, "#!/bin/sh\nset -- %s\n%s", directory, script)
	check(t, os.WriteFile(comet, binary, 0o700))
	write(t, manifest, fmt.Appendf(nil, `{"platforms":{"%s/%s":{"sha256":"%x"}}}`, runtime.GOOS, runtime.GOARCH, sha256.Sum256(binary)))
	return &fakeNode{directory: directory, app: app,
		args: []string{"--home", home, "--app-store", store, "--comet", comet, "--manifest", manifest}}
}

func (n *fakeNode) start(arguments ...string) <-chan error {
	done := make(chan error, 1)
	go func() { done <- start(append(n.args, arguments...)) }()
	return done
}

// await returns the named file of the node's directory once it holds content for ready.
func (n *fakeNode) await(t *testing.T, done <-chan error, name string, ready func(string) bool) string {
	t.Helper()
	for {
		raw, err := os.ReadFile(filepath.Join(n.directory, name))
		if err == nil && ready(string(raw)) {
			return string(raw)
		}
		select {
		case err = <-done:
			t.Fatalf("start ended before %s: %v", name, err)
		case <-time.After(time.Millisecond):
		}
	}
}

func exists(string) bool { return true }

func TestCometBFTThatHangsWhenTheAppStopsIsKilled(t *testing.T) {
	defer func(grace time.Duration) { stopGrace = grace }(stopGrace)
	stopGrace = 10 * time.Millisecond
	node := newFakeNode(t, "trap '' TERM\ntouch $1/started\nexec sleep 600\n")
	done := node.start()
	connection, err := node.app.Accept()
	check(t, err)
	node.await(t, done, "started", exists)
	check(t, connection.Close())
	refused(t, <-done, "the app closed its connection")
}

func TestTheKeyRunsOnlyWithTheAppThatWasReady(t *testing.T) {
	for name, restarts := range map[string]bool{"the app keeps running": false, "another app takes over": true} {
		t.Run(name, func(t *testing.T) {
			node := newFakeNode(t, `trap 'touch $1/stopping; while [ -e $1 ] && [ ! -e $1/stop ]; do sleep 0.01; done; exit 0' TERM
echo "$CMT_PRIV_VALIDATOR_KEY_FILE" >> $1/launches
while [ -e $1 ]; do sleep 0.01; done
`)
			key := newKey(t)
			states := t.TempDir()
			check(t, initState([]string{"--sign-state-dir", states, "--chain-id", "etna"}))
			done := node.start("--priv-key", key, "--sign-state-dir", states)
			connection, err := node.app.Accept()
			check(t, err)
			node.await(t, done, "stopping", exists)
			if restarts {
				check(t, connection.Close())
				time.Sleep(100 * time.Millisecond)
			}
			write(t, filepath.Join(node.directory, "stop"), nil)
			if !restarts {
				launches := node.await(t, done, "launches", func(all string) bool { return strings.Count(all, "\n") == 2 })
				if !strings.HasSuffix(launches, key+"\n") {
					t.Fatalf("CometBFT ran with %s", launches)
				}
				check(t, errors.Join(node.app.Close(), connection.Close()))
			}
			select {
			case err = <-done:
				refused(t, err, "the app closed its connection")
			case <-time.After(5 * time.Second):
				t.Fatal("start outlived the app")
			}
			launches, err := os.ReadFile(filepath.Join(node.directory, "launches"))
			check(t, err)
			if restarts && strings.Contains(string(launches), key) {
				t.Fatalf("the key ran with another app: %s", launches)
			}
		})
	}
}

func TestRunRequiresACommand(t *testing.T) {
	refused(t, run(nil), "expected start")
}
