package consensus

import (
	"bytes"
	"os"
	"path/filepath"

	cstypes "github.com/cometbft/cometbft/consensus/types"
	"github.com/cometbft/cometbft/privval"
	sm "github.com/cometbft/cometbft/state"
	"github.com/cometbft/cometbft/types"
	"github.com/stretchr/testify/require"
	"github.com/syndtr/goleveldb/leveldb"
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

// Reopen both databases without bootstrapping either. Keep the same ABCI
// connection and event bus, but give consensus a new executor and FilePV.
func (n *lateNode) reopenProgress(offline func(sm.State)) sm.State {
	t := n.t
	t.Helper()
	parent := n.stored()
	height := n.blockStore.Height()
	require.Equal(t, parent.LastBlockHeight, height)
	block := n.blockStore.LoadBlock(height)
	seen := n.blockStore.LoadSeenCommit(height)
	require.NotNil(t, block)
	require.NotNil(t, seen)
	bus := n.eventBus
	n.State, n.key = nil, nil
	require.NoError(t, n.stores.close())
	n.stores.open(t)

	loaded, err := n.stores.states.Load()
	require.NoError(t, err)
	require.Equal(t, height, loaded.LastBlockHeight)
	require.True(t, parent.Equals(loaded))
	blocks := n.stores.blocks
	require.Equal(t, height, blocks.Height())
	recovered := blocks.LoadBlock(height)
	require.Equal(t, block, recovered)
	require.True(t, recovered.HashesTo(loaded.LastBlockID.Hash))
	saved := blocks.LoadSeenCommit(height)
	require.NotNil(t, saved)
	require.Equal(t, seen.ToProto(), saved.ToProto())
	require.NoError(t, loaded.LastValidators.VerifyCommit(loaded.ChainID, loaded.LastBlockID, height, saved))
	require.Nil(t, blocks.LoadBlockCommit(height))

	if offline != nil {
		offline(loaded)
	}
	n.State = n.stores.consensus(loaded)
	n.SetEventBus(bus)
	n.key = privval.LoadFilePV(filepath.Join(n.dir, "key"), filepath.Join(n.dir, "state"))
	require.LessOrEqual(t, n.key.LastSignState.Height, loaded.LastBlockHeight)
	n.SetPrivValidator(n.key)
	return parent
}

// The prefix choice is explicit and independent of flush timing.
func (n *lateNode) replayProgress(path string, vote *types.Vote, retain bool, sample func(int64), offline func(sm.State)) {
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

	signed, calls := n.saved(), len(n.app.calls)
	previous, key := n.State, n.key
	parent := n.reopenProgress(offline)
	// A warm block store can return the same signatures from its cache.
	require.NotSame(t, previous.blockStore, n.blockStore)
	require.NotSame(t, previous.blockExec, n.blockExec)
	require.NotSame(t, key, n.key)
	_, err = previous.blockExec.Store().Load()
	require.ErrorIs(t, err, leveldb.ErrClosed)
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
