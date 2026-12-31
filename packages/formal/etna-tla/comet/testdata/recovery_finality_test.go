package consensus

import (
	"context"
	"encoding/json"
	"fmt"
	"testing"

	abcicli "github.com/cometbft/cometbft/abci/client"
	abci "github.com/cometbft/cometbft/abci/types"
	cstypes "github.com/cometbft/cometbft/consensus/types"
	cmtproto "github.com/cometbft/cometbft/proto/tendermint/types"
	sm "github.com/cometbft/cometbft/state"
	"github.com/cometbft/cometbft/types"
	"github.com/stretchr/testify/require"
)

func (r *rolloverTrace) finalityEcho(t *testing.T, mask int64, command string) {
	t.Helper()
	for i, n := range r.peers {
		if mask&(1<<i) != 0 {
			reply, err := n.wire.Echo(t.Context(), command)
			require.NoError(t, err)
			require.Equal(t, "ready", reply.Message)
		}
	}
}

// Mixed prevotes require the scheduled wait. A nil majority, like a
// block majority, enters precommit immediately. Sample locks on every
// recipient before any deciding precommit can reset the round state.
func (r *rolloverTrace) finalityLocks(t *testing.T, round int32, id types.BlockID, pv *rolloverVotes) int64 {
	t.Helper()
	var locked int64
	for i, n := range r.peers {
		majority, ok := pv.deliver(t, i, n)
		require.Equal(t, pv.block == 0 || pv.nilMask == 0, ok)
		if !ok {
			require.Equal(t, cstypes.RoundStepPrevoteWait, n.Step)
			require.Empty(t, n.internalMsgQueue)
			n.expire(cstypes.RoundStepPrevoteWait)
		} else if pv.block == 0 {
			require.True(t, majority.IsZero())
		} else {
			require.True(t, majority.Equals(id))
		}
		require.Equal(t, cstypes.RoundStepPrecommit, n.Step)
		if n.LockedBlock != nil {
			require.Equal(t, round, n.LockedRound)
			require.True(t, n.LockedBlock.HashesTo(id.Hash))
			require.True(t, n.LockedBlockParts.HasHeader(id.PartSetHeader))
			locked |= 1 << i
		} else {
			require.Equal(t, int32(-1), n.LockedRound)
			require.Nil(t, n.LockedBlockParts)
		}
		require.Equal(t, ok && !majority.IsZero(), n.LockedBlock != nil)
	}
	return locked
}

// Observe the cut after Comet saves the block and before the application
// sees FinalizeBlock. Forward the original request and response unchanged.
type finalityClient struct {
	abcicli.Client
	before func(*abci.RequestFinalizeBlock)
}

func (c *finalityClient) FinalizeBlock(ctx context.Context, req *abci.RequestFinalizeBlock) (*abci.ResponseFinalizeBlock, error) {
	c.before(req)
	return c.Client.FinalizeBlock(ctx, req)
}

func (r *rolloverTrace) deliverDecision(t *testing.T, prior sm.State, round int32, id types.BlockID, pc *rolloverVotes, i int, done int64) {
	t.Helper()
	n := r.peers[i]
	require.Nil(t, n.blockStore.LoadSeenCommit(rolloverSuccessor))
	require.Nil(t, n.blockStore.LoadBlockCommit(prior.LastBlockHeight))
	client := n.wire.Client
	defer func() { n.wire.Client = client }()
	called := false
	n.wire.Client = &finalityClient{Client: client, before: func(req *abci.RequestFinalizeBlock) {
		require.False(t, called)
		called = true
		require.Equal(t, int64(rolloverSuccessor), req.Height)
		require.Equal(t, []byte(id.Hash), req.Hash)
		require.Equal(t, cstypes.RoundStepCommit, n.Step)
		require.Equal(t, round, n.CommitRound)
		require.Empty(t, n.timeoutTicker.(*timeoutTicker).tickChan)
		require.True(t, pc.sets[i].HasAll())
		if pc.votes[i] == nil {
			require.Equal(t, pc.block, done)
		}
		for j, peer := range r.peers {
			peer.checkLast(r.last[j])
			st := peer.stored()
			if done&(1<<j) != 0 {
				require.Equal(t, req.Height, st.LastBlockHeight)
				require.True(t, id.Equals(st.LastBlockID))
				require.Equal(t, "commit", peer.app.calls[len(peer.app.calls)-1])
			} else {
				require.True(t, prior.Equals(st))
				require.True(t, prior.Equals(peer.state))
				if i != j {
					require.Nil(t, peer.app.finalize)
					require.Equal(t, prior.LastBlockHeight, peer.blockStore.Height())
				}
			}
		}

		// These are the first successful reads of both commit keys.
		// SaveBlock in v0.40.1 writes the batch without warming either cache.
		require.Equal(t, req.Height, n.blockStore.Height())
		block := n.blockStore.LoadBlock(req.Height)
		require.True(t, block.HashesTo(id.Hash))
		require.Equal(t, r.seen.ToProto(), block.LastCommit.ToProto())
		require.Equal(t, r.seen.ToProto(), n.blockStore.LoadBlockCommit(prior.LastBlockHeight).ToProto())
		require.Nil(t, n.blockStore.LoadBlockCommit(req.Height))
		seen := n.blockStore.LoadSeenCommit(req.Height)
		require.Equal(t, pc.block, r.commitMask(t, prior.Validators, seen, round))
		require.NoError(t, prior.Validators.VerifyCommit(prior.ChainID, id, req.Height, seen))
		for _, vote := range pc.votes {
			if vote != nil {
				require.Equal(t, vote, seen.GetVote(vote.ValidatorIndex))
			}
		}
	}}
	majority, ok := pc.deliver(t, i, n)
	require.True(t, ok && majority.Equals(id))
	require.True(t, called)
	require.Equal(t, int64(rolloverSuccessor), n.stored().LastBlockHeight)
}

// Deliver to the validators first. An observer may need to wait inside
// FinalizeBlock for the updated L1 view after both signers have committed.
func (r *rolloverTrace) finalityCommit(t *testing.T, prior sm.State, round int32, id types.BlockID, pc *rolloverVotes) (sm.State, int64, int64, int64) {
	t.Helper()
	require.True(t, pc.block == 0 || pc.nilMask == 0)
	var done int64
	for _, signer := range []bool{true, false} {
		for i, n := range r.peers {
			if (pc.votes[i] != nil) != signer {
				continue
			}
			if pc.block != 0 {
				r.deliverDecision(t, prior, round, id, pc, i, done)
				done |= 1 << i
				continue
			}
			majority, ok := pc.deliver(t, i, n)
			require.True(t, ok && majority.IsZero())
			require.Equal(t, cstypes.RoundStepPrecommit, n.Step)
			require.True(t, n.TriggeredTimeoutPrecommit)
			n.checkLast(r.last[i])
			require.Nil(t, n.app.finalize)
			require.True(t, prior.Equals(n.state))
			require.True(t, prior.Equals(n.stored()))
			require.Equal(t, prior.LastBlockHeight, n.blockStore.Height())
			require.Nil(t, n.blockStore.LoadBlock(rolloverSuccessor))
			require.Nil(t, n.blockStore.LoadSeenCommit(rolloverSuccessor))
			require.Nil(t, n.blockStore.LoadBlockCommit(prior.LastBlockHeight))
			require.Equal(t, r.seen.ToProto(), n.blockStore.LoadSeenCommit(prior.LastBlockHeight).ToProto())
		}
	}
	if pc.block == 0 {
		return r.peers[0].stored(), 0, 0, 0
	}
	return r.applied(t, prior, id, rolloverSuccessor, round)
}

func TestEtnaRecoveryFinality(t *testing.T) {
	in := readRolloverInput(t)
	require.Zero(t, in.Cut)
	require.GreaterOrEqual(t, in.Early, int64(0))
	require.LessOrEqual(t, in.Early, int64(7))
	require.Contains(t, []int64{0, 1}, in.Poll)
	r := in.start(t)
	states, prefix := r.advance(t, 0, rolloverSuccessor-1)
	require.Len(t, prefix, 4)
	parent := states[len(states)-1]
	signers := r.roster(t, parent.Validators)
	r.finalityEcho(t, 7, "rollover/include")
	r.finalityEcho(t, in.Early, "finality/view")

	var rounds [][]int64
	for round := int32(0); round <= 1; round++ {
		proposer, id, full := r.propose(t, rolloverSuccessor, round)
		pv := r.collect(t, round, cmtproto.PrevoteType, id)
		locked := r.finalityLocks(t, round, id, pv)
		pc := r.collect(t, round, cmtproto.PrecommitType, id)
		require.Equal(t, pv.block|pv.nilMask, pc.block|pc.nilMask)
		require.Equal(t, locked != 0, pc.block != 0)
		st, applied, seen, confirmed := r.finalityCommit(t, parent, round, id, pc)
		rounds = append(rounds, []int64{int64(round), signers, proposer, full,
			pv.block, pv.nilMask, pc.block, pc.nilMask, locked, applied, seen, confirmed,
			r.roster(t, st.Validators), r.roster(t, st.NextValidators)})
		if applied != 0 {
			require.Equal(t, int64(7), applied)
			require.Equal(t, int64(1), full)
			states = append(states, st)
			break
		}
		require.Zero(t, round, "second round did not commit")
		// Only lagging validators catch up before the retry. A lagging
		// non-validator keeps its old view through ProcessProposal.
		r.finalityEcho(t, pc.nilMask&^in.Early, "finality/view")
	}
	r.finalityEcho(t, 7, "finality/read")
	r.readback(t, states)
	result, err := json.Marshal([2][][]int64{prefix, rounds})
	require.NoError(t, err)
	fmt.Println("ETNA-FINALITY " + string(result))
}
