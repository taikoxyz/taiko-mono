package main

import (
	"encoding/json"
	"fmt"
	"os"
	"testing"
	"time"

	dbm "github.com/cometbft/cometbft-db"
	"github.com/cometbft/cometbft/blocksync"
	"github.com/cometbft/cometbft/p2p"
	sm "github.com/cometbft/cometbft/state"
	"github.com/cometbft/cometbft/store"
	"github.com/stretchr/testify/require"
)

// Reuse the signed fixture and stock BaseApplication from pruned_peer_test.go.
// H is missing on every remaining peer after the first supplier disconnects.
func peerGap(t *testing.T, h, cut, route int64) [][]int64 {
	dir := t.TempDir()
	ledger := store.NewBlockStore(dbm.NewMemDB())
	defer ledger.Close()
	genesis, tip := peerChain(t, ledger)
	extend := func(dst *store.BlockStore, end int64) {
		for n := dst.Height() + 1; n <= end; n++ {
			b := ledger.LoadBlock(n)
			parts, _ := peerParts(t, b)
			dst.SaveBlock(b, parts, ledger.LoadSeenCommit(n))
		}
	}
	short := store.NewBlockStore(peerDB(t, dir, "suffix"))
	extend(short, peerTip)
	_, _, err := short.PruneBlocks(h+1, tip)
	require.NoError(t, err)
	require.NoError(t, short.Close())
	short = store.NewBlockStore(peerDB(t, dir, "suffix"))
	defer short.Close()
	require.Equal(t, h+1, short.Base())
	require.NotNil(t, short.LoadBlockMeta(h))
	require.Nil(t, short.LoadBlock(h))

	local := store.NewBlockStore(peerDB(t, dir, "local"))
	states := sm.NewStore(peerDB(t, dir, "state"), sm.StoreOptions{})
	exec := peerExecutor(states, local)
	require.NoError(t, states.Save(genesis))
	extend(local, h-1)
	st := genesis
	for n := int64(1); n < h; n++ {
		st, err = exec.ApplyBlock(st, local.LoadSeenCommit(n).BlockID, local.LoadBlock(n))
		require.NoError(t, err)
	}

	replicas := map[p2p.ID]*store.BlockStore{"suffix": short}
	ids := map[p2p.ID]int64{"initial": 1, "lag": 2, "suffix": 4, "late": 8}
	for _, id := range []p2p.ID{"initial", "lag", "late"} {
		bs := store.NewBlockStore(dbm.NewMemDB())
		defer bs.Close()
		replicas[id] = bs
	}
	requests := make(chan blocksync.BlockRequest, 16)
	pool := blocksync.NewBlockPool(h, requests, nil, time.Minute)
	require.NoError(t, pool.Start())
	defer pool.Stop()
	online := map[p2p.ID]*store.BlockStore{}
	advertise := func(id p2p.ID, end int64) {
		bs := replicas[id]
		extend(bs, end)
		online[id] = bs
		pool.SetPeerRange(id, bs.Base(), bs.Height())
	}
	advertise("initial", h)
	advertise("lag", h-2)
	advertise("suffix", peerTip)
	var rows [][]int64
	var verified int64
	record := func(event, height, source int64) {
		state, err := states.Load()
		require.NoError(t, err)
		first, second, _ := pool.PeekTwoBlocks()
		var eligible int64
		for id, bs := range online {
			if bs.LoadBlock(h) != nil {
				eligible |= ids[id]
			}
		}
		rows = append(rows, []int64{h, cut, route, event, height, source, eligible, pool.MaxPeerHeight(),
			present(pool.IsCaughtUp()), peerHeight(first), peerHeight(second), pool.Height() - 1,
			verified, local.Height(), state.LastBlockHeight})
	}

	// Channel order between concurrent heights is unspecified. Queue actual
	// requests by height and report their peer mask before releasing any
	// response for that height. Never fabricate an assignment on timeout.
	waiting := map[int64]map[p2p.ID]bool{}
	request := func(height int64, count int) {
		timeout := time.After(10 * time.Second)
		for len(waiting[height]) < count {
			select {
			case req := <-requests:
				bs := online[req.PeerID]
				require.NotNil(t, bs)
				require.NotNil(t, bs.LoadBlock(req.Height))
				if waiting[req.Height] == nil {
					waiting[req.Height] = map[p2p.ID]bool{}
				}
				require.False(t, waiting[req.Height][req.PeerID])
				waiting[req.Height][req.PeerID] = true
			case <-timeout:
				t.Fatalf("missing request at %d, queued %v", height, waiting)
			}
		}
		var mask int64
		for id := range waiting[height] {
			mask |= ids[id]
		}
		record(1, height, mask)
	}
	receive := func(height int64, id p2p.ID) {
		require.True(t, waiting[height][id])
		delete(waiting[height], id)
		block := online[id].LoadBlock(height)
		require.NotNil(t, block)
		require.NoError(t, pool.AddBlock(id, block, nil, block.Size()))
		record(2, block.Height, ids[id])
	}

	request(h, 1)
	require.True(t, waiting[h]["initial"])
	if cut == 1 {
		receive(h, "initial")
	}
	pool.RemovePeer("initial")
	delete(online, "initial")
	delete(waiting[h], "initial")
	// Synchronize with the stock requester redoing the removed assignment.
	// A lost response must also disappear from the first slot.
	require.Eventually(t, func() bool { return !pool.HasPendingRequestFrom("initial") }, 5*time.Second, time.Millisecond)
	next, pending, workers := pool.GetStatus()
	require.Equal(t, h, next)
	require.Equal(t, int32(1), pending)
	require.Equal(t, 1, workers)
	record(3, h, 0)
	advertise("lag", h-1)
	record(4, h, 0)

	recovery := p2p.ID("lag")
	if route == 2 {
		recovery = "late"
	}
	advertise(recovery, h)
	request(h, 1)
	receive(h, recovery)
	first, second, _ := pool.PeekTwoBlocks()
	require.NotNil(t, first)
	require.Nil(t, second)
	// The suffix alone starts too high. Widen the recovery source by one
	// block. Both it and the suffix now get a request for the successor.
	advertise(recovery, h+1)
	request(h+1, 2)
	primary, other := recovery, p2p.ID("suffix")
	if cut == 1 {
		primary, other = other, primary
	}
	receive(h+1, primary)
	receive(h+1, other)

	for n := h; n < peerTip; n++ {
		if n > h {
			request(n+1, 1)
			receive(n+1, "suffix")
		}
		first, second, _ := pool.PeekTwoBlocks()
		require.NotNil(t, first)
		require.NotNil(t, second)
		require.Equal(t, n, first.Height)
		require.Equal(t, n+1, second.Height)
		parts, id := peerParts(t, first)
		require.NoError(t, st.Validators.VerifyCommit(st.ChainID, id, n, second.LastCommit))
		require.NoError(t, exec.ValidateBlock(st, first))
		verified = second.LastCommit.Height
		record(5, n, 0)
		pool.PopRequest()
		local.SaveBlock(first, parts, second.LastCommit)
		record(6, n, 0)
		st, err = exec.ApplyVerifiedBlock(st, id, first)
		require.NoError(t, err)
		record(7, n, 0)
	}
	for _, queued := range waiting {
		require.Empty(t, queued)
	}
	require.Empty(t, requests)
	require.NoError(t, local.Close())
	require.NoError(t, states.Close())
	local = store.NewBlockStore(peerDB(t, dir, "local"))
	defer local.Close()
	states = sm.NewStore(peerDB(t, dir, "state"), sm.StoreOptions{})
	defer states.Close()
	reopened, err := states.Load()
	require.NoError(t, err)
	require.True(t, st.Equals(reopened))
	for n := int64(1); n < peerTip; n++ {
		want, err := ledger.LoadBlock(n).ToProto()
		require.NoError(t, err)
		got, err := local.LoadBlock(n).ToProto()
		require.NoError(t, err)
		require.Equal(t, want, got)
		require.Equal(t, ledger.LoadBlock(n+1).LastCommit.ToProto(), local.LoadSeenCommit(n).ToProto())
	}
	record(8, reopened.LastBlockHeight, 0)
	return rows
}

func TestPeerGap(t *testing.T) {
	cases := [][3]int64{{3, 0, 1}, {3, 0, 2}, {3, 1, 1}, {3, 1, 2}, {4, 0, 1}, {4, 0, 2}, {4, 1, 1}, {4, 1, 2}}
	if raw := os.Getenv("ETNA_PEER_GAP"); raw != "" {
		require.NoError(t, json.Unmarshal([]byte(raw), &cases))
	}
	for _, c := range cases {
		t.Run(fmt.Sprint(c), func(t *testing.T) {
			t.Parallel()
			data, err := json.Marshal(peerGap(t, c[0], c[1], c[2]))
			require.NoError(t, err)
			fmt.Println("ETNA " + string(data))
		})
	}
}
