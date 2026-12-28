package consensus

import (
	"encoding/json"
	"fmt"
	"os"
	"testing"
	"time"

	cstypes "github.com/cometbft/cometbft/consensus/types"
	cmtproto "github.com/cometbft/cometbft/proto/tendermint/types"
	"github.com/cometbft/cometbft/types"

	"github.com/stretchr/testify/require"
)

func TestEtnaDrain(t *testing.T) {
	// Deliver the stale timer and the two prevotes in every order. Derive
	// any subsequent wait from the timer stock consensus actually schedules.
	var cases [][]int64
	for _, power := range []int64{2, 3} {
		for _, order := range [][3]int64{{1, 2, 3}, {1, 3, 2}, {2, 1, 3}, {2, 3, 1}, {3, 1, 2}, {3, 2, 1}} {
			for _, commits := range [][2]int64{{5, 6}, {6, 5}} {
				cases = append(cases, []int64{power, order[0], order[1], order[2], commits[0], commits[1]})
			}
		}
	}
	inputs := cases
	if raw, ok := os.LookupEnv("ETNA_DRAIN_INPUT"); ok {
		inputs = nil
		require.NoError(t, json.Unmarshal([]byte(raw), &inputs))
	}
	require.NotEmpty(t, inputs)
	for _, input := range inputs {
		require.Contains(t, cases, input)
		t.Run(fmt.Sprint(input), func(t *testing.T) {
			trace := etnaDrainTrace(t, input)
			require.NotEmpty(t, trace)
			data, err := json.Marshal(trace)
			require.NoError(t, err)
			fmt.Println("ETNA " + string(data))
		})
	}
}

func etnaDrainTrace(t *testing.T, input []int64) [][10]int64 {
	t.Helper()
	var rows [][10]int64
	etnaWaitTrace(t, 3, input[0], func(q etnaWaitQueue) {
		rows = q.drain(t, input)
	})
	return rows
}

func (q etnaWaitQueue) drain(t *testing.T, input []int64) [][10]int64 {
	t.Helper()
	cs := q.cs
	ticker := cs.timeoutTicker.(*timeoutTicker)
	require.Empty(t, ticker.tickChan)
	require.Len(t, ticker.tockChan, 1)
	require.Len(t, cs.internalMsgQueue, 1)
	require.Len(t, cs.peerMsgQueue, 1)
	local, peer := q.local.Key.Address, q.peer.Key.Address
	mask := func(set *types.VoteSet) int64 {
		var bits int64
		if set.GetByAddress(local) != nil {
			bits |= 1
		}
		if set.GetByAddress(peer) != nil {
			bits |= 2
		}
		return bits
	}
	var rows [][10]int64
	var signed int64
	sample := func(action int64) {
		t.Helper()
		st, err := q.states.Load()
		require.NoError(t, err)
		require.Equal(t, int64(41), st.LastBlockHeight)
		require.Equal(t, int64(42), cs.Height)
		require.Nil(t, cs.blockStore.LoadBlock(42))
		require.Equal(t, int32(-1), cs.LockedRound)
		var waiting, locked int64
		if cs.TriggeredTimeoutPrecommit {
			waiting = 1
		}
		if cs.LockedBlock != nil {
			locked = 1
		}
		require.Zero(t, locked)
		if cs.Round == 0 {
			// On entry to round 1, FilePV can already hold a new proposal.
			// Retain the prior precommit, verified at delivery below.
			last := q.saved()
			require.Equal(t, cs.Height, last.Height)
			require.Zero(t, last.Round)
			if last.Step == 3 {
				signed = 1
			} else {
				require.Equal(t, int8(2), last.Step)
				require.Zero(t, signed)
			}
		}
		rows = append(rows, [10]int64{input[0], action, int64(cs.Round), int64(cs.Step),
			mask(cs.Votes.Prevotes(0)), signed, mask(cs.Votes.Precommits(0)), waiting, locked, st.LastBlockHeight})
	}
	sample(0)
	for _, action := range input[1:4] {
		switch action {
		case 1:
			require.Len(t, ticker.tockChan, 1)
			ti := <-ticker.tockChan
			require.Equal(t, cstypes.RoundStepPropose, ti.Step)
			cs.handleTimeout(ti, cs.RoundState)
		case 2:
			// B's prevote can already have caused a local nil precommit.
			// Our prevote still precedes it in the internal FIFO.
			require.NotEmpty(t, cs.internalMsgQueue)
			mi := <-cs.internalMsgQueue
			v := mi.Msg.(*VoteMessage).Vote
			require.Equal(t, cmtproto.PrevoteType, v.Type)
			require.True(t, v.BlockID.Equals(cs.Proposal.BlockID))
			cs.handleMsg(mi)
			require.Equal(t, v, cs.Votes.Prevotes(0).GetByAddress(local))
		case 3:
			require.Len(t, cs.peerMsgQueue, 1)
			mi := <-cs.peerMsgQueue
			v := mi.Msg.(*VoteMessage).Vote
			require.True(t, v.BlockID.IsZero())
			cs.handleMsg(mi)
			require.Equal(t, v, cs.Votes.Prevotes(0).GetByAddress(peer))
		}
		sample(action)
	}
	// Deliver only the timeouts the stopped stock ticker was asked to schedule.
	expire := func(step cstypes.RoundStepType) {
		t.Helper()
		require.Len(t, ticker.tickChan, 1)
		ti := <-ticker.tickChan
		require.Equal(t, int64(42), ti.Height)
		require.Zero(t, ti.Round)
		require.Equal(t, step, ti.Step)
		cs.handleTimeout(ti, cs.RoundState)
	}
	if len(ticker.tickChan) > 0 {
		require.Equal(t, cstypes.RoundStepPrevoteWait, cs.Step)
		expire(cstypes.RoundStepPrevoteWait)
		sample(4)
	}
	require.Equal(t, cstypes.RoundStepPrecommit, cs.Step)
	require.Len(t, cs.internalMsgQueue, 1)
	require.Empty(t, cs.peerMsgQueue)
	idx, _ := cs.Validators.GetByAddress(peer)
	b := &types.Vote{ValidatorAddress: peer, ValidatorIndex: idx, Height: 42, Type: cmtproto.PrecommitType, Timestamp: time.Now().UTC()}
	_, err := types.SignAndCheckVote(b, q.peer, cs.state.ChainID, false)
	require.NoError(t, err)
	require.NoError(t, b.Verify(cs.state.ChainID, q.peer.Key.PubKey))
	_, err = cs.AddVote(b, "peer")
	require.NoError(t, err)
	for _, action := range input[4:] {
		queue := cs.internalMsgQueue
		if action == 6 {
			queue = cs.peerMsgQueue
		}
		require.Len(t, queue, 1)
		mi := <-queue
		v := mi.Msg.(*VoteMessage).Vote
		if action == 5 {
			q.checkVote(v, cmtproto.PrecommitType)
		} else {
			require.Equal(t, b, v)
		}
		require.True(t, v.BlockID.IsZero())
		cs.handleMsg(mi)
		require.Equal(t, v, cs.Votes.Precommits(0).GetByAddress(v.ValidatorAddress))
		sample(action)
	}
	require.True(t, cs.TriggeredTimeoutPrecommit)
	require.Empty(t, cs.internalMsgQueue)
	require.Empty(t, cs.peerMsgQueue)
	expire(cstypes.RoundStepPrecommitWait)
	require.Equal(t, int32(1), cs.Round)
	require.Equal(t, cstypes.RoundStepPropose, cs.Step)
	require.Nil(t, cs.Proposal)
	require.False(t, cs.TriggeredTimeoutPrecommit)
	sample(7)
	return rows
}
