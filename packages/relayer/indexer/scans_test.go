package indexer

import (
	"context"
	"errors"
	"math/big"
	"slices"
	"testing"
	"time"

	"github.com/ethereum/go-ethereum"
	"github.com/ethereum/go-ethereum/accounts/abi/bind"
	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/core/types"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
	"github.com/taikoxyz/taiko-mono/packages/relayer"
	"github.com/taikoxyz/taiko-mono/packages/relayer/bindings/bridge"
	"github.com/taikoxyz/taiko-mono/packages/relayer/pkg/encoding"
	"github.com/taikoxyz/taiko-mono/packages/relayer/pkg/mock"
)

// forkingNode serves the headers and the MessageProcessed logs of its current chain. Each block in
// events has one message, which has the number of the block as its hash.
type forkingNode struct {
	mock.EthClient
	*chain
	events map[string][]uint64
	failAt uint64
	// next is the chain from the next log request on.
	next *chain
}

func (n *forkingNode) HeaderByNumber(ctx context.Context, number *big.Int) (*types.Header, error) {
	if n.failAt != 0 && number != nil && number.Uint64() == n.failAt {
		return nil, errors.New("no answer")
	}

	return n.chain.HeaderByNumber(ctx, number)
}

func (n *forkingNode) BlockNumber(context.Context) (uint64, error) {
	return n.head, nil
}

func (n *forkingNode) FilterLogs(ctx context.Context, query ethereum.FilterQuery) ([]types.Log, error) {
	if n.next != nil {
		n.chain, n.next = n.next, nil
	}

	event := encoding.BridgeABI.Events[relayer.EventNameMessageProcessed]
	message := bridge.IBridgeMessage{DestChainId: mock.MockChainID.Uint64(), Value: new(big.Int)}

	data, err := event.Inputs.NonIndexed().Pack(message, bridge.BridgeProcessingStats{})
	if err != nil {
		return nil, err
	}

	var logs []types.Log

	for _, number := range n.events[n.fork] {
		if number < query.FromBlock.Uint64() || number > query.ToBlock.Uint64() {
			continue
		}

		header, err := n.chain.HeaderByNumber(ctx, new(big.Int).SetUint64(number))
		if err != nil {
			return nil, err
		}

		logs = append(logs, types.Log{
			Topics:      []common.Hash{event.ID, common.BigToHash(header.Number)},
			Data:        data,
			BlockNumber: number,
			BlockHash:   header.Hash(),
		})
	}

	return logs, nil
}

// processedLogs is a bridge that reads its MessageProcessed events from the node.
type processedLogs struct {
	relayer.Bridge
	filterer *bridge.BridgeFilterer
}

func (b *processedLogs) FilterMessageProcessed(
	opts *bind.FilterOpts, msgHash [][32]byte,
) (*bridge.BridgeMessageProcessedIterator, error) {
	return b.filterer.FilterMessageProcessed(opts, msgHash)
}

func TestFilterScansTheBlocksThatReplacedScannedOnes(t *testing.T) {
	a := func(head uint64) *chain { return &chain{head: head, fork: "a", finalized: min(head, 100)} }
	b := func(head uint64) *chain { return &chain{head: head, fork: "b", finalized: min(head, 100)} }

	// Both forks have the blocks up to 100.
	events := map[string][]uint64{"a": {90, 130}, "b": {90, 110, 150}}

	type step struct {
		chain   *chain
		restart bool
		failAt  uint64
		// lagging answers the first scan after a restart.
		lagging *chain
		// next replaces the chain between the header and the logs of the scan.
		next *chain
	}

	tests := []struct {
		name  string
		steps []step
		want  []uint64
	}{
		{"a fork switch", []step{{chain: a(95)}, {chain: a(140)}, {chain: b(150)}}, []uint64{90, 110, 130, 150}},
		{
			"a rewind that the indexer sees only once the chain passed the old height",
			[]step{{chain: a(140)}, {chain: b(105)}, {chain: b(120)}, {chain: b(150)}},
			[]uint64{90, 110, 130, 150},
		},
		{
			"a fork switch below the first scan",
			[]step{{chain: a(140)}, {chain: a(141), restart: true}, {chain: b(150)}, {chain: b(151)}},
			[]uint64{90, 110, 130, 150},
		},
		{
			"a restart on the other fork and back",
			[]step{{chain: a(140)}, {chain: b(150)}, {chain: a(160), restart: true}, {chain: b(160), restart: true}},
			[]uint64{90, 110, 130, 150},
		},
		{
			"an error while the indexer looks for the last valid scan",
			[]step{{chain: a(95)}, {chain: a(140)}, {chain: b(150), failAt: 95}, {chain: b(150)}},
			[]uint64{90, 110, 130, 150},
		},
		{
			"a node that is behind at the first scan",
			[]step{{chain: a(140)}, {chain: a(140), restart: true, lagging: a(120)}, {chain: b(150)}},
			[]uint64{90, 110, 130, 150},
		},
		{
			"a fork switch during a scan, and a restart before the next one",
			[]step{{chain: a(140)}, {chain: a(160), next: b(160)}, {chain: b(161), restart: true}},
			[]uint64{90, 110, 130, 150},
		},
		{"a node that is behind", []step{{chain: a(140)}, {chain: a(120)}, {chain: a(140)}}, []uint64{90, 130}},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			repo := &storedEvents{mock.NewEventRepository()}

			var (
				svc  *Indexer
				node *forkingNode
			)

			for n, s := range tt.steps {
				if n == 0 || s.restart {
					node = &forkingNode{events: events}
					filterer, err := bridge.NewBridgeFilterer(common.Address{}, node)
					require.NoError(t, err)

					svc, _ = newTestService(Sync, FilterAndSubscribe)
					svc.eventRepo = repo
					svc.eventName = relayer.EventNameMessageProcessed
					svc.cfg = &Config{ConfirmationTimeout: time.Second}
					svc.numGoroutines = 1 // the mock repository has no lock
					svc.srcEthClient = node
					svc.bridge = &processedLogs{svc.bridge, filterer}
				}

				node.chain, node.failAt, node.next = s.chain, s.failAt, s.next

				if n == 0 || s.restart {
					require.NoError(t, svc.setInitialIndexingBlockByMode(Sync, svc.srcChainId))
				}

				if s.lagging != nil {
					node.chain = s.lagging
				}

				assert.Equal(t, s.failAt != 0, svc.filter(t.Context()) != nil)
			}

			var stored []uint64
			for _, e := range repo.SavedEvents() {
				stored = append(stored, e.EmittedBlockID)
			}

			slices.Sort(stored)
			assert.Equal(t, tt.want, stored)
		})
	}
}

func TestIndexerForgetsOldScans(t *testing.T) {
	svc, _ := newTestService(Sync, FilterAndSubscribe)
	svc.scans = []scan{{number: 0}}

	for number := range int64(maxScans + 10) {
		svc.addScan(&types.Header{Number: big.NewInt(number)})
	}

	assert.Len(t, svc.scans, maxScans)
	assert.Equal(t, uint64(10), svc.scans[0].number)
	assert.Equal(t, uint64(maxScans+9), svc.scans[maxScans-1].number)
}
