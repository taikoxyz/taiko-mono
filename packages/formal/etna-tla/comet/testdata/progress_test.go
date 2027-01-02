package consensus

import (
	"encoding/json"
	"testing"

	cstypes "github.com/cometbft/cometbft/consensus/types"
	cmtproto "github.com/cometbft/cometbft/proto/tendermint/types"
	"github.com/cometbft/cometbft/rpc/core/types"
	sm "github.com/cometbft/cometbft/state"
	"github.com/cometbft/cometbft/types"
	"github.com/stretchr/testify/require"
)

type progressView struct {
	Height, Checkpoint, Included, Finalized, Target, Ready, Miss int64
	Hash                                                         []byte
}

func (w *lateWireApp) progressEcho(t *testing.T, command string, height int64) progressView {
	t.Helper()
	echo, err := w.Echo(t.Context(), "progress/"+command)
	require.NoError(t, err)
	view := progressView{Miss: -1, Ready: -1, Target: -1}
	require.NoError(t, json.Unmarshal([]byte(echo.Message), &view))
	require.Equal(t, height-4, view.Included)
	require.LessOrEqual(t, view.Checkpoint, view.Finalized)
	require.LessOrEqual(t, view.Finalized, view.Included)
	if command == "reopen" {
		require.Zero(t, view.Target)
	} else {
		// The worker can still be at 128 after the application advances.
		require.GreaterOrEqual(t, view.Target, int64(128))
	}
	require.LessOrEqual(t, view.Target, view.Finalized)
	require.Contains(t, []int64{0, 1}, view.Ready)
	return view
}

// Ask only for an unsigned candidate. The real NewHeight timeout is still
// pending and must be the one that starts this round after finality.
func progressPlaceholder(t *testing.T, proposer, peer *lateNode) {
	t.Helper()
	parent := proposer.stored()
	addr := proposer.key.Key.Address
	require.Equal(t, addr, parent.Validators.GetProposer().Address)
	signed, idle := proposer.saved(), peer.saved()
	seen := proposer.blockStore.LoadSeenCommit(parent.LastBlockHeight)
	require.NotNil(t, seen)
	block, err := proposer.createProposalBlock(t.Context())
	require.NoError(t, err)
	require.NotNil(t, block)
	require.Equal(t, parent.LastBlockHeight+1, block.Height)
	require.Equal(t, addr, block.ProposerAddress)
	require.Empty(t, block.Txs)
	require.Equal(t, seen.ToProto(), block.LastCommit.ToProto())
	require.Equal(t, []string{"prepare"}, proposer.app.calls)
	require.Empty(t, peer.app.calls)
	require.Equal(t, signed, proposer.saved())
	require.Equal(t, signed, proposer.key.LastSignState)
	require.Equal(t, idle, peer.saved())
	require.Equal(t, idle, peer.key.LastSignState)
	require.Equal(t, seen, proposer.blockStore.LoadSeenCommit(parent.LastBlockHeight))
	for _, n := range []*lateNode{proposer, peer} {
		require.True(t, parent.Equals(n.stored()))
		require.True(t, parent.Equals(n.state))
		require.Equal(t, parent.LastBlockHeight, n.blockStore.Height())
		require.Equal(t, cstypes.RoundStepNewHeight, n.Step)
		require.Zero(t, n.Round)
		require.Nil(t, n.Proposal)
		require.Empty(t, n.internalMsgQueue)
	}
}

type commitReader func(sm.BlockStore, int64) (*coretypes.ResultCommit, error)

func driveProgress(t *testing.T, in lateWireInput, a, b *lateNode, aw, bw *lateWireApp, readCommit commitReader) [][]int64 {
	t.Helper()
	var rows [][]int64
	seen133 := make(map[*lateNode]*types.Commit)
	var walPath string
	var held *types.Vote
	var confirmed133 *types.Commit
	var id133 types.BlockID
	base := a.stored()
	index, member := base.Validators.GetByAddress(a.key.Key.Address)
	require.NotNil(t, member)
	// Query one fixed height as it moves from future to tip to confirmed.
	// In particular, a late vote can change B's live set while RPC still
	// returns the original locally saved commit.
	rpc133 := func(n *lateNode, applied int64) (int64, int64) {
		t.Helper()
		blocks := n.stores.blocks
		if n.State != nil {
			require.Same(t, n.blockStore, blocks)
		}
		require.Equal(t, applied, blocks.Height())
		result, err := readCommit(blocks, 133)
		if applied < 133 {
			require.Nil(t, result)
			require.EqualError(t, err, "height 133 must be less than or equal to the current blockchain height 132")
			return 0, 0
		}
		require.NoError(t, err)
		require.NotNil(t, result)
		require.NoError(t, result.SignedHeader.ValidateBasic(base.ChainID))
		require.Equal(t, int64(133), result.Height)
		require.Equal(t, id133.Hash, result.Header.Hash())
		require.Equal(t, blocks.LoadBlock(133).Header.ToProto(), result.Header.ToProto())
		require.NoError(t, base.Validators.VerifyCommit(base.ChainID, id133, 133, result.Commit))
		require.Equal(t, seen133[n].ToProto(), blocks.LoadSeenCommit(133).ToProto())
		require.Equal(t, applied > 133, result.CanonicalCommit)
		var canonical int64
		if result.CanonicalCommit {
			canonical = 1
			require.Equal(t, confirmed133.ToProto(), result.Commit.ToProto())
			require.Equal(t, blocks.LoadBlockCommit(133).ToProto(), result.Commit.ToProto())
		} else {
			require.Nil(t, blocks.LoadBlockCommit(133))
			require.Equal(t, seen133[n].ToProto(), result.Commit.ToProto())
		}
		return int64(result.Commit.Signatures[index].BlockIDFlag), canonical
	}
	for height := int64(133); height <= 134; height++ {
		parent := a.stored()
		require.Equal(t, height-1, parent.LastBlockHeight)
		require.True(t, parent.Equals(b.stored()))
		proposer, peer, pw, rw, bit := a, b, aw, bw, int64(1)
		if height == 134 {
			proposer, peer, pw, rw, bit = b, a, bw, aw, 2
		}
		addr := proposer.key.Key.Address
		i, prev := parent.LastValidators.GetByAddress(a.key.Key.Address)
		require.NotNil(t, prev)
		ai, av := parent.Validators.GetByAddress(a.key.Key.Address)
		bi, bv := parent.Validators.GetByAddress(b.key.Key.Address)
		require.NotNil(t, av)
		require.NotNil(t, bv)
		require.Equal(t, int64(1), av.VotingPower)
		require.Equal(t, int64(3), bv.VotingPower)
		saved := proposer.blockStore.LoadSeenCommit(height - 1)
		require.NotNil(t, saved)
		if height == 134 {
			require.Equal(t, seen133[b].ToProto(), saved.ToProto())
			if in.Progress >= 3 {
				require.NotEqual(t, seen133[a].Signatures[i], saved.Signatures[i])
			} else {
				require.Equal(t, seen133[a].ToProto(), saved.ToProto())
			}
		}
		for _, w := range []*lateWireApp{aw, bw} {
			w.log.calls, w.log.process, w.log.finalize, w.prepare = nil, nil, nil, nil
			w.progressEcho(t, "include", height)
		}
		var embedded, prevotes, precommits int64
		var hash []byte
		miss := int64(3)
		observe := func(n *lateNode, view progressView) int64 {
			t.Helper()
			var state sm.State
			if n.State != nil {
				state = n.stored()
			} else {
				var err error
				state, err = n.stores.states.Load()
				require.NoError(t, err)
			}
			require.Equal(t, state.LastBlockHeight, view.Height)
			if n.app.process == nil {
				require.Equal(t, int64(3), view.Miss)
				require.Empty(t, view.Hash)
			} else {
				require.Contains(t, []int64{0, 1, 2}, view.Miss)
				require.Len(t, view.Hash, 32)
				if hash == nil {
					hash, miss = view.Hash, view.Miss
				}
				require.Equal(t, hash, view.Hash)
				require.Equal(t, miss, view.Miss)
			}
			seen := n.stores.blocks.LoadSeenCommit(height)
			if seen == nil {
				require.Equal(t, height-1, view.Height)
				return 0
			}
			require.Equal(t, height, view.Height)
			require.Equal(t, hash, state.AppHash)
			return int64(seen.Signatures[ai].BlockIDFlag)
		}
		record := func(event int64, left, right progressView) {
			t.Helper()
			require.NotNil(t, a.State)
			require.Equal(t, event >= 14 && event <= 16, b.State == nil)
			sa, sb := observe(a, left), observe(b, right)
			var live int64
			if right.Height == 133 && b.State != nil {
				require.Equal(t, right.Height, b.LastCommit.GetHeight())
				live = int64(b.LastCommit.GetByAddress(a.key.Key.Address).CommitSig().BlockIDFlag)
			}
			rpcA, canonicalA := rpc133(a, left.Height)
			rpcB, canonicalB := rpc133(b, right.Height)
			rows = append(rows, []int64{in.Profile, in.Route, in.CatchUp, in.Progress, event, height, bit,
				left.Height, right.Height, left.Checkpoint, right.Checkpoint, left.Finalized, right.Finalized,
				left.Target, right.Target, left.Ready, right.Ready, embedded, miss, prevotes, precommits, sa, sb, live,
				rpcA, canonicalA, rpcB, canonicalB})
		}
		sample := func(event int64) {
			t.Helper()
			record(event, aw.progressEcho(t, "read", height), bw.progressEcho(t, "read", height))
		}
		deliverHeld := func(step cstypes.RoundStepType) {
			t.Helper()
			require.Equal(t, int64(134), b.Height)
			require.Equal(t, step, b.Step)
			require.NotNil(t, held)
			require.Equal(t, seen133[a].Signatures[i], held.CommitSig())
			require.Nil(t, b.LastCommit.GetByAddress(a.key.Key.Address))
			before, calls := b.saved(), len(b.app.calls)
			if in.Progress >= 7 {
				// The receive loop writes peer messages before handling them.
				mi := msgInfo{Msg: &VoteMessage{Vote: held}, PeerID: "peer"}
				require.NoError(t, b.wal.Write(mi))
				b.handleMsg(mi)
			} else {
				b.deliver(held)
			}
			if step == cstypes.RoundStepNewHeight {
				require.Equal(t, held, b.LastCommit.GetByAddress(a.key.Key.Address))
			} else {
				require.Nil(t, b.LastCommit.GetByAddress(a.key.Key.Address))
			}
			held = nil
			require.Equal(t, before, b.saved())
			require.Equal(t, step, b.Step)
			require.Len(t, b.app.calls, calls)
			require.Empty(t, b.internalMsgQueue)
			require.True(t, parent.Equals(b.stored()))
			require.Equal(t, seen133[b].ToProto(), b.blockStore.LoadSeenCommit(133).ToProto())
			require.Nil(t, b.blockStore.LoadBlockCommit(133))
			sample(11)
		}

		progressPlaceholder(t, proposer, peer)
		sample(1)
		expected := saved
		if height == 134 && (in.Progress == 5 || in.Progress >= 7) {
			// B can still add A's vote to its live set during NewHeight.
			vote := held
			deliverHeld(cstypes.RoundStepNewHeight)
			retain := in.Progress == 8 || in.Progress == 10
			if in.Progress >= 7 {
				var offline func(sm.State)
				if in.Progress >= 9 {
					offline = func(loaded sm.State) {
						b.coldProgress(bw, loaded, func(event int64, right progressView) {
							record(event, aw.progressEcho(t, "read", height), right)
						})
					}
				}
				b.replayProgress(walPath, vote, retain, sample, offline)
			}
			if in.Progress == 5 || retain {
				expected = seen133[a]
			}
		}
		late := height == 133 && in.Progress == 1
		pw.progressEcho(t, "final", height)
		if !late {
			rw.progressEcho(t, "final", height)
		}
		if in.Progress >= 2 {
			aw.progressEcho(t, "poll", height)
			bw.progressEcho(t, "poll", height)
		}
		proposer.startSuccessor(height)
		proposer.app.step(t, proposer.State, "", nil)
		prop, parts, block := proposer.Proposal, proposer.ProposalBlockParts, proposer.ProposalBlock
		require.NotNil(t, prop)
		require.NotNil(t, block)
		require.NoError(t, prop.ValidateBasic())
		require.True(t, proposer.key.Key.PubKey.VerifySignature(types.ProposalSignBytes(parent.ChainID, prop.ToProto()), prop.Signature))
		id := prop.BlockID
		require.True(t, block.HashesTo(id.Hash))
		require.Equal(t, addr, block.ProposerAddress)
		require.Len(t, block.Txs, 1)
		require.NotEmpty(t, block.Txs[0])
		require.Equal(t, expected.ToProto(), block.LastCommit.ToProto())
		require.NoError(t, parent.LastValidators.VerifyCommit(parent.ChainID, parent.LastBlockID, height-1, block.LastCommit))
		if height == 133 {
			id133 = id
		} else {
			confirmed133 = expected
		}
		embedded = int64(block.LastCommit.Signatures[i].BlockIDFlag)
		var bPV *types.Vote
		prevote := func(n *lateNode) {
			t.Helper()
			v := n.vote(cmtproto.PrevoteType, 0, id)
			if n == b {
				bPV = v
				prevotes |= 2
			} else {
				prevotes |= 1
			}
		}
		prevote(proposer)
		require.Equal(t, []string{"prepare", "prepare", "process"}, proposer.app.calls)
		require.Equal(t, block.Txs.ToSliceOfBytes(), proposer.app.process.Txs)
		require.Equal(t, []byte(id.Hash), proposer.app.process.Hash)
		local, proposed := pw.prepare.LocalLastCommit, proposer.app.process.ProposedLastCommit
		require.Equal(t, block.LastCommit.Round, local.Round)
		require.Equal(t, local.Round, proposed.Round)
		require.Len(t, local.Votes, parent.LastValidators.Size())
		require.Len(t, proposed.Votes, len(local.Votes))
		for j, val := range parent.LastValidators.Validators {
			require.Equal(t, types.TM2PB.Validator(val), local.Votes[j].Validator)
			require.Equal(t, cmtproto.BlockIDFlag(block.LastCommit.Signatures[j].BlockIDFlag), local.Votes[j].BlockIdFlag)
			require.Equal(t, local.Votes[j].Validator, proposed.Votes[j].Validator)
			require.Equal(t, local.Votes[j].BlockIdFlag, proposed.Votes[j].BlockIdFlag)
		}
		sample(2)
		if height == 134 && in.Progress == 6 {
			// The previous-height vote arrives after B signed its proposal and prevote.
			deliverHeld(cstypes.RoundStepPrevote)
			require.Equal(t, saved.ToProto(), block.LastCommit.ToProto())
			require.True(t, block.HashesTo(id.Hash))
		}

		if late {
			rw.progressEcho(t, "final", height)
		}
		peer.startSuccessor(height)
		peer.handleMsg(msgInfo{Msg: &ProposalMessage{Proposal: prop}, PeerID: "peer"})
		for j := 0; j < int(parts.Total()); j++ {
			peer.handleMsg(msgInfo{Msg: &BlockPartMessage{Height: height, Round: 0, Part: parts.GetPart(j)}, PeerID: "peer"})
		}
		prevote(peer)
		require.Equal(t, proposer.app.process, peer.app.process)
		require.Equal(t, []string{"process"}, peer.app.calls)
		sample(3)

		// B alone has a quorum. Only deliver B's signed prevote.
		b.deliver(bPV)
		bPC := b.vote(cmtproto.PrecommitType, 0, id)
		precommits |= 2
		sample(4)
		a.deliver(bPV)
		aPC := a.vote(cmtproto.PrecommitType, 0, id)
		precommits |= 1
		sample(5)

		if height == 133 && in.Progress >= 5 {
			held = aPC
		}
		// Both signed. At 133, withhold A's precommit from B in cases
		// 3 and 5–10, and from A in case 4. B has 3/4 voting power.
		withholdFromB := in.Progress == 3 || in.Progress >= 5
		apply := func(n *lateNode) {
			t.Helper()
			omitA := height == 133 && ((withholdFromB && n == b) || (in.Progress == 4 && n == a))
			if !omitA {
				n.deliver(aPC)
				require.Equal(t, height-1, n.stored().LastBlockHeight)
			}
			n.deliver(bPC)
			state := n.stored()
			require.Equal(t, height, state.LastBlockHeight)
			require.True(t, state.LastBlockID.Equals(id))
			require.Equal(t, in.Current, state.NextValidators.Hash())
			require.Equal(t, cstypes.RoundStepNewHeight, n.Step)
			require.Empty(t, n.internalMsgQueue)
			seen := n.blockStore.LoadSeenCommit(height)
			require.NotNil(t, seen)
			require.Zero(t, seen.Round)
			require.NoError(t, state.LastValidators.VerifyCommit(state.ChainID, id, height, seen))
			if omitA {
				require.Equal(t, types.BlockIDFlagAbsent, seen.Signatures[ai].BlockIDFlag)
				require.Nil(t, n.LastCommit.GetByAddress(a.key.Key.Address))
			} else {
				require.Equal(t, aPC.CommitSig(), seen.Signatures[ai])
			}
			require.Equal(t, bPC.CommitSig(), seen.Signatures[bi])
			if height == 133 {
				seen133[n] = seen
				require.Nil(t, n.blockStore.LoadBlockCommit(133))
			}
			require.Equal(t, block.LastCommit.ToProto(), n.blockStore.LoadBlockCommit(height-1).ToProto())
			require.Equal(t, []byte(id.Hash), n.app.finalize.Hash)
			require.Equal(t, n.app.process.Txs, n.app.finalize.Txs)
			require.Equal(t, n.app.process.ProposedLastCommit, n.app.finalize.DecidedLastCommit)
		}
		if height == 133 && in.Progress >= 7 {
			// Start recording before B's own precommit triggers the stock
			// end-height marker in finalizeCommit.
			walPath = b.startProgressWAL(nil)
			b.writeInternalMsgToWAL(msgInfo{Msg: &VoteMessage{Vote: bPC}})
		}
		apply(b)
		sample(6)
		apply(a)
		require.True(t, a.stored().Equals(b.stored()))
		require.Equal(t, a.app.finalize, b.app.finalize)
		require.Equal(t, []string{"prepare", "prepare", "process", "finalize", "commit"}, proposer.app.calls)
		require.Equal(t, []string{"process", "finalize", "commit"}, peer.app.calls)
		sample(7)
		if height == 134 && in.Progress == 1 {
			// The workers still know 128. Both stores now start at 130.
			// A first observes the target with its record unavailable.
			// Let B match independently before retrying at A.
			beforeA, beforeB := a.saved(), b.saved()
			aw.progressEcho(t, "missing", height)
			sample(8)
			bw.progressEcho(t, "latest", height)
			sample(9)
			aw.progressEcho(t, "latest", height)
			sample(10)
			require.Equal(t, beforeA, a.saved())
			require.Equal(t, beforeB, b.saved())
		}
	}
	require.Nil(t, held)
	// The successor confirms B's embedded set on both nodes. A late
	// delivery never changes the original locally saved commit.
	for _, n := range []*lateNode{a, b} {
		require.Equal(t, seen133[n].ToProto(), n.blockStore.LoadSeenCommit(133).ToProto())
		require.Equal(t, confirmed133.ToProto(), n.blockStore.LoadBlockCommit(133).ToProto())
		require.Equal(t, confirmed133.ToProto(), n.blockStore.LoadBlock(134).LastCommit.ToProto())
	}
	return rows
}
