package consensus

import (
	"encoding/json"
	"testing"

	cstypes "github.com/cometbft/cometbft/consensus/types"
	cmtproto "github.com/cometbft/cometbft/proto/tendermint/types"
	"github.com/cometbft/cometbft/types"
	"github.com/stretchr/testify/require"
)

// The stopped ticker retains requests even after a step is obsolete. Use
// only the NewHeight timeout scheduled by the successful application of Y.
func (n *lateNode) startSuccessor(height int64) {
	t := n.t
	t.Helper()
	ticks := n.timeoutTicker.(*timeoutTicker).tickChan
	for len(ticks) > 1 {
		require.Equal(t, height-1, (<-ticks).Height)
	}
	require.Equal(t, height, n.Height)
	require.Equal(t, cstypes.RoundStepNewHeight, n.Step)
	n.expire(cstypes.RoundStepNewHeight)
	require.Zero(t, n.Round)
	require.Equal(t, cstypes.RoundStepPropose, n.Step)
}

func (w *lateWireApp) checkedHeader(t *testing.T, profile int64) (int64, []byte) {
	t.Helper()
	echo, err := w.Echo(t.Context(), "header")
	require.NoError(t, err)
	var header struct {
		Miss *int64
		Hash []byte
	}
	require.NoError(t, json.Unmarshal([]byte(echo.Message), &header))
	require.NotNil(t, header.Miss)
	allowed := [][]int64{{0, 1}, {0, 1}, {0, 2}, {0}}
	require.Contains(t, allowed[profile], *header.Miss)
	require.Len(t, header.Hash, 32)
	return *header.Miss, header.Hash
}

type childStep struct {
	height, embedded, miss, prevotes, precommits, seen int64
}

type aheadTrace struct {
	sample   func(int64, childStep)
	children []signedChild
}

// When A is blocked, only B runs. Otherwise the original round-one
// precommit, including the nil vote on the parts-only route, is available.
func driveSuccessor(t *testing.T, in lateWireInput, a, b *lateNode, aw, bw *lateWireApp,
	ahead *aheadTrace) [][]int64 {
	t.Helper()
	addr := a.key.Key.Address
	parent := b.stored()
	height := parent.LastBlockHeight + 1
	ai, av := parent.Validators.GetByAddress(addr)
	bi, bv := parent.Validators.GetByAddress(b.key.Key.Address)
	require.NotNil(t, av)
	require.NotNil(t, bv)
	require.Equal(t, int64(1), av.VotingPower)
	solo := bv.VotingPower > parent.Validators.TotalVotingPower()*2/3
	i, val := parent.LastValidators.GetByAddress(addr)
	require.NotNil(t, val)
	var delivery int64
	var savedA *types.Commit
	if ahead == nil {
		delivery = *in.Delivery
		require.NotNil(t, a.roundOnePrecommit)
		require.Equal(t, i, a.roundOnePrecommit.ValidatorIndex)
		savedA = a.blockStore.LoadSeenCommit(parent.LastBlockHeight)
		a.app.calls = nil
	} else {
		require.True(t, solo)
		require.Equal(t, b.key.Key.Address, parent.Validators.GetProposer().Address)
		require.Nil(t, b.LastCommit.GetByAddress(addr))
	}
	savedB := b.blockStore.LoadSeenCommit(parent.LastBlockHeight)
	b.app.calls = nil
	var rows [][]int64
	var prevotes, precommits int64
	var el []byte
	miss := int64(2)
	if in.Profile != 0 {
		miss = 3
	}
	seenFlag := func(n *lateNode) int64 {
		t.Helper()
		seen := n.blockStore.LoadSeenCommit(height)
		if seen == nil {
			require.Equal(t, parent.LastBlockHeight, n.stored().LastBlockHeight)
			return 0
		}
		require.Equal(t, height, n.stored().LastBlockHeight)
		return int64(seen.Signatures[ai].BlockIDFlag)
	}
	sample := func(event int64) {
		t.Helper()
		sb := b.blockStore.LoadSeenCommit(parent.LastBlockHeight)
		require.Equal(t, savedB, sb)
		var local, embedded int64
		block := b.ProposalBlock
		if b.LastCommit.GetHeight() == parent.LastBlockHeight {
			local = int64(b.LastCommit.GetByAddress(addr).CommitSig().BlockIDFlag)
		} else {
			require.Equal(t, height, b.LastCommit.GetHeight())
			block = b.blockStore.LoadBlock(height)
			require.NotNil(t, block)
		}
		if block != nil {
			require.Equal(t, height, block.Height)
			embedded = int64(block.LastCommit.Signatures[i].BlockIDFlag)
		}
		if ahead != nil {
			require.NotNil(t, block)
			require.Equal(t, int64(types.BlockIDFlagAbsent), embedded)
			events := map[int64]int64{3: 8, 5: 9, 7: 10}
			require.Contains(t, events, event)
			ahead.sample(events[event], childStep{block.Height, embedded, miss, prevotes, precommits, seenFlag(b)})
			return
		}
		sa := a.blockStore.LoadSeenCommit(parent.LastBlockHeight)
		require.Equal(t, savedA, sa)
		row := []int64{in.Mode, in.Route, delivery, event,
			int64(sa.Signatures[i].BlockIDFlag), int64(sb.Signatures[i].BlockIDFlag),
			local, embedded, miss, prevotes, precommits, b.stored().LastBlockHeight, a.stored().LastBlockHeight}
		if in.Profile != 0 {
			row = append([]int64{in.Profile}, row...)
			row = append(row, bv.VotingPower, seenFlag(b), seenFlag(a))
		}
		rows = append(rows, row)
	}
	if ahead == nil {
		sample(1)
		if delivery == 1 {
			b.deliver(a.roundOnePrecommit)
			require.Equal(t, a.roundOnePrecommit, b.LastCommit.GetByAddress(addr))
			sample(2)
		}
		a.startSuccessor(height)
	}
	b.startSuccessor(height)
	b.app.step(t, b.State, "", nil)
	proposal, parts, block := b.Proposal, b.ProposalBlockParts, b.ProposalBlock
	require.NotNil(t, block)
	id := proposal.BlockID
	require.True(t, block.HashesTo(id.Hash))
	require.Equal(t, b.key.Key.Address, block.ProposerAddress)
	if ahead != nil {
		require.Equal(t, savedB.ToProto(), block.LastCommit.ToProto())
	}
	require.NoError(t, parent.LastValidators.VerifyCommit(parent.ChainID, parent.LastBlockID, parent.LastBlockHeight, block.LastCommit))
	require.Equal(t, b.LastCommit.GetByAddress(addr).CommitSig(), block.LastCommit.Signatures[i])
	require.Equal(t, height, bw.prepare.Height)
	local := bw.prepare.LocalLastCommit
	require.Equal(t, block.LastCommit.Round, local.Round)
	require.Len(t, local.Votes, parent.LastValidators.Size())
	for j, validator := range parent.LastValidators.Validators {
		require.Equal(t, types.TM2PB.Validator(validator), local.Votes[j].Validator)
		require.Equal(t, cmtproto.BlockIDFlag(block.LastCommit.Signatures[j].BlockIDFlag), local.Votes[j].BlockIdFlag)
	}
	prevote := func(n *lateNode, wire *lateWireApp, bit int64) *types.Vote {
		t.Helper()
		v := n.vote(cmtproto.PrevoteType, 0, id)
		prevotes |= bit
		req := n.app.process
		require.Equal(t, height, req.Height)
		require.Equal(t, []byte(id.Hash), req.Hash)
		require.Equal(t, block.Txs.ToSliceOfBytes(), req.Txs)
		info := req.ProposedLastCommit
		require.Equal(t, local.Round, info.Round)
		require.Len(t, info.Votes, len(local.Votes))
		for j, vote := range local.Votes {
			require.Equal(t, vote.Validator, info.Votes[j].Validator)
			require.Equal(t, vote.BlockIdFlag, info.Votes[j].BlockIdFlag)
		}
		bitmap, hash := wire.checkedHeader(t, in.Profile)
		if n == b {
			miss, el = bitmap, hash
		} else {
			require.Equal(t, miss, bitmap)
			require.Equal(t, el, hash)
		}
		return v
	}
	bPV := prevote(b, bw, 2)
	sample(3)
	if delivery == 2 {
		b.deliver(a.roundOnePrecommit)
		require.Nil(t, b.LastCommit.GetByAddress(addr))
		sample(2)
	}
	// Give B its own vote before sending the proposal to A only if B
	// alone can form a quorum. Otherwise both prevotes are required.
	var aPV, bPC, aPC *types.Vote
	precommit := func(n *lateNode, bit int64) *types.Vote {
		t.Helper()
		n.deliver(bPV)
		require.Equal(t, solo, n.Votes.Prevotes(0).HasTwoThirdsMajority())
		if !solo {
			require.Equal(t, cstypes.RoundStepPrevote, n.Step)
			require.Empty(t, n.internalMsgQueue)
			n.deliver(aPV)
		}
		v := n.vote(cmtproto.PrecommitType, 0, id)
		precommits |= bit
		return v
	}
	if solo {
		bPC = precommit(b, 2)
		sample(5)
	}
	if ahead == nil {
		a.handleMsg(msgInfo{Msg: &ProposalMessage{Proposal: proposal}, PeerID: "peer"})
		for j := 0; j < int(parts.Total()); j++ {
			a.handleMsg(msgInfo{Msg: &BlockPartMessage{Height: height, Round: 0, Part: parts.GetPart(j)}, PeerID: "peer"})
		}
		aPV = prevote(a, aw, 1)
		sample(4)
		if !solo {
			bPC = precommit(b, 2)
			sample(5)
		}
		aPC = precommit(a, 1)
		sample(6)
	}
	apply := func(n *lateNode) {
		t.Helper()
		if solo {
			// B decides without A. A processes its own precommit first.
			if n == a {
				n.deliver(aPC)
				require.Equal(t, parent.LastBlockHeight, n.stored().LastBlockHeight)
			}
			n.deliver(bPC)
		} else {
			n.deliver(bPC)
			require.Equal(t, parent.LastBlockHeight, n.stored().LastBlockHeight)
			n.deliver(aPC)
		}
		st := n.stored()
		require.Equal(t, height, st.LastBlockHeight)
		require.True(t, st.LastBlockID.Equals(id))
		require.Equal(t, el, st.AppHash)
		require.Equal(t, parent.Validators.Hash(), st.LastValidators.Hash())
		require.Equal(t, parent.NextValidators.Hash(), st.Validators.Hash())
		if in.Profile != 0 {
			require.Equal(t, in.Current, st.NextValidators.Hash())
			require.Equal(t, parent.LastHeightValidatorsChanged, st.LastHeightValidatorsChanged)
		}
		seen := n.blockStore.LoadSeenCommit(height)
		require.NotNil(t, seen)
		require.Zero(t, seen.Round)
		require.NoError(t, st.LastValidators.VerifyCommit(st.ChainID, id, height, seen))
		require.Equal(t, bPC.CommitSig(), seen.Signatures[bi])
		if solo && n == b {
			require.Equal(t, types.BlockIDFlagAbsent, seen.Signatures[ai].BlockIDFlag)
		} else {
			require.Equal(t, aPC.CommitSig(), seen.Signatures[ai])
		}
		stored := n.blockStore.LoadBlock(height)
		require.True(t, stored.HashesTo(id.Hash))
		require.Equal(t, block.LastCommit.ToProto(), stored.LastCommit.ToProto())
		require.Equal(t, block.LastCommit.ToProto(), n.blockStore.LoadBlockCommit(parent.LastBlockHeight).ToProto())
		req := n.app.finalize
		require.Equal(t, height, req.Height)
		require.Equal(t, []byte(id.Hash), req.Hash)
		require.Equal(t, n.app.process.Txs, req.Txs)
		require.Equal(t, n.app.process.ProposedLastCommit, req.DecidedLastCommit)
	}
	apply(b)
	require.Equal(t, []string{"prepare", "process", "finalize", "commit"}, b.app.calls)
	sample(7)
	if ahead != nil {
		if in.CatchUp != 0 {
			ahead.children = append(ahead.children, signedChild{
				proposal: proposal, parts: parts, prevote: bPV, precommit: bPC, miss: miss,
				state: b.stored(), process: b.app.process, finalize: b.app.finalize,
			})
		}
		return nil
	}
	apply(a)
	require.Equal(t, []string{"process", "finalize", "commit"}, a.app.calls)
	require.Equal(t, b.stored().AppHash, a.stored().AppHash)
	sample(8)
	return rows
}
