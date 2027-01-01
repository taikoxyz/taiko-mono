package rpc

import (
	"context"
	"time"

	"github.com/cenkalti/backoff/v4"
	"github.com/ethereum/go-ethereum/accounts/abi/bind"
	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/core/types"
	"github.com/ethereum/go-ethereum/event"
	"github.com/ethereum/go-ethereum/log"

	shastaBindings "github.com/taikoxyz/taiko-mono/packages/taiko-client/bindings/shasta"
)

const (
	// l1PollInterval is how often the polling backend asks an HTTP L1 for new
	// Proved log ranges. Tuned well below an L1 slot. Callers of
	// SubscribeChainHead pass their own cadence (e.g. the driver gives L2 a
	// faster cadence than L1).
	l1PollInterval = 3 * time.Second
	// maxPollRange caps the block range of one Filter* query so that long
	// catch-ups don't issue a single oversized eth_getLogs call.
	maxPollRange = uint64(1000)
)

// SubscribeEvent creates an event subscription and retries if the established subscription fails.
func SubscribeEvent(
	eventName string,
	handler func(ctx context.Context) (event.Subscription, error),
) event.Subscription {
	return event.ResubscribeErr(
		backoff.DefaultMaxInterval,
		func(ctx context.Context, _ error) (event.Subscription, error) {
			sub, err := handler(ctx)
			if err != nil {
				log.Error("Create "+eventName+" subscription error", "error", err)
				return nil, err
			}
			defer sub.Unsubscribe()

			// Wait here instead of returning the live subscription: ResubscribeErr then waits before it
			// redials after a drop, and starts again at 6s when the subscription was up for over a minute.
			select {
			case err := <-sub.Err():
				return sub, err
			case <-ctx.Done():
				return sub, ctx.Err()
			}
		},
	)
}

// SubscribeProposed subscribes the protocol's Proposed events. The only caller
// today is the prover, which requires --l1.ws, so there is no HTTP polling
// fallback (see SubscribeProved / pollProved for the polling pattern if needed).
func SubscribeProposed(
	taikoInbox *shastaBindings.ShastaInboxClient,
	ch chan *shastaBindings.ShastaInboxClientProposed,
) event.Subscription {
	return SubscribeEvent("Inbox.Proposed", func(context.Context) (event.Subscription, error) {
		return taikoInbox.WatchProposed(nil, ch, nil, nil)
	})
}

// SubscribeProved subscribes the protocol's Proved events. If the L1 client
// is HTTP-only, it falls back to polling FilterProved at l1PollInterval.
func SubscribeProved(
	l1 *EthClient,
	taikoInbox *shastaBindings.ShastaInboxClient,
	ch chan *shastaBindings.ShastaInboxClientProved,
) event.Subscription {
	if l1.IsHTTP() {
		return pollProved(l1, taikoInbox, ch, l1PollInterval)
	}
	return SubscribeEvent("Inbox.Proved", func(context.Context) (event.Subscription, error) {
		return taikoInbox.WatchProved(nil, ch, nil)
	})
}

// SubscribeChainHead subscribes the new chain heads. WS-backed clients use
// eth_subscribe and ignore pollInterval; HTTP-backed clients fall back to
// polling HeaderByNumber at pollInterval.
func SubscribeChainHead(
	client *EthClient,
	ch chan *types.Header,
	pollInterval time.Duration,
) event.Subscription {
	if client.IsHTTP() {
		return pollChainHead(client, ch, pollInterval)
	}
	return SubscribeEvent("chain head", func(ctx context.Context) (event.Subscription, error) {
		return client.SubscribeNewHead(ctx, ch)
	})
}

// pollChainHead polls HeaderByNumber(nil) for HTTP-only clients, which cannot use eth_subscribe,
// and sends each new head on ch, or drops it when ch is full. Heads are compared by hash, so a
// same-height reorg is delivered too.
func pollChainHead(
	client *EthClient,
	ch chan *types.Header,
	interval time.Duration,
) event.Subscription {
	return event.NewSubscription(func(quit <-chan struct{}) error {
		ticker := time.NewTicker(interval)
		defer ticker.Stop()

		var lastHash common.Hash
		for {
			select {
			case <-quit:
				return nil
			case <-ticker.C:
				h, err := client.HeaderByNumber(context.Background(), nil)
				if err != nil {
					log.Warn("pollChainHead: HeaderByNumber failed", "err", err)
					continue
				}
				hash := h.Hash()
				if hash == lastHash {
					continue
				}
				select {
				case ch <- h:
				default:
					log.Debug("pollChainHead: receiver channel full, dropping", "number", h.Number.Uint64(), "hash", hash)
				}
				lastHash = hash
			}
		}
	})
}

// nextFilterRange computes the next [start, end] block range to poll for logs.
// Returns ok=false when there is nothing new to fetch (head <= cursor).
func nextFilterRange(head, cursor, maxRange uint64) (start, end uint64, ok bool) {
	if head <= cursor {
		return 0, 0, false
	}
	start = cursor + 1
	end = head
	if end-cursor > maxRange {
		end = cursor + maxRange
	}
	return start, end, true
}

// pollProved polls FilterProved over the L1 range advanced since the last tick
// and forwards every event on ch. Used when the L1 client is HTTP-only.
func pollProved(
	l1 *EthClient,
	taikoInbox *shastaBindings.ShastaInboxClient,
	ch chan *shastaBindings.ShastaInboxClientProved,
	interval time.Duration,
) event.Subscription {
	return event.NewSubscription(func(quit <-chan struct{}) error {
		ticker := time.NewTicker(interval)
		defer ticker.Stop()

		var cursor uint64
		bootstrapped := false

		for {
			select {
			case <-quit:
				return nil
			case <-ticker.C:
				head, err := l1.BlockNumber(context.Background())
				if err != nil {
					log.Warn("pollProved: BlockNumber failed", "err", err)
					continue
				}
				if !bootstrapped {
					cursor = head
					bootstrapped = true
					continue
				}
				start, end, ok := nextFilterRange(head, cursor, maxPollRange)
				if !ok {
					if head < cursor {
						cursor = head
					}
					continue
				}
				iter, err := taikoInbox.FilterProved(&bind.FilterOpts{
					Start:   start,
					End:     &end,
					Context: context.Background(),
				}, nil)
				if err != nil {
					log.Warn("pollProved: FilterProved failed", "start", start, "end", end, "err", err)
					continue
				}
				for iter.Next() {
					select {
					case ch <- iter.Event:
					default:
						log.Warn(
							"pollProved: receiver channel full, dropping (cursor still advances; downstream may miss this event)",
							"start", start,
							"end", end,
						)
					}
				}
				if iterErr := iter.Error(); iterErr != nil {
					// Don't hold the cursor on a permanent error (e.g. ABI decode
					// of a single bad log) — that would deadlock the polling loop.
					// Log loudly; downstream can still recover the missed event from
					// the chain syncer's canonical re-read on the next L1 head tick.
					log.Warn(
						"pollProved: iterator error, advancing cursor anyway to preserve liveness",
						"start", start,
						"end", end,
						"err", iterErr,
					)
				}
				_ = iter.Close()
				cursor = end
			}
		}
	})
}
