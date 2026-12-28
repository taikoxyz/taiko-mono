package consensus

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"os"
	"path/filepath"
	"testing"
	"time"

	abcicli "github.com/cometbft/cometbft/abci/client"
	abci "github.com/cometbft/cometbft/abci/types"
	"github.com/cometbft/cometbft/crypto/secp256k1eth"
	"github.com/cometbft/cometbft/privval"
	cmtproto "github.com/cometbft/cometbft/proto/tendermint/types"
	sm "github.com/cometbft/cometbft/state"
	"github.com/cometbft/cometbft/types"
	"github.com/stretchr/testify/require"
)

// A signed the parent on its own. B joins at the disputed height,
// including the new validator's normal proposer priority penalty.
func lateWireValidators(t *testing.T, power, nextPower int64) (*types.ValidatorSet, *types.ValidatorSet, *types.ValidatorSet) {
	t.Helper()
	a := types.NewValidator(secp256k1eth.PrivKey{31: 2}.PubKey(), 1)
	b := types.NewValidator(secp256k1eth.PrivKey{31: 3}.PubKey(), power)
	prev := types.NewValidatorSet([]*types.Validator{a})
	current := prev.Copy()
	require.NoError(t, current.UpdateWithChangeSet([]*types.Validator{b}))
	current.IncrementProposerPriority(1)
	require.Equal(t, a.Address, current.GetProposer().Address)
	require.Equal(t, b.Address, current.CopyIncrementProposerPriority(1).GetProposer().Address)
	// The original fixture changes B's power at 43. The roster fixture
	// retains both members and their voting powers at 131.
	next := current.Copy()
	if power != nextPower {
		require.NoError(t, next.UpdateWithChangeSet([]*types.Validator{types.NewValidator(b.PubKey, nextPower)}))
	}
	next.IncrementProposerPriority(1)
	require.Equal(t, b.Address, next.GetProposer().Address)
	require.Equal(t, 1, prev.Size())
	require.Equal(t, power+1, current.TotalVotingPower())
	require.Equal(t, nextPower+1, next.TotalVotingPower())
	_, validator := next.GetByAddress(b.Address)
	require.Equal(t, nextPower, validator.VotingPower)
	if power == 3 && nextPower == 3 {
		// Check the 132..134 successors without moving the actual set at 131.
		future := next.Copy()
		for _, expected := range []types.Address{b.Address, a.Address, b.Address} {
			future.IncrementProposerPriority(1)
			require.Equal(t, expected, future.GetProposer().Address)
		}
	}
	return prev, current, next
}

func TestEtnaLateWirePriorities(t *testing.T) {
	lateWireValidators(t, 2, 2)
	lateWireValidators(t, 3, 2)
	lateWireValidators(t, 3, 3)
}

// Record the four consensus calls but let the actual ABCI socket client
// deliver every unmodified request and response.
type lateWireApp struct {
	abcicli.Client
	log     *lateApp
	control net.Conn
	prepare *abci.RequestPrepareProposal
}

func (w *lateWireApp) PrepareProposal(ctx context.Context, req *abci.RequestPrepareProposal) (*abci.ResponsePrepareProposal, error) {
	w.log.calls = append(w.log.calls, "prepare")
	w.prepare = req
	return w.Client.PrepareProposal(ctx, req)
}

func (w *lateWireApp) ProcessProposal(ctx context.Context, req *abci.RequestProcessProposal) (*abci.ResponseProcessProposal, error) {
	w.log.calls = append(w.log.calls, "process")
	w.log.process = req
	if w.log.mode != 3 {
		return w.Client.ProcessProposal(ctx, req)
	}
	// Only A's first call has a gate. Rust sends P once that real request is
	// pending on its EL, then waits for R before resuming the same future.
	type result struct {
		reply *abci.ResponseProcessProposal
		err   error
	}
	done := make(chan result, 1)
	go func() {
		reply, err := w.Client.ProcessProposal(ctx, req)
		done <- result{reply, err}
	}()
	if err := w.control.SetReadDeadline(time.Now().Add(4 * time.Second)); err != nil {
		return nil, err
	}
	var buf [1]byte
	if _, err := io.ReadFull(w.control, buf[:]); err != nil {
		return nil, err
	}
	if buf[0] != 'P' {
		return nil, fmt.Errorf("unexpected control message %q", buf)
	}
	w.log.entered <- "process"
	<-w.log.release
	select {
	case <-done:
		return nil, fmt.Errorf("ProcessProposal returned before release")
	default:
	}
	if err := w.control.SetWriteDeadline(time.Now().Add(time.Second)); err != nil {
		return nil, err
	}
	if _, err := w.control.Write([]byte{'R'}); err != nil {
		return nil, err
	}
	select {
	case r := <-done:
		return r.reply, r.err
	case <-time.After(4 * time.Second):
		return nil, fmt.Errorf("ProcessProposal did not resume")
	}
}

func (w *lateWireApp) FinalizeBlock(ctx context.Context, req *abci.RequestFinalizeBlock) (*abci.ResponseFinalizeBlock, error) {
	w.log.calls = append(w.log.calls, "finalize")
	w.log.finalize = req
	return w.Client.FinalizeBlock(ctx, req)
}

func (w *lateWireApp) Commit(ctx context.Context, req *abci.RequestCommit) (*abci.ResponseCommit, error) {
	w.log.calls = append(w.log.calls, "commit")
	return w.Client.Commit(ctx, req)
}

type lateWireInput struct {
	Mode, Route, Time, Profile, Ahead, CatchUp, Finality int64
	Progress                                             int64
	Delivery                                             *int64
	Chain, Socket, Peer, Control                         string
	ParentHash, ParentID, Current, Next, X, Y, XEL, YEL  []byte
}

func RunEtnaLateWire(t *testing.T, readCommit commitReader) {
	t.Helper()
	input := os.Getenv("ETNA_BALLOT_INPUT")
	if input == "" {
		t.Skip("no two-node ABCI fixture")
	}
	data, err := os.ReadFile(input)
	require.NoError(t, err)
	var in lateWireInput
	require.NoError(t, json.Unmarshal(data, &in))
	require.Contains(t, etnaLateCases, []int64{in.Mode, in.Route})
	require.Contains(t, []int64{0, 1, 2, 3}, in.Profile)
	height, nextPower := int64(42), int64(2)
	if in.Profile != 0 {
		height, nextPower = 130, in.Mode
		if in.Ahead == 0 {
			require.NotNil(t, in.Delivery)
		}
	}
	if in.Ahead != 0 {
		require.Contains(t, []int64{1, 2}, in.Ahead)
		require.NotZero(t, in.Profile)
		require.Equal(t, int64(3), in.Mode)
		require.Contains(t, []int64{3, 4}, in.Route)
		require.Nil(t, in.Delivery)
	}
	if in.CatchUp != 0 {
		require.Contains(t, []int64{1, 2, 3, 4}, in.CatchUp)
		require.Equal(t, int64(2), in.Ahead)
	}
	if in.Finality != 0 {
		require.Contains(t, []int64{1, 2}, in.Finality)
		require.NotZero(t, in.CatchUp)
	}
	if in.Progress != 0 {
		require.Contains(t, []int64{1, 2, 3, 4, 5, 6, 7, 8, 9, 10}, in.Progress)
		require.NotZero(t, in.CatchUp)
		require.Zero(t, in.Finality)
	}
	if in.Delivery != nil {
		require.Contains(t, []int64{0, 1, 2}, *in.Delivery)
		if in.Mode == 2 {
			require.Zero(t, *in.Delivery)
		}
	}
	for _, hash := range [][]byte{in.ParentHash, in.ParentID, in.XEL, in.YEL} {
		require.Len(t, hash, 32)
	}
	require.NotEqual(t, in.XEL, in.YEL)
	require.NotEqual(t, in.X, in.Y)
	require.NotEqual(t, in.Socket, in.Peer)
	prev, current, next := lateWireValidators(t, in.Mode, nextPower)
	if in.Profile != 0 {
		require.Equal(t, in.Current, current.Hash())
	}
	require.Equal(t, in.Next, next.Hash())
	params := types.DefaultConsensusParams()
	params.Validator.PubKeyTypes = []string{secp256k1eth.KeyType}
	st := sm.State{
		Version: sm.InitStateVersion, ChainID: in.Chain, InitialHeight: height - 3, LastBlockHeight: height - 1,
		LastBlockID: types.BlockID{Hash: in.ParentID, PartSetHeader: types.PartSetHeader{Total: 1, Hash: make([]byte, 32)}},
		AppHash:     in.ParentHash, LastResultsHash: sm.TxResultsHash([]*abci.ExecTxResult{{}}),
		LastValidators: prev, Validators: current, NextValidators: next, LastHeightValidatorsChanged: height,
		ConsensusParams: *params, LastHeightConsensusParamsChanged: height,
	}
	if in.Mode != nextPower {
		st.LastHeightValidatorsChanged = height + 1
	}
	node := func(key byte, tx []byte) *lateNode {
		dir := t.TempDir()
		pv := privval.NewFilePV(secp256k1eth.PrivKey{31: key}, filepath.Join(dir, "key"), filepath.Join(dir, "state"))
		pv.Save()
		return &lateNode{app: lateApp{tx: tx}, key: pv, dir: dir, t: t}
	}
	a, b := node(2, in.X), node(3, in.Y)
	vote := &types.Vote{ValidatorAddress: a.key.Key.Address, Type: cmtproto.PrecommitType,
		Height: st.LastBlockHeight, BlockID: st.LastBlockID, Timestamp: time.Unix(in.Time, 0).UTC()}
	_, err = types.SignAndCheckVote(vote, a.key, st.ChainID, false)
	require.NoError(t, err)
	seen := &types.Commit{Height: st.LastBlockHeight, BlockID: st.LastBlockID, Signatures: []types.CommitSig{vote.CommitSig()}}
	require.NoError(t, prev.VerifyCommit(st.ChainID, st.LastBlockID, st.LastBlockHeight, seen))
	control, err := net.DialTimeout("unix", in.Control, 3*time.Second)
	require.NoError(t, err)
	defer control.Close()
	connect := func(n *lateNode, addr string, gate net.Conn) *lateWireApp {
		client := abcicli.NewSocketClient(addr, true)
		require.NoError(t, client.Start())
		t.Cleanup(func() { client.Stop() })
		wire := &lateWireApp{Client: client, log: &n.app, control: gate}
		n.State, n.stores = etnaWaitNode(t, n.key, wire, st.Copy(), seen)
		return wire
	}
	aw := connect(a, in.Socket, control)
	bw := connect(b, in.Peer, nil)
	var rows any
	var children []signedChild
	if in.Ahead != 0 {
		rows, children = driveAhead(t, in, a, b, bw)
	} else {
		rows = driveLate(t, in.Mode, in.Route, a, b, in.YEL)
	}
	for _, n := range []*lateNode{a, b} {
		state := n.stored()
		require.Equal(t, current.Hash(), state.LastValidators.Hash())
		require.Equal(t, next.Hash(), state.Validators.Hash())
		require.Equal(t, nextPower+1, state.Validators.TotalVotingPower())
		if in.Profile == 0 {
			require.Equal(t, prev.Hash(), state.NextValidators.Hash())
			require.Equal(t, height+2, state.LastHeightValidatorsChanged)
		} else {
			require.Equal(t, current.Hash(), state.NextValidators.Hash())
			require.Equal(t, height, state.LastHeightValidatorsChanged)
		}

		// The same Y can be saved with different sets of signatures.
		seen := n.blockStore.LoadSeenCommit(height)
		i, _ := current.GetByAddress(a.key.Key.Address)
		j, _ := current.GetByAddress(b.key.Key.Address)
		flag := types.BlockIDFlagAbsent
		if in.Mode == 2 || (n == a && in.Route != 3) {
			flag = types.BlockIDFlagCommit
		}
		require.Equal(t, flag, seen.Signatures[i].BlockIDFlag)
		require.Equal(t, types.BlockIDFlagCommit, seen.Signatures[j].BlockIDFlag)
	}
	if in.Delivery != nil {
		rows = driveSuccessor(t, in, a, b, aw, bw, nil)
	}
	if in.CatchUp != 0 {
		rows = driveCatchUp(t, in, a, b, aw, children)
	}
	if in.Finality != 0 {
		rows = driveLimit(t, in, a, b, aw, bw)
	}
	if in.Progress != 0 {
		rows = driveProgress(t, in, a, b, aw, bw, readCommit)
	}
	output, err := json.Marshal(rows)
	require.NoError(t, err)
	fmt.Println("ETNA " + string(output))
}

func driveAhead(t *testing.T, in lateWireInput, a, b *lateNode, bw *lateWireApp) ([][18]int64, []signedChild) {
	t.Helper()
	height := b.Height
	var rows [][18]int64
	var trace aheadTrace
	child := childStep{miss: 3}
	record := func(row [10]int64) {
		t.Helper()
		// Attribute the power to this block even after Commit has
		// advanced Validators to the committee for the next height.
		h := height
		if child.height != 0 {
			h = child.height
		}
		state := b.stored()
		set := state.Validators
		if h == state.LastBlockHeight {
			set = state.LastValidators
		} else {
			require.Equal(t, state.LastBlockHeight+1, h)
		}
		_, bv := set.GetByAddress(b.key.Key.Address)
		require.NotNil(t, bv)
		require.Equal(t, in.Mode, bv.VotingPower)
		out := [18]int64{in.Profile, in.Route, in.Ahead}
		copy(out[3:11], row[2:])
		copy(out[11:], []int64{child.height, child.embedded, child.miss, child.prevotes,
			child.precommits, child.seen, bv.VotingPower})
		rows = append(rows, out)
	}
	advance := func(sample func(int64)) {
		t.Helper()
		saved := b.blockStore.LoadSeenCommit(height)
		require.NotNil(t, saved)
		for step := int64(1); step <= in.Ahead; step++ {
			trace.sample = func(event int64, observed childStep) {
				child = observed
				require.Equal(t, height+step, child.height)
				sample(event)
			}
			driveSuccessor(t, in, a, b, nil, bw, &trace)
			require.Equal(t, height+step, b.stored().LastBlockHeight)
			require.Equal(t, saved, b.blockStore.LoadSeenCommit(height))
		}
	}
	replayLate(t, in.Mode, in.Route, a, b, in.YEL, record, advance)
	require.True(t, a.stored().LastBlockID.Equals(b.blockStore.LoadSeenCommit(height).BlockID))
	return rows, trace.children
}
