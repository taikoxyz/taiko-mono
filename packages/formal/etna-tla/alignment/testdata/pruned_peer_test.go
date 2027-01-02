package main

import (
	"encoding/json"
	"fmt"
	"os"
	"testing"
	"time"

	dbm "github.com/cometbft/cometbft-db"
	abcicli "github.com/cometbft/cometbft/abci/client"
	abci "github.com/cometbft/cometbft/abci/types"
	"github.com/cometbft/cometbft/blocksync"
	"github.com/cometbft/cometbft/crypto/secp256k1eth"
	"github.com/cometbft/cometbft/libs/log"
	"github.com/cometbft/cometbft/mempool"
	"github.com/cometbft/cometbft/p2p"
	"github.com/cometbft/cometbft/proxy"
	sm "github.com/cometbft/cometbft/state"
	"github.com/cometbft/cometbft/store"
	"github.com/cometbft/cometbft/types"
	"github.com/stretchr/testify/require"
)

const peerTip int64 = 6

func peerDB(t *testing.T, dir, name string) dbm.DB {
	db, err := dbm.NewGoLevelDB(name, dir)
	require.NoError(t, err)
	return db
}

// A stock ABCI base app executes synthetic transactions. No Etna application,
// EL, reactor handoff or trust check is involved in this pool-level fixture.
func peerExecutor(states sm.Store, blocks *store.BlockStore) *sm.BlockExecutor {
	app := abcicli.NewLocalClient(nil, abci.NewBaseApplication())
	conn := proxy.NewAppConnConsensus(app, proxy.NopMetrics())
	return sm.NewBlockExecutor(states, log.NewNopLogger(), conn, &mempool.NopMempool{}, sm.EmptyEvidencePool{}, blocks)
}

func peerParts(t *testing.T, b *types.Block) (*types.PartSet, types.BlockID) {
	parts, err := b.MakePartSet(types.BlockPartSizeBytes)
	require.NoError(t, err)
	return parts, types.BlockID{Hash: b.Hash(), PartSetHeader: parts.Header()}
}

// One honest signer and a time span entirely inside the evidence window.
func peerChain(t *testing.T, full *store.BlockStore) (sm.State, sm.State) {
	key := secp256k1eth.GenPrivKey()
	params := types.DefaultConsensusParams()
	params.Validator.PubKeyTypes = []string{secp256k1eth.KeyType}
	genesis, err := sm.MakeGenesisState(&types.GenesisDoc{
		ChainID: "history", GenesisTime: time.Unix(1600000000, 0).UTC(),
		ConsensusParams: params, Validators: []types.GenesisValidator{{PubKey: key.PubKey(), Power: 1}},
	})
	require.NoError(t, err)
	states := sm.NewStore(dbm.NewMemDB(), sm.StoreOptions{})
	defer states.Close()
	state := genesis.Copy()
	require.NoError(t, states.Save(state))
	exec := peerExecutor(states, full)
	commit := &types.Commit{}
	addr := key.PubKey().Address()
	for h := int64(1); h <= peerTip; h++ {
		block, err := state.MakeBlock(h, []types.Tx{{byte(h)}}, commit, nil, addr)
		require.NoError(t, err)
		parts, id := peerParts(t, block)
		commit = &types.Commit{Height: h, BlockID: id, Signatures: []types.CommitSig{{
			BlockIDFlag: types.BlockIDFlagCommit, ValidatorAddress: addr, Timestamp: block.Time.Add(time.Second),
		}}}
		commit.Signatures[0].Signature, err = key.Sign(commit.VoteSignBytes(state.ChainID, 0))
		require.NoError(t, err)
		full.SaveBlock(block, parts, commit)
		state, err = exec.ApplyBlock(state, id, block)
		require.NoError(t, err)
	}
	return genesis, state
}

func present(b bool) int64 {
	if b {
		return 1
	}
	return 0
}

func peerHeight(b *types.Block) int64 {
	if b == nil {
		return 0
	}
	return b.Height
}

func recoverPeer(t *testing.T, base, offer int64, archiveFirst bool) [][]int64 {
	dir := t.TempDir()
	peer := store.NewBlockStore(peerDB(t, dir, "peer"))
	genesis, tip := peerChain(t, peer)
	archive := store.NewBlockStore(peerDB(t, dir, "archive"))
	defer archive.Close()
	// The prefix peer starts behind the pruned peer. Keep the overlap
	// available for a later range update in the no-overlap case.
	for h := int64(1); h <= offer; h++ {
		block := peer.LoadBlock(h)
		parts, _ := peerParts(t, block)
		archive.SaveBlock(block, parts, peer.LoadSeenCommit(h))
	}
	local := store.NewBlockStore(peerDB(t, dir, "local"))
	states := sm.NewStore(peerDB(t, dir, "state"), sm.StoreOptions{})
	require.NoError(t, states.Save(genesis))
	exec := peerExecutor(states, local)
	requests := make(chan blocksync.BlockRequest, 16)
	pool := blocksync.NewBlockPool(1, requests, nil, time.Minute)
	require.NoError(t, pool.Start())
	defer pool.Stop()

	var rows [][]int64
	var prefix int64
	record := func(event, h, source int64) {
		state, err := states.Load()
		require.NoError(t, err)
		first, second, _ := pool.PeekTwoBlocks()
		require.Equal(t, state.LastBlockHeight+1, pool.Height())
		boundary := base - 1
		rows = append(rows, []int64{base, offer, event, h, source, peer.Base(),
			present(peer.LoadBlock(boundary) != nil), present(peer.LoadSeenCommit(boundary) != nil),
			present(peer.LoadBlockMeta(boundary) != nil), present(peer.LoadBlockCommit(boundary) != nil),
			prefix, pool.MaxPeerHeight(), present(pool.IsCaughtUp()), peerHeight(first),
			peerHeight(second), local.Height(), state.LastBlockHeight})
	}
	record(1, 0, 0)
	// Explicit offline pruning. Etna's Commit returns retain_height = 0.
	count, evidence, err := peer.PruneBlocks(base, tip)
	require.NoError(t, err)
	require.Equal(t, uint64(base-1), count)
	require.Equal(t, int64(1), evidence)
	require.NoError(t, peer.Close())
	peer = store.NewBlockStore(peerDB(t, dir, "peer"))
	defer peer.Close()
	for h := int64(1); h < base; h++ {
		require.Nil(t, peer.LoadBlock(h))
		require.Nil(t, peer.LoadSeenCommit(h))
		meta, commit := peer.LoadBlockMeta(h), peer.LoadBlockCommit(h)
		require.NotNil(t, meta)
		require.NotNil(t, commit)
		require.Equal(t, archive.LoadBlockMeta(h).BlockID, meta.BlockID)
		require.Equal(t, archive.LoadSeenCommit(h).ToProto(), commit.ToProto())
		signed := types.SignedHeader{Header: &meta.Header, Commit: commit}
		require.NoError(t, signed.ValidateBasic(genesis.ChainID))
		require.NoError(t, genesis.Validators.VerifyCommit(genesis.ChainID, meta.BlockID, h, commit))
	}
	pool.SetPeerRange("pruned", peer.Base(), peer.Height())
	record(2, 0, 0)

	// Collect real pool requests, then release responses in descending
	// height order. Both peers serve the overlap. The native pass
	// reverses which of their two outstanding requests completes first.
	deliver := func(from, to int64) {
		outstanding := map[blocksync.BlockRequest]bool{}
		for h := from; h <= to; h++ {
			if h <= prefix {
				outstanding[blocksync.BlockRequest{Height: h, PeerID: "archive"}] = true
			}
			if h >= base {
				outstanding[blocksync.BlockRequest{Height: h, PeerID: "pruned"}] = true
			}
		}
		deadline := time.After(10 * time.Second)
		for len(outstanding) > 0 {
			select {
			case req := <-requests:
				require.True(t, outstanding[req], "unexpected block request %v", req)
				delete(outstanding, req)
			case <-deadline:
				t.Fatalf("missing pool requests %v", outstanding)
			}
		}
		send := func(id p2p.ID, bs *store.BlockStore, h int64) {
			b := bs.LoadBlock(h)
			require.NotNil(t, b)
			require.NoError(t, pool.AddBlock(id, b, nil, b.Size()))
			record(4, b.Height, 1+present(id == "pruned"))
		}
		for h := to; h >= from; h-- {
			if h == base && !archiveFirst {
				send("pruned", peer, h)
				send("archive", archive, h)
				continue
			}
			if h <= prefix {
				send("archive", archive, h)
			}
			if h >= base {
				send("pruned", peer, h)
			}
		}
		for {
			first, second, _ := pool.PeekTwoBlocks()
			if first == nil || second == nil {
				break
			}
			st, err := states.Load()
			require.NoError(t, err)
			parts, id := peerParts(t, first)
			require.NoError(t, st.Validators.VerifyCommit(st.ChainID, id, first.Height, second.LastCommit))
			require.NoError(t, exec.ValidateBlock(st, first))
			pool.PopRequest()
			local.SaveBlock(first, parts, second.LastCommit)
			_, err = exec.ApplyVerifiedBlock(st, id, first)
			require.NoError(t, err)
			record(5, first.Height, 0)
		}
	}
	advertise := func() {
		prefix = archive.Height()
		pool.SetPeerRange("archive", archive.Base(), prefix)
		record(3, 0, 0)
	}
	advertise()
	deliver(1, prefix)
	if offer < base {
		block := peer.LoadBlock(base)
		parts, _ := peerParts(t, block)
		archive.SaveBlock(block, parts, peer.LoadSeenCommit(base))
		advertise()
		deliver(base, base)
	}
	deliver(base+1, peerTip)
	require.NoError(t, local.Close())
	require.NoError(t, states.Close())
	local = store.NewBlockStore(peerDB(t, dir, "local"))
	defer local.Close()
	states = sm.NewStore(peerDB(t, dir, "state"), sm.StoreOptions{})
	defer states.Close()
	state, err := states.Load()
	require.NoError(t, err)
	require.Equal(t, peerTip-1, state.LastBlockHeight)
	require.Equal(t, peer.LoadBlock(peerTip).LastBlockID, state.LastBlockID)
	for h := int64(1); h < peerTip; h++ {
		source := archive
		if h >= base {
			source = peer
		}
		want, err := source.LoadBlock(h).ToProto()
		require.NoError(t, err)
		got, err := local.LoadBlock(h).ToProto()
		require.NoError(t, err)
		require.Equal(t, want, got)
		require.Equal(t, source.LoadSeenCommit(h).ToProto(), local.LoadSeenCommit(h).ToProto())
	}
	record(6, 0, 0)
	return rows
}

func TestPrunedPeer(t *testing.T) {
	var cases [][2]int64
	raw := os.Getenv("ETNA_PRUNED_PEER")
	if raw != "" {
		require.NoError(t, json.Unmarshal([]byte(raw), &cases))
	} else {
		for k := int64(2); k <= peerTip; k++ {
			cases = append(cases, [2]int64{k, k - 1}, [2]int64{k, k})
		}
	}
	for _, c := range cases {
		t.Run(fmt.Sprint(c), func(t *testing.T) {
			t.Parallel()
			data, err := json.Marshal(recoverPeer(t, c[0], c[1], raw != ""))
			require.NoError(t, err)
			fmt.Println("ETNA " + string(data))
		})
	}
}
