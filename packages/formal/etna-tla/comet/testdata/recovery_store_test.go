package consensus

import (
	"context"
	"encoding/json"
	"fmt"
	"math/bits"
	"os"
	"path/filepath"
	"testing"

	abcicli "github.com/cometbft/cometbft/abci/client"
	abci "github.com/cometbft/cometbft/abci/types"
	cstypes "github.com/cometbft/cometbft/consensus/types"
	"github.com/cometbft/cometbft/libs/log"
	"github.com/cometbft/cometbft/mempool"
	"github.com/cometbft/cometbft/privval"
	cmtproto "github.com/cometbft/cometbft/proto/tendermint/types"
	"github.com/cometbft/cometbft/proxy"
	sm "github.com/cometbft/cometbft/state"
	"github.com/cometbft/cometbft/types"
	"github.com/stretchr/testify/require"
)

// Interrupt just one synchronous ApplyVerifiedBlock. Count real application
// calls separately from replies that reached the block executor. There is
// no synthetic ABCI success response and no assumption about WAL survival.
type recoveryStoreClient struct {
	abcicli.Client
	t                    *testing.T
	stop                 int64
	interrupt            error
	finals, commits, ack int64
}

func (c *recoveryStoreClient) FinalizeBlock(ctx context.Context, req *abci.RequestFinalizeBlock) (*abci.ResponseFinalizeBlock, error) {
	if c.stop == 0 {
		return nil, c.interrupt
	}
	out, err := c.Client.FinalizeBlock(ctx, req)
	require.NoError(c.t, err)
	require.NotNil(c.t, out)
	c.finals++
	if c.stop == 1 {
		return nil, c.interrupt
	}
	return out, nil
}

func (c *recoveryStoreClient) Commit(ctx context.Context, req *abci.RequestCommit) (*abci.ResponseCommit, error) {
	if c.stop == 2 || c.stop == 3 {
		if c.stop == 3 {
			reply, err := c.Client.Echo(ctx, "store/save")
			require.NoError(c.t, err)
			require.Equal(c.t, "ready", reply.Message)
		}
		return nil, c.interrupt
	}
	out, err := c.Client.Commit(ctx, req)
	require.NoError(c.t, err)
	require.NotNil(c.t, out)
	c.commits++
	if c.stop == 4 {
		return nil, c.interrupt
	}
	c.ack++
	return out, nil
}

// Stop 5 is after the Commit reply, immediately before Comet saves its
// state. The block store and the saved ABCI response are unaffected.
type interruptedStateStore struct {
	sm.Store
	client *recoveryStoreClient
	staged sm.State
}

func (s *interruptedStateStore) Save(st sm.State) error {
	require.Equal(s.client.t, int64(1), s.client.ack)
	require.Zero(s.client.t, s.staged.LastBlockHeight)
	s.staged = st.Copy()
	return s.client.interrupt
}

type storeTrial struct {
	*rolloverTrace
	target int
	other  *recoveryPeer
	client *recoveryStoreClient
	signed []byte
	rows   [][]int64
}

// Read the block store independently of the state store. Both commit keys
// must already be durable even when no ABCI request reached the app.
func (r *storeTrial) sample(t *testing.T, step int64, parent, tip sm.State, replay, proposer, pv, pc int64) (sm.State, sm.State) {
	t.Helper()
	n, c := r.peers[r.target], r.client
	r.finalityEcho(t, 1<<r.target, "store/sample")
	info, err := n.wire.Info(t.Context(), proxy.RequestInfo)
	require.NoError(t, err)
	app := tip
	if info.LastBlockHeight == parent.LastBlockHeight {
		app = parent
	}
	require.Equal(t, app.LastBlockHeight, info.LastBlockHeight)
	require.Equal(t, app.AppHash, info.LastBlockAppHash)
	st, err := n.stores.states.Load()
	require.NoError(t, err)
	require.True(t, st.Equals(tip) || st.Equals(parent))
	blocks := n.stores.blocks
	h := blocks.Height()
	require.Equal(t, tip.LastBlockHeight, h)
	block := blocks.LoadBlock(h)
	require.True(t, block.HashesTo(tip.LastBlockID.Hash))
	require.True(t, block.LastBlockID.Equals(parent.LastBlockID))
	seen, confirmed := blocks.LoadSeenCommit(h), blocks.LoadBlockCommit(h-1)
	require.Equal(t, r.other.blockStore.LoadSeenCommit(h).ToProto(), seen.ToProto())
	require.Equal(t, blocks.LoadSeenCommit(h-1).ToProto(), confirmed.ToProto())
	require.Equal(t, confirmed.ToProto(), block.LastCommit.ToProto())
	require.Nil(t, blocks.LoadBlockCommit(h))
	require.NoError(t, tip.LastValidators.VerifyCommit(st.ChainID, tip.LastBlockID, h, seen))
	require.NoError(t, parent.LastValidators.VerifyCommit(st.ChainID, parent.LastBlockID, h-1, confirmed))
	for _, peer := range r.peers {
		if idx, v := tip.LastValidators.GetByAddress(peer.key.Key.Address); v != nil {
			require.Equal(t, peer.precommit, seen.GetVote(idx))
		}
	}

	response := h
	result, err := n.stores.states.LoadFinalizeBlockResponse(h)
	if err != nil {
		require.ErrorIs(t, err, sm.ErrNoABCIResponsesForHeight{Height: h})
		response--
		result, err = n.stores.states.LoadFinalizeBlockResponse(response)
		require.NoError(t, err)
	}
	last, err := n.stores.states.LoadLastFinalizeBlockResponse(response)
	require.NoError(t, err)
	require.Equal(t, result, last)
	ref, err := r.other.stores.states.LoadFinalizeBlockResponse(response)
	require.NoError(t, err)
	require.Equal(t, ref, last)
	if step < 3 {
		raw, err := os.ReadFile(filepath.Join(n.dir, "state"))
		require.NoError(t, err)
		require.Equal(t, r.signed, raw)
	}
	vote := n.saved()
	require.Equal(t, n.key.LastSignState, vote)
	require.Equal(t, r.last[r.target].Height, vote.Height)
	r.rows = append(r.rows, []int64{step, h, st.LastBlockHeight, response, info.LastBlockHeight,
		replay, c.finals, c.commits, c.ack, r.roster(t, st.Validators), r.roster(t, st.NextValidators),
		vote.Height, r.commitMask(t, tip.LastValidators, seen, 0), r.commitMask(t, parent.LastValidators, confirmed, 0),
		proposer, pv, pc})
	c.finals, c.commits, c.ack = 0, 0, 0
	return st, app
}

func (r *storeTrial) interrupt(t *testing.T, parent sm.State) sm.State {
	t.Helper()
	n, c := r.peers[r.target], r.client
	store := &interruptedStateStore{Store: n.stores.states, client: c}
	if c.stop == 5 {
		n.blockExec = sm.NewBlockExecutor(store, log.NewNopLogger(), n.stores.conn,
			&mempool.NopMempool{}, sm.EmptyEvidencePool{}, n.stores.blocks)
		n.blockExec.SetEventBus(n.eventBus)
	}
	blocked := r.blockedPrepare(t, parent)
	proposer, id, full := r.propose(t, rolloverSuccessor, 0)
	require.Equal(t, blocked, proposer)
	require.Equal(t, int64(1), full)
	pv, _ := r.relay(t, cmtproto.PrevoteType, id)
	pc := r.collect(t, 0, cmtproto.PrecommitType, id)
	require.Zero(t, pc.nilMask)
	require.Equal(t, pv, pc.block)
	raw, err := os.ReadFile(filepath.Join(n.dir, "state"))
	require.NoError(t, err)
	r.signed = raw
	var done int64
	for i, peer := range r.peers {
		if i == r.target {
			continue
		}
		majority, ok := pc.deliver(t, i, peer)
		require.True(t, ok && majority.Equals(id))
		peer.timer(cstypes.RoundStepNewHeight)
		peer.checkLast(r.last[i])
		done |= 1 << i
	}
	tip := r.other.stored()
	require.True(t, id.Equals(tip.LastBlockID))
	for i, peer := range r.peers {
		if i != r.target {
			require.True(t, tip.Equals(peer.stored()))
		}
	}

	deliver := func() { r.deliverDecision(t, parent, 0, id, pc, r.target, done) }
	if c.stop == 6 {
		deliver()
		n.timer(cstypes.RoundStepNewHeight)
	} else {
		reason := c.interrupt.Error()
		if c.stop >= 2 && c.stop <= 4 {
			reason = "commit failed for application: " + reason
		}
		require.PanicsWithValue(t, "failed to apply block; error "+reason, deliver)
		require.Equal(t, cstypes.RoundStepCommit, n.Step)
		if c.stop == 5 {
			require.True(t, tip.Equals(store.staged))
		}
	}
	n.checkLast(r.last[r.target])
	st, _ := r.sample(t, 0, parent, tip, 0, proposer, pv, pc.block)
	require.Equal(t, c.stop == 6, tip.Equals(st))
	c.stop = -1
	return tip
}

func (r *storeTrial) recover(t *testing.T, parent, tip sm.State) {
	t.Helper()
	n := r.peers[r.target]
	require.NoError(t, n.eventBus.Stop())
	n.State = nil
	require.NoError(t, n.stores.close())
	r.finalityEcho(t, 1<<r.target, "store/reopen")
	n.stores.open(t)
	key := privval.LoadFilePV(filepath.Join(n.dir, "key"), filepath.Join(n.dir, "state"))
	require.Equal(t, n.key.Key.Address, key.Key.Address)
	n.key = key
	doc, err := types.GenesisDocFromFile(r.paths[r.target])
	require.NoError(t, err)
	require.Equal(t, r.doc, doc)
	loaded, app := r.sample(t, 1, parent, tip, 0, 0, 0, 0)
	require.Equal(t, r.rows[0][1:4], r.rows[1][1:4])
	conns := &progressConns{
		info:      progressInfo{AppConnQuery: proxy.NewAppConnQuery(n.wire, proxy.NopMetrics()), t: t, tip: app},
		consensus: n.stores.conn,
	}
	hs := NewHandshaker(n.stores.states, loaded, n.stores.blocks, doc)
	require.NoError(t, hs.HandshakeWithContext(t.Context(), conns))
	require.NotNil(t, conns.info.reply)
	require.Equal(t, tip.LastBlockHeight-loaded.LastBlockHeight, int64(hs.NBlocks()))
	// Only a lagging application should see the replay. If it committed,
	// stock Comet uses its saved response instead of calling it again.
	live := tip.LastBlockHeight - app.LastBlockHeight
	require.Equal(t, [3]int64{live, live, live}, [3]int64{r.client.finals, r.client.commits, r.client.ack})
	st, app := r.sample(t, 2, parent, tip, int64(hs.NBlocks()), 0, 0, 0)
	require.True(t, tip.Equals(st) && tip.Equals(app))
	r.seen = r.other.blockStore.LoadSeenCommit(tip.LastBlockHeight)
	r.resumePeer(t, r.target, tip)
}

func TestEtnaRecoveryStore(t *testing.T) {
	in := readRolloverInput(t)
	require.Zero(t, in.Cut)
	require.Contains(t, []int64{1, 2, 4}, in.Target)
	require.Contains(t, []int64{0, 1, 2, 3, 4, 5, 6}, in.Stop)
	target := bits.TrailingZeros64(uint64(in.Target))
	trace := in.start(t)
	states, prefix := trace.advance(t, 0, rolloverSuccessor-1)
	parent := states[len(states)-1]
	n := trace.peers[target]
	client := &recoveryStoreClient{Client: n.wire.Client, t: t, stop: in.Stop, interrupt: fmt.Errorf("Etna store stop %d", in.Stop)}
	n.wire.Client = client
	r := &storeTrial{rolloverTrace: trace, target: target, other: trace.peers[(target+1)%3], client: client}
	tip := r.interrupt(t, parent)
	r.recover(t, parent, tip)
	r.finalityEcho(t, 7, "store/next")
	h := tip.LastBlockHeight + 1
	proposer, id, full := r.propose(t, h, 0)
	require.Equal(t, int64(1), full)
	pv, _ := r.relay(t, cmtproto.PrevoteType, id)
	pc, _ := r.relay(t, cmtproto.PrecommitType, id)
	next, _, _, _ := r.applied(t, tip, id, h, 0)
	st, app := r.sample(t, 3, tip, next, 0, proposer, pv, pc)
	require.True(t, next.Equals(st) && next.Equals(app))
	r.readback(t, append(states, tip, next))
	result, err := json.Marshal([2][][]int64{prefix, r.rows})
	require.NoError(t, err)
	fmt.Println("ETNA-STORE " + string(result))
}
