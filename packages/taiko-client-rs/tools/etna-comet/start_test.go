package main

import (
	"bytes"
	"context"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	abcicli "github.com/cometbft/cometbft/abci/client"
	abci "github.com/cometbft/cometbft/abci/types"
	cfg "github.com/cometbft/cometbft/config"
	"github.com/cometbft/cometbft/crypto/secp256k1eth"
	"github.com/cometbft/cometbft/privval"
	cmtproto "github.com/cometbft/cometbft/proto/tendermint/types"
	"github.com/cometbft/cometbft/types"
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

func TestLockIsExclusive(t *testing.T) {
	directory := t.TempDir()
	check(t, lock(directory))
	refused(t, lock(directory), "another CometBFT uses")
}

func TestPublishedStartWaitsForTheApp(t *testing.T) {
	store := t.TempDir()
	go func() {
		time.Sleep(20 * time.Millisecond)
		next := filepath.Join(store, "next")
		_ = os.Mkdir(next, 0o700)
		_ = os.WriteFile(filepath.Join(next, "genesis.json"), []byte("genesis"), 0o600)
		_ = os.WriteFile(filepath.Join(next, "bootstrap.json"), []byte("root"), 0o600)
		_ = os.Rename(next, filepath.Join(store, "comet"))
	}()
	genesis, trustRoot, err := publishedStart(store)
	check(t, err)
	if string(genesis) != "genesis" || string(trustRoot) != "root" {
		t.Fatalf("read %q and %q", genesis, trustRoot)
	}
	check(t, os.Remove(filepath.Join(store, "comet/bootstrap.json")))
	if _, trustRoot, err = publishedStart(store); err != nil || trustRoot != nil {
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
	key := newKey(t)
	_, err := loadSigner(key, directory, "etna")
	refused(t, err, "init-state")
	directory = t.TempDir()
	args := []string{"--sign-state-dir", directory, "--chain-id", "etna"}
	check(t, initState(args))
	validator, err := loadSigner(key, directory, "etna")
	check(t, err)
	if last := validator.LastSignState; last.Height != 0 || last.Signature != nil {
		t.Fatalf("a new state holds %+v", last)
	}
	vote := &cmtproto.Vote{Type: cmtproto.PrevoteType, Height: 7}
	check(t, validator.SignVote("etna", vote))
	if last := privval.LoadFilePV(key, statePath(directory, "etna")).LastSignState; last.Height != 7 || !bytes.Equal(last.Signature, vote.Signature) {
		t.Fatalf("loaded %+v", last)
	}
	refused(t, initState(args), "exists")
	refused(t, initState([]string{"--sign-state-dir", directory, "--chain-id", "../etna"}), "requires")
}

func TestTheKeyResumesAtAnUndecidedHeightOnlyWithTheStoresItSignedWith(t *testing.T) {
	record := filepath.Join(t.TempDir(), "validator-key")
	resumes := func(last, head int64, want bool) {
		t.Helper()
		if got := mayResume(record, "key", last, head, true); got != want {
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
	if mayResume(record, "key", 5, 3, false) {
		t.Fatal("resumed below the undecided height")
	}
	resumes(5, 4, true)
	resumes(5, 3, false)
	resumes(5, 4, false)
	resumes(5, 5, true)
}

type statusApp struct {
	abci.BaseApplication
	head  int64
	trust string
}

func (a *statusApp) Query(context.Context, *abci.RequestQuery) (*abci.ResponseQuery, error) {
	return &abci.ResponseQuery{Value: fmt.Appendf(nil, `{"head":%d,"trust_phase":%q}`, a.head, a.trust)}, nil
}

// Block sync brings stores restored from height 99 to 199 before the app trusts the chain. They still
// lack the lock of 200, the key's last signature.
func TestTheKeyDoesNotResumeWithOlderStoresThatCaughtUp(t *testing.T) {
	app := &statusApp{}
	signer := privval.NewFilePV(secp256k1eth.GenPrivKey(), "", "")
	signer.LastSignState.Height = 200
	record := filepath.Join(t.TempDir(), "validator-key")
	write(t, record, []byte(signer.GetAddress().String()))
	waits := func(head int64, trust string, replayed, want bool) {
		t.Helper()
		app.head, app.trust = head, trust
		if reason := keyMustWait(abcicli.NewLocalClient(nil, app), signer, record, replayed); (reason != "") != want {
			t.Fatalf("head %d, %s: %q", head, trust, reason)
		}
	}
	waits(99, "acquiring", false, true)
	waits(99, "catching_up", true, true)
	waits(199, "ready", true, true)
	waits(199, "ready", false, true)
	waits(200, "ready", true, false)
}

func TestStartRequiresAKeyWithItsStates(t *testing.T) {
	for _, o := range []options{{}, {store: "a", key: "k"}, {store: "a", states: "s"}} {
		_, err := newNode(cfg.DefaultConfig(), nil, o)
		refused(t, err, "start requires")
	}
}
