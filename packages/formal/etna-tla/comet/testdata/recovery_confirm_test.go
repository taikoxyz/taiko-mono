package consensus

import (
	"encoding/json"
	"fmt"
	"testing"

	cstypes "github.com/cometbft/cometbft/consensus/types"
	cmtproto "github.com/cometbft/cometbft/proto/tendermint/types"
	"github.com/cometbft/cometbft/types"
	"github.com/stretchr/testify/require"
)

func TestEtnaRecoveryConfirm(t *testing.T) {
	runRecoveryFresh(t, confirmRecovery)
}

// A's signed vote, each peer's seen commit, C's mutable LastCommit and the
// commit embedded in the next block are distinct observations.
type confirmTrace struct {
	peers                     []*recoveryPeer
	index                     int32
	signed, lastA             *types.Vote
	seen                      [3]*types.Commit
	votes, commits            [3]*types.Vote
	delivered, reopened, miss int64
	el                        []byte
}

func (r *confirmTrace) checkHeader(t *testing.T, n *recoveryPeer) {
	t.Helper()
	miss, el := n.wire.checkedHeader(t, 0)
	if r.el == nil {
		r.miss, r.el = miss, el
	}
	require.Equal(t, r.miss, miss)
	require.Equal(t, r.el, el)
}

// After reopen the old executor is gone. Read the canonical block, both
// commits and the app hash from fresh store handles at the same paths.
func (r *confirmTrace) sample(t *testing.T, step int64) []int64 {
	t.Helper()
	a, c := r.peers[0], r.peers[2]
	var memory, prepare, embedded, processed, process, votes, commits, applied, finalize, canonical, seen7 int64
	var seen6 [3]int64
	var block *types.Block
	if c.State != nil && c.Height == 7 {
		require.Equal(t, int64(6), c.LastCommit.GetHeight())
		v := c.LastCommit.GetByAddress(a.key.Key.Address)
		if v != nil {
			require.Equal(t, r.signed, v)
		}
		memory = int64(v.CommitSig().BlockIDFlag)
		block = c.ProposalBlock
	} else {
		block = c.stores.blocks.LoadBlock(7)
		require.NotNil(t, block)
	}
	// enterPropose creates the block and signs its proposal at step 3.
	// C first reassembles it from its own proposal and parts at step 5.
	if req := c.wire.prepare; req != nil && req.Height == 7 {
		prepare = int64(req.LocalLastCommit.Votes[r.index].BlockIdFlag)
	}
	if block != nil {
		embedded = int64(block.LastCommit.Signatures[r.index].BlockIDFlag)
		local := c.wire.prepare.LocalLastCommit
		require.Equal(t, embedded, prepare)
		require.Equal(t, block.LastCommit.Round, local.Round)
		for j, sig := range block.LastCommit.Signatures {
			require.Equal(t, cmtproto.BlockIDFlag(sig.BlockIDFlag), local.Votes[j].BlockIdFlag)
		}
	}
	for i, n := range r.peers {
		bit := int64(1) << i
		st, err := n.stores.states.Load()
		require.NoError(t, err)
		store := n.stores.blocks
		prior := store.LoadSeenCommit(6)
		require.Equal(t, r.seen[i].ToProto(), prior.ToProto())
		seen6[i] = int64(prior.Signatures[r.index].BlockIDFlag)
		if req := n.app.process; req.Height == 7 {
			processed |= bit
			require.Equal(t, []byte(block.Hash()), req.Hash)
			require.Equal(t, block.Txs.ToSliceOfBytes(), req.Txs)
			info := req.ProposedLastCommit
			process = int64(info.Votes[r.index].BlockIdFlag)
			require.Equal(t, embedded, process)
			require.Equal(t, block.LastCommit.Round, info.Round)
			for j, v := range c.wire.prepare.LocalLastCommit.Votes {
				require.Equal(t, v.Validator, info.Votes[j].Validator)
				require.Equal(t, v.BlockIdFlag, info.Votes[j].BlockIdFlag)
			}
		}
		if r.votes[i] != nil {
			votes |= bit
		}
		if r.commits[i] != nil {
			commits |= bit
		}
		if n == a && r.votes[i] == nil {
			a.checkLast(r.lastA)
		} else if n.State != nil && r.votes[i] != nil {
			last := r.votes[i]
			if r.commits[i] != nil {
				last = r.commits[i]
			}
			n.checkLast(last)
		}
		confirmed := store.LoadBlockCommit(6)
		seen := store.LoadSeenCommit(7)
		require.Nil(t, store.LoadBlockCommit(7))
		if st.LastBlockHeight == 6 {
			require.Nil(t, confirmed)
			require.Nil(t, seen)
			require.Nil(t, store.LoadBlock(7))
			continue
		}
		require.Equal(t, int64(7), st.LastBlockHeight)
		applied |= bit
		require.Equal(t, r.el, st.AppHash)
		require.Equal(t, int64(7), n.app.finalize.Height)
		require.Equal(t, n.app.process.Hash, n.app.finalize.Hash)
		require.Equal(t, n.app.process.Txs, n.app.finalize.Txs)
		require.Equal(t, n.app.process.ProposedLastCommit, n.app.finalize.DecidedLastCommit)
		finalize = int64(n.app.finalize.DecidedLastCommit.Votes[r.index].BlockIdFlag)
		require.Equal(t, embedded, finalize)
		stored := store.LoadBlock(7)
		require.True(t, stored.HashesTo(st.LastBlockID.Hash))
		require.True(t, stored.HashesTo(block.Hash()))
		require.Equal(t, block.LastCommit.ToProto(), stored.LastCommit.ToProto())
		require.Equal(t, block.LastCommit.ToProto(), confirmed.ToProto())
		canonical = int64(confirmed.Signatures[r.index].BlockIDFlag)
		require.NotNil(t, seen)
		require.Zero(t, seen.Round)
		require.NoError(t, st.LastValidators.VerifyCommit(st.ChainID, st.LastBlockID, 7, seen))
		seen7 |= bit
	}
	return []int64{step, int64(r.signed.CommitSig().BlockIDFlag), seen6[0], seen6[1], seen6[2],
		r.delivered, memory, prepare, embedded, processed, process, votes, commits, applied,
		finalize, canonical, seen7, r.reopened, r.miss}
}

// Select once at NewHeight, even when the message will be delayed or dropped.
func (r *confirmTrace) pickPriorVote(t *testing.T) *types.Vote {
	t.Helper()
	a, c := r.peers[0], r.peers[2]
	require.Equal(t, int64(6), r.signed.Height)
	require.Equal(t, int32(1), r.signed.Round)
	require.Equal(t, cmtproto.PrecommitType, r.signed.Type)
	prior := a.LastCommit.GetByAddress(a.key.Key.Address)
	require.Equal(t, r.seen[0].Signatures[r.index], prior.CommitSig())
	if prior == nil {
		// Route 5 held A's own nil outside the vote set through application.
		require.Equal(t, a.nilCommit, r.signed)
		a.deliver(r.signed)
	}
	require.Equal(t, int64(7), a.Height)
	require.Equal(t, cstypes.RoundStepNewHeight, a.Step)
	require.Equal(t, r.signed, a.LastCommit.GetByAddress(a.key.Key.Address))
	require.Equal(t, r.seen[0].ToProto(), a.stores.blocks.LoadSeenCommit(6).ToProto())
	a.checkLast(r.lastA)

	msg, err := MsgFromProto(makeRoundStepMessage(c.GetRoundState()))
	require.NoError(t, err)
	ps := NewPeerState(nil)
	ps.ApplyNewRoundStepMessage(msg.(*NewRoundStepMessage))
	ps.EnsureVoteBitArrays(c.LastCommit.GetHeight(), c.LastCommit.Size())
	for _, n := range r.peers[1:] {
		v := c.LastCommit.GetByAddress(n.key.Key.Address)
		require.Equal(t, n.precommit, v)
		ps.SetHasVote(v)
	}
	view := ps.GetRoundState()
	require.Equal(t, a.Height, view.Height)
	require.Equal(t, cstypes.RoundStepNewHeight, view.Step)
	require.Equal(t, c.LastCommit.BitArray().Bytes(), view.LastCommit.Bytes())
	picked := pickVoteCurrentHeight(a.Logger, a.GetRoundState(), view, ps)
	require.Equal(t, r.signed, picked)
	data, err := picked.ToProto().Marshal()
	require.NoError(t, err)
	var wire cmtproto.Vote
	require.NoError(t, wire.Unmarshal(data))
	queued, err := types.VoteFromProto(&wire)
	require.NoError(t, err)
	require.Equal(t, picked, queued)
	return queued
}

func confirmRecovery(t *testing.T, fresh *freshTrace, arrival int64) {
	t.Helper()
	peers := fresh.peers
	a, c := peers[0], peers[2]
	parent := c.stored()
	idx, _ := parent.LastValidators.GetByAddress(a.key.Key.Address)
	r := confirmTrace{peers: peers, index: idx, signed: a.precommit}
	if r.signed == nil {
		r.signed = a.nilCommit
	}
	require.NotNil(t, r.signed)
	r.lastA = r.signed
	if v := fresh.voteTwo; v != nil {
		// FilePV has advanced past the precommit A can still gossip.
		require.Equal(t, int64(6), v.Height)
		require.Equal(t, int32(2), v.Round)
		require.Equal(t, cmtproto.PrevoteType, v.Type)
		require.True(t, v.BlockID.IsZero() || v.BlockID.Equals(fresh.id))
		require.NoError(t, v.Verify(parent.ChainID, a.key.Key.PubKey))
		require.Equal(t, r.signed, a.stores.blocks.LoadSeenCommit(6).GetVote(idx))
		r.lastA = v
	}
	a.checkLast(r.lastA)
	require.NoError(t, r.signed.Verify(parent.ChainID, a.key.Key.PubKey))
	for i, n := range peers {
		require.Equal(t, int64(7), n.Height)
		require.Equal(t, cstypes.RoundStepNewHeight, n.Step)
		require.Equal(t, c.key.Key.Address, n.Validators.GetProposer().Address)
		r.seen[i] = n.stores.blocks.LoadSeenCommit(6)
		require.NoError(t, parent.LastValidators.VerifyCommit(parent.ChainID, parent.LastBlockID, 6, r.seen[i]))
	}
	var rows [][]int64
	sample := func(step int64) { rows = append(rows, r.sample(t, step)) }
	require.Nil(t, c.LastCommit.GetByAddress(a.key.Key.Address))
	sample(1)
	queued := r.pickPriorVote(t)
	deliver := func(step cstypes.RoundStepType) {
		require.Equal(t, int64(7), c.Height)
		require.Equal(t, step, c.Step)
		require.Nil(t, c.LastCommit.GetByAddress(a.key.Key.Address))
		c.deliver(queued)
		require.Equal(t, int64(7), c.Height)
		require.Equal(t, step, c.Step)
		if step == cstypes.RoundStepNewHeight {
			require.Equal(t, queued, c.LastCommit.GetByAddress(a.key.Key.Address))
		} else {
			require.Nil(t, c.LastCommit.GetByAddress(a.key.Key.Address))
		}
		r.delivered = 1
	}
	if arrival == 1 {
		deliver(cstypes.RoundStepNewHeight)
	}
	sample(2)
	for _, n := range peers {
		n.startSuccessor(7)
	}
	sample(3)
	if arrival == 2 {
		deliver(cstypes.RoundStepPropose)
	}
	sample(4)

	signed := c.saved()
	c.app.step(t, c.State, "", nil)
	p, parts, block := c.Proposal, c.ProposalBlockParts, c.ProposalBlock
	require.Equal(t, p.Signature, []byte(signed.Signature))
	require.True(t, c.key.Key.PubKey.VerifySignature(types.ProposalSignBytes(parent.ChainID, p.ToProto()), p.Signature))
	require.Equal(t, int64(7), block.Height)
	require.Equal(t, c.key.Key.Address, block.ProposerAddress)
	require.True(t, block.LastBlockID.Equals(parent.LastBlockID))
	require.NoError(t, parent.LastValidators.VerifyCommit(parent.ChainID, parent.LastBlockID, 6, block.LastCommit))
	require.Equal(t, c.LastCommit.MakeExtendedCommit(parent.ConsensusParams.ABCI).ToCommit().ToProto(), block.LastCommit.ToProto())
	for j, v := range parent.LastValidators.Validators {
		require.Equal(t, types.TM2PB.Validator(v), c.wire.prepare.LocalLastCommit.Votes[j].Validator)
	}
	id := p.BlockID
	require.True(t, block.HashesTo(id.Hash))
	require.True(t, parts.HasHeader(id.PartSetHeader))
	r.votes[2] = c.sign(cmtproto.PrevoteType, id)
	r.checkHeader(t, c)
	sample(5)
	for i, n := range peers[:2] {
		n.handleMsg(msgInfo{Msg: &ProposalMessage{Proposal: p}, PeerID: "peer"})
		for j := 0; j < int(parts.Total()); j++ {
			n.handleMsg(msgInfo{Msg: &BlockPartMessage{Height: 7, Round: 0, Part: parts.GetPart(j)}, PeerID: "peer"})
		}
		r.votes[i] = n.sign(cmtproto.PrevoteType, id)
		r.checkHeader(t, n)
	}
	sample(6)
	for i, n := range peers {
		for j, v := range r.votes {
			if i != j {
				n.deliver(v)
			}
		}
		r.commits[i] = n.sign(cmtproto.PrecommitType, id)
	}
	sample(7)
	for i, n := range peers {
		local := n.Votes.Precommits(0)
		for j, v := range r.commits {
			if i != j && n.Height == 7 {
				n.deliver(v)
			}
		}
		require.Equal(t, int64(8), n.Height)
		require.Equal(t, local.MakeExtendedCommit(parent.ConsensusParams.ABCI).ToCommit().ToProto(), n.stores.blocks.LoadSeenCommit(7).ToProto())
		r.checkHeader(t, n)
	}
	sample(8)
	for i, n := range peers {
		before := n.stored()
		seen := n.stores.blocks.LoadSeenCommit(7)
		n.State = nil
		require.NoError(t, n.stores.close())
		n.stores.open(t)
		loaded, err := n.stores.states.Load()
		require.NoError(t, err)
		require.True(t, loaded.Equals(before))
		require.Equal(t, seen.ToProto(), n.stores.blocks.LoadSeenCommit(7).ToProto())
		r.reopened |= 1 << i
	}
	sample(9)
	out, err := json.Marshal(rows)
	require.NoError(t, err)
	fmt.Println("ETNA-CONFIRM " + string(out))
}
