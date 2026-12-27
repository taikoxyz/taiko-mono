package consensus

import (
	"encoding/json"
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
	"github.com/cometbft/cometbft/privval"
	cmtproto "github.com/cometbft/cometbft/proto/tendermint/types"
	"github.com/cometbft/cometbft/proxy"
	sm "github.com/cometbft/cometbft/state"
	"github.com/cometbft/cometbft/store"
	"github.com/cometbft/cometbft/types"
	"github.com/stretchr/testify/require"
)

type ballotInput struct {
	Mode, Height, Time, Power                        int64
	Steps                                            []int64
	Chain, Socket                                    string
	Tx, Next, Proposer, ParentHash, ParentID, PubKey []byte
}

// The Rust prefix supplies the parent hashes and one validator. Only the
// parent part-set header is symbolic. Stock builds the candidate and its ID.
func (in ballotInput) start(t *testing.T, app abcicli.Client, pv *privval.FilePV) (*State, *types.Block) {
	t.Helper()
	require.Equal(t, int64(3), in.Height)
	require.Len(t, in.ParentHash, 32)
	require.Len(t, in.ParentID, 32)
	require.Equal(t, pv.Key.PubKey.Bytes(), in.PubKey)
	v := types.NewValidator(pv.Key.PubKey, in.Power)
	vs := types.NewValidatorSet([]*types.Validator{v})
	require.Equal(t, vs.Hash(), in.Next)
	require.Equal(t, []byte(v.Address), in.Proposer)
	params := types.DefaultConsensusParams()
	params.Validator.PubKeyTypes = []string{secp256k1eth.KeyType}
	st := sm.State{
		Version: sm.InitStateVersion, ChainID: in.Chain, InitialHeight: 1,
		LastBlockHeight: in.Height - 1, AppHash: in.ParentHash,
		LastBlockID:     types.BlockID{Hash: in.ParentID, PartSetHeader: types.PartSetHeader{Total: 1, Hash: make([]byte, 32)}},
		LastResultsHash: sm.TxResultsHash([]*abci.ExecTxResult{{}}),
		LastValidators:  vs, Validators: vs, NextValidators: vs, LastHeightValidatorsChanged: in.Height,
		ConsensusParams: *params, LastHeightConsensusParamsChanged: in.Height,
	}
	seen := &types.Commit{Height: st.LastBlockHeight, BlockID: st.LastBlockID, Signatures: []types.CommitSig{{
		BlockIDFlag: types.BlockIDFlagCommit, ValidatorAddress: v.Address, Timestamp: time.Unix(in.Time, 0).UTC(),
	}}}
	sig, err := pv.Key.PrivKey.Sign(seen.VoteSignBytes(in.Chain, 0))
	require.NoError(t, err)
	seen.Signatures[0].Signature = sig
	block, err := st.MakeBlock(in.Height, []types.Tx{in.Tx}, seen, nil, in.Proposer)
	require.NoError(t, err)
	states := sm.NewStore(dbm.NewMemDB(), sm.StoreOptions{})
	blocks := store.NewBlockStore(dbm.NewMemDB())
	t.Cleanup(func() { require.NoError(t, states.Close()); require.NoError(t, blocks.Close()) })
	require.NoError(t, states.Bootstrap(st))
	require.NoError(t, blocks.SaveSeenCommit(st.LastBlockHeight, seen))
	conn := proxy.NewAppConnConsensus(app, proxy.NopMetrics())
	pool, evidence := &mempool.NopMempool{}, sm.EmptyEvidencePool{}
	exec := sm.NewBlockExecutor(states, log.NewNopLogger(), conn, pool, evidence, blocks)
	cs := NewState(cfg.DefaultConsensusConfig(), st, exec, blocks, pool, evidence)
	bus := types.NewEventBus()
	require.NoError(t, bus.Start())
	t.Cleanup(func() { require.NoError(t, bus.Stop()) })
	cs.SetEventBus(bus)
	cs.SetPrivValidator(pv)
	cs.updateRoundStep(0, cstypes.RoundStepPropose)
	return cs, block
}

func deliverBallotProposal(t *testing.T, cs *State, pv *privval.FilePV, block *types.Block) {
	t.Helper()
	parts, err := block.MakePartSet(types.BlockPartSizeBytes)
	require.NoError(t, err)
	id := types.BlockID{Hash: block.Hash(), PartSetHeader: parts.Header()}
	proposal := types.NewProposal(block.Height, 0, -1, id)
	proposal.Timestamp = block.Time
	pb := proposal.ToProto()
	require.NoError(t, pv.SignProposal(cs.state.ChainID, pb))
	proposal.Signature = pb.Signature
	require.NoError(t, proposal.ValidateBasic())
	require.NoError(t, cs.defaultSetProposal(proposal))
	for i := 0; i < int(parts.Total()); i++ {
		added, err := cs.addProposalBlockPart(&BlockPartMessage{Height: block.Height, Part: parts.GetPart(i)}, "")
		require.NoError(t, err)
		require.True(t, added)
	}
	cs.handleCompleteProposal(block.Height)
	require.Equal(t, cstypes.RoundStepPrevote, cs.Step)
}

func ballotVote(t *testing.T, cs *State, kind cmtproto.SignedMsgType) (*types.Vote, int64) {
	t.Helper()
	require.Len(t, cs.internalMsgQueue, 1)
	vote := (<-cs.internalMsgQueue).Msg.(*VoteMessage).Vote
	require.Equal(t, kind, vote.Type)
	require.Equal(t, cs.Height, vote.Height)
	require.Zero(t, vote.Round)
	require.Zero(t, vote.ValidatorIndex)
	require.NoError(t, vote.ValidateBasic())
	require.NoError(t, vote.Verify(cs.state.ChainID, cs.Validators.Validators[0].PubKey))
	if vote.BlockID.IsZero() {
		return vote, 2
	}
	require.True(t, vote.BlockID.Equals(cs.Proposal.BlockID))
	return vote, 1
}

// No reactor or timers. Deliver only the signed prevote. Its quorum drives
// the actual precommit path, and the precommit remains outside the vote set.
func TestEtnaBallot(t *testing.T) {
	path := os.Getenv("ETNA_BALLOT_INPUT")
	if path == "" {
		t.Skip("no ballot fixture")
	}
	raw, err := os.ReadFile(path)
	require.NoError(t, err)
	var in ballotInput
	require.NoError(t, json.Unmarshal(raw, &in))
	app := abcicli.NewSocketClient(in.Socket, true)
	require.NoError(t, app.Start())
	defer app.Stop()
	dir := t.TempDir()
	key, state := filepath.Join(dir, "key"), filepath.Join(dir, "state")
	pv := privval.NewFilePV(secp256k1eth.PrivKey{31: 2}, key, state)
	pv.Save()
	cs, block := in.start(t, app, pv)
	var last *types.Vote
	var prevote, precommit int64
	var rows [][]int64
	for i, step := range in.Steps {
		command := "sample"
		switch step {
		case 1:
			require.Zero(t, i)
		case 2:
			command = "poll"
		case 3:
			deliverBallotProposal(t, cs, pv, block)
			last, prevote = ballotVote(t, cs, cmtproto.PrevoteType)
		case 4:
			require.NotNil(t, last)
			require.Equal(t, cmtproto.PrevoteType, last.Type)
			added, err := cs.addVote(last, "")
			require.NoError(t, err)
			require.True(t, added)
			require.Equal(t, cstypes.RoundStepPrecommit, cs.Step)
			last, precommit = ballotVote(t, cs, cmtproto.PrecommitType)
		default:
			t.Fatalf("unknown ballot step %d", step)
		}

		echo, err := app.Echo(t.Context(), command)
		require.NoError(t, err)
		var sample struct {
			Head, Target, Ready, Fatal, Verdict int64
			Hash                                []byte
		}
		require.NoError(t, json.Unmarshal([]byte(echo.Message), &sample))
		if sample.Fatal != 0 {
			require.Equal(t, len(in.Steps)-1, i)
		}
		require.Empty(t, cs.internalMsgQueue)
		saved := privval.LoadFilePV(key, state).LastSignState
		var disk, locked int64
		if last == nil {
			require.Zero(t, saved.Height)
			require.Zero(t, saved.Step)
			require.Zero(t, sample.Verdict)
			require.Empty(t, sample.Hash)
		} else {
			require.NotZero(t, sample.Verdict)
			require.Equal(t, []byte(block.Hash()), sample.Hash)
			require.Equal(t, in.Height, saved.Height)
			require.Zero(t, saved.Round)
			disk = int64(saved.Step) - 1 // FilePV steps 2 and 3 are prevote and precommit.
			require.Equal(t, int64(last.Type), disk)
			require.Equal(t, last.Signature, []byte(saved.Signature))
			require.Equal(t, types.VoteSignBytes(in.Chain, last.ToProto()), []byte(saved.SignBytes))
		}
		if cs.LockedBlock != nil {
			require.Zero(t, cs.LockedRound)
			require.True(t, cs.LockedBlock.HashesTo(block.Hash()))
			locked = 1
		} else {
			require.Equal(t, int32(-1), cs.LockedRound)
		}
		rows = append(rows, []int64{in.Mode, step, sample.Head, sample.Target, sample.Ready,
			sample.Fatal, sample.Verdict, prevote, precommit, locked, disk})
	}
	result, err := json.Marshal(rows)
	require.NoError(t, err)
	fmt.Println("ETNA " + string(result))
}
