package main

import (
	"bytes"
	"context"
	"fmt"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"sync/atomic"
	"testing"
	"time"

	dbm "github.com/cometbft/cometbft-db"
	"github.com/cometbft/cometbft/abci/example/kvstore"
	"github.com/cometbft/cometbft/abci/server"
	abci "github.com/cometbft/cometbft/abci/types"
	cfg "github.com/cometbft/cometbft/config"
	"github.com/cometbft/cometbft/crypto/secp256k1eth"
	"github.com/cometbft/cometbft/libs/log"
	"github.com/cometbft/cometbft/privval"
	"github.com/cometbft/cometbft/proxy"
	"github.com/cometbft/cometbft/types"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
)

func launchConfig(root string) (*cfg.Config, options) {
	config := cfg.DefaultConfig().SetRoot(root)
	config.RPC.ListenAddress = ""
	config.P2P.ListenAddress = "tcp://127.0.0.1:0"
	return config, options{
		store: filepath.Join(root, "store"), key: filepath.Join(root, "key.json"),
		states: filepath.Join(root, "sign"), timeoutCommit: time.Second,
	}
}

// Run the real constructor once per process. Never start consensus or P2P.
// The parent passes the temporary working directory itself as stdin.
func TestPromotionLaunchChild(t *testing.T) {
	input, err := os.Stdin.Stat()
	require.NoError(t, err)
	if !input.IsDir() {
		t.Skip("promotion subprocess only")
	}
	cwd, err := os.Stat(".")
	require.NoError(t, err)
	require.True(t, os.SameFile(input, cwd))
	root, err := os.Getwd()
	require.NoError(t, err)
	config, o := launchConfig(root)
	config.ProxyApp = "tcp://127.0.0.1:" + os.Getenv("ETNA_LAUNCH_PORT")
	pending := privval.LoadFilePV(o.key, statePath(o.states, persistenceChain))
	node, err := newNode(config, log.NewNopLogger(), o)
	require.NoError(t, err)
	require.NotNil(t, node)
	signer, ok := node.PrivValidator().(*privval.FilePV)
	require.True(t, ok)
	require.Equal(t, pending.GetAddress(), signer.GetAddress())
	require.Equal(t, pending.LastSignState, signer.LastSignState)
	require.Equal(t, signer.LastSignState.Height, node.BlockStore().Height())
	fmt.Println("PROMOTED", signer.GetAddress(), node.BlockStore().Height())
}

type promotionLaunch struct {
	config  *cfg.Config
	opts    options
	marker  string
	signer  *privval.FilePV
	history diskHistory
}

func newPromotionLaunch(t *testing.T, target int64) *promotionLaunch {
	config, o := launchConfig(t.TempDir())
	require.NoError(t, os.MkdirAll(o.states, 0700))
	signer := privval.NewFilePV(secp256k1eth.GenPrivKey(), o.key, statePath(o.states, persistenceChain))
	signer.LastSignState.Height = target
	signer.Save()
	marker := filepath.Join(filepath.Dir(config.Consensus.WalFile()), "validator-key")
	return &promotionLaunch{config: config, opts: o, marker: marker, signer: signer}
}

func (l *promotionLaunch) snapshot(t *testing.T, dir string, history diskHistory, gen *types.GenesisDoc) {
	require.NoError(t, os.CopyFS(l.config.DBDir(), os.DirFS(dir)))
	for _, path := range []string{l.config.GenesisFile(), filepath.Join(l.opts.store, "comet", "genesis.json")} {
		require.NoError(t, os.MkdirAll(filepath.Dir(path), 0700))
		require.NoError(t, gen.SaveAs(path))
	}
	// The direct restarts populate these maps with the recovered state.
	l.history = history
}

// The launcher asks /status before recording ownership. The stock handshaker
// then calls Info. Inspect the marker synchronously at both socket requests.
type launchApp struct {
	*kvstore.Application
	t              *testing.T
	launch         *promotionLaunch
	first          bool
	queries, infos atomic.Int32
}

func (a *launchApp) checkMarker(absent bool) {
	owner, err := os.ReadFile(a.launch.marker)
	if absent {
		assert.ErrorIs(a.t, err, os.ErrNotExist)
	} else {
		assert.NoError(a.t, err)
		assert.Equal(a.t, a.launch.signer.GetAddress().String(), string(owner))
	}
}

func (a *launchApp) Query(ctx context.Context, req *abci.RequestQuery) (*abci.ResponseQuery, error) {
	assert.Equal(a.t, "/status", req.Path)
	a.checkMarker(a.first)
	info, err := a.Application.Info(ctx, proxy.RequestInfo)
	if err != nil {
		return nil, err
	}
	value := fmt.Sprintf("{\"head\":%d,\"trust_phase\":\"ready\"}", info.LastBlockHeight)
	a.queries.Add(1)
	return &abci.ResponseQuery{Value: []byte(value)}, nil
}

func (a *launchApp) Info(ctx context.Context, req *abci.RequestInfo) (*abci.ResponseInfo, error) {
	assert.EqualValues(a.t, 1, a.queries.Load())
	a.checkMarker(false)
	info, err := a.Application.Info(ctx, req)
	if err == nil {
		h := a.launch.history.target
		assert.Equal(a.t, h, info.LastBlockHeight)
		assert.Equal(a.t, a.launch.history.responses[h].AppHash, info.LastBlockAppHash)
	}
	a.infos.Add(1)
	return info, err
}

func (a *launchApp) InitChain(ctx context.Context, req *abci.RequestInitChain) (*abci.ResponseInitChain, error) {
	a.t.Error("launcher repeated InitChain")
	return a.Application.InitChain(ctx, req)
}

func (a *launchApp) FinalizeBlock(ctx context.Context, req *abci.RequestFinalizeBlock) (*abci.ResponseFinalizeBlock, error) {
	a.t.Error("launcher repeated FinalizeBlock")
	return a.Application.FinalizeBlock(ctx, req)
}

func (a *launchApp) Commit(ctx context.Context, req *abci.RequestCommit) (*abci.ResponseCommit, error) {
	a.t.Error("launcher repeated Commit")
	return a.Application.Commit(ctx, req)
}

func (l *promotionLaunch) boot(t *testing.T, first bool, result int64) {
	db, err := dbm.NewGoLevelDB("app", l.config.DBDir())
	require.NoError(t, err)
	defer func() { require.NoError(t, db.Close()) }()
	app := &launchApp{Application: kvstore.NewApplication(db), t: t, launch: l, first: first}
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	require.NoError(t, err)
	svc := server.NewSocketServerWithListener(listener, app)
	svc.SetLogger(log.NewNopLogger())
	require.NoError(t, svc.Start())
	defer func() { require.NoError(t, svc.Stop()) }()

	self, err := os.Executable()
	require.NoError(t, err)
	dir, err := os.Open(l.config.RootDir)
	require.NoError(t, err)
	defer dir.Close()
	ctx, cancel := context.WithTimeout(t.Context(), 8*time.Second)
	defer cancel()
	cmd := exec.CommandContext(ctx, self, "-test.run=^TestPromotionLaunchChild$", "-test.timeout=7s", "-test.v")
	cmd.Dir, cmd.Stdin = l.config.RootDir, dir
	// Require a handshaker frame even when the parent suppresses tracebacks.
	cmd.Env = append(cmd.Environ(), "GOTRACEBACK=single", fmt.Sprintf("ETNA_LAUNCH_PORT=%d", listener.Addr().(*net.TCPAddr).Port))
	out, status := cmd.CombinedOutput()
	require.NoError(t, ctx.Err(), "%s", out)
	require.EqualValues(t, 1, app.queries.Load(), "%s", out)
	require.EqualValues(t, 1, app.infos.Load(), "%s", out)
	app.checkMarker(false)
	// Only the parent test goroutine may call FailNow for socket assertions.
	if t.Failed() {
		t.FailNow()
	}
	switch result {
	case 1:
		require.NoError(t, status, "%s", out)
		require.Contains(t, string(out), fmt.Sprintln("PROMOTED", l.signer.GetAddress(), l.history.target))
	case 2:
		require.Error(t, status)
		require.Equal(t, 2, cmd.ProcessState.ExitCode(), "%s", out)
		require.Regexp(t, fmt.Sprintf(`(?m)^panic: StoreBlockHeight \(%d\) > StateBlockHeight \+ 1 \(1\)( \[recovered, repanicked\])?$`, l.history.target), string(out))
		require.Contains(t, string(out), "consensus.(*Handshaker).ReplayBlocksWithContext(")
		require.NotContains(t, string(out), "PROMOTED")
	default:
		t.Fatalf("unexpected direct handshake result %d", result)
	}
}

func (l *promotionLaunch) compare(t *testing.T, direct [][]int64) {
	read := func(path string) []byte {
		data, err := os.ReadFile(path)
		require.NoError(t, err)
		return data
	}
	stateFile := statePath(l.opts.states, persistenceChain)
	key, state := read(l.opts.key), read(stateFile)
	for i, row := range direct {
		if i > 0 {
			l.boot(t, i == 1, row[8])
			require.True(t, bytes.Equal(key, read(l.opts.key)), "FilePV key changed")
			require.Equal(t, state, read(stateFile))
		}
		withDiskStores(t, l.config.DBDir(), func(d diskStores) {
			require.Equal(t, row[4:8], l.history.read(t, d))
		})
	}
}
