package consensus

import (
	"bytes"
	"encoding/json"
	"fmt"
	"net/netip"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	abcicli "github.com/cometbft/cometbft/abci/client"
	cstypes "github.com/cometbft/cometbft/consensus/types"
	"github.com/cometbft/cometbft/crypto/merkle"
	"github.com/cometbft/cometbft/crypto/secp256k1eth"
	"github.com/cometbft/cometbft/libs/protoio"
	"github.com/cometbft/cometbft/privval"
	cmtproto "github.com/cometbft/cometbft/proto/tendermint/types"
	"github.com/cometbft/cometbft/proxy"
	sm "github.com/cometbft/cometbft/state"
	"github.com/cometbft/cometbft/types"
	"github.com/stretchr/testify/require"
)

type rolloverInput struct {
	Sockets      []string
	Genesis      []string
	Mode, Cut    int64
	Early, Poll  int64
	Target, Stop int64
	OldChain     string
	RecoveryTime int64
	ParentHash   []byte
}

type rolloverTrace struct {
	peers []*recoveryPeer
	paths []string
	doc   *types.GenesisDoc
	last  [3]*types.Vote // Last FilePV vote, even when that key leaves the set.
	seen  *types.Commit  // Compare with the next block's LastCommit.
}

// Pack A, B and C's powers in base four, independent of Comet's sort order.
func (r *rolloverTrace) roster(t *testing.T, vs *types.ValidatorSet) int64 {
	t.Helper()
	var code, power int64
	for i, n := range r.peers {
		if _, v := vs.GetByAddress(n.key.Key.Address); v != nil {
			require.Equal(t, n.key.Key.PubKey, v.PubKey)
			require.Contains(t, []int64{1, 2}, v.VotingPower)
			power += v.VotingPower
			code |= v.VotingPower << (2 * i)
		}
	}
	require.Equal(t, int64(3), power)
	require.Equal(t, power, vs.TotalVotingPower())
	return code
}

// Read the exact Rust recovery document and mirror the already completed
// InitChain (no validator or parameter overrides). No G0 block is imported.
func (in rolloverInput) start(t *testing.T) *rolloverTrace {
	t.Helper()
	require.Len(t, in.Genesis, 3)
	doc, err := types.GenesisDocFromFile(in.Genesis[0])
	require.NoError(t, err)
	require.NotEmpty(t, in.OldChain)
	require.NotEqual(t, in.OldChain, doc.ChainID)
	require.Equal(t, rolloverCheckpoint+1, doc.InitialHeight)
	require.Equal(t, time.Unix(in.RecoveryTime, 0).UTC(), doc.GenesisTime)
	require.Empty(t, doc.AppState)
	// START-10-21 also fixes the authority, which InitChain does not expose.
	require.Equal(t, &types.ConsensusParams{
		Block:     types.BlockParams{MaxBytes: 2_097_152, MaxGas: -1},
		Evidence:  types.EvidenceParams{MaxAgeNumBlocks: 16, MaxAgeDuration: 3 * time.Minute},
		Validator: types.ValidatorParams{PubKeyTypes: []string{secp256k1eth.KeyType}},
		Version:   types.VersionParams{App: 1},
	}, doc.ConsensusParams)
	require.Len(t, in.ParentHash, 32)
	require.Equal(t, in.ParentHash, []byte(doc.AppHash))
	st, err := sm.MakeGenesisState(doc)
	require.NoError(t, err)
	st.Version.Consensus.App = doc.ConsensusParams.Version.App
	st.LastResultsHash = merkle.HashFromByteSlices(nil)
	r := &rolloverTrace{paths: in.Genesis, doc: doc}
	require.Len(t, in.Sockets, 3)
	for i, addr := range in.Sockets {
		require.NotContains(t, in.Sockets[:i], addr)
		require.NotContains(t, in.Genesis[:i], in.Genesis[i])
		host, ok := strings.CutPrefix(addr, "tcp://")
		require.True(t, ok)
		endpoint, err := netip.ParseAddrPort(host)
		require.NoError(t, err)
		require.True(t, endpoint.Addr().IsLoopback())
		require.NotZero(t, endpoint.Port())

		dir := t.TempDir()
		pv := privval.NewFilePV(secp256k1eth.PrivKey{31: byte(i + 2)}, filepath.Join(dir, "key"), filepath.Join(dir, "state"))
		pv.Save()
		n := &recoveryPeer{lateNode: lateNode{t: t, dir: dir, key: pv}}
		client := abcicli.NewSocketClient(addr, true)
		require.NoError(t, client.Start())
		t.Cleanup(func() { client.Stop() })
		n.wire = &lateWireApp{Client: client, log: &n.app}
		n.stores = &etnaWaitStores{dir: dir, conn: proxy.NewAppConnConsensus(n.wire, proxy.NopMetrics())}
		t.Cleanup(func() { require.NoError(t, n.stores.close()) })
		n.stores.open(t)
		require.NoError(t, n.stores.states.Save(st))
		r.peers = append(r.peers, n)
	}
	require.Equal(t, int64(21), r.roster(t, st.Validators))
	r.resume(t, st, false)
	return r
}

// Replace consensus with a fresh instance. A requested cut reopens both
// stores and FilePV and asks Rust to reopen the corresponding ABCI store.
func (r *rolloverTrace) resume(t *testing.T, st sm.State, reopen bool) {
	t.Helper()
	for i, n := range r.peers {
		if reopen {
			require.NoError(t, n.eventBus.Stop())
			n.State = nil
			require.NoError(t, n.stores.close())
			reply, err := n.wire.Echo(t.Context(), "reopen")
			require.NoError(t, err)
			require.Equal(t, "ready", reply.Message)
			n.stores.open(t)
			key := privval.LoadFilePV(filepath.Join(n.dir, "key"), filepath.Join(n.dir, "state"))
			require.Equal(t, n.key.Key.Address, key.Key.Address)
			n.key = key
		}
		r.resumePeer(t, i, st)
	}
}

func (r *rolloverTrace) resumePeer(t *testing.T, i int, st sm.State) {
	t.Helper()
	n := r.peers[i]
	// Rust publishes a new start directory on each open. Parse the
	// file that the launcher would see, including after each reopen.
	doc, err := types.GenesisDocFromFile(r.paths[i])
	require.NoError(t, err)
	require.Equal(t, r.doc, doc)
	loaded, err := n.stores.states.Load()
	require.NoError(t, err)
	require.True(t, loaded.Equals(st))
	n.State = n.stores.consensus(loaded)
	bus := types.NewEventBus()
	require.NoError(t, bus.Start())
	t.Cleanup(func() {
		if bus.IsRunning() {
			require.NoError(t, bus.Stop())
		}
	})
	n.SetEventBus(bus)
	n.SetPrivValidator(n.key)
	n.checkLast(r.last[i])
	if r.seen == nil {
		require.Equal(t, st.InitialHeight, n.Height)
		require.True(t, loaded.LastBlockID.IsZero())
		require.Nil(t, n.LastCommit)
		require.Zero(t, n.blockStore.Height())
	} else {
		require.Equal(t, st.LastBlockHeight+1, n.Height)
		rebuilt := n.LastCommit.MakeExtendedCommit(st.ConsensusParams.ABCI).ToCommit()
		require.Equal(t, r.seen.ToProto(), rebuilt.ToProto())
	}
}

func checkRolloverPrepare(t *testing.T, proposer *recoveryPeer, block *types.Block) {
	t.Helper()
	prepare := proposer.wire.prepare
	require.NotNil(t, prepare)
	require.Empty(t, prepare.Txs)
	require.Equal(t, proposer.Height, prepare.Height)
	require.Equal(t, block.Time, prepare.Time)
	require.Equal(t, proposer.state.NextValidators.Hash(), prepare.NextValidatorsHash)
	require.Equal(t, []byte(proposer.key.Key.Address), prepare.ProposerAddress)
	local := prepare.LocalLastCommit
	require.Zero(t, local.Round)
	require.Len(t, local.Votes, proposer.state.LastValidators.Size())
	for j, vote := range local.Votes {
		require.Equal(t, types.TM2PB.Validator(proposer.state.LastValidators.Validators[j]), vote.Validator)
		require.Equal(t, cmtproto.BlockIDFlagCommit, vote.BlockIdFlag)
	}
}

// The first matching landing is included but not final. Ask only the
// scheduled proposer to prepare at the limit, without entering a round.
func (r *rolloverTrace) blockedPrepare(t *testing.T, st sm.State) int64 {
	t.Helper()
	address := st.Validators.GetProposer().Address
	checkParent := func() {
		t.Helper()
		for i, n := range r.peers {
			n.checkLast(r.last[i])
			require.True(t, st.Equals(n.stored()))
			require.True(t, st.Equals(n.state))
			require.Equal(t, cstypes.RoundStepNewHeight, n.Step)
			require.Zero(t, n.Round)
			require.Nil(t, n.Proposal)
			require.Nil(t, n.ProposalBlock)
			require.Equal(t, address, n.Validators.GetProposer().Address)
			require.Equal(t, st.LastBlockHeight, n.blockStore.Height())
			require.Nil(t, n.blockStore.LoadSeenCommit(n.Height))
			require.Nil(t, n.blockStore.LoadBlockCommit(st.LastBlockHeight))
			require.Equal(t, r.seen.ToProto(), n.blockStore.LoadSeenCommit(st.LastBlockHeight).ToProto())
			local := n.LastCommit.MakeExtendedCommit(st.ConsensusParams.ABCI).ToCommit()
			require.Equal(t, r.seen.ToProto(), local.ToProto())
		}
	}
	echo := func(command string) {
		t.Helper()
		for _, n := range r.peers {
			reply, err := n.wire.Echo(t.Context(), command)
			require.NoError(t, err)
			require.Equal(t, "ready", reply.Message)
		}
	}
	checkParent()
	echo("rollover/include")
	var bit int64
	for i, n := range r.peers {
		if !bytes.Equal(n.key.Key.Address, address) {
			continue
		}
		require.Zero(t, bit)
		n.app = lateApp{}
		n.wire.prepare = nil
		block, err := n.createProposalBlock(t.Context())
		require.NoError(t, err)
		require.NotNil(t, block)
		require.Equal(t, []string{"prepare"}, n.app.calls)
		checkRolloverPrepare(t, n, block)
		require.Empty(t, block.Txs)
		require.Equal(t, st.ChainID, block.ChainID)
		require.Equal(t, st.LastBlockHeight+1, block.Height)
		require.Equal(t, address, block.ProposerAddress)
		require.Equal(t, st.AppHash, []byte(block.AppHash))
		require.Equal(t, st.Validators.Hash(), []byte(block.ValidatorsHash))
		require.True(t, st.LastBlockID.Equals(block.LastBlockID))
		require.Equal(t, r.seen.ToProto(), block.LastCommit.ToProto())
		bit = 1 << i
	}
	require.NotZero(t, bit)
	checkParent()
	echo("rollover/final")
	return bit
}

func (r *rolloverTrace) propose(t *testing.T, h int64, round int32) (int64, types.BlockID, int64) {
	t.Helper()
	var proposer *recoveryPeer
	var bit int64
	for i, n := range r.peers {
		require.Equal(t, h, n.Height)
		require.Nil(t, n.LockedBlock)
		require.Equal(t, int32(-1), n.LockedRound)
		n.prevote, n.precommit = nil, nil
		n.app = lateApp{}
		n.wire.prepare = nil
		if round == 0 {
			require.Equal(t, cstypes.RoundStepNewHeight, n.Step)
			n.enterNewRound(h, 0)
		} else {
			require.Equal(t, int32(1), round)
			require.True(t, n.TriggeredTimeoutPrecommit)
			n.expire(cstypes.RoundStepPrecommitWait)
		}
		require.Equal(t, round, n.Round)
		n.timer(cstypes.RoundStepPropose)
		if bytes.Equal(n.Validators.GetProposer().Address, n.key.Key.Address) {
			require.Nil(t, proposer)
			proposer, bit = n, 1<<i
		}
	}
	require.NotNil(t, proposer)
	proposer.app.step(t, proposer.State, "", nil)
	batch := proposer.queueProposal(-1)
	id := proposer.Proposal.BlockID
	checkRolloverPrepare(t, proposer, proposer.ProposalBlock)
	full := int64(len(proposer.ProposalBlock.Txs))
	require.LessOrEqual(t, full, int64(1))
	prepare := proposer.wire.prepare
	local := prepare.LocalLastCommit
	for _, n := range r.peers {
		if n != proposer {
			for _, mi := range batch {
				n.handleMsg(mi)
			}
			require.Equal(t, []string{"process"}, n.app.calls)
		} else {
			require.Equal(t, []string{"prepare", "process"}, n.app.calls)
		}
		require.Equal(t, cstypes.RoundStepPrevote, n.Step)
		require.Equal(t, []byte(id.Hash), n.app.process.Hash)
		require.Equal(t, prepare.ProposerAddress, n.app.process.ProposerAddress)
		require.Equal(t, prepare.ProposerAddress, []byte(n.ProposalBlock.ProposerAddress))
		info := n.app.process.ProposedLastCommit
		require.Equal(t, local.Round, info.Round)
		require.Len(t, info.Votes, len(local.Votes))
		for j, vote := range info.Votes {
			require.Equal(t, local.Votes[j].Validator, vote.Validator)
			require.Equal(t, local.Votes[j].BlockIdFlag, vote.BlockIdFlag)
		}
		require.True(t, n.ProposalBlock.HashesTo(id.Hash))
		require.Len(t, n.ProposalBlock.Txs, int(full))
		require.Len(t, n.app.process.Txs, int(full))
		if full == 1 {
			require.NotEmpty(t, n.ProposalBlock.Txs[0])
			require.Equal(t, []byte(n.ProposalBlock.Txs[0]), n.app.process.Txs[0])
		}
	}
	return bit, id, full
}

type rolloverVotes struct {
	votes                 [3]*types.Vote
	sets                  [3]*types.VoteSet
	block, nilMask, exact int64
}

// Only the controlled delivery order is supplied. Each peer handles its own
// signed vote first. Pause on a real recipient at exactly two of three power
// before completing the phase on any peer, then check every local VoteSet.
func (r *rolloverTrace) collect(t *testing.T, round int32, kind cmtproto.SignedMsgType, id types.BlockID) *rolloverVotes {
	t.Helper()
	var out rolloverVotes
	votes, sets := &out.votes, &out.sets
	for i, n := range r.peers {
		sets[i] = n.Votes.Prevotes(round)
		if kind == cmtproto.PrecommitType {
			sets[i] = n.Votes.Precommits(round)
		}
		if !n.Validators.HasAddress(n.key.Key.Address) {
			n.checkLast(r.last[i])
			continue
		}
		// Observe the actual choice on disk. signAt then checks the queued
		// vote, including its exact sign bytes, against that choice.
		var signed cmtproto.CanonicalVote
		require.NoError(t, protoio.UnmarshalDelimited(n.saved().SignBytes, &signed))
		want := id
		if signed.BlockID == nil {
			want = types.BlockID{}
		}
		votes[i] = n.signAt(kind, round, want)
		if votes[i].BlockID.IsZero() {
			out.nilMask |= 1 << i
		} else {
			out.block |= 1 << i
		}
		if kind == cmtproto.PrevoteType {
			n.prevote = votes[i]
		} else {
			n.precommit = votes[i]
			r.last[i] = votes[i]
		}
	}
	var sample int
	if out.block|out.nilMask == 7 {
		r.peers[0].deliver(votes[1])
	} else {
		sample = 2
	}
	observer, set := r.peers[sample], sets[sample]
	var power int64
	for i, v := range votes {
		if v != nil && set.GetByIndex(v.ValidatorIndex) != nil {
			require.Equal(t, v, set.GetByIndex(v.ValidatorIndex))
			_, val := observer.Validators.GetByAddress(v.ValidatorAddress)
			power += val.VotingPower
			out.exact |= 1 << i
		}
	}
	require.Equal(t, int64(2), power)
	require.False(t, set.HasTwoThirdsMajority())
	require.False(t, set.HasTwoThirdsAny())
	require.Empty(t, observer.internalMsgQueue)
	if kind == cmtproto.PrevoteType {
		require.Equal(t, cstypes.RoundStepPrevote, observer.Step)
		require.Nil(t, observer.LockedBlock)
	} else {
		require.Equal(t, cstypes.RoundStepPrecommit, observer.Step)
		require.Nil(t, observer.app.finalize)
		require.Nil(t, observer.blockStore.LoadSeenCommit(observer.Height))
	}
	return &out
}

func (v *rolloverVotes) deliver(t *testing.T, i int, n *recoveryPeer) (types.BlockID, bool) {
	t.Helper()
	set := v.sets[i]
	for _, vote := range v.votes {
		if vote == nil {
			continue
		}
		if set.GetByIndex(vote.ValidatorIndex) == nil {
			n.deliver(vote)
		}
		require.Equal(t, vote, set.GetByIndex(vote.ValidatorIndex))
	}
	require.True(t, set.HasAll())
	return set.TwoThirdsMajority()
}

func (r *rolloverTrace) relay(t *testing.T, kind cmtproto.SignedMsgType, id types.BlockID) (int64, int64) {
	t.Helper()
	votes := r.collect(t, 0, kind, id)
	require.Zero(t, votes.nilMask)
	for i, n := range r.peers {
		majority, ok := votes.deliver(t, i, n)
		require.True(t, ok && majority.Equals(id))
		if kind == cmtproto.PrevoteType {
			require.Equal(t, cstypes.RoundStepPrecommit, n.Step)
			require.Zero(t, n.LockedRound)
			require.True(t, n.LockedBlock.HashesTo(id.Hash))
		}
	}
	return votes.block, votes.exact
}

// A seen commit belongs to this height. Only the successor's LastCommit
// supplies a block commit for it, and the last tip stays unconfirmed.
func (r *rolloverTrace) commitMask(t *testing.T, vs *types.ValidatorSet, c *types.Commit, round int32) int64 {
	t.Helper()
	require.NotNil(t, c)
	require.NoError(t, c.ValidateBasic())
	require.Equal(t, round, c.Round)
	require.Len(t, c.Signatures, vs.Size())
	var mask int64
	for i, n := range r.peers {
		if idx, v := vs.GetByAddress(n.key.Key.Address); v != nil {
			sig := c.Signatures[idx]
			require.Equal(t, types.BlockIDFlagCommit, sig.BlockIDFlag)
			require.Equal(t, v.Address, sig.ValidatorAddress)
			mask |= 1 << i
		}
	}
	return mask
}

func (r *rolloverTrace) applied(t *testing.T, prior sm.State, id types.BlockID, h int64, round int32) (sm.State, int64, int64, int64) {
	t.Helper()
	var applied, seenMask, confirmed int64
	st := r.peers[0].stored()
	require.Equal(t, h, st.LastBlockHeight)
	require.True(t, id.Equals(st.LastBlockID))
	require.Len(t, st.AppHash, 32)
	require.Equal(t, prior.Validators, st.LastValidators)
	require.Equal(t, prior.NextValidators, st.Validators)
	var seen *types.Commit
	for i, n := range r.peers {
		require.True(t, n.stored().Equals(st))
		n.checkLast(r.last[i])
		require.Equal(t, cstypes.RoundStepNewHeight, n.Step)
		n.timer(cstypes.RoundStepNewHeight)
		require.Equal(t, []string{"finalize", "commit"}, n.app.calls[len(n.app.calls)-2:])
		require.Equal(t, []byte(id.Hash), n.app.finalize.Hash)
		require.Equal(t, n.app.process.Txs, n.app.finalize.Txs)
		require.Equal(t, n.app.process.ProposedLastCommit, n.app.finalize.DecidedLastCommit)
		block := n.blockStore.LoadBlock(h)
		require.True(t, block.HashesTo(id.Hash))
		require.Equal(t, prior.AppHash, []byte(block.AppHash))
		require.Nil(t, n.blockStore.LoadBlockCommit(h))
		if r.seen == nil {
			require.Equal(t, st.InitialHeight, h)
			require.Zero(t, block.LastCommit.Size())
			require.True(t, block.LastBlockID.IsZero())
			require.Equal(t, prior.LastBlockTime, block.Time)
		} else {
			priorCommit := n.blockStore.LoadBlockCommit(h - 1)
			require.Equal(t, r.seen.ToProto(), priorCommit.ToProto())
			require.Equal(t, priorCommit.ToProto(), block.LastCommit.ToProto())
			confirmed = r.commitMask(t, prior.LastValidators, priorCommit, 0)
		}
		c := n.blockStore.LoadSeenCommit(h)
		seenMask = r.commitMask(t, st.LastValidators, c, round)
		require.NoError(t, st.LastValidators.VerifyCommit(st.ChainID, id, h, c))
		for _, sender := range r.peers {
			if idx, v := st.LastValidators.GetByAddress(sender.key.Key.Address); v != nil {
				require.Equal(t, sender.precommit, c.GetVote(idx))
			}
		}
		if seen != nil {
			require.Equal(t, seen.ToProto(), c.ToProto())
		}
		seen = c
		applied |= 1 << i
	}
	r.seen = seen
	return st, applied, seenMask, confirmed
}

// Reopen final storage even for uninterrupted histories. Check the whole
// sequence, including the two scheduled validator sets beyond the tip.
func (r *rolloverTrace) readback(t *testing.T, states []sm.State) {
	t.Helper()
	tip := states[len(states)-1]
	for i, n := range r.peers {
		n.checkLast(r.last[i])
		require.NoError(t, n.stores.close())
		n.stores.open(t)
		loaded, err := n.stores.states.Load()
		require.NoError(t, err)
		require.True(t, loaded.Equals(tip))
		blocks := n.stores.blocks
		require.Equal(t, tip.InitialHeight, blocks.Base())
		require.Equal(t, tip.LastBlockHeight, blocks.Height())
		for _, s := range states {
			h := s.LastBlockHeight
			if h > 0 {
				require.True(t, blocks.LoadBlock(h).HashesTo(s.LastBlockID.Hash))
				result, err := n.stores.states.LoadFinalizeBlockResponse(h)
				require.NoError(t, err)
				require.Equal(t, s.AppHash, result.AppHash)
				seen := blocks.LoadSeenCommit(h)
				require.NoError(t, s.LastValidators.VerifyCommit(s.ChainID, s.LastBlockID, h, seen))
				if h < tip.LastBlockHeight {
					require.Equal(t, seen.ToProto(), blocks.LoadBlockCommit(h).ToProto())
				} else {
					require.Nil(t, blocks.LoadBlockCommit(h))
					require.Equal(t, r.seen.ToProto(), seen.ToProto())
				}
			}
			next := max(h+1, s.InitialHeight)
			for j, vs := range []*types.ValidatorSet{s.Validators, s.NextValidators} {
				restored, err := n.stores.states.LoadValidators(next + int64(j))
				require.NoError(t, err)
				require.Equal(t, vs.Hash(), restored.Hash())
				require.Equal(t, vs.ProposerPriorityHash(), restored.ProposerPriorityHash())
				require.Equal(t, vs.GetProposer(), restored.GetProposer())
			}
		}
	}
}

func readRolloverInput(t *testing.T) rolloverInput {
	t.Helper()
	path := os.Getenv("ETNA_BALLOT_INPUT")
	if path == "" {
		t.Skip("no recovery genesis and three ABCI sockets")
	}
	data, err := os.ReadFile(path)
	require.NoError(t, err)
	var in rolloverInput
	require.NoError(t, json.Unmarshal(data, &in))
	require.Contains(t, []int64{0, 1, 2, 3, 4}, in.Mode)
	require.Contains(t, []int64{0, 126, 127, 128, 129, 130, 131}, in.Cut)
	return in
}

const rolloverSuccessor = rolloverCheckpoint + 5

func (r *rolloverTrace) advance(t *testing.T, cut, through int64) ([]sm.State, [][]int64) {
	t.Helper()
	st := r.peers[0].state
	states := []sm.State{st}
	if cut == rolloverCheckpoint {
		r.resume(t, st, true)
	}
	var rows [][]int64
	for h := st.InitialHeight; h <= through; h++ {
		var blocked int64
		if h == rolloverSuccessor {
			blocked = r.blockedPrepare(t, st)
		}
		proposer, id, full := r.propose(t, h, 0)
		require.Equal(t, int64(1), full)
		if h == rolloverSuccessor {
			require.Equal(t, blocked, proposer)
		}
		signers := r.roster(t, st.Validators)
		pv, exactPV := r.relay(t, cmtproto.PrevoteType, id)
		pc, exactPC := r.relay(t, cmtproto.PrecommitType, id)
		next, applied, seen, confirmed := r.applied(t, st, id, h, 0)
		st = next
		states = append(states, st)
		var restarted int64
		if cut == h {
			r.resume(t, st, true)
			restarted = 1
		}
		rows = append(rows, []int64{h, proposer, signers, pv, pc, applied, r.roster(t, st.Validators),
			r.roster(t, st.NextValidators), seen, confirmed, restarted, exactPV, exactPC, blocked})
	}
	return states, rows
}

func TestEtnaRecoveryRollover(t *testing.T) {
	in := readRolloverInput(t)
	r := in.start(t)
	states, rows := r.advance(t, in.Cut, rolloverSuccessor)
	r.readback(t, states)
	result, err := json.Marshal(rows)
	require.NoError(t, err)
	fmt.Println("ETNA-ROLLOVER " + string(result))
}
