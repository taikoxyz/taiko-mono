package rpc

import (
	"errors"
	"math/big"
	"net/http/httptest"
	"testing"

	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/common/hexutil"
	"github.com/ethereum/go-ethereum/core/types"
	"github.com/ethereum/go-ethereum/eth/filters"
	gethrpc "github.com/ethereum/go-ethereum/rpc"
	"github.com/stretchr/testify/require"

	"github.com/taikoxyz/taiko-mono/packages/taiko-client/bindings/encoding"
	shastaBindings "github.com/taikoxyz/taiko-mono/packages/taiko-client/bindings/shasta"
)

// Proposal 1 is anchored to L1 block 80, and the L1 head is block 30000.
func TestGetProposalByIDWithRangeLimit(t *testing.T) {
	for _, tt := range []struct {
		name       string
		proposedIn uint64
		wantErr    bool
	}{
		{name: "in the anchor block", proposedIn: 80},
		{name: "soon after the anchor", proposedIn: 100},
		{name: "beyond the range limit", proposedIn: 25_000},
		{name: "in the head block", proposedIn: 30_000},
		{name: "before the anchor", proposedIn: 79, wantErr: true},
	} {
		t.Run(tt.name, func(t *testing.T) {
			server := gethrpc.NewServer()
			t.Cleanup(server.Stop)
			chain := &rangeLimitedChain{head: 30_000, rangeLimit: 10_000, proposedIn: tt.proposedIn}
			require.NoError(t, server.RegisterName("eth", chain))
			require.NoError(t, server.RegisterName("taikoAuth", chain))
			endpoint := httptest.NewServer(server)
			t.Cleanup(endpoint.Close)
			client, err := NewEthClient(t.Context(), endpoint.URL, 0)
			require.NoError(t, err)
			t.Cleanup(client.Client.Close)
			inbox, err := shastaBindings.NewShastaInboxClient(common.Address{1}, client)
			require.NoError(t, err)

			event, eventLog, err := (&Client{
				L1:            client,
				L2:            client,
				L2Engine:      &EngineClient{Client: client.Client},
				ShastaClients: &ShastaClients{Inbox: inbox},
			}).GetProposalByID(t.Context(), common.Big1)
			if tt.wantErr {
				require.ErrorContains(t, err, "proposal event not found")
				return
			}
			require.NoError(t, err)
			require.Equal(t, common.Big1, event.Id)
			require.Equal(t, tt.proposedIn, eventLog.BlockNumber)
		})
	}
}

// rangeLimitedChain refuses the log queries that geth refuses with `--rpc.rangelimit`: the ones that span
// more blocks, and every one from a block number to `latest`.
type rangeLimitedChain struct {
	p2pSyncedChain
	head, rangeLimit, proposedIn uint64
}

func (c *rangeLimitedChain) BlockNumber() hexutil.Uint64 { return hexutil.Uint64(c.head) }

func (c *rangeLimitedChain) GetLogs(query filters.FilterCriteria) ([]*types.Log, error) {
	from, to := query.FromBlock, query.ToBlock
	if to == nil || to.Sign() < 0 || new(big.Int).Sub(to, from).Uint64() > c.rangeLimit {
		return nil, errors.New("exceed maximum block range")
	}
	if to.Uint64() > c.head {
		return nil, errors.New("block range extends beyond current head block")
	}
	if c.proposedIn < from.Uint64() || c.proposedIn > to.Uint64() {
		return []*types.Log{}, nil
	}
	event := encoding.ShastaInboxABI.Events["Proposed"]
	data, err := event.Inputs.NonIndexed().Pack(
		[32]byte{}, common.Big0, uint8(0), []shastaBindings.IInboxDerivationSource{},
	)
	if err != nil {
		return nil, err
	}
	return []*types.Log{{
		Address:     common.Address{1},
		Topics:      []common.Hash{event.ID, common.BigToHash(common.Big1), {}},
		Data:        data,
		BlockNumber: c.proposedIn,
	}}, nil
}
