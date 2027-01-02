package consensus

import (
	"testing"

	abci "github.com/cometbft/cometbft/abci/types"
	cstypes "github.com/cometbft/cometbft/consensus/types"
	cmtproto "github.com/cometbft/cometbft/proto/tendermint/types"
	sm "github.com/cometbft/cometbft/state"
	"github.com/cometbft/cometbft/types"
	"github.com/stretchr/testify/require"
)

// Preserve the actual messages and application results before B moves on.
type signedChild struct {
	proposal           *types.Proposal
	parts              *types.PartSet
	prevote, precommit *types.Vote
	miss               int64
	state              sm.State
	process            *abci.RequestProcessProposal
	finalize           *abci.RequestFinalizeBlock
}

func driveCatchUp(t *testing.T, in lateWireInput, a, b *lateNode, aw *lateWireApp, children []signedChild) [][15]int64 {
	t.Helper()
	require.Len(t, children, 2)
	end := b.stored()
	require.Equal(t, a.stored().LastBlockHeight+2, end.LastBlockHeight)
	// In order: both proposals, only the first, only the second, neither.
	cold := [2]bool{in.CatchUp >= 3, in.CatchUp == 2 || in.CatchUp == 4}
	var rows [][15]int64
	for j, child := range children {
		parent := a.stored()
		height := parent.LastBlockHeight + 1
		prop := child.proposal
		require.Equal(t, height, prop.Height)
		require.Zero(t, prop.Round)
		require.NoError(t, prop.ValidateBasic())
		require.True(t, b.key.Key.PubKey.VerifySignature(types.ProposalSignBytes(parent.ChainID, prop.ToProto()), prop.Signature))
		id := prop.BlockID
		require.True(t, child.parts.HasHeader(id.PartSetHeader))
		addr := a.key.Key.Address
		i, prev := parent.LastValidators.GetByAddress(addr)
		ai, av := parent.Validators.GetByAddress(addr)
		bi, bv := parent.Validators.GetByAddress(b.key.Key.Address)
		require.NotNil(t, prev)
		require.NotNil(t, av)
		require.NotNil(t, bv)
		saved := a.blockStore.LoadSeenCommit(parent.LastBlockHeight)
		peer := b.blockStore.LoadSeenCommit(height)
		require.NotNil(t, saved)
		require.NotNil(t, peer)
		require.Equal(t, saved.Signatures[i], a.LastCommit.GetByAddress(addr).CommitSig())
		require.Equal(t, types.BlockIDFlagAbsent, peer.Signatures[ai].BlockIDFlag)
		require.Equal(t, child.precommit.CommitSig(), peer.Signatures[bi])

		a.app.calls, a.app.process, a.app.finalize = nil, nil, nil
		var pv, pc *types.Vote
		miss := int64(3)
		checkHeader := func() {
			t.Helper()
			bitmap, hash := aw.checkedHeader(t, in.Profile)
			require.Equal(t, child.miss, bitmap)
			require.Equal(t, child.state.AppHash, hash)
			miss = bitmap
		}
		sample := func(event int64) {
			t.Helper()
			parentSeen := a.blockStore.LoadSeenCommit(parent.LastBlockHeight)
			require.Equal(t, saved, parentSeen)
			peerSeen := b.blockStore.LoadSeenCommit(height)
			require.Equal(t, peer, peerSeen)
			stopped := b.stored()
			require.True(t, end.Equals(stopped))
			var embedded, checked, prevote, precommit, seenA int64
			block := a.ProposalBlock
			if seen := a.blockStore.LoadSeenCommit(height); seen != nil {
				block = a.blockStore.LoadBlock(height)
				seenA = int64(seen.Signatures[ai].BlockIDFlag)
			}
			if block != nil {
				require.True(t, block.HashesTo(id.Hash))
				embedded = int64(block.LastCommit.Signatures[i].BlockIDFlag)
			}
			if a.app.process != nil {
				require.Equal(t, child.process, a.app.process)
				checked = 1
			}
			if pv != nil {
				prevote = int64(pv.CommitSig().BlockIDFlag)
			}
			if pc != nil {
				precommit = int64(pc.CommitSig().BlockIDFlag)
			}
			rows = append(rows, [15]int64{in.Profile, in.Route, in.CatchUp, event, height,
				a.stored().LastBlockHeight, stopped.LastBlockHeight, int64(parentSeen.Signatures[i].BlockIDFlag),
				embedded, miss, prevote, precommit, checked, seenA, int64(peerSeen.Signatures[ai].BlockIDFlag)})
		}
		sample(1)
		a.startSuccessor(height)
		parts := func() {
			t.Helper()
			for k := 0; k < int(child.parts.Total()); k++ {
				a.handleMsg(msgInfo{Msg: &BlockPartMessage{Height: height, Round: prop.Round, Part: child.parts.GetPart(k)}, PeerID: "peer"})
			}
		}
		if cold[j] {
			// Withhold the proposal and A's nil precommit. Only B's vote
			// is in the vote set when the last part completes the commit.
			a.deliver(child.precommit)
			require.Equal(t, cstypes.RoundStepCommit, a.Step)
			require.Nil(t, a.Proposal)
			require.Nil(t, a.ProposalBlock)
			require.True(t, a.ProposalBlockParts.HasHeader(id.PartSetHeader))
			pc = a.vote(cmtproto.PrecommitType, prop.Round, types.BlockID{})
			sample(3)
			parts()
			require.Equal(t, []string{"finalize", "commit"}, a.app.calls)
		} else {
			a.handleMsg(msgInfo{Msg: &ProposalMessage{Proposal: prop}, PeerID: "peer"})
			parts()
			pv = a.vote(cmtproto.PrevoteType, prop.Round, id)
			checkHeader()
			sample(2)
			a.deliver(pv)
			a.deliver(child.prevote)
			pc = a.vote(cmtproto.PrecommitType, prop.Round, id)
			sample(3)
			a.deliver(pc)
			a.deliver(child.precommit)
			require.Equal(t, []string{"process", "finalize", "commit"}, a.app.calls)
		}

		checkHeader()
		st := a.stored()
		require.True(t, child.state.Equals(st))
		require.Equal(t, child.finalize, a.app.finalize)
		require.Equal(t, cstypes.RoundStepNewHeight, a.Step)
		require.Empty(t, a.internalMsgQueue)
		seen := a.blockStore.LoadSeenCommit(height)
		require.NotNil(t, seen)
		require.NoError(t, st.LastValidators.VerifyCommit(st.ChainID, id, height, seen))
		require.Equal(t, seen.Signatures[ai], a.LastCommit.GetByAddress(addr).CommitSig())
		require.Equal(t, peer.Signatures[bi], seen.Signatures[bi])
		if cold[j] {
			require.Equal(t, types.BlockIDFlagAbsent, seen.Signatures[ai].BlockIDFlag)
		} else {
			require.Equal(t, pc.CommitSig(), seen.Signatures[ai])
		}
		stored := a.blockStore.LoadBlock(height)
		require.True(t, stored.HashesTo(id.Hash))
		require.Equal(t, b.blockStore.LoadBlock(height).LastCommit.ToProto(), stored.LastCommit.ToProto())
		require.Equal(t, stored.LastCommit.ToProto(), a.blockStore.LoadBlockCommit(parent.LastBlockHeight).ToProto())
		sample(4)
	}
	return rows
}
