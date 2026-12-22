package main

import (
	"bytes"
	"context"
	"crypto/sha256"
	"fmt"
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
	cs "github.com/cometbft/cometbft/consensus"
	"github.com/cometbft/cometbft/crypto/secp256k1eth"
	"github.com/cometbft/cometbft/libs/cli"
	"github.com/cometbft/cometbft/privval"
	cmtcons "github.com/cometbft/cometbft/proto/tendermint/consensus"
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

// refused requires an error that names want.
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

// genesisJSON is a valid genesis document of chain.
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

// A stock CometBFT started by a launch reads every setting of the launch over its config.toml.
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

// walWith is a stock WAL that decided height 4 and then received a prevote with signature "sig" at
// height 5 from peer, or from this node when peer is empty.
func walWith(t *testing.T, decided int64, peer string) string {
	t.Helper()
	path := filepath.Join(t.TempDir(), "cs.wal/wal")
	wal, err := cs.NewWAL(path)
	check(t, err)
	check(t, wal.Start())
	message, err := cs.WALFromProto(&cmtcons.WALMessage{Sum: &cmtcons.WALMessage_MsgInfo{MsgInfo: &cmtcons.MsgInfo{
		PeerID: peer,
		Msg: cmtcons.Message{Sum: &cmtcons.Message_Vote{Vote: &cmtcons.Vote{Vote: &cmtproto.Vote{
			Type: cmtproto.PrevoteType, Height: decided + 1, ValidatorAddress: make([]byte, 20), Signature: []byte("sig"),
		}}}},
	}}})
	check(t, err)
	// A new WAL starts with #ENDHEIGHT 0.
	if decided > 0 {
		check(t, wal.WriteSync(cs.EndHeightMessage{Height: decided}))
	}
	check(t, wal.WriteSync(message))
	check(t, wal.Stop())
	wal.Wait()
	return path
}

func TestTheKeyResumesOnlyWithItsLastHeightCommittedOrInTheWAL(t *testing.T) {
	own, peers := walWith(t, 4, ""), walWith(t, 4, strings.Repeat("ab", 20))
	first := walWith(t, 0, "")
	torn := walWith(t, 4, "")
	raw, err := os.ReadFile(torn)
	check(t, err)
	write(t, torn, raw[:len(raw)-3])
	for _, c := range []struct {
		name          string
		wal           string
		initial, last int64
		signature     string
		head          int64
		want          bool
	}{
		{"never signed", "/absent", 1, 0, "", 0, true},
		{"behind its last height", own, 1, 5, "sig", 3, false},
		{"at its last height, own message in the WAL", own, 1, 5, "sig", 4, true},
		{"at its last height, another signature in the WAL", own, 1, 5, "other", 4, false},
		{"at its last height, only a peer holds its message", peers, 1, 5, "sig", 4, false},
		{"at its last height, no WAL", "/absent", 1, 5, "sig", 4, false},
		{"at its last height, the message is torn", torn, 1, 5, "sig", 4, false},
		{"at the generation's first height", first, 71, 71, "sig", 70, true},
		{"past its last height", "/absent", 1, 5, "sig", 5, true},
	} {
		t.Run(c.name, func(t *testing.T) {
			last := privval.FilePVLastSignState{Height: c.last, Signature: []byte(c.signature)}
			if got := mayResume(c.wal, c.initial, last, c.head); got != c.want {
				t.Fatalf("mayResume %v, want %v", got, c.want)
			}
		})
	}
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

func TestFirstBlockCommandsRequireTheirFlags(t *testing.T) {
	full := []string{"--home", "comet", "--backup", "backup", "--app", "tcp://127.0.0.1:1"}
	for drop := 0; drop < len(full); drop += 2 {
		args := append([]string{"repair-first-block"}, full[:drop]...)
		refused(t, run(append(args, full[drop+2:]...)), "repair-first-block requires --home, --backup and --app")
	}
	refused(t, run([]string{"export-first-block"}), "export-first-block requires only --home")
	refused(t, run(nil), "expected start")
}
