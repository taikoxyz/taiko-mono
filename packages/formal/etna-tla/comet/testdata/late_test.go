package consensus

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"testing"

	abcicli "github.com/cometbft/cometbft/abci/client"
	abci "github.com/cometbft/cometbft/abci/types"
	cstypes "github.com/cometbft/cometbft/consensus/types"
	"github.com/cometbft/cometbft/privval"
	cmtproto "github.com/cometbft/cometbft/proto/tendermint/types"
	sm "github.com/cometbft/cometbft/state"
	"github.com/cometbft/cometbft/types"
	"github.com/stretchr/testify/require"
)

var etnaLateCases = [][]int64{{2, 2}, {3, 2}, {3, 3}, {3, 4}}

func TestEtnaLate(t *testing.T) {
	inputs := etnaLateCases
	if raw, ok := os.LookupEnv("ETNA_LATE_INPUT"); ok {
		inputs = nil
		require.NoError(t, json.Unmarshal([]byte(raw), &inputs))
	}
	require.NotEmpty(t, inputs)
	for _, in := range inputs {
		require.Contains(t, etnaLateCases, in)
		rows := etnaLateTrace(t, in[0], in[1])
		require.NotEmpty(t, rows)
		data, err := json.Marshal(rows)
		require.NoError(t, err)
		fmt.Println("ETNA " + string(data))
	}
}

// Only the block's data come from the test. Stock consensus builds and signs
// each proposal when that validator's turn comes.
type lateApp struct {
	etnaWaitApp
	tx []byte
}

func (a *lateApp) PrepareProposal(context.Context, *abci.RequestPrepareProposal) (*abci.ResponsePrepareProposal, error) {
	a.calls = append(a.calls, "prepare")
	return &abci.ResponsePrepareProposal{Txs: [][]byte{a.tx}}, nil
}

type lateNode struct {
	*State
	stores            *etnaWaitStores
	app               lateApp
	key               *privval.FilePV
	dir               string
	t                 *testing.T
	roundOnePrecommit *types.Vote
}

func (n *lateNode) timer(step cstypes.RoundStepType) timeoutInfo {
	n.t.Helper()
	scheduled := n.timeoutTicker.(*timeoutTicker).tickChan
	require.Len(n.t, scheduled, 1)
	ti := <-scheduled
	require.Equal(n.t, n.Height, ti.Height)
	require.Equal(n.t, n.Round, ti.Round)
	require.Equal(n.t, step, ti.Step)
	return ti
}

func (n *lateNode) expire(step cstypes.RoundStepType) {
	n.t.Helper()
	n.handleTimeout(n.timer(step), n.RoundState)
}

func (n *lateNode) saved() privval.FilePVLastSignState {
	return privval.LoadFilePV(filepath.Join(n.dir, "key"), filepath.Join(n.dir, "state")).LastSignState
}

// Read the signed message before allowing either node to process it.
func (n *lateNode) vote(kind cmtproto.SignedMsgType, round int32, id types.BlockID) *types.Vote {
	t := n.t
	t.Helper()
	require.Len(t, n.internalMsgQueue, 1)
	v := (<-n.internalMsgQueue).Msg.(*VoteMessage).Vote
	require.Equal(t, kind, v.Type)
	require.Equal(t, n.Height, v.Height)
	require.Equal(t, round, v.Round)
	idx, _ := n.Validators.GetByAddress(n.key.Key.Address)
	require.Equal(t, idx, v.ValidatorIndex)
	require.True(t, v.BlockID.Equals(id))
	require.NoError(t, v.ValidateBasic())
	require.NoError(t, v.Verify(n.state.ChainID, n.key.Key.PubKey))
	last := n.saved()
	require.Equal(t, v.Height, last.Height)
	require.Equal(t, v.Round, last.Round)
	require.Equal(t, int8(kind)+1, last.Step)
	require.Equal(t, v.Signature, []byte(last.Signature))
	require.Equal(t, types.VoteSignBytes(n.state.ChainID, v.ToProto()), []byte(last.SignBytes))
	return v
}

func (n *lateNode) deliver(v *types.Vote) {
	n.t.Helper()
	require.NotNil(n.t, v)
	mi := msgInfo{Msg: &VoteMessage{Vote: v}}
	if !bytes.Equal(v.ValidatorAddress, n.key.Key.Address) {
		mi.PeerID = "peer"
	}
	n.handleMsg(mi)
	if n.Height == v.Height {
		set := n.Votes.Prevotes(v.Round)
		if v.Type == cmtproto.PrecommitType {
			set = n.Votes.Precommits(v.Round)
		}
		require.Equal(n.t, v, set.GetByAddress(v.ValidatorAddress))
	}
}

func (n *lateNode) stored() sm.State {
	n.t.Helper()
	st, err := n.blockExec.Store().Load()
	require.NoError(n.t, err)
	require.Equal(n.t, st.LastBlockHeight+1, n.Height)
	return st
}

func (n *lateNode) applied(height int64, id types.BlockID, tx, appHash []byte) {
	t := n.t
	t.Helper()
	st := n.stored()
	require.Equal(t, height, st.LastBlockHeight)
	require.True(t, st.LastBlockID.Equals(id))
	if appHash == nil {
		// The local stub uses the Comet block hash as its app hash.
		appHash = id.Hash
	}
	require.Equal(t, appHash, st.AppHash)
	require.Equal(t, []byte(id.Hash), n.app.finalize.Hash)
	require.Equal(t, [][]byte{tx}, n.app.finalize.Txs)
	require.True(t, n.blockStore.LoadBlock(height).HashesTo(id.Hash))
	seen := n.blockStore.LoadSeenCommit(height)
	require.NotNil(t, seen)
	require.Equal(t, int32(1), seen.Round)
	require.NoError(t, st.LastValidators.VerifyCommit(st.ChainID, id, height, seen))
	require.Equal(t, cstypes.RoundStepNewHeight, n.Step)
}

func etnaLateTrace(t *testing.T, power, route int64) [][10]int64 {
	t.Helper()
	makeNode := func(tx byte) *lateNode {
		dir := t.TempDir()
		return &lateNode{app: lateApp{tx: []byte{tx}}, dir: dir, key: etnaWaitPV(dir), t: t}
	}
	a, b := makeNode('X'), makeNode('Y')
	vs := types.NewValidatorSet([]*types.Validator{
		types.NewValidator(a.key.Key.PubKey, 1), types.NewValidator(b.key.Key.PubKey, power),
	})
	// Advance by normal priority increments, including any address tie-break.
	for i := 0; i < 4 && !bytes.Equal(vs.GetProposer().Address, a.key.Key.Address); i++ {
		vs.IncrementProposerPriority(1)
	}
	require.Equal(t, a.key.Key.Address, vs.GetProposer().Address)
	require.Equal(t, b.key.Key.Address, vs.CopyIncrementProposerPriority(1).GetProposer().Address)
	parent, seen := etnaWaitParent(t, []*privval.FilePV{a.key, b.key}, vs)
	for _, n := range []*lateNode{a, b} {
		n.State, n.stores = etnaWaitNode(t, n.key, abcicli.NewLocalClient(nil, &n.app), parent.Copy(), seen)
	}
	return driveLate(t, power, route, a, b, nil)
}

// Drive exactly the same signed messages and timers for the local application
// and the two independent Rust applications.
func driveLate(t *testing.T, power, route int64, a, b *lateNode, yEL []byte) [][10]int64 {
	t.Helper()
	var rows [][10]int64
	replayLate(t, power, route, a, b, yEL, func(row [10]int64) { rows = append(rows, row) }, nil)
	return rows
}

// An optional continuation runs while A is still waiting on X and B has
// already applied Y. It can sample both nodes using the same observations.
func replayLate(t *testing.T, power, route int64, a, b *lateNode, yEL []byte,
	record func([10]int64), advance func(sample func(int64))) {
	t.Helper()
	height := a.Height
	require.Equal(t, height, b.Height)
	a.enterNewRound(height, 0)
	b.enterNewRound(height, 0)
	var x, y types.BlockID
	var aX, bY *types.Vote
	var yParts *types.PartSet
	var yProp *types.Proposal
	sample := func(event int64) {
		t.Helper()
		st := a.stored()
		var first, peerY, checked, selected int64
		if aX != nil {
			first = 1
		} else {
			// A is still inside ProcessProposal. Only its proposal is signed.
			last := a.saved()
			require.Equal(t, height, last.Height)
			require.Zero(t, last.Round)
			require.Equal(t, int8(1), last.Step)
			require.Equal(t, a.Proposal.Signature, []byte(last.Signature))
			require.Equal(t, cstypes.RoundStepPropose, a.Step)
			require.Empty(t, a.internalMsgQueue)
			require.Len(t, a.peerMsgQueue, 1)
			require.Len(t, a.timeoutTicker.Chan(), 1)
		}
		if bY != nil {
			peerY = 1
		}
		if !y.IsZero() && bytes.Equal(a.app.process.Hash, y.Hash) {
			checked = 1
		}
		round := a.Round
		if st.LastBlockHeight == height {
			round = a.blockStore.LoadSeenCommit(height).Round
			switch {
			case st.LastBlockID.Equals(x):
				selected = 1
			case st.LastBlockID.Equals(y):
				selected = 2
			default:
				t.Fatal("unknown applied block")
			}
		}
		record([10]int64{power, route, event, first, peerY, b.stored().LastBlockHeight,
			int64(round), checked, st.LastBlockHeight, selected})
	}
	proposeY := func() {
		b.expire(cstypes.RoundStepPrecommitWait)
		require.Equal(t, int32(1), b.Round)
		b.app.step(t, b.State, "", nil)
		yProp, yParts = b.Proposal, b.ProposalBlockParts
		y = yProp.BlockID
		require.False(t, x.Equals(y))
		require.Equal(t, []byte(y.Hash), b.app.process.Hash)
		require.Equal(t, [][]byte{b.app.tx}, b.app.process.Txs)
		bY = b.vote(cmtproto.PrevoteType, 1, y)
		sample(2)
		b.deliver(bY)
	}
	var bNil, bCommit *types.Vote
	applyB := func() {
		b.deliver(bCommit)
		b.applied(height, y, b.app.tx, yEL)
		require.Equal(t, []string{"prepare", "process", "finalize", "commit"}, b.app.calls)
		sample(3)
	}
	// X never reaches B. Both timeouts were scheduled at round entry.
	a.app.mode = 3
	a.app.step(t, a.State, "process", func() {
		x = a.Proposal.BlockID
		require.Equal(t, []byte(x.Hash), a.app.process.Hash)
		require.Equal(t, [][]byte{a.app.tx}, a.app.process.Txs)
		require.Nil(t, b.Proposal)
		b.expire(cstypes.RoundStepPropose)
		nilVote := b.vote(cmtproto.PrevoteType, 0, types.BlockID{})
		_, err := a.AddVote(nilVote, "peer")
		require.NoError(t, err)
		a.timeoutTicker.(*timeoutTicker).tockChan <- a.timer(cstypes.RoundStepPropose)
		require.Len(t, a.peerMsgQueue, 1)
		require.Len(t, a.timeoutTicker.Chan(), 1)
		require.Empty(t, a.internalMsgQueue)
		sample(1)
		b.deliver(nilVote)
		if power == 2 {
			require.Equal(t, cstypes.RoundStepPrevote, b.Step)
			require.Empty(t, b.internalMsgQueue)
			return
		}
		bNil = b.vote(cmtproto.PrecommitType, 0, types.BlockID{})
		b.deliver(bNil)
		proposeY()
		bCommit = b.vote(cmtproto.PrecommitType, 1, y)
		if route == 3 || route == 4 {
			applyB()
			if advance != nil {
				advance(sample)
			}
		}
	})
	a.app.mode = 0
	aX = a.vote(cmtproto.PrevoteType, 0, x)
	require.Len(t, a.peerMsgQueue, 1)
	require.Len(t, a.timeoutTicker.Chan(), 1)
	sample(4)
	a.handleTimeout(<-a.timeoutTicker.Chan(), a.RoundState)
	a.handleMsg(<-a.peerMsgQueue)
	require.NotNil(t, a.Votes.Prevotes(0).GetByAddress(b.key.Key.Address))
	a.deliver(aX)
	if power == 2 {
		b.deliver(aX)
		for _, n := range []*lateNode{a, b} {
			n.expire(cstypes.RoundStepPrevoteWait)
		}
	}
	aNil := a.vote(cmtproto.PrecommitType, 0, types.BlockID{})
	a.deliver(aNil)
	if power == 2 {
		bNil = b.vote(cmtproto.PrecommitType, 0, types.BlockID{})
		b.deliver(bNil)
		b.deliver(aNil)
		a.deliver(bNil)
		proposeY()
	}
	if route == 3 {
		// A can learn the next round's decision before its proposal. It has
		// no prevotes at round 1, so it signs nil and waits for the parts.
		a.deliver(bCommit)
		require.Equal(t, cstypes.RoundStepCommit, a.Step)
		require.Equal(t, int32(1), a.CommitRound)
		require.Nil(t, a.ProposalBlock)
		require.True(t, a.ProposalBlockParts.HasHeader(y.PartSetHeader))
		a.roundOnePrecommit = a.vote(cmtproto.PrecommitType, 1, types.BlockID{})
		sample(6)
	} else {
		if power == 3 {
			// Even after B has applied Y, its earlier round-zero vote and
			// proposal can arrive before its round-one precommit.
			a.deliver(bNil)
		}
		a.expire(cstypes.RoundStepPrecommitWait)
		a.handleMsg(msgInfo{Msg: &ProposalMessage{Proposal: yProp}, PeerID: "peer"})
	}
	for i := 0; i < int(yParts.Total()); i++ {
		a.handleMsg(msgInfo{Msg: &BlockPartMessage{Height: height, Round: 1, Part: yParts.GetPart(i)}, PeerID: "peer"})
	}
	calls := []string{"prepare", "process"}
	if route != 3 {
		aY := a.vote(cmtproto.PrevoteType, 1, y)
		require.Equal(t, []byte(y.Hash), a.app.process.Hash)
		require.Equal(t, [][]byte{b.app.tx}, a.app.process.Txs)
		sample(5)
		a.deliver(aY)
		a.deliver(bY)
		a.roundOnePrecommit = a.vote(cmtproto.PrecommitType, 1, y)
		a.deliver(a.roundOnePrecommit)
		if power == 2 {
			b.deliver(aY)
			bCommit = b.vote(cmtproto.PrecommitType, 1, y)
			b.deliver(a.roundOnePrecommit)
		}
		if route == 2 {
			applyB()
		}
		a.deliver(bCommit)
		calls = append(calls, "process")
	}
	a.applied(height, y, b.app.tx, yEL)
	require.Equal(t, append(calls, "finalize", "commit"), a.app.calls)
	sample(7)
}
