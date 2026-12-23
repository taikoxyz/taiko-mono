package main

import (
	"context"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"syscall"
	"testing"
	"time"

	"github.com/cometbft/cometbft/abci/server"
	abci "github.com/cometbft/cometbft/abci/types"
	cmtjson "github.com/cometbft/cometbft/libs/json"
	"github.com/cometbft/cometbft/privval"
	"github.com/cometbft/cometbft/types"
)

// TestMain lets the test binary run as etna-comet.
func TestMain(m *testing.M) {
	if os.Getenv("RUN_ETNA_COMET") != "" {
		main()
		return
	}
	os.Exit(m.Run())
}

type holding struct {
	abci.BaseApplication
	starting, held, release chan struct{}
}

func (a *holding) Info(context.Context, *abci.RequestInfo) (*abci.ResponseInfo, error) {
	close(a.starting)
	return &abci.ResponseInfo{}, nil
}

func (a *holding) Query(context.Context, *abci.RequestQuery) (*abci.ResponseQuery, error) {
	return &abci.ResponseQuery{Value: []byte(`{"head":0,"trust_phase":"ready"}`)}, nil
}

func (a *holding) FinalizeBlock(_ context.Context, r *abci.RequestFinalizeBlock) (*abci.ResponseFinalizeBlock, error) {
	if r.Height == 2 {
		close(a.held)
		<-a.release
	}
	results := make([]*abci.ExecTxResult, len(r.Txs))
	for i := range results {
		results[i] = &abci.ExecTxResult{}
	}
	return &abci.ResponseFinalizeBlock{TxResults: results}, nil
}

func freeAddress(t *testing.T) string {
	l, err := net.Listen("tcp", "127.0.0.1:0")
	check(t, err)
	defer l.Close()
	return "tcp://" + l.Addr().String()
}

// startNode runs the only validator of a new chain.
func startNode(t *testing.T) (app *holding, node *exec.Cmd, ended chan error, dump func()) {
	t.Parallel()
	binary, err := os.Executable()
	check(t, err)
	root := t.TempDir()
	home, store, states := filepath.Join(root, "home"), filepath.Join(root, "store"), filepath.Join(root, "states")
	check(t, os.Mkdir(states, 0o700))
	key := newKey(t)
	check(t, initState([]string{"--sign-state-dir", states, "--chain-id", "etna"}))
	etnaComet := func(args ...string) *exec.Cmd {
		cmd := exec.Command(binary, args...)
		cmd.Env = append(os.Environ(), "RUN_ETNA_COMET=1")
		return cmd
	}
	out, err := etnaComet("init", "--home", home).CombinedOutput()
	if err != nil {
		t.Fatalf("%v: %s", err, out)
	}
	raw, err := os.ReadFile(key)
	check(t, err)
	var pv privval.FilePVKey
	check(t, cmtjson.Unmarshal(raw, &pv))
	params := types.DefaultConsensusParams()
	params.Validator.PubKeyTypes = []string{"secp256k1eth"}
	document := types.GenesisDoc{ChainID: "etna", InitialHeight: 1, GenesisTime: time.Now(), ConsensusParams: params,
		Validators: []types.GenesisValidator{{PubKey: pv.PubKey, Power: 1}}}
	check(t, os.MkdirAll(filepath.Join(store, "comet"), 0o700))
	check(t, document.SaveAs(filepath.Join(store, "comet/genesis.json")))

	app = &holding{starting: make(chan struct{}), held: make(chan struct{}), release: make(chan struct{})}
	address := freeAddress(t)
	srv := server.NewSocketServer(address, app)
	check(t, srv.Start())
	log, err := os.Create(filepath.Join(root, "log"))
	check(t, err)
	node = etnaComet("start", "--home", home, "--proxy_app", address, "--rpc.laddr", freeAddress(t),
		"--p2p.laddr", freeAddress(t), "--app-store", store, "--priv-key", key, "--sign-state-dir", states, "--timeout-commit", "100ms")
	node.Stdout, node.Stderr = log, log
	check(t, node.Start())
	ended = make(chan error, 1)
	go func() { ended <- node.Wait() }()
	dump = func() { raw, _ := os.ReadFile(log.Name()); t.Logf("%s", raw[max(0, len(raw)-3000):]) }
	return app, node, ended, dump
}

func TestSigtermDuringTheStartStopsTheNode(t *testing.T) {
	app, node, ended, dump := startNode(t)
	close(app.release)
	// CometBFT asks for Info before it traps signals.
	<-app.starting
	check(t, node.Process.Signal(syscall.SIGTERM))
	select {
	case err := <-ended:
		if err != nil {
			dump()
			t.Fatalf("unclean exit: %v", err)
		}
	case <-time.After(25 * time.Second):
		node.Process.Kill()
		dump()
		t.Fatal("ignored SIGTERM")
	}
}

func TestSigtermEndsTheNodeWhileTheAppHoldsARequest(t *testing.T) {
	app, node, ended, dump := startNode(t)
	select {
	case <-app.held:
	case err := <-ended:
		dump()
		t.Fatalf("ended early: %v", err)
	case <-time.After(20 * time.Second):
		node.Process.Kill()
		dump()
		t.Fatal("no FinalizeBlock at height 2")
	}
	check(t, node.Process.Signal(syscall.SIGTERM))
	at := time.Now()
	select {
	case err := <-ended:
		t.Logf("ended %v after SIGTERM: %v", time.Since(at).Round(10*time.Millisecond), err)
	case <-time.After(25 * time.Second):
		close(app.release)
		select {
		case <-ended:
			t.Errorf("ignored SIGTERM for 25 s; ended once the app answered")
		case <-time.After(10 * time.Second):
			node.Process.Kill()
			t.Errorf("ignored SIGTERM for 25 s and after the app's answer")
		}
	}
}
