package consensus

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"testing"
	"time"

	dbm "github.com/cometbft/cometbft-db"
	abcicli "github.com/cometbft/cometbft/abci/client"
	abci "github.com/cometbft/cometbft/abci/types"
	cfg "github.com/cometbft/cometbft/config"
	cstypes "github.com/cometbft/cometbft/consensus/types"
	"github.com/cometbft/cometbft/crypto/secp256k1eth"
	"github.com/cometbft/cometbft/libs/log"
	"github.com/cometbft/cometbft/mempool"
	"github.com/cometbft/cometbft/p2p"
	"github.com/cometbft/cometbft/privval"
	cmtproto "github.com/cometbft/cometbft/proto/tendermint/types"
	"github.com/cometbft/cometbft/proxy"
	sm "github.com/cometbft/cometbft/state"
	"github.com/cometbft/cometbft/store"
	"github.com/cometbft/cometbft/types"
	"github.com/stretchr/testify/require"
)

func TestEtnaWait(t *testing.T) {
	cases := [][]int64{{3, 2}, {3, 3}, {4, 2}, {6, 0}, {7, 0}}
	inputs := cases
	if raw, ok := os.LookupEnv("ETNA_WAIT_INPUT"); ok {
		inputs = nil
		require.NoError(t, json.Unmarshal([]byte(raw), &inputs))
	}
	require.NotEmpty(t, inputs)
	for _, input := range inputs {
		require.Contains(t, cases, input)
		trace := etnaWaitTrace(t, input[0], input[1], nil)
		require.NotEmpty(t, trace)
		data, err := json.Marshal(trace)
		require.NoError(t, err)
		fmt.Println("ETNA " + string(data))
	}
}

// Block the actual local ABCI client at a channel rendezvous. The controller
// may inspect consensus while receiveRoutine is suspended inside that call.
type etnaWaitApp struct {
	abci.BaseApplication
	mode     int64
	entered  chan string
	release  chan struct{}
	process  *abci.RequestProcessProposal
	finalize *abci.RequestFinalizeBlock
	calls    []string
}

func (a *etnaWaitApp) ProcessProposal(_ context.Context, req *abci.RequestProcessProposal) (*abci.ResponseProcessProposal, error) {
	a.process = req
	a.calls = append(a.calls, "process")
	if a.mode == 3 || a.mode == 7 {
		a.entered <- "process"
		<-a.release
	}
	status := abci.ResponseProcessProposal_ACCEPT
	if a.mode == 4 {
		status = abci.ResponseProcessProposal_REJECT
	}
	return &abci.ResponseProcessProposal{Status: status}, nil
}

func (a *etnaWaitApp) FinalizeBlock(ctx context.Context, req *abci.RequestFinalizeBlock) (*abci.ResponseFinalizeBlock, error) {
	a.finalize = req
	a.calls = append(a.calls, "finalize")
	if a.mode == 6 || a.mode == 7 {
		a.entered <- "finalize"
		<-a.release
	}
	res, err := a.BaseApplication.FinalizeBlock(ctx, req)
	res.AppHash = req.Hash
	return res, err
}

func (a *etnaWaitApp) Commit(ctx context.Context, req *abci.RequestCommit) (*abci.ResponseCommit, error) {
	a.calls = append(a.calls, "commit")
	return a.BaseApplication.Commit(ctx, req)
}

// Pause after one stock consensus step, before the next select can drain queues.
// A single step may synchronously apply the decided block and enter a new height.
func (a *etnaWaitApp) step(t *testing.T, cs *State, want string, observe func()) {
	t.Helper()
	a.entered = make(chan string, 1)
	a.release = make(chan struct{})
	done := make(chan struct{})
	go func() {
		defer close(done)
		cs.receiveRoutine(cs.nSteps + 1)
	}()
	// Even a failed assertion in observe must release and join the receiver
	// before test cleanup closes its stores.
	defer func() {
		close(a.release)
		select {
		case <-done:
		case <-time.After(5 * time.Second):
			t.Fatal("consensus did not finish its step")
		}
		select {
		case <-cs.done:
			t.Fatal("receiveRoutine stopped unexpectedly")
		default:
		}
		require.Empty(t, a.entered)
		require.Zero(t, cs.nSteps)
	}()
	if want != "" {
		select {
		case got := <-a.entered:
			require.Equal(t, want, got)
			observe()
		case <-done:
			t.Fatalf("consensus returned before %s", want)
		case <-time.After(5 * time.Second):
			t.Fatalf("did not enter %s", want)
		}
	}
}

func etnaWaitPV(dir string) *privval.FilePV {
	pv := privval.NewFilePV(secp256k1eth.GenPrivKey(), filepath.Join(dir, "key"), filepath.Join(dir, "state"))
	pv.Save()
	return pv
}

// Bootstrap the parent with a signed commit. Only the parent block ID is symbolic.
func etnaWaitParent(t *testing.T, keys []*privval.FilePV, vs *types.ValidatorSet) (sm.State, *types.Commit) {
	t.Helper()
	params := types.DefaultConsensusParams()
	params.Validator.PubKeyTypes = []string{secp256k1eth.KeyType}
	st := sm.State{
		Version: sm.InitStateVersion, ChainID: "etna-wait", InitialHeight: 1, LastBlockHeight: 41,
		LastBlockID:    types.BlockID{Hash: make([]byte, 32), PartSetHeader: types.PartSetHeader{Total: 1, Hash: make([]byte, 32)}},
		LastValidators: vs, Validators: vs, NextValidators: vs.CopyIncrementProposerPriority(1),
		LastHeightValidatorsChanged: 42, ConsensusParams: *params, LastHeightConsensusParamsChanged: 42,
	}
	seen := &types.Commit{BlockID: st.LastBlockID, Height: 41, Signatures: make([]types.CommitSig, vs.Size())}
	for _, key := range keys {
		idx, v := vs.GetByAddress(key.Key.Address)
		vote := &types.Vote{ValidatorAddress: v.Address, ValidatorIndex: idx, Type: cmtproto.PrecommitType, Height: 41,
			BlockID: st.LastBlockID, Timestamp: time.Unix(1760000000, 0).UTC()}
		_, err := types.SignAndCheckVote(vote, key, st.ChainID, false)
		require.NoError(t, err)
		seen.Signatures[idx] = vote.CommitSig()
	}
	return st, seen
}

type etnaWaitStores struct {
	dir    string
	conn   proxy.AppConnConsensus
	states sm.Store
	blocks *store.BlockStore
}

func (s *etnaWaitStores) open(t *testing.T) {
	t.Helper()
	require.Nil(t, s.states)
	require.Nil(t, s.blocks)
	stateDB, err := dbm.NewGoLevelDB("state", s.dir)
	require.NoError(t, err)
	s.states = sm.NewStore(stateDB, sm.StoreOptions{})
	blockDB, err := dbm.NewGoLevelDB("blockstore", s.dir)
	require.NoError(t, err)
	s.blocks = store.NewBlockStore(blockDB)
}

func (s *etnaWaitStores) close() error {
	var blockErr, stateErr error
	if s.blocks != nil {
		blockErr, s.blocks = s.blocks.Close(), nil
	}
	if s.states != nil {
		stateErr, s.states = s.states.Close(), nil
	}
	return errors.Join(blockErr, stateErr)
}

func (s *etnaWaitStores) consensus(st sm.State) *State {
	pool, evidence := &mempool.NopMempool{}, sm.EmptyEvidencePool{}
	exec := sm.NewBlockExecutor(s.states, log.NewNopLogger(), s.conn, pool, evidence, s.blocks)
	return NewState(cfg.DefaultConsensusConfig(), st, exec, s.blocks, pool, evidence)
}

func etnaWaitNode(t *testing.T, local *privval.FilePV, app abcicli.Client, st sm.State, seen *types.Commit) (*State, *etnaWaitStores) {
	t.Helper()
	return etnaWaitNodeAt(t, t.TempDir(), local, app, st, seen)
}

func etnaWaitNodeAt(t *testing.T, dir string, local *privval.FilePV, app abcicli.Client, st sm.State, seen *types.Commit) (*State, *etnaWaitStores) {
	t.Helper()
	s := &etnaWaitStores{dir: dir, conn: proxy.NewAppConnConsensus(app, proxy.NopMetrics())}
	t.Cleanup(func() { require.NoError(t, s.close()) })
	s.open(t)
	require.NoError(t, s.states.Bootstrap(st))
	require.NoError(t, s.blocks.SaveSeenCommit(st.LastBlockHeight, seen))
	cs := s.consensus(st)
	bus := types.NewEventBus()
	require.NoError(t, bus.Start())
	t.Cleanup(func() { require.NoError(t, bus.Stop()) })
	cs.SetEventBus(bus)
	cs.SetPrivValidator(local)
	return cs, s
}

func (a *etnaWaitApp) start(t *testing.T, local, proposer *privval.FilePV, power int64) (*State, sm.Store, types.BlockID) {
	t.Helper()
	keys := []*privval.FilePV{local}
	vals := []*types.Validator{types.NewValidator(local.Key.PubKey, 1)}
	if power > 0 {
		keys = append(keys, proposer)
		vals = append(vals, types.NewValidator(proposer.Key.PubKey, power))
	}
	vs := types.NewValidatorSet(vals)
	require.Equal(t, proposer.Key.Address, vs.GetProposer().Address)
	st, seen := etnaWaitParent(t, keys, vs)
	cs, stores := etnaWaitNode(t, local, abcicli.NewLocalClient(nil, a), st, seen)
	cs.updateRoundStep(0, cstypes.RoundStepPropose)
	block, err := st.MakeBlock(42, []types.Tx{{'X'}}, seen, nil, proposer.Key.Address)
	require.NoError(t, err)
	parts, err := block.MakePartSet(types.BlockPartSizeBytes)
	require.NoError(t, err)
	id := types.BlockID{Hash: block.Hash(), PartSetHeader: parts.Header()}
	proposal := types.NewProposal(42, 0, -1, id)
	proposal.Timestamp = block.Time
	pb := proposal.ToProto()
	require.NoError(t, proposer.SignProposal(st.ChainID, pb))
	proposal.Signature = pb.Signature
	require.NoError(t, proposal.ValidateBasic())
	var sender p2p.ID
	if power > 0 {
		sender = "proposer"
	}
	require.NoError(t, cs.SetProposalAndBlock(proposal, block, parts, sender))
	return cs, stores.states, id
}

// A continuation can deliver the still-queued inputs after the first signed
// vote. Keep this type here so the original wait test can still run alone.
type etnaWaitQueue struct {
	cs          *State
	states      sm.Store
	local, peer *privval.FilePV
	saved       func() privval.FilePVLastSignState
	checkVote   func(*types.Vote, cmtproto.SignedMsgType)
}

func etnaWaitTrace(t *testing.T, mode, power int64, drain func(etnaWaitQueue)) [][10]int64 {
	t.Helper()
	dir := t.TempDir()
	local := etnaWaitPV(dir)
	proposer := local
	if power > 0 {
		proposer = etnaWaitPV(t.TempDir())
	}
	a := &etnaWaitApp{mode: mode}
	cs, states, id := a.start(t, local, proposer, power)
	signers := cs.Validators.Copy()
	// No ticker goroutine. Deliver controlled expirations via the stock ticker's output.
	timers := cs.timeoutTicker.(*timeoutTicker).tockChan
	timer := timeoutInfo{Height: 42, Round: 0, Step: cstypes.RoundStepPropose}
	saved := func() privval.FilePVLastSignState {
		return privval.LoadFilePV(filepath.Join(dir, "key"), filepath.Join(dir, "state")).LastSignState
	}
	var rows [][10]int64
	var first int64
	sample := func(event int64, peers, ticks int) {
		t.Helper()
		st, err := states.Load()
		require.NoError(t, err)
		require.Len(t, cs.peerMsgQueue, peers)
		require.Len(t, timers, ticks)
		require.Zero(t, cs.Round)
		require.Equal(t, st.LastBlockHeight+1, cs.Height)
		// Comet writes the block and seen commit before calling FinalizeBlock.
		// The state store advances only once the ABCI Commit has returned.
		var stored int64
		if block := cs.blockStore.LoadBlock(42); block != nil {
			require.True(t, block.HashesTo(id.Hash))
			seen := cs.blockStore.LoadSeenCommit(42)
			require.NotNil(t, seen)
			require.True(t, seen.BlockID.Equals(id))
			require.NoError(t, signers.VerifyCommit(cs.state.ChainID, id, 42, seen))
			stored = 1
		}
		require.Equal(t, event >= 4, stored == 1)
		if event == 5 {
			require.Equal(t, int64(42), st.LastBlockHeight)
			require.True(t, st.LastBlockID.Equals(id))
			require.Equal(t, []byte(id.Hash), st.AppHash)
		} else {
			require.Equal(t, int64(41), st.LastBlockHeight)
		}
		rows = append(rows, [10]int64{mode, power, event, cs.Height, int64(cs.Round), first,
			int64(len(cs.peerMsgQueue)), int64(len(timers)), st.LastBlockHeight, stored})
	}
	checkVote := func(v *types.Vote, kind cmtproto.SignedMsgType) {
		t.Helper()
		require.NotNil(t, v)
		idx, _ := signers.GetByAddress(local.Key.Address)
		require.Equal(t, idx, v.ValidatorIndex)
		require.Equal(t, kind, v.Type)
		require.Equal(t, int64(42), v.Height)
		require.Zero(t, v.Round)
		require.NoError(t, v.ValidateBasic())
		require.NoError(t, v.Verify(cs.state.ChainID, local.Key.PubKey))
		s := saved()
		require.Equal(t, v.Height, s.Height)
		require.Equal(t, v.Round, s.Round)
		require.Equal(t, int8(kind)+1, s.Step)
		require.Equal(t, v.Signature, []byte(s.Signature))
		require.Equal(t, types.VoteSignBytes(cs.state.ChainID, v.ToProto()), []byte(s.SignBytes))
	}
	var peer *types.Vote
	var hold string
	var peers, ticks int
	if mode == 3 || mode == 7 {
		hold = "process"
		ticks = 1
		if power > 0 {
			peers = 1
			idx, v := cs.Validators.GetByAddress(proposer.Key.Address)
			peer = &types.Vote{Height: 42, Type: cmtproto.PrevoteType, ValidatorIndex: idx, ValidatorAddress: v.Address, Timestamp: time.Now().UTC()}
			_, err := types.SignAndCheckVote(peer, proposer, cs.state.ChainID, false)
			require.NoError(t, err)
			require.NoError(t, peer.Verify(cs.state.ChainID, v.PubKey))
		}
	}
	before := saved()
	a.step(t, cs, hold, func() {
		if peer != nil {
			_, err := cs.AddVote(peer, "peer")
			require.NoError(t, err)
		}
		timers <- timer
		require.Equal(t, cstypes.RoundStepPropose, cs.Step)
		require.Empty(t, cs.internalMsgQueue)
		require.Equal(t, before, saved())
		sample(1, peers, ticks)
	})
	require.Equal(t, []string{"process"}, a.calls)
	require.Equal(t, int64(42), a.process.Height)
	require.Equal(t, []byte(id.Hash), a.process.Hash)
	require.Equal(t, cstypes.RoundStepPrevote, cs.Step)
	require.Len(t, cs.internalMsgQueue, 1)
	mi := <-cs.internalMsgQueue
	vote := mi.Msg.(*VoteMessage).Vote
	checkVote(vote, cmtproto.PrevoteType)
	if vote.BlockID.IsZero() {
		first = 2
	} else {
		require.True(t, vote.BlockID.Equals(id))
		first = 1
	}
	require.Equal(t, mode == 4, first == 2)
	sample(2, peers, ticks)
	if drain != nil {
		require.Equal(t, int64(3), mode)
		cs.internalMsgQueue <- mi
		drain(etnaWaitQueue{cs: cs, states: states, local: local, peer: proposer, saved: saved, checkVote: checkVote})
		require.Equal(t, []string{"process"}, a.calls)
		return rows
	}
	if ticks > 0 {
		cs.handleTimeout(<-timers, cs.RoundState)
		require.Equal(t, cstypes.RoundStepPrevote, cs.Step)
		require.Empty(t, cs.internalMsgQueue)
	}
	if peer != nil {
		// Deliver the peer input without also delivering our own prevote.
		require.Nil(t, cs.Votes.Prevotes(0).GetByAddress(peer.ValidatorAddress))
		cs.handleMsg(<-cs.peerMsgQueue)
		require.Equal(t, peer, cs.Votes.Prevotes(0).GetByAddress(peer.ValidatorAddress))
		if power == 3 {
			require.Equal(t, cstypes.RoundStepPrecommit, cs.Step)
			require.Len(t, cs.internalMsgQueue, 1)
			pre := (<-cs.internalMsgQueue).Msg.(*VoteMessage).Vote
			checkVote(pre, cmtproto.PrecommitType)
			require.True(t, pre.BlockID.IsZero())
		} else {
			require.Equal(t, cstypes.RoundStepPrevote, cs.Step)
			require.Empty(t, cs.internalMsgQueue)
			checkVote(vote, cmtproto.PrevoteType)
		}
		sample(3, 0, 0)
	}
	if power == 0 {
		cs.internalMsgQueue <- mi
		a.step(t, cs, "", nil)
		require.Equal(t, cstypes.RoundStepPrecommit, cs.Step)
		require.Len(t, cs.internalMsgQueue, 1)
		// There is only one proposal timeout for this round. Mode 7
		// already consumed it after the first prevote.
		ticks = 0
		a.step(t, cs, "finalize", func() {
			if mode == 6 {
				timers <- timer
				ticks = 1
			}
			require.Equal(t, cstypes.RoundStepCommit, cs.Step)
			require.Equal(t, int64(42), a.finalize.Height)
			require.Equal(t, a.process.Hash, a.finalize.Hash)
			require.Equal(t, []string{"process", "finalize"}, a.calls)
			pre := cs.Votes.Precommits(0).GetByAddress(local.Key.Address)
			checkVote(pre, cmtproto.PrecommitType)
			require.True(t, pre.BlockID.Equals(id))
			require.Equal(t, int64(42), cs.blockStore.Height())
			sample(4, 0, ticks)
		})
		require.Equal(t, []string{"process", "finalize", "commit"}, a.calls)
		require.Equal(t, cstypes.RoundStepNewHeight, cs.Step)
		require.Empty(t, cs.internalMsgQueue)
		sample(5, 0, ticks)
	}
	return rows
}
