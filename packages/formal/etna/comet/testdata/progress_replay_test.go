package consensus

import (
	"bytes"
	"os"
	"path/filepath"

	cstypes "github.com/cometbft/cometbft/consensus/types"
	"github.com/cometbft/cometbft/privval"
	"github.com/cometbft/cometbft/types"
	"github.com/stretchr/testify/require"
)

func (n *lateNode) startProgressWAL(prefix []byte) string {
	t := n.t
	t.Helper()
	path := filepath.Join(t.TempDir(), "wal")
	if prefix != nil {
		require.NoError(t, os.WriteFile(path, prefix, 0o600))
	}
	wal, err := NewWAL(path)
	require.NoError(t, err)
	require.NoError(t, wal.Start())
	t.Cleanup(func() {
		if wal.IsRunning() {
			require.NoError(t, wal.Stop())
			wal.Wait()
		}
	})
	n.wal = wal
	return path
}

// Reconstruct just B's consensus object. Keep the app, event bus and
// stores open. The prefix choice is explicit and independent of flush timing.
func (n *lateNode) replayProgress(path string, vote *types.Vote, retain bool, sample func(int64)) {
	t := n.t
	t.Helper()
	require.NoError(t, n.wal.FlushAndSync())
	require.NoError(t, n.wal.Stop())
	n.wal.Wait()
	data, err := os.ReadFile(path)
	require.NoError(t, err)
	reader := bytes.NewReader(data)
	decoder := NewWALDecoder(reader)
	next := func() WALMessage {
		t.Helper()
		record, err := decoder.Decode()
		require.NoError(t, err)
		return record.Msg
	}
	for {
		if end, ok := next().(EndHeightMessage); ok && end.Height == 133 {
			break
		}
	}
	// Both prefixes include the same NewHeight record. The only
	// difference is whether the following peer precommit survived.
	require.Equal(t, types.EventDataRoundState{
		Height: 134, Round: 0, Step: cstypes.RoundStepNewHeight.String(),
	}, next())
	beforeVote := len(data) - reader.Len()
	require.Equal(t, msgInfo{Msg: &VoteMessage{Vote: vote}, PeerID: "peer"}, next())
	require.Zero(t, reader.Len())
	if !retain {
		data = data[:beforeVote]
	}

	parent := n.stored()
	signed, calls := n.saved(), len(n.app.calls)
	old := n.State
	n.State = NewState(old.config, parent, old.blockExec, old.blockStore, old.txNotifier, old.evpool)
	n.SetEventBus(old.eventBus)
	n.key = privval.LoadFilePV(filepath.Join(n.dir, "key"), filepath.Join(n.dir, "state"))
	n.SetPrivValidator(n.key)
	n.startProgressWAL(data)
	check := func(event int64, want *types.Vote) {
		t.Helper()
		require.Equal(t, int64(134), n.Height)
		require.Zero(t, n.Round)
		require.Equal(t, cstypes.RoundStepNewHeight, n.Step)
		require.Equal(t, want, n.LastCommit.GetByAddress(vote.ValidatorAddress))
		require.Len(t, n.app.calls, calls)
		require.Equal(t, signed, n.saved())
		require.Equal(t, signed, n.key.LastSignState)
		require.True(t, parent.Equals(n.stored()))
		require.True(t, parent.Equals(n.state))
		require.Empty(t, n.internalMsgQueue)
		require.Empty(t, n.timeoutTicker.(*timeoutTicker).tickChan)
		sample(event)
	}
	check(12, nil)
	require.NoError(t, n.catchupReplay(134))
	if retain {
		check(13, vote)
	} else {
		check(13, nil)
	}
	// As in OnStart, arm the first round only after replay. The fixture
	// drives the queued timeout explicitly in startSuccessor.
	n.scheduleRound0(n.GetRoundState())
}
