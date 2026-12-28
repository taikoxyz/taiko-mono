package main

import (
	"bytes"
	"context"
	"errors"
	"strings"
	"testing"
	"time"

	dbm "github.com/cometbft/cometbft-db"
	abcicli "github.com/cometbft/cometbft/abci/client"
	abci "github.com/cometbft/cometbft/abci/types"
	"github.com/cometbft/cometbft/consensus"
	"github.com/cometbft/cometbft/crypto/secp256k1eth"
	"github.com/cometbft/cometbft/libs/log"
	"github.com/cometbft/cometbft/mempool"
	cmtstore "github.com/cometbft/cometbft/proto/tendermint/store"
	"github.com/cometbft/cometbft/proxy"
	sm "github.com/cometbft/cometbft/state"
	"github.com/cometbft/cometbft/store"
	"github.com/cometbft/cometbft/types"
)

// The accepted envelope and expected post-state come from the Rust fixture.
type replayBlock struct {
	Height, Time                int64
	Tx, Next, Proposer, AppHash []byte
}

// Capture the handshaker's own Info response even when it has no blocks to replay.
type handshakeQuery struct {
	proxy.AppConnQuery
	initial *abci.ResponseInfo
}

func (q *handshakeQuery) Info(ctx context.Context, req *abci.RequestInfo) (*abci.ResponseInfo, error) {
	reply, err := q.AppConnQuery.Info(ctx, req)
	q.initial = reply
	return reply, err
}

// The handshaker calls only Query and Consensus, sequentially on one socket.
type stockReplay struct {
	proxy.AppConns
	client        abcicli.Client
	states        sm.Store
	store         *store.BlockStore
	seen          *types.Commit
	blocks        map[int64]*types.Block
	ids           map[int64]types.BlockID
	hashes        map[int64][]byte
	hello         handshakeQuery
	handshakeHead int
}

func (r *stockReplay) Query() proxy.AppConnQuery {
	return &r.hello
}

func (r *stockReplay) Consensus() proxy.AppConnConsensus {
	return proxy.NewAppConnConsensus(r.client, proxy.NopMetrics())
}

// GenesisSpec::new(1) uses test_key(1) in the archived ABCI crate.
func fixtureValidatorKey() secp256k1eth.PrivKey { return secp256k1eth.PrivKey{31: 2} }

func fixtureCommit(t *testing.T, chain string, h int64, id types.BlockID, when time.Time, v *types.Validator) *types.Commit {
	t.Helper()
	key := fixtureValidatorKey()
	if !key.PubKey().Equals(v.PubKey) {
		t.Fatal("unexpected Rust fixture validator")
	}
	commit := &types.Commit{Height: h, BlockID: id, Signatures: []types.CommitSig{{
		BlockIDFlag: types.BlockIDFlagCommit, ValidatorAddress: v.Address, Timestamp: when,
	}}}
	sig, err := key.Sign(commit.VoteSignBytes(chain, 0))
	check(t, err)
	commit.Signatures[0].Signature = sig
	return commit
}

func makeReplay(t *testing.T, client abcicli.Client, chain string, parentHash, parentID, pubKey []byte, power int64, proposals []replayBlock, voting bool) *stockReplay {
	t.Helper()
	if len(proposals) != 2 || len(parentHash) != 32 || len(parentID) != 32 {
		t.Fatal("expected a committed parent and two proposals")
	}
	// The prefix ends at 3. Only its Comet hash is available, so the
	// prefix part-set header is symbolic. Compute both subsequent IDs in Go.
	db := dbm.NewMemDB()
	store.SaveBlockStoreState(&cmtstore.BlockStoreState{Base: 3, Height: 3}, db)
	r := &stockReplay{
		client: client,
		hello:  handshakeQuery{AppConnQuery: proxy.NewAppConnQuery(client, proxy.NopMetrics())},
		states: sm.NewStore(dbm.NewMemDB(), sm.StoreOptions{}),
		store:  store.NewBlockStore(db),
		blocks: make(map[int64]*types.Block),
		ids:    map[int64]types.BlockID{3: {Hash: parentID, PartSetHeader: types.PartSetHeader{Total: 1, Hash: make([]byte, 32)}}},
		hashes: map[int64][]byte{3: parentHash},
	}
	t.Cleanup(func() { check(t, r.states.Close()) })
	t.Cleanup(func() { check(t, r.store.Close()) })
	v := types.NewValidator(secp256k1eth.PubKey(pubKey), power)
	vals := types.NewValidatorSet([]*types.Validator{v})
	params := types.DefaultConsensusParams()
	params.Validator.PubKeyTypes = []string{secp256k1eth.KeyType}
	// Each accepted envelope yields one empty successful TxResult. ApplyBlock
	// checks the second header against the actual result of the first commit.
	state := sm.State{
		Version: sm.InitStateVersion, LastResultsHash: sm.TxResultsHash([]*abci.ExecTxResult{{}}),
		ChainID: chain, InitialHeight: 1, LastBlockHeight: 3, LastBlockID: r.ids[3], AppHash: parentHash,
		LastValidators: vals, Validators: vals, NextValidators: vals, LastHeightValidatorsChanged: 4,
		ConsensusParams: *params, LastHeightConsensusParamsChanged: 4,
	}
	check(t, r.states.Bootstrap(state))
	for i, p := range proposals {
		h := int64(i + 4)
		if p.Height != h || len(p.AppHash) != 32 || !bytes.Equal(p.Next, vals.Hash()) {
			t.Fatalf("unexpected proposal for height %d", h)
		}
		when := time.Unix(p.Time, 0).UTC()
		commit := fixtureCommit(t, chain, h-1, r.ids[h-1], when, v)
		b, err := state.MakeBlock(h, []types.Tx{p.Tx}, commit, nil, p.Proposer)
		check(t, err)
		check(t, b.ValidateBasic())
		parts, err := b.MakePartSet(types.BlockPartSizeBytes)
		check(t, err)
		r.blocks[h], r.hashes[h] = b, p.AppHash
		r.ids[h] = types.BlockID{Hash: b.Hash(), PartSetHeader: parts.Header()}
		state.LastBlockHeight, state.LastBlockID, state.AppHash = h, r.ids[h], p.AppHash
	}
	seenAt := r.blocks[5].Time
	if voting {
		// This single precommit supplies the median time for the next block.
		seenAt = seenAt.Add(2 * time.Second)
	}
	r.seen = fixtureCommit(t, chain, 5, r.ids[5], seenAt, v)
	return r
}

func (r *stockReplay) checkInfo(t *testing.T, reply *abci.ResponseInfo, h int64) {
	t.Helper()
	if reply == nil {
		t.Fatalf("missing Info at height %d", h)
	}
	if reply.LastBlockHeight != h || !bytes.Equal(reply.LastBlockAppHash, r.hashes[h]) {
		t.Fatalf("Info got %d/%X, want %d/%X", reply.LastBlockHeight, reply.LastBlockAppHash, h, r.hashes[h])
	}
}

func (r *stockReplay) info(t *testing.T, h int64) int64 {
	t.Helper()
	reply, err := r.client.Info(t.Context(), proxy.RequestInfo)
	check(t, err)
	r.checkInfo(t, reply, h)
	return reply.LastBlockHeight
}

func (r *stockReplay) saveBlock(t *testing.T, h int64) {
	t.Helper()
	parts, err := r.blocks[h].MakePartSet(types.BlockPartSizeBytes)
	check(t, err)
	commit := r.seen
	if h == 4 {
		commit = r.blocks[5].LastCommit
	}
	r.store.SaveBlock(r.blocks[h], parts, commit)
}

func (r *stockReplay) state(t *testing.T) sm.State {
	t.Helper()
	state, err := r.states.Load()
	check(t, err)
	h := state.LastBlockHeight
	if !state.LastBlockID.Equals(r.ids[h]) || !bytes.Equal(state.AppHash, r.hashes[h]) {
		t.Fatalf("unexpected stored block ID or app hash at %d", h)
	}
	return state
}

func (r *stockReplay) stateHead(t *testing.T) int {
	return int(r.state(t).LastBlockHeight) + 39
}

func (r *stockReplay) runHandshake(t *testing.T, initial int64, want int) int {
	t.Helper()
	state := r.state(t)
	genesis := &types.GenesisDoc{ChainID: state.ChainID, InitialHeight: state.InitialHeight}
	hs := consensus.NewHandshaker(r.states, state, r.store, genesis)
	r.hello.initial = nil
	check(t, hs.HandshakeWithContext(t.Context(), r))
	r.checkInfo(t, r.hello.initial, initial)
	if hs.NBlocks() != want {
		t.Fatalf("handshake replayed %d blocks, want %d", hs.NBlocks(), want)
	}
	return int(r.info(t, r.store.Height())) + 39
}

func (r *stockReplay) handshake(t *testing.T, replay bool) {
	t.Helper()
	if r.hello.initial != nil {
		t.Fatal("duplicate handshake")
	}
	want := 0
	if replay {
		r.saveBlock(t, 4)
		state := r.state(t)
		state.LastBlockHeight, state.LastBlockID, state.AppHash = 4, r.ids[4], r.hashes[4]
		check(t, r.states.Save(state))
		want = 1
	}
	r.handshakeHead = r.runHandshake(t, 3, want)
}

// Comet has saved the FinalizeBlock response. Stop before sending Commit
// or after the app acknowledges it, before Comet saves the updated state.
type cutCommit struct {
	proxy.AppConnConsensus
	after, reached bool
}

var interruptedCommit = errors.New("interrupted fixture commit")

func (c *cutCommit) Commit(ctx context.Context) (*abci.ResponseCommit, error) {
	if c.after {
		if _, err := c.AppConnConsensus.Commit(ctx); err != nil {
			return nil, err
		}
	}
	c.reached = true
	return nil, interruptedCommit
}

func (r *stockReplay) apply(t *testing.T, h int64, conn proxy.AppConnConsensus) error {
	t.Helper()
	r.saveBlock(t, h)
	exec := sm.NewBlockExecutor(r.states, log.NewNopLogger(), conn, &mempool.NopMempool{}, sm.EmptyEvidencePool{}, r.store)
	_, err := exec.ApplyBlock(r.state(t), r.ids[h], r.blocks[h])
	return err
}

func (r *stockReplay) response(t *testing.T) []byte {
	t.Helper()
	reply, err := r.states.LoadLastFinalizeBlockResponse(5)
	check(t, err)
	if !bytes.Equal(reply.AppHash, r.hashes[5]) || len(reply.TxResults) != 1 || reply.TxResults[0].Code != 0 {
		t.Fatal("unexpected persisted FinalizeBlock response at 44")
	}
	raw, err := reply.Marshal()
	check(t, err)
	return raw
}

func (r *stockReplay) interrupt(t *testing.T, mode int) {
	t.Helper()
	check(t, r.apply(t, 4, r.Consensus()))
	r.info(t, 4)
	before := r.state(t)
	cut := &cutCommit{AppConnConsensus: r.Consensus(), after: mode == 101}
	err := r.apply(t, 5, cut)
	// BlockExecutor includes the commit error in its message without wrapping it.
	if !cut.reached || err == nil || !strings.Contains(err.Error(), interruptedCommit.Error()) {
		t.Fatalf("did not reach the intended interruption: %v", err)
	}
	if r.store.Height() != 5 || before.LastBlockHeight != 4 || !before.Equals(r.state(t)) {
		t.Fatal("interruption must leave block 44 on disk and Comet state at 43")
	}
	r.response(t)
	if cut.after {
		r.info(t, 5)
	} else {
		r.info(t, 4)
	}
}

func (r *stockReplay) recoverBlock(t *testing.T, mode int) {
	t.Helper()
	if r.hello.initial != nil || r.store.Height() != 5 || r.stateHead(t) != 43 {
		t.Fatal("expected one pending block before recovery")
	}
	saved := r.response(t)
	// Comet counts its last block even when only the saved response is applied.
	initial, want := int64(4), 1
	switch mode {
	case 91:
	case 101:
		initial = 5
	case 111:
		initial, want = 3, 2
	default:
		t.Fatalf("unknown crash mode %d", mode)
	}
	r.handshakeHead = r.runHandshake(t, initial, want)
	recovered := r.state(t)
	if recovered.LastBlockHeight != 5 || !bytes.Equal(saved, r.response(t)) {
		t.Fatal("replay failed to restore the committed state and response at 44")
	}
	r.runHandshake(t, 5, 0)
	if !recovered.Equals(r.state(t)) || !bytes.Equal(saved, r.response(t)) {
		t.Fatal("second handshake changed the recovered state or response")
	}
}

// Feed a later peer decision directly through Comet's ABCI execution path.
func (r *stockReplay) deliver(t *testing.T, height int64) {
	t.Helper()
	r.info(t, height-1)
	hash, err := sm.ExecCommitBlock(r.Consensus(), r.blocks[height], log.NewNopLogger(), r.states, 1)
	check(t, err)
	if !bytes.Equal(hash, r.hashes[height]) {
		t.Fatalf("wrong app hash at %d: %X", height, hash)
	}
	r.info(t, height)
}
