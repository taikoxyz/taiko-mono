package consensus

import (
	"bytes"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/netip"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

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

// A was the sole parent validator. Apply both additions together so the
// stock proposer priorities determine who prepares the common envelope.
func recoveryRoster(t *testing.T, profile int64) (*types.ValidatorSet, *types.ValidatorSet) {
	t.Helper()
	require.Contains(t, []int64{1, 2, 3}, profile)
	validator := func(i byte) *types.Validator {
		power := int64(1)
		if profile == 2 {
			power += int64(i)
		} else if profile == 3 && i == 2 {
			power = 2
		}
		return types.NewValidator(secp256k1eth.PrivKey{31: 2 + i}.PubKey(), power)
	}
	parent := types.NewValidatorSet([]*types.Validator{validator(0)})
	current := parent.Copy()
	require.NoError(t, current.UpdateWithChangeSet([]*types.Validator{validator(1), validator(2)}))
	current.IncrementProposerPriority(1)
	require.Equal(t, parent.GetProposer().Address, current.GetProposer().Address)
	return parent, current
}

// The rollover fixture straddles the staking snapshot boundary at 128.
// All other G0 fixtures keep their original heights.
const rolloverCheckpoint int64 = 126

type recoveryInput struct {
	Plan                                []int64
	Replace                             bool
	Rollover                            bool
	ConfirmAfter                        int64
	Sockets                             []string
	Chain                               string
	Time                                int64
	ParentHash, ParentID, Current, Next []byte
}

type recoveryPeer struct {
	lateNode
	wire                          *lateWireApp
	stopped                       bool
	retained                      bool
	contested                     int64 // G0 height under vote, stable across commits.
	prevote, precommit, nilCommit *types.Vote
}

func (in recoveryInput) start(t *testing.T) []*recoveryPeer {
	t.Helper()
	require.Len(t, in.Sockets, 3)
	require.NotEmpty(t, in.Chain)
	require.Len(t, in.ParentID, 32)
	require.Len(t, in.ParentHash, 32)
	parent, current := recoveryRoster(t, in.Plan[0])
	next := current.CopyIncrementProposerPriority(1)
	require.Equal(t, in.Current, current.Hash())
	require.Equal(t, in.Next, next.Hash())
	params := types.DefaultConsensusParams()
	params.Validator.PubKeyTypes = []string{secp256k1eth.KeyType}
	initial, h := int64(1), int64(6)
	if in.Rollover {
		initial, h = rolloverCheckpoint-2, rolloverCheckpoint+3
	}
	st := sm.State{
		Version: sm.InitStateVersion, ChainID: in.Chain, InitialHeight: initial, LastBlockHeight: h - 1,
		LastBlockID: types.BlockID{Hash: in.ParentID, PartSetHeader: types.PartSetHeader{Total: 1, Hash: make([]byte, 32)}},
		AppHash:     in.ParentHash, LastResultsHash: sm.TxResultsHash([]*abci.ExecTxResult{{}}),
		LastValidators: parent, Validators: current, NextValidators: next, LastHeightValidatorsChanged: h,
		ConsensusParams: *params, LastHeightConsensusParamsChanged: h,
	}
	var seen *types.Commit
	var peers []*recoveryPeer
	for i, addr := range in.Sockets {
		require.NotContains(t, in.Sockets[:i], addr)
		host, ok := strings.CutPrefix(addr, "tcp://")
		require.True(t, ok)
		endpoint, err := netip.ParseAddrPort(host)
		require.NoError(t, err)
		require.True(t, endpoint.Addr().IsLoopback())
		require.NotZero(t, endpoint.Port())
		var dir string
		if in.Rollover {
			// Keep G0's stores and last signatures until the separate G1
			// execution has finished. The Rust caller owns the case directory.
			dir = filepath.Join(filepath.Dir(os.Getenv("ETNA_BALLOT_INPUT")), fmt.Sprintf("old-comet-%d", i))
			require.NoError(t, os.Mkdir(dir, 0o700))
		} else {
			dir = t.TempDir()
		}
		pv := privval.NewFilePV(secp256k1eth.PrivKey{31: byte(i + 2)}, filepath.Join(dir, "key"), filepath.Join(dir, "state"))
		pv.Save()
		if i == 0 {
			v := &types.Vote{Type: cmtproto.PrecommitType, Height: st.LastBlockHeight, BlockID: st.LastBlockID,
				ValidatorAddress: pv.Key.Address, Timestamp: time.Unix(in.Time, 0).UTC()}
			_, err := types.SignAndCheckVote(v, pv, st.ChainID, false)
			require.NoError(t, err)
			seen = &types.Commit{Height: st.LastBlockHeight, BlockID: st.LastBlockID, Signatures: []types.CommitSig{v.CommitSig()}}
			require.NoError(t, parent.VerifyCommit(st.ChainID, st.LastBlockID, st.LastBlockHeight, seen))
		}
		n := &recoveryPeer{lateNode: lateNode{t: t, dir: dir, key: pv}, retained: in.Rollover, contested: h}
		client := abcicli.NewSocketClient(addr, true)
		require.NoError(t, client.Start())
		t.Cleanup(func() { client.Stop() })
		n.wire = &lateWireApp{Client: client, log: &n.app}
		n.State, n.stores = etnaWaitNodeAt(t, dir, pv, n.wire, st.Copy(), seen)
		n.enterNewRound(h, 0)
		peers = append(peers, n)
	}
	return peers
}

func (n *recoveryPeer) sign(kind cmtproto.SignedMsgType, id types.BlockID) *types.Vote {
	n.t.Helper()
	return n.signAt(kind, 0, id)
}

// Serialize the vote from the local VoteSet before the next poll. A
// message in flight survives the sender and shares no slices with it.
func (n *recoveryPeer) signAt(kind cmtproto.SignedMsgType, round int32, id types.BlockID) *types.Vote {
	n.t.Helper()
	v := n.vote(kind, round, id)
	n.deliver(v)
	set := n.Votes.Prevotes(v.Round)
	if kind == cmtproto.PrecommitType {
		set = n.Votes.Precommits(v.Round)
	}
	data, err := set.GetByAddress(n.key.Key.Address).ToProto().Marshal()
	require.NoError(n.t, err)
	var wire cmtproto.Vote
	require.NoError(n.t, wire.Unmarshal(data))
	queued, err := types.VoteFromProto(&wire)
	require.NoError(n.t, err)
	require.Equal(n.t, v, queued)
	return queued
}

func (n *recoveryPeer) halt(addr, marker string) {
	t := n.t
	t.Helper()
	require.False(t, n.stopped)
	require.NoFileExists(t, marker)
	// Send only the fatal Echo. A pipelined Flush could still be waiting
	// for a response when the worker closes every connection.
	conn, err := net.DialTimeout("tcp", strings.TrimPrefix(addr, "tcp://"), time.Second)
	require.NoError(t, err)
	defer conn.Close()
	require.NoError(t, conn.SetDeadline(time.Now().Add(3*time.Second)))
	require.NoError(t, abci.WriteMessage(abci.ToRequestEcho("poll"), conn))
	reply, err := io.ReadAll(io.LimitReader(conn, 1))
	require.NoError(t, err)
	require.Empty(t, reply)
	select {
	case <-n.wire.Quit():
		require.Error(t, n.wire.Error())
	case <-time.After(3 * time.Second):
		t.Fatal("consensus connection is still live")
	}
	// A socket error alone cannot establish a safety halt. The Rust
	// server also has to observe the worker exit and record its cause.
	require.Eventually(t, func() bool {
		b, err := os.ReadFile(marker)
		return err == nil && string(b) == "1"
	}, 3*time.Second, time.Millisecond)
	n.stopped = true
}

// A precommit quorum can drive enterPrecommit and enterCommit in one
// handleMsg call. Inspect the still-queued message against the old set.
func (n *recoveryPeer) readNil(st sm.State) {
	t := n.t
	t.Helper()
	require.Nil(t, n.precommit)
	require.Len(t, n.internalMsgQueue, 1)
	v := (<-n.internalMsgQueue).Msg.(*VoteMessage).Vote
	require.NoError(t, v.ValidateBasic())
	require.Equal(t, n.contested, v.Height)
	require.Zero(t, v.Round)
	require.Equal(t, cmtproto.PrecommitType, v.Type)
	require.True(t, v.BlockID.IsZero())
	idx, _ := st.Validators.GetByAddress(n.key.Key.Address)
	require.Equal(t, idx, v.ValidatorIndex)
	require.Equal(t, n.key.Key.Address, v.ValidatorAddress)
	require.NoError(t, v.Verify(st.ChainID, n.key.Key.PubKey))
	n.nilCommit = v
}

// The collector can see a quorum even if no live recipient remains.
func collectRecoveryVotes(t *testing.T, st sm.State, peers []*recoveryPeer, round int32, kind cmtproto.SignedMsgType, id types.BlockID, skipStopped bool) (messages [3]*types.Vote, mask int64, ok bool) {
	t.Helper()
	h := peers[0].contested
	set := types.NewVoteSet(st.ChainID, h, round, kind, st.Validators)
	for i, n := range peers {
		v := n.prevote
		if kind == cmtproto.PrecommitType {
			v = n.precommit
		}
		if v == nil || (skipStopped && n.stopped) {
			continue
		}
		added, err := set.AddVote(v)
		require.NoError(t, err)
		require.True(t, added)
		messages[i] = v
		mask |= 1 << i
	}
	chosen, ok := set.TwoThirdsMajority()
	if ok {
		require.True(t, chosen.Equals(id))
		if kind == cmtproto.PrecommitType {
			commit := set.MakeExtendedCommit(st.ConsensusParams.ABCI).ToCommit()
			require.NoError(t, st.Validators.VerifyCommit(st.ChainID, id, h, commit))
		}
	}
	return messages, mask, ok
}

// Routes 2, 3 and 4 withhold B's prevote, precommit or both only from A.
func relayRecoveryVotes(t *testing.T, peers []*recoveryPeer, kind cmtproto.SignedMsgType, id types.BlockID, route int64) (mask, quorum int64) {
	t.Helper()
	st := peers[0].stored()
	messages, mask, ok := collectRecoveryVotes(t, st, peers, 0, kind, id, route == 1)
	if ok {
		quorum = 1
	}
	// Each peer has already ingested its own vote. Only reorder the
	// remaining precommits, leaving the passive collector unchanged.
	order := [3]int{0, 1, 2}
	if route >= 5 && kind == cmtproto.PrecommitType {
		// Routes 5–9 follow ABC in lexicographic order.
		order = [...][3]int{{0, 2, 1}, {1, 0, 2}, {1, 2, 0}, {2, 0, 1}, {2, 1, 0}}[route-5]
	}
	for i, n := range peers {
		if n.stopped {
			continue
		}
		local := n.Votes.Prevotes(0)
		if kind == cmtproto.PrecommitType {
			local = n.Votes.Precommits(0)
		}
		withhold := i == 0 && (route == 4 || (route == 2 && kind == cmtproto.PrevoteType) ||
			(route == 3 && kind == cmtproto.PrecommitType))
		for _, j := range order {
			v := messages[j]
			if v == nil || (withhold && j == 1) {
				continue
			}
			if n.Height != n.contested {
				break
			}
			if local.GetByAddress(v.ValidatorAddress) == nil {
				n.deliver(v)
			}
			require.Equal(t, v, local.GetByAddress(v.ValidatorAddress))
		}
		result, majority := local.TwoThirdsMajority()
		if withhold {
			require.Nil(t, local.GetByAddress(peers[1].key.Key.Address))
		} else {
			require.Equal(t, ok, majority)
		}
		if majority {
			require.True(t, result.Equals(id))
		}
		if kind == cmtproto.PrevoteType {
			if len(n.internalMsgQueue) > 0 {
				n.precommit = n.sign(cmtproto.PrecommitType, id)
			}
			require.Equal(t, majority, n.precommit != nil)
		} else {
			require.Equal(t, majority, n.stored().LastBlockHeight == n.contested)
			if majority {
				if len(n.internalMsgQueue) > 0 {
					require.Zero(t, i)
					n.readNil(st)
				}
				seen := n.blockStore.LoadSeenCommit(n.contested)
				require.NotNil(t, seen)
				require.NoError(t, st.Validators.VerifyCommit(st.ChainID, id, n.contested, seen))
				require.Equal(t, local.MakeExtendedCommit(st.ConsensusParams.ABCI).ToCommit().ToProto(), seen.ToProto())
			}
		}
	}
	return mask, quorum
}

// Read the last signed message even after a peer has stopped. Load the
// local consensus state independently from the collector's result.
func (n *recoveryPeer) check(id types.BlockID, peers []*recoveryPeer) (bool, int64) {
	t := n.t
	t.Helper()
	v := n.nilCommit
	if v == nil {
		v = n.precommit
	}
	if v == nil {
		v = n.prevote
	}
	n.checkLast(v)
	if v != nil {
		require.Equal(t, []byte(id.Hash), n.app.process.Hash)
	}
	return n.checkStored(id, peers, 0)
}

func (n *recoveryPeer) checkLast(v *types.Vote) {
	t := n.t
	t.Helper()
	require.Empty(t, n.internalMsgQueue)
	last := n.saved()
	require.Equal(t, last, n.key.LastSignState)
	if v == nil {
		require.Zero(t, last.Height)
		require.Empty(t, last.Signature)
		require.Empty(t, last.SignBytes)
		require.Empty(t, n.app.calls)
	} else {
		require.Equal(t, v.Height, last.Height)
		require.Equal(t, v.Round, last.Round)
		require.Equal(t, int8(v.Type)+1, last.Step)
		require.Equal(t, v.Signature, []byte(last.Signature))
		require.Equal(t, types.VoteSignBytes(n.state.ChainID, v.ToProto()), []byte(last.SignBytes))
	}
}

func (n *recoveryPeer) checkStored(id types.BlockID, peers []*recoveryPeer, round int32) (bool, int64) {
	n.t.Helper()
	return n.checkStoredProposal(id, peers, round, n.app.process)
}

// A locked validator can finalize a proposal processed only by its peers.
func (n *recoveryPeer) checkStoredProposal(id types.BlockID, peers []*recoveryPeer, round int32, proposal *abci.RequestProcessProposal) (bool, int64) {
	t := n.t
	t.Helper()
	st := n.stored()
	if st.LastBlockHeight == n.contested-1 {
		require.Nil(t, n.blockStore.LoadSeenCommit(n.contested))
		require.Nil(t, n.blockStore.LoadBlock(n.contested))
		require.Nil(t, n.app.finalize)
		require.NotContains(t, n.app.calls, "commit")
		return false, 0
	}
	require.Equal(t, n.contested, st.LastBlockHeight)
	require.True(t, id.Equals(st.LastBlockID))
	require.True(t, n.blockStore.LoadBlock(n.contested).HashesTo(id.Hash))
	require.Equal(t, cstypes.RoundStepNewHeight, n.Step)
	require.Equal(t, []byte(id.Hash), n.app.finalize.Hash)
	require.NotNil(t, proposal)
	require.Equal(t, []byte(id.Hash), proposal.Hash)
	require.Equal(t, proposal.Txs, n.app.finalize.Txs)
	require.Equal(t, []string{"finalize", "commit"}, n.app.calls[len(n.app.calls)-2:])
	// A peer saves the first sufficient set it receives. Resolve each
	// signature by validator address, independent of voting-power order.
	seen := n.blockStore.LoadSeenCommit(n.contested)
	require.NotNil(t, seen)
	require.NoError(t, seen.ValidateBasic())
	require.Equal(t, round, seen.Round)
	require.Len(t, seen.Signatures, len(peers))
	require.NoError(t, st.LastValidators.VerifyCommit(st.ChainID, id, n.contested, seen))
	var mask int64
	for i, sender := range peers {
		idx, val := st.LastValidators.GetByAddress(sender.key.Key.Address)
		require.NotNil(t, val)
		switch seen.Signatures[idx].BlockIDFlag {
		case types.BlockIDFlagAbsent:
			continue
		case types.BlockIDFlagNil:
			require.Equal(t, sender.nilCommit, seen.GetVote(idx))
		case types.BlockIDFlagCommit:
			require.Equal(t, sender.precommit, seen.GetVote(idx))
			mask |= 1 << i
		default:
			t.Fatalf("unexpected seen signature flag at %d", idx)
		}
	}
	return true, mask
}

// Read both stores with fresh handles, without restarting consensus.
func (n *recoveryPeer) checkReopened() {
	t := n.t
	t.Helper()
	prior := n.stored()
	seen := n.stores.blocks.LoadSeenCommit(n.contested).ToProto()
	n.State = nil
	require.NoError(t, n.stores.close())
	n.stores.open(t)

	loaded, err := n.stores.states.Load()
	require.NoError(t, err)
	require.True(t, loaded.Equals(prior))
	if n.retained {
		n.reportOld(loaded)
	}
	saved := n.stores.blocks.LoadSeenCommit(n.contested)
	require.Equal(t, seen, saved.ToProto())
	block := n.stores.blocks.LoadBlock(n.contested)
	if loaded.LastBlockHeight == n.contested-1 {
		require.Nil(t, saved)
		require.Nil(t, block)
		return
	}
	require.NotNil(t, block)
	require.True(t, block.HashesTo(loaded.LastBlockID.Hash))
	require.NoError(t, loaded.LastValidators.VerifyCommit(loaded.ChainID, loaded.LastBlockID, n.contested, saved))
}

// The H129 stake is one unit below the anchored minimum. Only A is due at H131.
func (n *recoveryPeer) reportOld(st sm.State) {
	t := n.t
	t.Helper()
	var role, current, next int64
	for i := range 3 {
		addr := secp256k1eth.PrivKey{31: byte(i + 2)}.PubKey().Address()
		if bytes.Equal(n.key.Key.Address, addr) {
			role = 1 << i
		}
		_, signer := st.Validators.GetByAddress(addr)
		require.NotNil(t, signer)
		current += signer.VotingPower << (2 * i)
		if _, future := st.NextValidators.GetByAddress(addr); future != nil {
			next += future.VotingPower << (2 * i)
		}
	}
	require.NotZero(t, role)
	require.Equal(t, int64(4), st.Validators.TotalVotingPower())
	require.Equal(t, int64(37), current)
	if st.LastBlockHeight == n.contested {
		require.Equal(t, int64(1), st.NextValidators.TotalVotingPower())
		require.Equal(t, int64(1), next)
	} else {
		require.Equal(t, n.contested-1, st.LastBlockHeight)
		require.Equal(t, current, next)
		require.Equal(t, int64(4), st.NextValidators.TotalVotingPower())
	}
	last := n.saved()
	require.Equal(t, n.key.LastSignState, last)
	data, err := json.Marshal([]int64{role, st.LastBlockHeight, current, next, last.Height, int64(last.Round), int64(last.Step)})
	require.NoError(t, err)
	fmt.Println("ETNA-OLD " + string(data))
}

// Keep the contested VoteSets across updateToState. Verify each received
// entry against that sender's queued block vote, including A's own vote.
func receivedRecovery(t *testing.T, set *types.VoteSet, peers []*recoveryPeer, id types.BlockID) int64 {
	t.Helper()
	var mask int64
	for i, n := range peers {
		v := set.GetByAddress(n.key.Key.Address)
		if v == nil {
			continue
		}
		require.True(t, v.BlockID.Equals(id))
		require.Equal(t, v, set.GetByIndex(v.ValidatorIndex))
		want := n.prevote
		if set.Type() == byte(cmtproto.PrecommitType) {
			want = n.precommit
		}
		require.Equal(t, want, v)
		mask |= 1 << i
	}
	return mask
}

func TestEtnaRecoveryQuorum(t *testing.T) {
	input := os.Getenv("ETNA_BALLOT_INPUT")
	if input == "" {
		t.Skip("no three-node ABCI fixture")
	}
	data, err := os.ReadFile(input)
	require.NoError(t, err)
	var in recoveryInput
	require.NoError(t, json.Unmarshal(data, &in))
	require.Len(t, in.Plan, 5)
	require.Contains(t, []int64{1, 2}, in.Plan[0])
	route := in.Plan[4]
	stable := in.Plan[1] == 4
	if stable {
		require.Equal(t, []int64{4, 4, 4, 0}, in.Plan[1:])
	} else {
		require.Contains(t, []int64{1, 2, 3}, in.Plan[1])
		for _, cut := range in.Plan[2:4] {
			require.Contains(t, []int64{0, 1, 2, 3}, cut)
		}
		require.Contains(t, []int64{0, 1, 2, 3, 4, 5, 6, 7, 8, 9}, route)
		if route >= 2 {
			for _, cut := range in.Plan[1:4] {
				require.GreaterOrEqual(t, cut, int64(2))
			}
			if route == 3 || route == 4 {
				require.Equal(t, int64(3), in.Plan[1])
			}
		}
	}
	peers := in.start(t)
	a := peers[0]
	a.app.step(t, a.State, "", nil)
	prop, parts := a.Proposal, a.ProposalBlockParts
	require.NotNil(t, prop)
	id := prop.BlockID
	require.NoError(t, prop.ValidateBasic())
	require.True(t, a.key.Key.PubKey.VerifySignature(types.ProposalSignBytes(in.Chain, prop.ToProto()), prop.Signature))
	require.True(t, a.ProposalBlock.HashesTo(id.Hash))
	require.True(t, parts.HasHeader(id.PartSetHeader))
	require.Len(t, a.ProposalBlock.Txs, 1)
	require.Equal(t, []string{"prepare", "process"}, a.app.calls)
	a.prevote = a.sign(cmtproto.PrevoteType, id)
	aVotes, aCommits := a.Votes.Prevotes(0), a.Votes.Precommits(0)

	var rows [][]int64
	var offered, prevoteQC, offeredCommit, commitQC int64
	sample := func(step int64) {
		t.Helper()
		var halted, prevotes, precommits, applied int64
		var saved [3]int64
		for i, n := range peers {
			if n.stopped {
				halted |= 1 << i
			}
			if n.prevote != nil {
				prevotes |= 1 << i
			}
			if n.precommit != nil {
				precommits |= 1 << i
			}
			ok, mask := n.check(id, peers)
			saved[i] = mask
			if ok {
				applied |= 1 << i
			}
		}
		var nilVote int64
		if a.nilCommit != nil {
			require.False(t, aVotes.HasTwoThirdsMajority())
			require.True(t, aCommits.HasTwoThirdsMajority())
			require.Nil(t, aCommits.GetByAddress(a.key.Key.Address))
			nilVote = 1
		}
		rows = append(rows, append(in.Plan[:5:5], step, halted, prevotes, offered, prevoteQC,
			precommits, offeredCommit, commitQC, applied, receivedRecovery(t, aVotes, peers, id),
			receivedRecovery(t, aCommits, peers, id), nilVote, saved[0], saved[1], saved[2]))
	}
	poll := func(cut int64) {
		t.Helper()
		for i, n := range peers {
			if in.Plan[i+1] == cut {
				n.halt(in.Sockets[i], filepath.Join(filepath.Dir(input), fmt.Sprintf("halt-%d", i)))
			}
		}
	}

	sample(1)
	if in.Replace {
		var first string
		for i, n := range peers {
			reply, err := n.wire.Echo(t.Context(), "replace")
			require.NoError(t, err)
			if i == 0 {
				first = reply.Message
				require.NotEmpty(t, first)
				require.False(t, strings.ContainsAny(first, "\r\n"))
			} else {
				require.Equal(t, first, reply.Message)
			}
		}
		fmt.Println("ETNA-VIEWS " + first)
	} else if !stable {
		for _, n := range peers {
			reply, err := n.wire.Echo(t.Context(), "recover")
			require.NoError(t, err)
			require.Equal(t, "1", reply.Message)
		}
	}
	poll(0)
	sample(2)
	for _, n := range peers[1:] {
		if n.stopped {
			continue
		}
		n.handleMsg(msgInfo{Msg: &ProposalMessage{Proposal: prop}, PeerID: "peer"})
		for j := 0; j < int(parts.Total()); j++ {
			n.handleMsg(msgInfo{Msg: &BlockPartMessage{Height: n.contested, Round: 0, Part: parts.GetPart(j)}, PeerID: "peer"})
		}
		require.Equal(t, []string{"process"}, n.app.calls)
		require.Equal(t, a.app.process.Txs, n.app.process.Txs)
		n.prevote = n.sign(cmtproto.PrevoteType, id)
	}
	sample(3)
	poll(1)
	sample(4)
	offered, prevoteQC = relayRecoveryVotes(t, peers, cmtproto.PrevoteType, id, route)
	sample(5)
	poll(2)
	sample(6)
	offeredCommit, commitQC = relayRecoveryVotes(t, peers, cmtproto.PrecommitType, id, route)
	sample(7)
	poll(3)
	if stable {
		for _, n := range peers {
			reply, err := n.wire.Echo(t.Context(), "poll")
			require.NoError(t, err)
			require.Equal(t, "ready", reply.Message)
		}
	}
	sample(8)
	for _, n := range peers {
		n.checkReopened()
	}
	out, err := json.Marshal(rows)
	require.NoError(t, err)
	fmt.Println("ETNA " + string(out))
}
