package main

import (
	"context"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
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
	trusted, answering      chan struct{}
	started                 sync.Once
}

func (a *holding) Info(context.Context, *abci.RequestInfo) (*abci.ResponseInfo, error) {
	a.started.Do(func() { close(a.starting) })
	<-a.answering
	return &abci.ResponseInfo{}, nil
}

func (a *holding) Query(context.Context, *abci.RequestQuery) (*abci.ResponseQuery, error) {
	select {
	case <-a.trusted:
		return &abci.ResponseQuery{Value: []byte(`{"head":0,"trust_phase":"ready"}`)}, nil
	default:
		return &abci.ResponseQuery{Value: []byte(`{"head":0,"trust_phase":"catching_up"}`)}, nil
	}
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

var ports atomic.Int32

// freeAddress returns each port once, from below the ephemeral range, so that no other socket takes
// it before the caller listens on it.
func freeAddress(t *testing.T) string {
	for {
		address := fmt.Sprintf("127.0.0.1:%d", 20000+os.Getpid()%10000+int(ports.Add(1)))
		if l, err := net.Listen("tcp", address); err == nil {
			check(t, l.Close())
			return "tcp://" + address
		}
	}
}

// startNode runs the only validator of a new chain, whose app trusts it from the start if trusted.
func startNode(t *testing.T, trusted bool, env ...string) (app *holding, node *exec.Cmd, ended chan error, dump func()) {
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
		// Stock CometBFT would sign with a remote signer at this address, not with the key.
		cmd.Env = append(append(os.Environ(), env...), "RUN_ETNA_COMET=1", "CMT_PRIV_VALIDATOR_LADDR="+freeAddress(t))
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

	app = &holding{starting: make(chan struct{}), held: make(chan struct{}), release: make(chan struct{}), trusted: make(chan struct{}), answering: make(chan struct{})}
	if trusted {
		close(app.trusted)
		close(app.answering)
	}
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
	for name, trusted := range map[string]bool{"with the key": true, "before the switch to the key": false} {
		t.Run(name, func(t *testing.T) {
			app, node, ended, dump := startNode(t, trusted)
			close(app.release)
			// CometBFT asks for Info before it traps signals.
			select {
			case <-app.starting:
			case err := <-ended:
				dump()
				t.Fatalf("ended early: %v", err)
			}
			check(t, node.Process.Signal(syscall.SIGTERM))
			if !trusted {
				time.Sleep(pollInterval / 2)
				close(app.trusted)
				close(app.answering)
			}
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
		})
	}
}

func TestSigtermEndsTheNodeWhileTheAppHoldsARequest(t *testing.T) {
	app, node, ended, dump := startNode(t, true)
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

func TestMetricsShowWhetherTheNodeRunsWithTheKey(t *testing.T) {
	address := strings.TrimPrefix(freeAddress(t), "tcp://")
	app, node, ended, dump := startNode(t, false,
		"CMT_INSTRUMENTATION_PROMETHEUS=true", "CMT_INSTRUMENTATION_PROMETHEUS_LISTEN_ADDR="+address)
	defer func() { node.Process.Kill(); <-ended }()
	close(app.release)
	await := func(sample string) {
		t.Helper()
		for deadline := time.Now().Add(20 * time.Second); time.Now().Before(deadline); time.Sleep(50 * time.Millisecond) {
			response, err := http.Get("http://" + address + "/metrics")
			if err != nil {
				continue
			}
			body, err := io.ReadAll(response.Body)
			response.Body.Close()
			if err == nil && strings.Contains(string(body), "\n"+sample+"\n") {
				return
			}
		}
		dump()
		t.Fatalf("the metrics never showed %q", sample)
	}
	close(app.answering)
	await("etna_comet_validator_key_loaded 0")
	close(app.trusted)
	await("etna_comet_validator_key_loaded 1")
}
