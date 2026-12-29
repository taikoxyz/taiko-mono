package blocksinserter

import (
	"encoding/json"
	"net/http/httptest"
	"testing"

	"github.com/ethereum/go-ethereum/beacon/engine"
	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/common/hexutil"
	consensus "github.com/ethereum/go-ethereum/consensus/taiko"
	"github.com/ethereum/go-ethereum/core/rawdb"
	"github.com/ethereum/go-ethereum/core/types"
	"github.com/ethereum/go-ethereum/crypto"
	"github.com/ethereum/go-ethereum/miner"
	gethrpc "github.com/ethereum/go-ethereum/rpc"
	"github.com/ethereum/go-ethereum/trie"
	"github.com/stretchr/testify/require"

	"github.com/taikoxyz/taiko-mono/packages/taiko-client/pkg/rpc"
)

func TestIsKnownCanonicalBlockRequiresOriginOfSameBlock(t *testing.T) {
	var (
		parent   = &types.Header{Number: common.Big1, Difficulty: common.Big0}
		anchorTx = types.NewTx(&types.LegacyTx{Data: []byte{1}})
		meta     = &createPayloadAndSetHeadMetaData{
			createExecutionPayloadsMetaData: &createExecutionPayloadsMetaData{
				BlockID:   common.Big2,
				GasLimit:  30_000_000,
				Timestamp: 12,
				BaseFee:   common.Big1,
			},
			Parent: parent,
		}
		block = types.NewBlock(&types.Header{
			ParentHash: parent.Hash(),
			Number:     meta.BlockID,
			Difficulty: common.Big0,
			GasLimit:   meta.GasLimit + consensus.AnchorV3V4GasLimit,
			Time:       meta.Timestamp,
			BaseFee:    meta.BaseFee,
		}, &types.Body{Transactions: types.Transactions{anchorTx}}, nil, trie.NewStackTrie(nil))
		txListHash = crypto.Keccak256Hash(nil)
		payloadID  = (&miner.BuildPayloadArgs{
			Parent: parent.Hash(), Timestamp: meta.Timestamp, Version: engine.PayloadV2, TxListHash: &txListHash,
		}).Id()
	)

	for _, tt := range []struct {
		name       string
		originHash common.Hash
		known      bool
	}{
		{name: "same block", originHash: block.Hash(), known: true},
		{name: "another block", originHash: common.Hash{1}},
	} {
		t.Run(tt.name, func(t *testing.T) {
			server := gethrpc.NewServer()
			t.Cleanup(server.Stop)
			chain := &singleBlockChain{block, &rawdb.L1Origin{
				BlockID: meta.BlockID, L2BlockHash: tt.originHash, BuildPayloadArgsID: payloadID,
			}}
			require.NoError(t, server.RegisterName("eth", chain))
			require.NoError(t, server.RegisterName("taiko", chain))
			endpoint := httptest.NewServer(server)
			t.Cleanup(endpoint.Close)
			client, err := rpc.NewEthClient(t.Context(), endpoint.URL, 0)
			require.NoError(t, err)
			t.Cleanup(client.Client.Close)

			_, known, err := isKnownCanonicalBlock(t.Context(), &rpc.Client{L2: client}, meta, nil, anchorTx)
			require.NoError(t, err)
			require.Equal(t, tt.known, known)
		})
	}
}

type singleBlockChain struct {
	block  *types.Block
	origin *rawdb.L1Origin
}

func (*singleBlockChain) ChainId() hexutil.Uint64 { return 1 }

func (c *singleBlockChain) GetBlockByNumber(gethrpc.BlockNumber, bool) (map[string]any, error) {
	header, err := json.Marshal(c.block.Header())
	if err != nil {
		return nil, err
	}
	block := map[string]any{}
	if err := json.Unmarshal(header, &block); err != nil {
		return nil, err
	}
	block["transactions"] = c.block.Transactions()
	return block, nil
}

func (c *singleBlockChain) L1OriginByID(*hexutil.Big) *rawdb.L1Origin { return c.origin }
