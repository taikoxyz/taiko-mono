package consensus

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"testing"

	cstypes "github.com/cometbft/cometbft/consensus/types"
	cmtproto "github.com/cometbft/cometbft/proto/tendermint/types"
	"github.com/cometbft/cometbft/types"
	"github.com/cosmos/gogoproto/proto"
	"github.com/stretchr/testify/require"
)

// Queue the signed proposal and its parts before any sender can stop.
// Stock consensus, including proposal validation, handles the copies.
func (n *recoveryPeer) queueProposal(pol int32) []msgInfo {
	t := n.t
	t.Helper()
	p := n.Proposal
	require.NotNil(t, p)
	require.NoError(t, p.ValidateBasic())
	require.Equal(t, n.Height, p.Height)
	require.Equal(t, n.Round, p.Round)
	require.Equal(t, pol, p.POLRound)
	require.True(t, n.key.Key.PubKey.VerifySignature(types.ProposalSignBytes(n.state.ChainID, p.ToProto()), p.Signature))
	require.True(t, n.ProposalBlock.HashesTo(p.BlockID.Hash))
	require.True(t, n.ProposalBlockParts.HasHeader(p.BlockID.PartSetHeader))
	var batch []msgInfo
	queue := func(msg Message) {
		wire, err := MsgToProto(msg)
		require.NoError(t, err)
		data, err := proto.Marshal(wire)
		require.NoError(t, err)
		require.NoError(t, proto.Unmarshal(data, wire))
		queued, err := MsgFromProto(wire)
		require.NoError(t, err)
		batch = append(batch, msgInfo{Msg: queued, PeerID: "peer"})
	}
	queue(&ProposalMessage{Proposal: p})
	for j := 0; j < int(n.ProposalBlockParts.Total()); j++ {
		queue(&BlockPartMessage{Height: p.Height, Round: p.Round, Part: n.ProposalBlockParts.GetPart(j)})
	}
	return batch
}

// Retain round-zero votes across both the round and the height transition.
// Each peer's prevote and precommit fields are reserved for round one.
type recoveryRoundTrace struct {
	peers             []*recoveryPeer
	id                types.BlockID
	votes, commits    [3]*types.Vote
	sets              [3]*types.VoteSet
	entered, proposed int64
}

func (r *recoveryRoundTrace) sample(t *testing.T, plan []int64, step int64) []int64 {
	t.Helper()
	var halted, votes, nilVotes, commits, nilCommits, lock0, valid0, pol0 int64
	var processed, votes1, commits1, lock1, valid1, applied int64
	var saved [3]int64
	for i, n := range r.peers {
		bit := int64(1) << i
		if n.stopped {
			halted |= bit
		}
		last := r.votes[i]
		if last.BlockID.IsZero() {
			nilVotes |= bit
		} else {
			votes |= bit
		}
		if v := r.commits[i]; v != nil {
			last = v
			if v.BlockID.IsZero() {
				nilCommits |= bit
			} else {
				commits |= bit
			}
		}
		if n.prevote != nil {
			votes1 |= bit
			last = n.prevote
		}
		if n.precommit != nil {
			commits1 |= bit
			last = n.precommit
		}
		n.checkLast(last)
		if id, ok := r.sets[i].TwoThirdsMajority(); ok {
			require.True(t, id.Equals(r.id))
			pol0 |= bit
		}
		if n.Round == 1 {
			r.entered |= bit
			if n.Proposal != nil {
				require.Zero(t, n.Proposal.POLRound)
				require.True(t, n.Proposal.BlockID.Equals(r.id))
				require.True(t, n.ProposalBlock.HashesTo(r.id.Hash))
				require.True(t, n.ProposalBlockParts.IsComplete())
				r.proposed |= bit
			}
		}
		if n.LockedRound >= 0 {
			require.True(t, n.LockedBlock.HashesTo(r.id.Hash))
			require.True(t, n.LockedBlockParts.HasHeader(r.id.PartSetHeader))
			if n.LockedRound == 0 {
				lock0 |= bit
			} else {
				require.Equal(t, int32(1), n.LockedRound)
				lock1 |= bit
			}
		}
		if n.ValidRound >= 0 {
			require.True(t, n.ValidBlock.HashesTo(r.id.Hash))
			require.True(t, n.ValidBlockParts.HasHeader(r.id.PartSetHeader))
			if n.ValidRound == 0 {
				valid0 |= bit
			} else {
				require.Equal(t, int32(1), n.ValidRound)
				valid1 |= bit
			}
		}

		ok, mask := n.checkStored(r.id, r.peers, 1)
		saved[i] = mask
		calls := [][]string{{"prepare", "process"}, nil, {"process"}}[i]
		if len(n.app.calls) > len(calls) && n.app.calls[len(calls)] == "process" {
			calls = append(calls, "process")
			processed |= bit
		}
		if ok {
			applied |= bit
			calls = append(calls, "finalize", "commit")
		}
		require.Equal(t, calls, n.app.calls)
		if n.app.process != nil {
			require.Equal(t, []byte(r.id.Hash), n.app.process.Hash)
		}
	}
	return append(plan[:5:5], step, halted, votes, nilVotes, commits, nilCommits, lock0, valid0,
		r.entered, r.proposed, pol0, processed, votes1, commits1, lock1, applied, saved[0], saved[1], saved[2], valid1)
}

// Each recipient has its own vote already. Other messages may outlive their
// sender. Stop on a local decision, retaining the actual round-one VoteSet.
func (r *recoveryRoundTrace) relay(t *testing.T, kind cmtproto.SignedMsgType) {
	t.Helper()
	// Check the full set even if every recipient has already stopped.
	// C has two units of power. It needs one of A or B to reach quorum.
	messages, mask, quorum := collectRecoveryVotes(t, r.peers[0].stored(), r.peers, 1, kind, r.id, false)
	require.Equal(t, mask == 5 || mask == 6 || mask == 7, quorum)
	for i, n := range r.peers {
		if n.stopped {
			continue
		}
		set := n.Votes.Prevotes(1)
		if kind == cmtproto.PrecommitType {
			set = n.Votes.Precommits(1)
		}
		for j, v := range messages {
			if v == nil || j == i {
				continue
			}
			n.deliver(v)
			require.Equal(t, v, set.GetByAddress(v.ValidatorAddress))
			if n.Height != n.contested {
				break
			}
		}
		id, majority := set.TwoThirdsMajority()
		require.Equal(t, quorum, majority)
		if majority {
			require.True(t, id.Equals(r.id))
		}
		if kind == cmtproto.PrevoteType {
			if n.Step == cstypes.RoundStepPrevoteWait {
				require.Same(t, r.peers[0], n)
				require.Nil(t, n.Proposal)
				n.expire(cstypes.RoundStepPrevoteWait)
			}
			if len(n.internalMsgQueue) > 0 {
				n.precommit = n.signAt(cmtproto.PrecommitType, 1, r.id)
			}
			require.Equal(t, majority, n.precommit != nil)
		} else {
			require.Equal(t, majority, n.stored().LastBlockHeight == n.contested)
			if majority {
				seen := n.blockStore.LoadSeenCommit(n.contested)
				require.Equal(t, set.MakeExtendedCommit(n.state.ConsensusParams.ABCI).ToCommit().ToProto(), seen.ToProto())
			}
		}
	}
}

func (r *recoveryRoundTrace) view(t *testing.T, step int64, command string) []int64 {
	t.Helper()
	var first []int64
	for i, n := range r.peers {
		require.False(t, n.stopped)
		reply, err := n.wire.Echo(t.Context(), command)
		require.NoError(t, err)
		var values []int64
		require.NoError(t, json.Unmarshal([]byte(reply.Message), &values))
		require.Len(t, values, 4)
		if i == 0 {
			first = values
		} else {
			require.Equal(t, first, values)
		}
	}
	return append([]int64{step}, first...)
}

func (r *recoveryRoundTrace) prevoteZero(t *testing.T) {
	t.Helper()
	a, b, c := r.peers[0], r.peers[1], r.peers[2]
	// A and C see X. B reaches the scheduled proposal timeout first.
	require.Equal(t, a.contested, a.Height)
	a.app.step(t, a.State, "", nil)
	for _, msg := range a.queueProposal(-1) {
		c.handleMsg(msg)
	}
	a.timer(cstypes.RoundStepPropose)
	c.timer(cstypes.RoundStepPropose)
	b.expire(cstypes.RoundStepPropose)
	r.id = a.Proposal.BlockID
	for i, n := range r.peers {
		r.sets[i] = n.Votes.Prevotes(0)
		id := r.id
		if n == b {
			id = types.BlockID{}
		}
		r.votes[i] = n.sign(cmtproto.PrevoteType, id)
	}
}

func (r *recoveryRoundTrace) precommitZero(t *testing.T) {
	t.Helper()
	a, b, c := r.peers[0], r.peers[1], r.peers[2]
	// Only A has a block POL. B and C have mixed votes of power three.
	a.deliver(r.votes[2])
	b.deliver(r.votes[2])
	c.deliver(r.votes[1])
	r.commits[0] = a.sign(cmtproto.PrecommitType, r.id)
	for i, n := range r.peers[1:] {
		require.False(t, n.Votes.Prevotes(0).HasTwoThirdsMajority())
		n.expire(cstypes.RoundStepPrevoteWait)
		r.commits[i+1] = n.sign(cmtproto.PrecommitType, types.BlockID{})
	}
}

// A sees a mixed precommit set, whereas B and C see a nil quorum.
// Every live validator waits for its own scheduled timeout.
func (r *recoveryRoundTrace) enterOne(t *testing.T) {
	t.Helper()
	c := r.peers[2]
	for i, n := range r.peers {
		if n.stopped {
			continue
		}
		if n == c {
			n.deliver(r.commits[1])
		} else {
			n.deliver(r.commits[2])
		}
		pcs := n.Votes.Precommits(0)
		require.True(t, pcs.HasTwoThirdsAny())
		id, majority := pcs.TwoThirdsMajority()
		require.Equal(t, i != 0, majority)
		if majority {
			require.True(t, id.IsZero())
		}
		require.True(t, n.TriggeredTimeoutPrecommit)
		n.expire(cstypes.RoundStepPrecommitWait)
		require.Equal(t, int32(1), n.Round)
		require.Equal(t, c.key.Key.Address, n.Validators.GetProposer().Address)
	}
}

func TestEtnaRecoveryRounds(t *testing.T) {
	input := os.Getenv("ETNA_BALLOT_INPUT")
	if input == "" {
		t.Skip("no three-node ABCI fixture")
	}
	data, err := os.ReadFile(input)
	require.NoError(t, err)
	var in recoveryInput
	require.NoError(t, json.Unmarshal(data, &in))
	require.True(t, in.Replace)
	require.Len(t, in.Plan, 5)
	require.Equal(t, int64(3), in.Plan[0])
	require.Contains(t, []int64{2, 4, 6, 8, 10}, in.ConfirmAfter)
	require.LessOrEqual(t, in.ConfirmAfter, 2+2*min(in.Plan[1], in.Plan[2], in.Plan[3]))
	stable, route := in.Plan[1] == 5, in.Plan[4]
	require.Contains(t, []int64{0, 1}, route)
	if stable {
		require.Equal(t, []int64{5, 5, 5}, in.Plan[1:4])
	} else {
		for _, cut := range in.Plan[1:4] {
			require.Contains(t, []int64{0, 1, 2, 3, 4}, cut)
		}
		require.Positive(t, in.Plan[3])
		if route == 1 {
			require.GreaterOrEqual(t, in.Plan[1], int64(2))
		}
	}
	peers := in.start(t)
	a, b, c := peers[0], peers[1], peers[2]
	r := recoveryRoundTrace{peers: peers}
	var views, rows [][]int64
	view := func(command string) {
		t.Helper()
		// Bind the observation to the actual ballot state at the command.
		last := rows[len(rows)-1]
		require.Equal(t, last, r.sample(t, in.Plan, last[5]))
		views = append(views, r.view(t, last[5], command))
	}
	poll := func(cut int64) {
		t.Helper()
		if rows[len(rows)-1][5] == in.ConfirmAfter {
			view("confirm")
		}
		for i, n := range peers {
			if in.Plan[i+1] == cut {
				n.halt(in.Sockets[i], filepath.Join(filepath.Dir(input), fmt.Sprintf("halt-%d", i)))
			}
		}
	}
	sample := func(step int64) { rows = append(rows, r.sample(t, in.Plan, step)) }
	r.prevoteZero(t)
	sample(1)
	view("show")
	r.precommitZero(t)
	sample(2)
	view("select")
	poll(0)
	sample(3)

	// C learns the POL after signing nil.
	c.deliver(r.votes[0])
	r.enterOne(t)
	c.app.step(t, c.State, "", nil)
	batch := c.queueProposal(0)
	require.True(t, c.Proposal.BlockID.Equals(r.id))
	c.prevote = c.signAt(cmtproto.PrevoteType, 1, r.id)
	if !b.stopped {
		for _, msg := range batch {
			b.handleMsg(msg)
		}
		require.Equal(t, cstypes.RoundStepPropose, b.Step)
		require.False(t, b.isProposalComplete())
	}
	sample(4)
	poll(1)
	sample(5)
	if !a.stopped {
		if route == 0 {
			for _, msg := range batch {
				a.handleMsg(msg)
			}
		} else {
			a.expire(cstypes.RoundStepPropose)
		}
		a.prevote = a.signAt(cmtproto.PrevoteType, 1, r.id)
	}
	if !b.stopped {
		b.deliver(r.votes[0])
		b.prevote = b.signAt(cmtproto.PrevoteType, 1, r.id)
	}
	sample(6)
	poll(2)
	sample(7)
	r.relay(t, cmtproto.PrevoteType)
	sample(8)
	poll(3)
	sample(9)
	r.relay(t, cmtproto.PrecommitType)
	sample(10)
	poll(4)
	if stable {
		for _, n := range peers {
			reply, err := n.wire.Echo(t.Context(), "poll")
			require.NoError(t, err)
			require.Equal(t, "ready", reply.Message)
		}
	}
	sample(11)
	for _, n := range peers {
		n.checkReopened()
	}
	out, err := json.Marshal(views)
	require.NoError(t, err)
	fmt.Println("ETNA-VIEWS " + string(out))
	out, err = json.Marshal(rows)
	require.NoError(t, err)
	fmt.Println("ETNA " + string(out))
}
