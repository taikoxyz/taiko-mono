package consensus

import (
	"context"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"testing"

	abcicli "github.com/cometbft/cometbft/abci/client"
	abci "github.com/cometbft/cometbft/abci/types"
	cstypes "github.com/cometbft/cometbft/consensus/types"
	"github.com/cometbft/cometbft/crypto/secp256k1eth"
	"github.com/cometbft/cometbft/privval"
	cmtproto "github.com/cometbft/cometbft/proto/tendermint/types"
	sm "github.com/cometbft/cometbft/state"
	"github.com/cometbft/cometbft/types"
	"github.com/stretchr/testify/require"
)

// The real socket client receives each request unmodified. Echo retrieves
// the app's observations before control returns to the block executor.
type waitWire struct {
	abcicli.Client
	t                  *testing.T
	cs                 *State
	in                 ballotInput
	hash, el           []byte
	key, state         string
	prevote, precommit *types.Vote
	rows               [][10]int64
}

// Read the block, saved ABCI response and consensus state independently.
// A saved response can precede the publication of both state heights.
func (w *waitWire) stores() [4]int64 {
	t := w.t
	t.Helper()
	height := w.in.Height
	states := w.cs.blockExec.Store()
	st, err := states.Load()
	require.NoError(t, err)
	switch st.LastBlockHeight {
	case height - 1:
		require.Equal(t, w.in.ParentID, []byte(st.LastBlockID.Hash))
		require.Equal(t, w.in.ParentHash, st.AppHash)
	case height:
		require.Equal(t, w.hash, []byte(st.LastBlockID.Hash))
		require.Equal(t, w.el, st.AppHash)
	default:
		t.Fatalf("unexpected state height %d", st.LastBlockHeight)
	}
	var signed, saved, response int64
	if b := w.cs.blockStore.LoadBlock(height); b != nil {
		require.True(t, b.HashesTo(w.hash))
		seen := w.cs.blockStore.LoadSeenCommit(height)
		require.NotNil(t, seen)
		require.Equal(t, w.hash, []byte(seen.BlockID.Hash))
		require.NoError(t, st.LastValidators.VerifyCommit(w.in.Chain, seen.BlockID, height, seen))
		saved = 1
	}
	if result, err := states.LoadFinalizeBlockResponse(height); err == nil {
		require.Equal(t, w.el, result.AppHash)
		require.Len(t, result.TxResults, 1)
		require.True(t, result.TxResults[0].IsOK())
		response = 1
	} else {
		require.ErrorAs(t, err, &sm.ErrNoABCIResponsesForHeight{})
	}
	last := privval.LoadFilePV(w.key, w.state).LastSignState
	require.Equal(t, height, last.Height)
	require.Zero(t, last.Round)
	// FilePV persists proposal, prevote and precommit as steps 1, 2 and 3.
	if last.Step == 1 {
		require.Nil(t, w.prevote)
	} else {
		vote := w.prevote
		if last.Step == 3 {
			vote, signed = w.precommit, 3
		} else {
			require.Equal(t, int8(2), last.Step)
			require.Nil(t, w.precommit)
			signed = 1
			if vote != nil && vote.BlockID.IsZero() {
				signed = 2
			}
		}
		require.NotNil(t, vote)
		require.Equal(t, vote.Signature, []byte(last.Signature))
		require.Equal(t, types.VoteSignBytes(w.in.Chain, vote.ToProto()), []byte(last.SignBytes))
	}
	return [4]int64{signed, saved, response, st.LastBlockHeight + 39}
}

func (w *waitWire) sample(event int64) {
	t := w.t
	t.Helper()
	reply, err := w.Client.Echo(t.Context(), "wire")
	require.NoError(t, err)
	var observation struct {
		Rows  [][]int64
		State []int64
		Hash  []byte
	}
	require.NoError(t, json.Unmarshal([]byte(reply.Message), &observation))
	require.Equal(t, w.hash, observation.Hash)
	require.Len(t, observation.State, 3)
	rows := observation.Rows
	switch event {
	case 3, 6, 8: // Local prevote, Commit entry and NewHeight.
		require.Empty(t, rows)
		rows = [][]int64{append([]int64{event, 0}, observation.State...)}
	default:
		require.NotEmpty(t, rows)
		last := rows[len(rows)-1]
		require.Len(t, last, 5)
		require.Equal(t, event, last[0])
		require.Equal(t, observation.State, last[2:])
	}
	stores := w.stores()
	for _, row := range rows {
		require.Len(t, row, 5)
		w.rows = append(w.rows, [10]int64{w.in.Mode, row[0], row[1], row[2], row[3], row[4],
			stores[0], stores[1], stores[2], stores[3]})
	}
}

func (w *waitWire) ProcessProposal(ctx context.Context, req *abci.RequestProcessProposal) (*abci.ResponseProcessProposal, error) {
	require.Equal(w.t, w.hash, req.Hash)
	before := w.stores()
	res, err := w.Client.ProcessProposal(ctx, req)
	require.NoError(w.t, err)
	require.Equal(w.t, before, w.stores())
	w.sample(2)
	require.Equal(w.t, int64(res.Status), w.rows[len(w.rows)-1][2])
	return res, nil
}

func (w *waitWire) FinalizeBlock(ctx context.Context, req *abci.RequestFinalizeBlock) (*abci.ResponseFinalizeBlock, error) {
	require.Equal(w.t, w.hash, req.Hash)
	before := w.stores()
	res, err := w.Client.FinalizeBlock(ctx, req)
	require.NoError(w.t, err)
	require.Equal(w.t, w.el, res.AppHash)
	require.Equal(w.t, before, w.stores())
	w.sample(5)
	return res, nil
}

func (w *waitWire) Commit(ctx context.Context, req *abci.RequestCommit) (*abci.ResponseCommit, error) {
	w.sample(6)
	res, err := w.Client.Commit(ctx, req)
	require.NoError(w.t, err)
	w.sample(7)
	return res, nil
}

func TestEtnaWireWait(t *testing.T) {
	path := os.Getenv("ETNA_BALLOT_INPUT")
	if path == "" {
		t.Skip("no wire fixture")
	}
	raw, err := os.ReadFile(path)
	require.NoError(t, err)
	var in struct {
		ballotInput
		EL []byte
	}
	require.NoError(t, json.Unmarshal(raw, &in))
	require.Len(t, in.EL, 32)
	app := abcicli.NewSocketClient(in.Socket, true)
	require.NoError(t, app.Start())
	defer app.Stop()
	dir := t.TempDir()
	w := &waitWire{Client: app, t: t, in: in.ballotInput, el: in.EL,
		key: filepath.Join(dir, "key"), state: filepath.Join(dir, "state")}
	pv := privval.NewFilePV(secp256k1eth.PrivKey{31: 2}, w.key, w.state)
	pv.Save()
	cs, block := w.in.start(t, w, pv)
	w.cs, w.hash = cs, block.Hash()
	deliverBallotProposal(t, cs, pv, block)
	w.prevote, _ = ballotVote(t, cs, cmtproto.PrevoteType)
	w.sample(3)
	// A rejected proposal stops at the nil vote. Otherwise deliver both
	// signed votes so stock consensus drives FinalizeBlock and Commit.
	if !w.prevote.BlockID.IsZero() {
		added, err := cs.addVote(w.prevote, "")
		require.NoError(t, err)
		require.True(t, added)
		require.Equal(t, cstypes.RoundStepPrecommit, cs.Step)
		w.precommit, _ = ballotVote(t, cs, cmtproto.PrecommitType)
		require.True(t, w.precommit.BlockID.Equals(w.prevote.BlockID))
		added, err = cs.addVote(w.precommit, "")
		require.NoError(t, err)
		require.True(t, added)
		require.Equal(t, cstypes.RoundStepNewHeight, cs.Step)
		require.Equal(t, in.Height+1, cs.Height)
		require.Zero(t, cs.Round)
		w.sample(8)
	}
	require.Empty(t, cs.internalMsgQueue)
	data, err := json.Marshal(w.rows)
	require.NoError(t, err)
	fmt.Println("ETNA " + string(data))
}
