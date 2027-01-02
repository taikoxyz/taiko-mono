package consensus

import (
	"bytes"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"testing"

	cfg "github.com/cometbft/cometbft/config"
	cstypes "github.com/cometbft/cometbft/consensus/types"
	"github.com/cometbft/cometbft/libs/events"
	"github.com/cometbft/cometbft/mempool"
	"github.com/cometbft/cometbft/privval"
	cmtproto "github.com/cometbft/cometbft/proto/tendermint/types"
	sm "github.com/cometbft/cometbft/state"
	"github.com/cometbft/cometbft/types"
	"github.com/stretchr/testify/require"
)

// Only intercept synchronous replay votes. Other methods pass through
// to the selected signer, and round one returns to the local FilePV.
type walReplaySigner struct {
	types.PrivValidator
	sign func(string, *cmtproto.Vote) error
}

func (s walReplaySigner) SignVote(chain string, vote *cmtproto.Vote) error {
	return s.sign(chain, vote)
}

// WALSigner supplies a replay-only signer for the synthetic voter. It can
// inspect a synchronous retry and check service counts after round one.
type WALSigner func(t *testing.T, dir, chain string, voter types.MockPV, paused func()) (types.PrivValidator, func(retained bool))

// CheckWAL controls the presence of the previous marker and supplies the round change.
// Stock consensus acquires the lock, replays the WAL and chooses the votes.
func CheckWAL(t *testing.T, st sm.State, exec *sm.BlockExecutor, blocks sm.BlockStore,
	keys map[string]types.PrivValidator, retained bool, service WALSigner,
) {
	t.Helper()
	height := st.LastBlockHeight + 1
	require.Greater(t, height, st.InitialHeight)
	seen := blocks.LoadSeenCommit(st.LastBlockHeight)
	dir := t.TempDir()
	key, state := filepath.Join(dir, "key"), filepath.Join(dir, st.ChainID+".json")
	// Choose a local voter that proposes in neither round.
	next := st.Validators.CopyIncrementProposerPriority(1)
	var local *types.Validator
	for _, v := range st.Validators.Validators {
		if !bytes.Equal(st.Validators.GetProposer().Address, v.Address) && !bytes.Equal(next.GetProposer().Address, v.Address) {
			local = v
			break
		}
	}
	require.NotNil(t, local)
	total := st.Validators.TotalVotingPower()
	require.Less(t, 3*local.VotingPower, total)
	require.Greater(t, 3*(total-local.VotingPower), 2*total)
	voter := keys[local.Address.String()].(types.MockPV)
	pv := privval.NewFilePV(voter.PrivKey, key, state)
	pv.Save()

	wal, err := NewWAL(filepath.Join(dir, "wal"))
	require.NoError(t, err)
	require.NoError(t, wal.Start())
	defer func() {
		require.NoError(t, wal.Stop())
		wal.Wait()
	}()
	if retained {
		require.NoError(t, wal.WriteSync(EndHeightMessage{st.LastBlockHeight}))
	}
	bus := types.NewEventBus()
	require.NoError(t, bus.Start())
	defer bus.Stop()
	start := func() *State {
		cs := NewState(cfg.DefaultConsensusConfig(), st, exec, blocks, &mempool.NopMempool{}, sm.EmptyEvidencePool{})
		cs.SetEventBus(bus)
		cs.wal = wal
		return cs
	}
	cs := start()
	cs.SetPrivValidator(privval.LoadFilePV(key, state))
	peer := func(msg Message) {
		mi := msgInfo{Msg: msg, PeerID: "peer"}
		require.NoError(t, wal.Write(mi))
		cs.handleMsg(mi)
	}
	propose := func(round int32) types.BlockID {
		addr := cs.Validators.GetProposer().Address
		block, err := st.MakeBlock(height, []types.Tx{{byte(round)}}, seen, nil, addr)
		require.NoError(t, err)
		parts, err := block.MakePartSet(types.BlockPartSizeBytes)
		require.NoError(t, err)
		id := types.BlockID{Hash: block.Hash(), PartSetHeader: parts.Header()}
		proposal := types.NewProposal(height, round, -1, id)
		pb := proposal.ToProto()
		require.NoError(t, keys[addr.String()].SignProposal(st.ChainID, pb))
		proposal.Signature = pb.Signature
		peer(&ProposalMessage{Proposal: proposal})
		for i := 0; i < int(parts.Total()); i++ {
			peer(&BlockPartMessage{Height: height, Round: round, Part: parts.GetPart(i)})
		}
		require.True(t, cs.ProposalBlock.HashesTo(id.Hash))
		return id
	}

	prevote := func(round int32, id types.BlockID) {
		for i, v := range st.Validators.Validators {
			if bytes.Equal(v.Address, local.Address) {
				continue
			}
			vote := &types.Vote{Height: height, Round: round, Type: cmtproto.PrevoteType, BlockID: id,
				ValidatorIndex: int32(i), ValidatorAddress: v.Address, Timestamp: cs.ProposalBlock.Time}
			_, err := types.SignAndCheckVote(vote, keys[v.Address.String()], st.ChainID, false)
			require.NoError(t, err)
			peer(&VoteMessage{Vote: vote})
		}
		polka, ok := cs.Votes.Prevotes(round).TwoThirdsMajority()
		require.True(t, ok && polka.Equals(id))
	}

	begin := timeoutInfo{Height: height, Step: cstypes.RoundStepNewHeight}
	require.NoError(t, wal.Write(begin))
	cs.handleTimeout(begin, cs.RoundState)
	x := propose(0)
	prevote(0, x)
	require.True(t, cs.LockedBlock.HashesTo(x.Hash))
	require.Zero(t, cs.LockedRound)
	require.Len(t, cs.internalMsgQueue, 2)
	original := (<-cs.internalMsgQueue).Msg.(*VoteMessage).Vote
	require.Equal(t, cmtproto.PrevoteType, original.Type)
	require.Equal(t, height, original.Height)
	require.Zero(t, original.Round)
	require.True(t, original.BlockID.Equals(x))
	require.NoError(t, original.Verify(st.ChainID, local.PubKey))
	signed := (<-cs.internalMsgQueue).Msg.(*VoteMessage).Vote
	require.Equal(t, cmtproto.PrecommitType, signed.Type)
	require.Equal(t, height, signed.Height)
	require.Zero(t, signed.Round)
	require.True(t, signed.BlockID.Equals(x))
	require.NoError(t, signed.Verify(st.ChainID, local.PubKey))
	require.NoError(t, wal.FlushAndSync())
	before := privval.LoadFilePV(key, state).LastSignState
	require.Equal(t, height, before.Height)
	require.Zero(t, before.Round)
	require.EqualValues(t, 3, before.Step)
	require.Equal(t, types.VoteSignBytes(st.ChainID, signed.ToProto()), []byte(before.SignBytes))
	require.Equal(t, signed.Signature, []byte(before.Signature))

	// The vote and precommit columns describe round one. Replay uses
	// separate request, reply and queue columns for round zero.
	mode := 2
	if retained {
		mode = 1
	}
	var y types.BlockID
	code := func(hash []byte) int {
		switch {
		case len(hash) == 0:
			return 0
		case bytes.Equal(hash, x.Hash):
			return 1
		default:
			require.True(t, bytes.Equal(hash, y.Hash))
			return 2
		}
	}
	var rows [][8]int
	observe := func(step int, vote, precommit *types.Vote, queued int) {
		row := [8]int{mode, step, code(cs.LockedBlock.Hash()), 7: queued}
		if vote != nil {
			row[3] = code(vote.BlockID.Hash)
		}
		if precommit != nil {
			row[4] = code(precommit.BlockID.Hash)
		}
		rows = append(rows, row)
	}
	observe(1, nil, nil, 0)

	cs = start()
	saved, err := os.ReadFile(state)
	require.NoError(t, err)
	unchanged := func() {
		raw, err := os.ReadFile(state)
		require.NoError(t, err)
		require.Equal(t, saved, raw)
	}
	var signer types.PrivValidator
	var verify func(bool)
	var pending *cmtproto.Vote
	if service == nil {
		signer = privval.LoadFilePV(key, state)
	} else {
		signer, verify = service(t, dir, st.ChainID, voter, func() {
			require.NotNil(t, pending)
			require.Equal(t, cmtproto.PrecommitType, pending.Type)
			require.Equal(t, x.ToProto(), pending.BlockID)
			require.Zero(t, cs.LockedRound)
			require.True(t, cs.LockedBlock.HashesTo(x.Hash))
			require.Empty(t, cs.internalMsgQueue)
			unchanged()
		})
	}
	requests := 0
	cs.SetPrivValidator(walReplaySigner{signer, func(chain string, v *cmtproto.Vote) error {
		lock := code(cs.LockedBlock.Hash())
		require.Equal(t, st.ChainID, chain)
		require.Empty(t, cs.internalMsgQueue)
		requests++
		require.Equal(t, requests, int(v.Type)) // prevote, then precommit
		want := original.ToProto()
		if v.Type == cmtproto.PrecommitType {
			want = signed.ToProto()
		}
		// Consensus chooses the request time anew. FilePV must restore the
		// original precommit time even if the request timestamp differs.
		require.False(t, v.Timestamp.IsZero())
		want.Timestamp, want.Signature = v.Timestamp, nil
		require.Equal(t, want, v)
		pending = v
		err := signer.SignVote(chain, v)
		pending = nil
		reply := 1
		if err != nil {
			require.Equal(t, cmtproto.PrevoteType, v.Type)
			require.EqualError(t, err, fmt.Sprintf("error signing vote: step regression at height %d round 0. Got 2, last step 3", height))
			require.Empty(t, v.Signature)
			require.Nil(t, cs.LockedBlock)
			require.Equal(t, int32(-1), cs.LockedRound)
			reply = 2
		} else {
			require.Equal(t, cmtproto.PrecommitType, v.Type)
			require.Zero(t, cs.LockedRound)
			require.True(t, cs.LockedBlock.HashesTo(x.Hash))
			require.Equal(t, signed.Timestamp, v.Timestamp)
			require.Equal(t, signed.Signature, v.Signature)
			require.True(t, local.PubKey.VerifySignature(types.VoteExtensionSignBytes(chain, v), v.ExtensionSignature))
		}
		unchanged()
		rows = append(rows, [8]int{mode, 1 + requests, lock, 0, 0, int(v.Type), reply})
		return err
	}})
	err = cs.catchupReplay(height)
	cs.SetPrivValidator(privval.LoadFilePV(key, state))
	queued := len(cs.internalMsgQueue)
	if retained {
		require.NoError(t, err)
		require.Zero(t, cs.LockedRound)
		require.True(t, cs.LockedBlock.HashesTo(x.Hash))
		require.Equal(t, 2, requests)
		require.Equal(t, 1, queued)
		msg := <-cs.internalMsgQueue
		require.Empty(t, msg.PeerID)
		replayed := msg.Msg.(*VoteMessage).Vote
		require.Equal(t, signed, replayed)
		require.NoError(t, replayed.Verify(st.ChainID, local.PubKey))
		// SignAndCheckVote omits the extension when consensus disables it.
		require.Empty(t, replayed.Extension)
		require.Empty(t, replayed.ExtensionSignature)
	} else {
		require.ErrorContains(t, err, "WAL does not contain #ENDHEIGHT")
		require.Nil(t, cs.LockedBlock)
		require.Equal(t, int32(-1), cs.LockedRound)
		require.Zero(t, requests)
		require.Zero(t, queued)
	}
	require.Equal(t, before, privval.LoadFilePV(key, state).LastSignState)
	observe(4, nil, nil, queued)
	cs.enterNewRound(height, 1)
	y = propose(1)
	require.False(t, x.Equals(y))
	signedOne := func(kind cmtproto.SignedMsgType) *types.Vote {
		require.Len(t, cs.internalMsgQueue, 1)
		vote := (<-cs.internalMsgQueue).Msg.(*VoteMessage).Vote
		require.Equal(t, height, vote.Height)
		require.Equal(t, int32(1), vote.Round)
		require.Equal(t, kind, vote.Type)
		require.NoError(t, vote.Verify(st.ChainID, local.PubKey))
		after := privval.LoadFilePV(key, state).LastSignState
		require.Equal(t, height, after.Height)
		require.Equal(t, int32(1), after.Round)
		require.Equal(t, vote.Signature, []byte(after.Signature))
		return vote
	}
	vote := signedOne(cmtproto.PrevoteType)
	if retained {
		require.True(t, vote.BlockID.Equals(x))
	} else {
		require.True(t, vote.BlockID.Equals(y))
	}
	observe(5, vote, nil, 0)

	// This synchronous event follows the fresh polka and any unlock, before
	// enterPrecommit locks Y in the very same message handler.
	validEvents := 0
	require.NoError(t, cs.evsw.AddListenerForEvent("probe", types.EventValidBlock, func(data events.EventData) {
		rs := data.(cstypes.RoundState)
		require.Equal(t, height, rs.Height)
		require.Equal(t, int32(1), rs.ValidRound)
		require.True(t, rs.ValidBlock.HashesTo(y.Hash))
		polka, ok := rs.Votes.Prevotes(rs.ValidRound).TwoThirdsMajority()
		require.True(t, ok && polka.Equals(y))
		require.Nil(t, rs.LockedBlock)
		require.Equal(t, int32(-1), rs.LockedRound)
		require.Empty(t, cs.internalMsgQueue)
		require.Equal(t, vote.Signature, []byte(privval.LoadFilePV(key, state).LastSignState.Signature))
		validEvents++
		observe(6, vote, nil, 0)
	}))
	prevote(1, y)
	require.Equal(t, 1, validEvents)
	precommit := signedOne(cmtproto.PrecommitType)
	require.True(t, precommit.BlockID.Equals(y))
	require.Equal(t, int32(1), cs.LockedRound)
	require.True(t, cs.LockedBlock.HashesTo(y.Hash))
	observe(7, vote, precommit, 0)
	if service != nil {
		verify(retained)
	}
	out, err := json.Marshal(rows)
	require.NoError(t, err)
	fmt.Println("ETNA", string(out))
}
