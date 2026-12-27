package consensus

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"testing"

	abci "github.com/cometbft/cometbft/abci/types"
	"github.com/cometbft/cometbft/proxy"
	sm "github.com/cometbft/cometbft/state"
	"github.com/cometbft/cometbft/types"
	"github.com/stretchr/testify/require"
)

// Query the app itself to distinguish an absent target from height zero.
func (w *lateWireApp) progressStatus(t *testing.T, phase string) (uint64, []byte) {
	t.Helper()
	reply, err := w.Query(t.Context(), &abci.RequestQuery{Path: "/status"})
	require.NoError(t, err)
	require.NotNil(t, reply)
	require.Zero(t, reply.Code, "%s", reply.Log)
	require.Equal(t, int64(133), reply.Height)
	var status struct {
		Head       int64
		Generation *uint64
		Checkpoint int64   `json:"last_checkpoint_height"`
		Phase      string  `json:"trust_phase"`
		Reason     *string `json:"trust_reason"`
		Target     *struct {
			Height     int64
			Generation *uint64
			CometHash  *string `json:"comet_hash"`
		} `json:"trust_target"`
	}
	require.NoError(t, json.Unmarshal(reply.Value, &status))
	require.Equal(t, reply.Height, status.Head)
	require.Equal(t, int64(129), status.Checkpoint)
	require.NotNil(t, status.Generation)
	require.Equal(t, phase, status.Phase)
	if phase == "acquiring" {
		require.Nil(t, status.Target)
	} else {
		require.NotNil(t, status.Target)
		require.Equal(t, status.Checkpoint, status.Target.Height)
		require.Equal(t, status.Generation, status.Target.Generation)
		require.Equal(t, phase == "ready", status.Target.CometHash != nil)
	}
	if phase == "catching_up" {
		require.NotNil(t, status.Reason)
		require.Contains(t, *status.Reason, "record unavailable")
	} else {
		require.Nil(t, status.Reason)
	}
	return *status.Generation, bytes.Clone(reply.Value)
}

// The launcher lives in a separate main package. Replay the four actual
// replies there while the test signer's saved height is still 133.
func (n *lateNode) checkAdmission(replies [][]byte, ready []int64) {
	t := n.t
	t.Helper()
	input, err := json.Marshal(replies)
	require.NoError(t, err)
	cmd := exec.CommandContext(t.Context(), "./etna-restart.test",
		"-test.run=^TestEtnaProgressAdmission$", "-test.v", "-test.timeout=5s")
	cmd.Env = append(os.Environ(), "ETNA_PROGRESS_HOME="+n.dir)
	cmd.Stdin = bytes.NewReader(input)
	out, err := cmd.CombinedOutput()
	require.NoError(t, err, "%s", out)
	require.Contains(t, string(out), "--- PASS: TestEtnaProgressAdmission ")
	require.Contains(t, string(out), fmt.Sprintf("\nETNA-ADMISSION %v\n", ready))
}

// Capture only the handshaker's own Info. An equal-tip handshake needs
// no consensus calls and must leave the application at the original tip.
type progressInfo struct {
	proxy.AppConnQuery
	t     *testing.T
	tip   sm.State
	reply *abci.ResponseInfo
}

func (q *progressInfo) Info(ctx context.Context, req *abci.RequestInfo) (*abci.ResponseInfo, error) {
	q.t.Helper()
	require.Nil(q.t, q.reply)
	reply, err := q.AppConnQuery.Info(ctx, req)
	require.NoError(q.t, err)
	require.NotNil(q.t, reply)
	// Reject an unexpected tip before it could trigger replay writes.
	require.Equal(q.t, q.tip.LastBlockHeight, reply.LastBlockHeight)
	require.Equal(q.t, q.tip.AppHash, reply.LastBlockAppHash)
	q.reply = reply
	return reply, nil
}

type progressConns struct {
	proxy.AppConns
	info      progressInfo
	consensus proxy.AppConnConsensus
}

func (c *progressConns) Query() proxy.AppConnQuery         { return &c.info }
func (c *progressConns) Consensus() proxy.AppConnConsensus { return c.consensus }

func (n *lateNode) coldProgress(w *lateWireApp, loaded sm.State, sample func(int64, progressView)) {
	t := n.t
	t.Helper()
	require.Equal(t, int64(133), loaded.LastBlockHeight)
	statePath := filepath.Join(n.dir, "state")
	signed, err := os.ReadFile(statePath)
	require.NoError(t, err)
	quiet := func() {
		t.Helper()
		require.Nil(t, n.State)
		require.Nil(t, n.key)
		current, err := os.ReadFile(statePath)
		require.NoError(t, err)
		require.Equal(t, signed, current)
		require.Equal(t, []string{"prepare"}, n.app.calls)
		after, err := n.stores.states.Load()
		require.NoError(t, err)
		require.True(t, loaded.Equals(after))
		blocks := n.stores.blocks
		require.Equal(t, loaded.LastBlockHeight, blocks.Height())
		require.True(t, blocks.LoadBlock(133).HashesTo(loaded.LastBlockID.Hash))
		require.Nil(t, blocks.LoadBlockCommit(133))
		require.Nil(t, blocks.LoadBlock(134))
		require.Nil(t, blocks.LoadSeenCommit(134))
	}

	quiet()
	generation, status := w.progressStatus(t, "ready")
	replies, ready := [][]byte{status}, []int64{1}
	for _, step := range []struct {
		command, phase       string
		event, target, ready int64
	}{
		{"reopen", "acquiring", 14, 0, 0},
		{"reopen-missing", "catching_up", 15, 129, 0},
		{"reopen-ready", "ready", 16, 129, 1},
	} {
		view := w.progressEcho(t, step.command, 134)
		current, status := w.progressStatus(t, step.phase)
		require.Equal(t, generation, current)
		require.Equal(t, int64(129), view.Checkpoint)
		require.Equal(t, int64(129), view.Finalized)
		require.Equal(t, step.target, view.Target)
		require.Equal(t, step.ready, view.Ready)
		replies = append(replies, status)
		ready = append(ready, view.Ready)
		quiet()
		sample(step.event, view)
	}

	n.checkAdmission(replies, ready)
	quiet()
	conns := &progressConns{
		info:      progressInfo{AppConnQuery: proxy.NewAppConnQuery(w, proxy.NopMetrics()), t: t, tip: loaded},
		consensus: n.stores.conn,
	}
	doc := &types.GenesisDoc{ChainID: loaded.ChainID, InitialHeight: loaded.InitialHeight}
	hs := NewHandshaker(n.stores.states, loaded, n.stores.blocks, doc)
	require.NoError(t, hs.HandshakeWithContext(t.Context(), conns))
	require.NotNil(t, conns.info.reply)
	require.Zero(t, hs.NBlocks())
	quiet()
}
