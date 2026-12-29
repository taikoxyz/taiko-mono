package rpc

import (
	"context"
	"encoding/json"
	"errors"
	"math/big"
	"net/http/httptest"
	"testing"
	"time"

	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/common/hexutil"
	"github.com/ethereum/go-ethereum/core/types"
	gethrpc "github.com/ethereum/go-ethereum/rpc"
	"github.com/stretchr/testify/require"

	shastaBindings "github.com/taikoxyz/taiko-mono/packages/taiko-client/bindings/shasta"
)

func TestGetActivationBlockNumber(t *testing.T) {
	for _, tt := range []struct {
		name       string
		activation uint64
		head       uint64
		oldest     uint64
		stalls     bool
		wantErr    string
	}{
		{name: "full history", activation: 80_000, head: 100_000},
		{name: "activated in the first block", activation: 1, head: 100_000},
		{name: "activated in the head block", activation: 100_000, head: 100_000, oldest: 90_000},
		{name: "older blocks pruned", activation: 80_000, head: 100_000, oldest: 60_000},
		{name: "activation block is the oldest", activation: 80_000, head: 100_000, oldest: 80_000},
		{name: "stalls below the middle block", activation: 50_000, head: 100_000, oldest: 50_000, stalls: true},
		{name: "stalls below the head block", activation: 100_000, head: 100_000, oldest: 100_000, stalls: true},
		{
			name: "activation block pruned", activation: 80_000, head: 100_000, oldest: 80_001,
			wantErr: "pruned history unavailable",
		},
	} {
		t.Run(tt.name, func(t *testing.T) {
			server := gethrpc.NewServer()
			t.Cleanup(server.Stop)
			require.NoError(t, server.RegisterName("eth", &activatedChain{tt.activation, tt.head, tt.oldest, tt.stalls}))
			endpoint := httptest.NewServer(server)
			t.Cleanup(endpoint.Close)
			client, err := NewEthClient(t.Context(), endpoint.URL, 0)
			require.NoError(t, err)
			t.Cleanup(client.Client.Close)
			inbox, err := shastaBindings.NewShastaInboxClient(common.Address{1}, client)
			require.NoError(t, err)

			ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
			defer cancel()
			number, err := (&Client{
				L1:            client,
				ShastaClients: &ShastaClients{Inbox: inbox},
			}).GetActivationBlockNumber(ctx)
			if tt.wantErr != "" {
				require.ErrorContains(t, err, tt.wantErr)
				return
			}
			require.NoError(t, err)
			require.Equal(t, tt.activation, number.Uint64())
			require.NoError(t, ctx.Err(), "the lookup used up the deadline of its caller")
		})
	}
}

// activatedChain is an L1 chain with a 12-second block time. It serves the blocks from `oldest` to `head`, and the
// inbox was activated in block `activation`. A request for an older block fails, or gets no answer if `stalls` is set.
type activatedChain struct {
	activation, head, oldest uint64
	stalls                   bool
}

func (*activatedChain) ChainId() hexutil.Uint64 { return 1 }

func (*activatedChain) timestamp(number uint64) uint64 { return 100 + 12*number }

func (c *activatedChain) Call(map[string]any, gethrpc.BlockNumberOrHash) hexutil.Bytes {
	return common.BigToHash(new(big.Int).SetUint64(c.timestamp(c.activation))).Bytes()
}

func (c *activatedChain) GetBlockByNumber(
	ctx context.Context, tag gethrpc.BlockNumber, _ bool,
) (map[string]any, error) {
	number := c.head
	if tag != gethrpc.LatestBlockNumber {
		number = uint64(tag.Int64())
	}
	if number < c.oldest {
		if c.stalls {
			<-ctx.Done()
		}
		return nil, errors.New("pruned history unavailable")
	}
	header, err := json.Marshal(&types.Header{
		Number:     new(big.Int).SetUint64(number),
		Difficulty: common.Big0,
		Time:       c.timestamp(number),
	})
	if err != nil {
		return nil, err
	}
	block := map[string]any{}
	return block, json.Unmarshal(header, &block)
}
