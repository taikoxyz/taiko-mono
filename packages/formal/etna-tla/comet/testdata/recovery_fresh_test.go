package consensus

import (
	"bytes"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"testing"

	cstypes "github.com/cometbft/cometbft/consensus/types"
	cmtproto "github.com/cometbft/cometbft/proto/tendermint/types"
	"github.com/cometbft/cometbft/types"
	"github.com/stretchr/testify/require"
)

// Without A's held prevote, C has no POL and prepares a fresh block.
// Retain each round-one VoteSet even after a local height transition.
type freshTrace struct {
	recoveryRoundTrace
	y           types.BlockID
	pcs         [3]*types.VoteSet
	headerA     int64
	status      [3][]bool
	proposalTwo *types.Proposal
	voteTwo     *types.Vote
}

func (r *freshTrace) checkProposalTwo(t *testing.T) {
	t.Helper()
	a, p := r.peers[0], r.proposalTwo
	last := a.saved()
	require.Equal(t, last, a.key.LastSignState)
	require.Equal(t, p.Height, last.Height)
	require.Equal(t, p.Round, last.Round)
	require.Equal(t, int8(1), last.Step)
	require.Equal(t, p.Signature, []byte(last.Signature))
	require.Equal(t, types.ProposalSignBytes(a.state.ChainID, p.ToProto()), []byte(last.SignBytes))
}

// A re-proposes its valid round-zero X while the last round-one precommit
// for Y is still in flight. Only route 6 holds local messages until the next height.
func (r *freshTrace) enterTwo(t *testing.T, route int64) []msgInfo {
	t.Helper()
	a := r.peers[0]
	a.expire(cstypes.RoundStepPrecommitWait)
	require.Equal(t, a.contested, a.Height)
	require.Equal(t, int32(2), a.Round)
	require.Equal(t, cstypes.RoundStepPropose, a.Step)
	require.Equal(t, a.key.Key.Address, a.Validators.GetProposer().Address)
	require.Zero(t, a.ValidRound)
	require.True(t, a.ValidBlock.HashesTo(r.id.Hash))
	require.True(t, a.ValidBlockParts.HasHeader(r.id.PartSetHeader))
	require.Len(t, a.internalMsgQueue, 1+int(a.ValidBlockParts.Total()))
	held := []msgInfo{<-a.internalMsgQueue}
	require.Empty(t, held[0].PeerID)
	p := held[0].Msg.(*ProposalMessage).Proposal
	require.NoError(t, p.ValidateBasic())
	require.Equal(t, a.Height, p.Height)
	require.Equal(t, a.Round, p.Round)
	require.Equal(t, a.ValidRound, p.POLRound)
	require.True(t, p.BlockID.Equals(r.id))
	require.True(t, a.key.Key.PubKey.VerifySignature(types.ProposalSignBytes(a.state.ChainID, p.ToProto()), p.Signature))
	r.proposalTwo = p
	r.checkProposalTwo(t)
	first := a.app.process
	if route != 6 {
		a.handleMsg(held[0])
		require.Equal(t, p, a.Proposal)
		held = nil
	}
	if route == 7 {
		// The timeout signs nil while the block is incomplete. The vote
		// joins the same FIFO behind all previously queued parts.
		a.expire(cstypes.RoundStepPropose)
		require.Equal(t, cstypes.RoundStepPrevote, a.Step)
		require.Len(t, a.internalMsgQueue, int(a.ValidBlockParts.Total())+1)
	}
	for i := 0; i < int(a.ValidBlockParts.Total()); i++ {
		msg := <-a.internalMsgQueue
		require.Equal(t, msgInfo{Msg: &BlockPartMessage{Height: p.Height, Round: p.Round, Part: a.ValidBlockParts.GetPart(i)}}, msg)
		if route == 6 {
			held = append(held, msg)
		} else {
			a.handleMsg(msg)
		}
	}
	if route == 6 {
		return held
	}
	require.True(t, a.ProposalBlock.HashesTo(r.id.Hash))
	require.Equal(t, cstypes.RoundStepPrevote, a.Step)
	if route == 7 {
		require.Same(t, first, a.app.process)
		r.voteTwo = a.signAt(cmtproto.PrevoteType, 2, types.BlockID{})
	} else {
		require.NotSame(t, first, a.app.process)
		require.Equal(t, first, a.app.process)
		require.Equal(t, []byte(r.id.Hash), a.app.process.Hash)
		require.Equal(t, []string{"prepare", "process", "process"}, a.app.calls)
		r.voteTwo = a.signAt(cmtproto.PrevoteType, 2, r.id)
	}
	return nil
}

func (r *freshTrace) sample(t *testing.T, plan []int64, step int64) []int64 {
	t.Helper()
	a, c := r.peers[0], r.peers[2]
	var halted, votes0, commits0, built, empty, processed int64
	var votesX, votesY, nilVotes, commitsY, nilCommits int64
	var lockX, lockY, validX, validY, waitPV, waitCommit, applied, savedA, nilSeen int64
	var mixedWait, enteredTwo, prevotedTwo, prevoteTwoX int64
	var appMasks [4]int64
	if c.wire.prepare != nil {
		built = 1
		if len(c.app.process.Txs) == 0 {
			empty = 1
		}
	}
	if a.Step == cstypes.RoundStepPrevoteWait {
		waitPV = 1
	}
	if a.Step == cstypes.RoundStepCommit {
		waitCommit = 1
	}
	if a.Round == 1 && a.TriggeredTimeoutPrecommit && r.pcs[0].HasTwoThirdsAny() && !r.pcs[0].HasTwoThirdsMajority() {
		mixedWait = 1
	}
	if r.proposalTwo != nil {
		enteredTwo = 1
	}
	if r.voteTwo != nil {
		prevotedTwo = 1
		if r.voteTwo.BlockID.Equals(r.id) {
			prevoteTwoX = 1
		}
	}
	for i, n := range r.peers {
		bit := int64(1) << i
		if n.stopped {
			halted |= bit
		} else {
			// Carry the last reading forward once the ABCI worker has stopped.
			reply, err := n.wire.Echo(t.Context(), "sample")
			require.NoError(t, err)
			require.NoError(t, json.Unmarshal([]byte(reply.Message), &r.status[i]))
			require.Len(t, r.status[i], len(appMasks))
		}
		for j, observed := range r.status[i] {
			if observed {
				appMasks[j] |= bit
			}
		}
		if n.Round == 1 {
			r.entered |= bit
		}
		last := r.votes[i]
		if last.BlockID.Equals(r.id) {
			votes0 |= bit
		}
		if v := r.commits[i]; v != nil {
			last = v
			if v.BlockID.Equals(r.id) {
				commits0 |= bit
			}
		}
		if v := n.prevote; v != nil {
			last = v
			switch {
			case v.BlockID.IsZero():
				nilVotes |= bit
			case v.BlockID.Equals(r.id):
				votesX |= bit
			default:
				require.True(t, v.BlockID.Equals(r.y))
				votesY |= bit
			}
		}
		if n.precommit != nil {
			require.Nil(t, n.nilCommit)
			last = n.precommit
			commitsY |= bit
		}
		if n.nilCommit != nil {
			last = n.nilCommit
			nilCommits |= bit
		}
		switch {
		case n == a && r.voteTwo != nil:
			n.checkLast(r.voteTwo)
		case n == a && r.proposalTwo != nil:
			require.Empty(t, a.internalMsgQueue)
			r.checkProposalTwo(t)
		default:
			n.checkLast(last)
		}
		observe := func(round int32, block *types.Block, parts *types.PartSet, x, y *int64) {
			if round < 0 {
				require.Nil(t, block)
				return
			}
			id := r.id
			if round == 0 {
				*x |= bit
			} else {
				require.Equal(t, int32(1), round)
				id = r.y
				*y |= bit
			}
			require.True(t, block.HashesTo(id.Hash))
			require.True(t, parts.HasHeader(id.PartSetHeader))
		}
		observe(n.LockedRound, n.LockedBlock, n.LockedBlockParts, &lockX, &lockY)
		observe(n.ValidRound, n.ValidBlock, n.ValidBlockParts, &validX, &validY)

		// A never processes Y. It can process X again in round two, then
		// finalize the payload processed by C.
		calls := [][]string{{"prepare", "process"}, nil, {"process"}}[i]
		if n == a && prevoteTwoX != 0 {
			calls = append(calls, "process")
		}
		if n.app.process != nil {
			if !r.y.IsZero() && bytes.Equal(r.y.Hash, n.app.process.Hash) {
				require.NotSame(t, a, n)
				processed |= bit
				if n == c {
					calls = append(calls, "prepare")
				}
				calls = append(calls, "process")
				require.Equal(t, c.app.process.Txs, n.app.process.Txs)
			} else {
				require.Equal(t, []byte(r.id.Hash), n.app.process.Hash)
			}
		}
		ok, signers := n.checkStoredProposal(r.y, r.peers, 1, c.app.process)
		if ok {
			applied |= bit
			calls = append(calls, "finalize", "commit")
			seen := n.blockStore.LoadSeenCommit(n.contested)
			require.Equal(t, r.pcs[i].MakeExtendedCommit(n.state.ConsensusParams.ABCI).ToCommit().ToProto(), seen.ToProto())
			idx, _ := n.stored().LastValidators.GetByAddress(a.key.Key.Address)
			if n == a {
				savedA = signers
				if seen.Signatures[idx].BlockIDFlag == types.BlockIDFlagNil {
					nilSeen = 1
				}
			} else {
				require.Equal(t, int64(6), signers)
				require.Equal(t, types.BlockIDFlagAbsent, seen.Signatures[idx].BlockIDFlag)
			}
		}
		require.Equal(t, calls, n.app.calls)
	}
	require.Equal(t, applied, appMasks[3])
	row := append(plan[:5:5], step, halted, votes0, commits0, r.entered, built, empty, processed,
		votesX, votesY, nilVotes, commitsY, nilCommits, lockX, lockY, validX, validY,
		waitPV, waitCommit, applied, savedA, nilSeen, r.headerA)
	return append(append(row, appMasks[:]...), mixedWait, enteredTwo, prevotedTwo, prevoteTwoX)
}

func TestEtnaRecoveryFresh(t *testing.T) {
	runRecoveryFresh(t, nil)
}

func runRecoveryFresh(t *testing.T, next func(*testing.T, *freshTrace, int64)) {
	t.Helper()
	input := os.Getenv("ETNA_BALLOT_INPUT")
	if input == "" {
		t.Skip("no three-node ABCI fixture")
	}
	data, err := os.ReadFile(input)
	require.NoError(t, err)
	var in struct {
		recoveryInput
		Arrival *int64
	}
	require.NoError(t, json.Unmarshal(data, &in))
	require.True(t, in.Replace)
	require.Len(t, in.Plan, 5)
	require.Equal(t, int64(3), in.Plan[0])
	g, route, after, stop := in.Plan[1], in.Plan[2], in.Plan[3], in.Plan[4]
	require.Contains(t, []int64{0, 1}, g)
	require.Contains(t, []int64{0, 1, 2, 3, 4, 5, 6, 7, 8}, route)
	require.Contains(t, []int64{2, 4, 6, 8, 10}, after)
	require.Equal(t, after, in.ConfirmAfter)
	require.Contains(t, []int64{0, 1, 2}, stop)
	if g == 1 && after == 2 {
		require.Contains(t, []int64{0, 4}, route)
	}
	if stop == 1 {
		require.True(t, g == 1 && after > 2 && route >= 3 && route <= 6)
	}
	if stop == 2 {
		require.True(t, g == 1 && after > 2 && route >= 6)
	}

	if next != nil {
		require.Zero(t, g)
		require.Contains(t, []int64{0, 4, 5, 7, 8}, route)
		require.Contains(t, []int64{2, 10}, after)
		require.NotNil(t, in.Arrival)
		require.Contains(t, []int64{0, 1, 2}, *in.Arrival)
	}
	peers := in.start(t)
	a, b, c := peers[0], peers[1], peers[2]
	r := freshTrace{recoveryRoundTrace: recoveryRoundTrace{peers: peers}}
	var rows, views [][]int64
	sample := func(step int64) {
		t.Helper()
		row := r.sample(t, in.Plan, step)
		rows = append(rows, row)
		view := func(command string) {
			require.Equal(t, row, r.sample(t, in.Plan, row[5]))
			views = append(views, r.view(t, row[5], command))
		}
		switch step {
		case 1:
			view("show")
		case 2:
			view("select")
		}
		if step == after {
			view("confirm")
		}
	}
	halt := func(i int) {
		peers[i].halt(in.Sockets[i], filepath.Join(filepath.Dir(input), fmt.Sprintf("halt-%d", i)))
	}
	deliver := func(n *recoveryPeer, batch []msgInfo) {
		require.False(t, n.stopped)
		for _, msg := range batch {
			n.handleMsg(msg)
			// Parts and the commit quorum can advance the height before
			// the next sample, clearing the accepted proposal.
			if n == a && a.Round == 1 && a.Proposal != nil {
				require.True(t, a.Proposal.BlockID.Equals(r.y))
				r.headerA = 1
			}
		}
	}
	r.prevoteZero(t)
	sample(1)
	r.precommitZero(t)
	sample(2)
	sample(3)

	r.enterOne(t)
	for i, n := range peers {
		r.pcs[i] = n.Votes.Precommits(1)
	}
	require.Nil(t, c.ValidBlock)
	c.app.step(t, c.State, "", nil)
	batch := c.queueProposal(-1)
	r.y = c.Proposal.BlockID
	require.False(t, r.y.Equals(r.id))
	empty := len(c.ProposalBlock.Txs) == 0
	require.Equal(t, g == 1 && after == 2, empty)
	target := r.y
	if empty {
		target = types.BlockID{}
	}
	pv, pc := cmtproto.PrevoteType, cmtproto.PrecommitType
	c.prevote = c.signAt(pv, 1, target)
	sample(4)
	sample(5)
	deliver(b, batch)
	b.prevote = b.signAt(pv, 1, target)
	if route == 0 {
		deliver(a, batch)
	} else {
		a.expire(cstypes.RoundStepPropose)
	}
	a.prevote = a.signAt(pv, 1, r.id)
	sample(6)
	sample(7)

	precommit := func(n *recoveryPeer, id types.BlockID) {
		v := n.signAt(pc, 1, id)
		if v.BlockID.IsZero() {
			n.nilCommit = v
		} else {
			n.precommit = v
		}
	}
	b.deliver(c.prevote)
	c.deliver(b.prevote)
	precommit(b, target)
	precommit(c, target)
	a.deliver(b.prevote)
	a.deliver(c.prevote)
	if len(a.internalMsgQueue) > 0 {
		precommit(a, target)
	} else {
		require.Equal(t, cstypes.RoundStepPrevoteWait, a.Step)
	}
	sample(8)
	sample(9)
	// The same quorum may arrive before the wait timer, or after A has
	// signed and consumed a local vote. Do not drain an unscheduled timer.
	if route == 1 {
		deliver(a, batch)
	}
	if a.Step == cstypes.RoundStepPrevoteWait && route != 5 {
		a.expire(cstypes.RoundStepPrevoteWait)
		id := types.BlockID{}
		if a.ProposalBlock != nil {
			id = r.y
		}
		precommit(a, id)
	}
	if route == 2 {
		deliver(a, batch)
	}
	bPC, cPC := b.precommit, c.precommit
	if empty {
		bPC, cPC = b.nilCommit, c.nilCommit
	}
	if route < 6 {
		a.deliver(bPC)
	}
	a.deliver(cPC)
	if route == 5 {
		// The QC generated a signed nil, still outside A's VoteSet.
		a.nilCommit = a.vote(pc, 1, types.BlockID{})
		require.Nil(t, r.pcs[0].GetByAddress(a.key.Key.Address))
	}
	b.deliver(cPC)
	c.deliver(bPC)
	for i, n := range peers {
		id, ok := r.pcs[i].TwoThirdsMajority()
		if n == a && route >= 6 {
			require.False(t, ok)
			require.True(t, a.TriggeredTimeoutPrecommit)
			require.True(t, r.pcs[i].HasTwoThirdsAny())
			require.Equal(t, a.nilCommit, r.pcs[i].GetByAddress(a.key.Key.Address))
			require.Nil(t, r.pcs[i].GetByAddress(b.key.Key.Address))
			require.Equal(t, cPC, r.pcs[i].GetByAddress(c.key.Key.Address))
			continue
		}
		require.True(t, ok)
		require.True(t, id.Equals(target))
		if empty {
			require.True(t, n.TriggeredTimeoutPrecommit)
			require.Equal(t, n.contested-1, n.stored().LastBlockHeight)
		}
	}
	sample(10)
	if stop == 1 {
		halt(0)
	}
	sample(11)
	if route == 3 && !a.stopped {
		deliver(a, batch[:1])
	}
	var held []msgInfo
	if route >= 6 && !a.stopped {
		held = r.enterTwo(t, route)
		a.deliver(bPC)
		require.Equal(t, int32(2), a.Round)
		require.Equal(t, int32(1), a.CommitRound)
		require.Equal(t, cstypes.RoundStepCommit, a.Step)
		require.Nil(t, a.ProposalBlock)
		require.True(t, a.ProposalBlockParts.HasHeader(r.y.PartSetHeader))
	}
	sample(12)
	if stop == 2 {
		halt(0)
	}
	if route >= 3 && !empty && !a.stopped {
		deliver(a, batch[1:])
		if len(held) > 0 {
			// Once Y has applied, A's old proposal for X is obsolete.
			require.Equal(t, a.contested+1, a.Height)
			deliver(a, held)
			require.Equal(t, a.contested+1, a.Height)
			require.Nil(t, a.Proposal)
			require.Nil(t, a.ProposalBlock)
		}
	}
	sample(13)
	for i, n := range peers {
		if n.stopped {
			continue
		}
		if g == 1 {
			halt(i)
		} else {
			reply, err := n.wire.Echo(t.Context(), "poll")
			require.NoError(t, err)
			require.Equal(t, "ready", reply.Message)
		}
	}
	sample(14)
	if next == nil {
		for _, n := range peers {
			n.checkReopened()
		}
	}
	out, err := json.Marshal(views)
	require.NoError(t, err)
	fmt.Println("ETNA-VIEWS " + string(out))
	out, err = json.Marshal(rows)
	require.NoError(t, err)
	fmt.Println("ETNA " + string(out))
	if next != nil {
		next(t, &r, *in.Arrival)
	}
}
