package preconfblocks

import (
	"encoding/json"
	"math/big"
	"net"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/ethereum-optimism/optimism/op-node/p2p"
	"github.com/ethereum-optimism/optimism/op-node/rollup"
	"github.com/ethereum-optimism/optimism/op-service/eth"
	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/core/rawdb"
	"github.com/ethereum/go-ethereum/core/types"
	"github.com/ethereum/go-ethereum/crypto"
	"github.com/ethereum/go-ethereum/log"
	lru "github.com/hashicorp/golang-lru/v2"
	ds "github.com/ipfs/go-datastore"
	dss "github.com/ipfs/go-datastore/sync"
	"github.com/labstack/echo/v4"
	"github.com/libp2p/go-libp2p"
	pcrypto "github.com/libp2p/go-libp2p/core/crypto"
	"github.com/stretchr/testify/require"

	"github.com/taikoxyz/taiko-mono/packages/taiko-client/bindings/encoding"
	bindings "github.com/taikoxyz/taiko-mono/packages/taiko-client/bindings/shasta"
	"github.com/taikoxyz/taiko-mono/packages/taiko-client/internal/metrics"
	"github.com/taikoxyz/taiko-mono/packages/taiko-client/pkg/rpc"
	"github.com/taikoxyz/taiko-mono/packages/taiko-client/pkg/utils"
	validator "github.com/taikoxyz/taiko-mono/packages/taiko-client/prover/anchor_tx_validator"
)

func TestStatusWhileWaitingForParent(t *testing.T) {
	key, err := crypto.GenerateKey()
	require.NoError(t, err)
	signer := crypto.PubkeyToAddress(key.PublicKey)
	anchorAddr := common.Address{1}
	el := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var req struct {
			ID     int
			Method string
			Params []json.RawMessage
		}
		if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
			t.Error(err)
			return
		}
		var result any
		switch req.Method {
		case "eth_chainId":
			result = "0x1"
		case "eth_syncing":
			result = false
		case "taiko_headL1Origin":
			result = &rawdb.L1Origin{BlockID: big.NewInt(100)}
		case "eth_call":
			if strings.Contains(strings.ToLower(string(req.Params[0])), strings.ToLower(anchorAddr.Hex())) {
				result = common.BytesToHash(signer.Bytes()).Hex()
			} else {
				result = "0x" + strings.Repeat("00", 32*6)
			}
		case "eth_getBlockByNumber":
			result = nil
		default:
			t.Errorf("unexpected RPC: %s", req.Method)
		}
		if err := json.NewEncoder(w).Encode(map[string]any{"jsonrpc": "2.0", "id": req.ID, "result": result}); err != nil {
			t.Error(err)
		}
	}))
	defer el.Close()
	l2, err := rpc.NewEthClient(t.Context(), el.URL, 0)
	require.NoError(t, err)
	defer l2.Client.Close()
	requests, err := lru.New[common.Hash, struct{}](maxTrackedPayloads)
	require.NoError(t, err)
	s := &PreconfBlockAPIServer{
		rpc:                           &rpc.Client{L2: l2},
		envelopesCache:                newEnvelopeQueue(),
		blockRequestsCache:            requests,
		highestUnsafeL2PayloadBlockID: 100,
	}
	s.rpc.ShastaClients = new(rpc.ShastaClients)
	s.rpc.ShastaClients.Anchor, err = bindings.NewShastaAnchor(anchorAddr, l2)
	require.NoError(t, err)
	s.rpc.ShastaClients.Inbox, err = bindings.NewShastaInboxClient(common.Address{2}, l2)
	require.NoError(t, err)
	s.anchorValidator, err = validator.New(anchorAddr, l2.ChainID, s.rpc)
	require.NoError(t, err)
	sk, _, err := pcrypto.GenerateSecp256k1Key(nil)
	require.NoError(t, err)
	cfg := &p2p.Config{
		Priv:               sk.(*pcrypto.Secp256k1PrivateKey),
		NoDiscovery:        true,
		ListenIP:           net.IPv4(127, 0, 0, 1),
		HostMux:            []libp2p.Option{p2p.YamuxC(), p2p.MplexC()},
		HostSecurity:       []libp2p.Option{p2p.NoiseC(), p2p.TlsC()},
		PeersLo:            1,
		PeersHi:            5,
		PeersGrace:         10 * time.Second,
		TimeoutNegotiation: 2 * time.Second,
		TimeoutAccept:      2 * time.Second,
		TimeoutDial:        2 * time.Second,
		Store:              dss.MutexWrap(ds.NewMapDatastore()),
	}
	s.lookahead = new(Lookahead)
	s.p2pNode, err = p2p.NewNodeP2P(
		t.Context(),
		&rollup.Config{L1ChainID: big.NewInt(1), L2ChainID: l2.ChainID, Taiko: true},
		log.Root(), cfg, s, nil, s, metrics.P2PNodeMetrics, false,
	)
	require.NoError(t, err)
	defer s.p2pNode.Close()
	s.SetSyncReady(true)
	height := func() uint64 {
		rec := httptest.NewRecorder()
		require.NoError(t, s.GetStatus(echo.New().NewContext(httptest.NewRequest(http.MethodGet, "/status", nil), rec)))
		var status Status
		require.NoError(t, json.Unmarshal(rec.Body.Bytes(), &status))
		return status.HighestUnsafeL2PayloadBlockID
	}
	require.Equal(t, uint64(100), height())
	parent := common.Hash{1}
	requests.Add(parent, struct{}{})
	msg := &eth.ExecutionPayloadEnvelope{ExecutionPayload: &eth.ExecutionPayload{
		BlockNumber: 460, BlockHash: common.Hash{2}, ParentHash: parent,
		Timestamp: eth.Uint64Quantity(time.Now().Unix()),
		ExtraData: []byte{0, 0, 0, 0, 0, 0, 1},
	}}
	anchorTx, err := types.SignNewTx(key, types.LatestSignerForChainID(l2.ChainID), &types.LegacyTx{
		To: &anchorAddr, Gas: 100000, Data: encoding.ShastaAnchorABI.Methods["anchorV4"].ID,
	})
	require.NoError(t, err)
	txs, err := utils.EncodeAndCompressTxList(types.Transactions{anchorTx})
	require.NoError(t, err)
	msg.ExecutionPayload.Transactions = []eth.Data{txs}
	msg.ExecutionPayload.FeeRecipient = common.Address{1}
	msg.ExecutionPayload.GasLimit = 30000000
	msg.ExecutionPayload.BaseFeePerGas = eth.Uint256Quantity{1}
	require.NoError(t, s.OnUnsafeL2Payload(t.Context(), "remote", msg))
	t.Logf("EL=100 received=460 status=%d", height())
	require.True(t, s.envelopesCache.hasExact(460, msg.ExecutionPayload.BlockHash))
	require.Equal(t, uint64(460), height())
	s.updateHighestUnsafeL2Payload(461)
	require.Equal(t, uint64(461), height())
	s.updateHighestUnsafeL2Payload(99)
	require.Equal(t, uint64(99), height())
}
