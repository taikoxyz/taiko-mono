package consensus

import (
	"encoding/json"
	"testing"

	cstypes "github.com/cometbft/cometbft/consensus/types"
	cmtproto "github.com/cometbft/cometbft/proto/tendermint/types"
	"github.com/cometbft/cometbft/types"
	"github.com/stretchr/testify/require"
)

type limitView struct {
	Height, Checkpoint, Included, Finalized, Matched, Miss int64
}

func (w *lateWireApp) limitEcho(t *testing.T, command string) limitView {
	t.Helper()
	echo, err := w.Echo(t.Context(), "limit/"+command)
	require.NoError(t, err)
	view := limitView{Miss: -1}
	require.NoError(t, json.Unmarshal([]byte(echo.Message), &view))
	require.Equal(t, int64(132), view.Height)
	require.Equal(t, int64(128), view.Checkpoint)
	require.LessOrEqual(t, view.Checkpoint, view.Matched)
	require.LessOrEqual(t, view.Matched, view.Finalized)
	require.LessOrEqual(t, view.Finalized, view.Included)
	require.LessOrEqual(t, view.Included, int64(129))
	require.Contains(t, []int64{0, 1, 2, 3}, view.Miss)
	return view
}

// Neither creating the unsigned block nor judging it may leave NewHeight,
// change FilePV, or replace the node's own record of the previous commit.
func limitParent(t *testing.T, n *lateNode, proposer types.Address) func() {
	t.Helper()
	parent := n.stored()
	require.Equal(t, int64(132), parent.LastBlockHeight)
	require.Equal(t, proposer, parent.Validators.GetProposer().Address)
	signed := n.saved()
	require.Equal(t, parent.LastBlockHeight, signed.Height)
	seen := n.blockStore.LoadSeenCommit(parent.LastBlockHeight)
	require.NotNil(t, seen)
	require.NoError(t, parent.LastValidators.VerifyCommit(parent.ChainID, parent.LastBlockID, parent.LastBlockHeight, seen))
	check := func() {
		t.Helper()
		require.True(t, parent.Equals(n.stored()))
		require.True(t, parent.Equals(n.state))
		require.Equal(t, cstypes.RoundStepNewHeight, n.Step)
		require.Zero(t, n.Round)
		require.Equal(t, proposer, n.Validators.GetProposer().Address)
		require.Nil(t, n.Proposal)
		require.Empty(t, n.internalMsgQueue)
		require.Equal(t, signed, n.saved())
		require.Equal(t, signed, n.key.LastSignState)
		require.Equal(t, parent.LastBlockHeight, n.blockStore.Height())
		require.Equal(t, seen, n.blockStore.LoadSeenCommit(parent.LastBlockHeight))
		local := n.LastCommit.MakeExtendedCommit(parent.ConsensusParams.ABCI).ToCommit()
		require.Equal(t, seen.ToProto(), local.ToProto())
	}
	check()
	return check
}

// Probe both ABCI applications on the exact same unsigned block. A cache
// hit in stock ValidateBlock must still be followed by ProcessProposal.
func driveLimit(t *testing.T, in lateWireInput, a, b *lateNode, aw, bw *lateWireApp) [][18]int64 {
	t.Helper()
	proposer := a.key.Key.Address
	checkA, checkB := limitParent(t, a, proposer), limitParent(t, b, proposer)
	parent := a.stored()
	require.True(t, parent.Equals(b.stored()))
	seen := a.blockStore.LoadSeenCommit(parent.LastBlockHeight)
	i, validator := parent.LastValidators.GetByAddress(proposer)
	require.NotNil(t, validator)
	first, second := aw, bw
	if in.Finality == 2 {
		first, second = bw, aw
	}
	var rows [][18]int64
	var block *types.Block
	var candidate []byte
	for event := int64(1); event <= 5; event++ {
		switch event {
		case 2:
			aw.limitEcho(t, "include")
			bw.limitEcho(t, "include")
		case 3:
			first.limitEcho(t, "final")
		case 4:
			second.limitEcho(t, "final")
		case 5:
			aw.limitEcho(t, "poll")
			bw.limitEcho(t, "poll")
		}

		a.app.calls, b.app.calls = nil, nil
		a.app.process, b.app.process = nil, nil
		prepare := event <= 3 || (event == 4 && len(block.Txs) == 0)
		if prepare {
			aw.prepare = nil
			var err error
			block, err = a.createProposalBlock(t.Context())
			require.NoError(t, err)
			require.NotNil(t, block)
			require.NotNil(t, aw.prepare)
			req := aw.prepare
			require.Empty(t, req.Txs)
			require.Equal(t, parent.LastBlockHeight+1, req.Height)
			require.Equal(t, []byte(proposer), req.ProposerAddress)
			require.Equal(t, parent.NextValidators.Hash(), req.NextValidatorsHash)
			require.Equal(t, block.Time, req.Time)
			require.Equal(t, seen.Round, req.LocalLastCommit.Round)
			require.Len(t, req.LocalLastCommit.Votes, parent.LastValidators.Size())
			for j, val := range parent.LastValidators.Validators {
				vote := req.LocalLastCommit.Votes[j]
				require.Equal(t, types.TM2PB.Validator(val), vote.Validator)
				require.Equal(t, cmtproto.BlockIDFlag(seen.Signatures[j].BlockIDFlag), vote.BlockIdFlag)
			}
		}
		require.Equal(t, seen.ToProto(), block.LastCommit.ToProto())
		require.Equal(t, proposer, block.ProposerAddress)
		require.Equal(t, parent.LastBlockHeight+1, block.Height)
		if event < 3 || event == 3 && in.Finality == 2 {
			require.Empty(t, block.Txs)
		} else {
			require.Len(t, block.Txs, 1)
			require.NotEmpty(t, block.Txs[0])
		}

		process := func(n *lateNode) int64 {
			t.Helper()
			st := n.stored()
			require.NoError(t, n.blockExec.ValidateBlock(st, block))
			accepted, err := n.blockExec.ProcessProposal(block, st)
			require.NoError(t, err)
			req := n.app.process
			require.NotNil(t, req)
			require.Equal(t, block.Height, req.Height)
			require.Equal(t, []byte(block.Hash()), req.Hash)
			require.Equal(t, block.Txs.ToSliceOfBytes(), req.Txs)
			require.Equal(t, block.Time, req.Time)
			require.Equal(t, []byte(proposer), req.ProposerAddress)
			require.Equal(t, aw.prepare.NextValidatorsHash, req.NextValidatorsHash)
			local := aw.prepare.LocalLastCommit
			require.Equal(t, local.Round, req.ProposedLastCommit.Round)
			require.Len(t, req.ProposedLastCommit.Votes, len(local.Votes))
			for j, vote := range req.ProposedLastCommit.Votes {
				require.Equal(t, local.Votes[j].Validator, vote.Validator)
				require.Equal(t, local.Votes[j].BlockIdFlag, vote.BlockIdFlag)
			}
			if len(block.Txs) != 0 {
				data, err := req.Marshal()
				require.NoError(t, err)
				if candidate == nil {
					candidate = data
				}
				require.Equal(t, candidate, data)
			}
			if accepted {
				return 1
			}
			return 2
		}
		va, vb := process(a), process(b)
		require.Equal(t, a.app.process, b.app.process)
		require.Equal(t, []string{"process"}, b.app.calls)
		if prepare {
			require.Equal(t, []string{"prepare", "process"}, a.app.calls)
		} else {
			require.Equal(t, []string{"process"}, a.app.calls)
		}
		left, right := aw.limitEcho(t, "read"), bw.limitEcho(t, "read")
		require.Equal(t, left.Included, right.Included)
		require.Equal(t, len(block.Txs) == 1, va == 1)
		require.Equal(t, event >= 4, vb == 1)
		require.Equal(t, va == 2, left.Miss == 3)
		require.Equal(t, vb == 2, right.Miss == 3)
		if va == 1 && vb == 1 {
			require.Equal(t, left.Miss, right.Miss)
		}
		checkA()
		checkB()
		rows = append(rows, [18]int64{in.Profile, in.Route, in.CatchUp, in.Finality, event,
			left.Height, right.Height, left.Checkpoint, left.Included,
			left.Finalized, right.Finalized, left.Matched, right.Matched,
			int64(len(block.Txs)), va, vb, int64(block.LastCommit.Signatures[i].BlockIDFlag), left.Miss})
	}
	return rows
}
