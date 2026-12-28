package http

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"math/big"
	"net/http"
	"net/http/httptest"
	"sync"
	"testing"
	"testing/synctest"
	"time"

	"github.com/cyberhorsey/webutils/testutils"
	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/core/types"
	"github.com/labstack/echo/v4"
	"github.com/stretchr/testify/assert"
	"github.com/taikoxyz/taiko-mono/packages/relayer"
	"github.com/taikoxyz/taiko-mono/packages/relayer/bindings/bridge"
	"github.com/taikoxyz/taiko-mono/packages/relayer/pkg/mock"
)

func Test_GetEventsByAddress(t *testing.T) {
	srv := newTestServer()

	_, err := srv.eventRepo.Save(context.Background(), &relayer.SaveEventOpts{
		Name:        "name",
		Data:        `{"Owner": "0x0000000000000000000000000000000000000123"}`,
		ChainID:     big.NewInt(167001),
		DestChainID: big.NewInt(167002),
		Status:      relayer.EventStatusNew,
	})

	assert.Equal(t, nil, err)

	tests := []struct {
		name                  string
		address               string
		chainID               string
		wantStatus            int
		wantBodyRegexpMatches []string
	}{
		{
			"successEmptyList",
			"0x456",
			"167001",
			http.StatusOK,
			[]string{`\[\]`},
		},
		{
			"success",
			"0x0000000000000000000000000000000000000123",
			"167001",
			http.StatusOK,
			[]string{`[{"id":780800018316137516,"name":"name",
			"data":{"Owner":"0x0000000000000000000000000000000000000123"},"status":0,"chainID":167001}]`},
		},
		{
			"successNoChainID",
			"0x0000000000000000000000000000000000000123",
			"",
			http.StatusOK,
			[]string{`[{"id":780800018316137516,"name":"name",
			"data":{"Owner":"0x0000000000000000000000000000000000000123"},"status":0,"chainID":167001}]`},
		},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			req := testutils.NewUnauthenticatedRequest(
				echo.GET,
				fmt.Sprintf("/events?address=%v&chainID=%v",
					tt.address,
					tt.chainID),

				nil,
			)

			rec := httptest.NewRecorder()

			srv.ServeHTTP(rec, req)

			testutils.AssertStatusAndBody(t, rec, tt.wantStatus, tt.wantBodyRegexpMatches)
		})
	}
}

// canonicalHeader is the header a test chain has at a height; canonicalHash is its hash, and
// orphanedHash the hash of a block at the same height that a reorg replaced. Each chain has
// its own, so a row can only be vouched for by the chain it names.
func canonicalHeader(chainID int64, block uint64) *types.Header {
	return &types.Header{Number: new(big.Int).SetUint64(block), Extra: fmt.Appendf(nil, "canonical:%d", chainID)}
}

func canonicalHash(chainID int64, block uint64) common.Hash {
	return canonicalHeader(chainID, block).Hash()
}

func orphanedHash(chainID int64, block uint64) common.Hash {
	return (&types.Header{Number: new(big.Int).SetUint64(block), Extra: fmt.Appendf(nil, "orphaned:%d", chainID)}).Hash()
}

// claimSenderClient answers every sender lookup with one address, so a test can tell which
// chain's client the handler asked, and serves its chain's canonical header of every height.
type claimSenderClient struct {
	mock.EthClient
	chainID    int64
	sender     common.Address
	headersErr error
}

func (c *claimSenderClient) TransactionSender(
	_ context.Context,
	_ *types.Transaction,
	_ common.Hash,
	_ uint,
) (common.Address, error) {
	return c.sender, nil
}

func (c *claimSenderClient) HeaderByNumber(_ context.Context, number *big.Int) (*types.Header, error) {
	if c.headersErr != nil {
		return nil, c.headersErr
	}

	return canonicalHeader(c.chainID, number.Uint64()), nil
}

// The relayer reports who claimed a message by reading the claim transaction named in the
// message's MessageStatusChanged row. When the relayer itself claims, its processor records a
// stub row carrying only the transaction hash before the destination-chain indexer stores the
// full log, and the first row is the stub: every relayer-claimed message came back with neither
// claimer nor claim hash, while self-claims had both.
func Test_GetEventsByAddress_claimedByTheRelayer(t *testing.T) {
	const (
		srcChainID   = 167001
		destChainID  = 167002
		owner        = "0x0000000000000000000000000000000000000123"
		msgHash      = "0x789cd5dcc77d50bec34b6458af936a3bfa802f3aa8b8466c07b2c6b663c92575"
		claimTxHash  = "0x27a4811c18012da320c7a1bf4d788aeca068ac2e34a5f2ff73df33fa5f0e4b44"
		retryTxHash  = "0x1111111111111111111111111111111111111111111111111111111111111111"
		recallTxHash = "0x2222222222222222222222222222222222222222222222222222222222222222"
	)

	srcSender := common.HexToAddress("0x000000000000000000000000000000000000AAAA")
	relayerAddr := common.HexToAddress("0x00006ca990540F6e30e3ef05F085a033Ae67F214")

	newServer := func() *Server {
		srv := newTestServer()
		srv.srcChainID = big.NewInt(srcChainID)
		srv.destChainID = big.NewInt(destChainID)
		srv.srcEthClient = &claimSenderClient{chainID: srcChainID, sender: srcSender}
		srv.destEthClient = &claimSenderClient{chainID: destChainID, sender: relayerAddr}

		// The message, sent from the source chain to the destination chain
		_, err := srv.eventRepo.Save(context.Background(), &relayer.SaveEventOpts{
			Name:         relayer.EventNameMessageSent,
			Event:        relayer.EventNameMessageSent,
			Data:         fmt.Sprintf(`{"Owner": "%s"}`, owner),
			ChainID:      big.NewInt(srcChainID),
			DestChainID:  big.NewInt(destChainID),
			Status:       relayer.EventStatusDone,
			MsgHash:      msgHash,
			MessageOwner: owner,
		})
		assert.Nil(t, err)

		return srv
	}

	// The processor's stub: written first, filed under the source chain, nothing but the hash
	saveStub := func(srv *Server) {
		_, err := srv.eventRepo.Save(context.Background(), &relayer.SaveEventOpts{
			Name:        relayer.EventNameMessageStatusChanged,
			Event:       relayer.EventNameMessageStatusChanged,
			Data:        fmt.Sprintf(`{"Raw":{"transactionHash": "%s"}}`, claimTxHash),
			ChainID:     big.NewInt(srcChainID),
			DestChainID: big.NewInt(destChainID),
			Status:      relayer.EventStatusDone,
			MsgHash:     msgHash,
		})
		assert.Nil(t, err)
	}

	// A status transition as the indexer stores it: the whole log, at the block it sits in
	saveAt := func(
		srv *Server, status relayer.EventStatus, txHash string, chainID int64, block uint64, blockHash common.Hash,
		logIndex uint64,
	) {
		_, err := srv.eventRepo.Save(context.Background(), &relayer.SaveEventOpts{
			Name:  relayer.EventNameMessageStatusChanged,
			Event: relayer.EventNameMessageStatusChanged,
			Data: fmt.Sprintf(
				`{"Raw":{"transactionHash": "%s", "transactionIndex": "0x1", "logIndex": "0x%x", `+
					`"blockHash": "%s", "blockNumber": "0x%x"}}`,
				txHash,
				logIndex,
				blockHash.Hex(),
				block,
			),
			ChainID:     big.NewInt(chainID),
			DestChainID: big.NewInt(srcChainID),
			Status:      status,
			MsgHash:     msgHash,
		})
		assert.Nil(t, err)
	}
	saveIndexed := func(srv *Server, status relayer.EventStatus, txHash string, chainID int64, block uint64) {
		saveAt(srv, status, txHash, chainID, block, canonicalHash(chainID, block), 1)
	}

	get := func(srv *Server) string {
		req := testutils.NewUnauthenticatedRequest(echo.GET, fmt.Sprintf("/events?address=%v", owner), nil)
		rec := httptest.NewRecorder()
		srv.ServeHTTP(rec, req)
		assert.Equal(t, http.StatusOK, rec.Code)

		return rec.Body.String()
	}

	t.Run("reads the claimer off the indexed log, not off the stub written before it", func(t *testing.T) {
		srv := newServer()
		saveStub(srv)
		saveIndexed(srv, relayer.EventStatusDone, claimTxHash, destChainID, 16)

		body := get(srv)

		assert.Contains(t, body, fmt.Sprintf(`"claimedBy":"%s"`, relayerAddr.Hex()))
		assert.Contains(t, body, fmt.Sprintf(`"processedTxHash":"%s"`, claimTxHash))
	})

	t.Run("still reports the claim hash when only the stub exists", func(t *testing.T) {
		// Nothing but the hash is known, and the sender cannot be recovered without the block
		srv := newServer()
		saveStub(srv)

		body := get(srv)

		assert.Contains(t, body, fmt.Sprintf(`"processedTxHash":"%s"`, claimTxHash))
		assert.Contains(t, body, `"claimedBy":""`)
	})

	t.Run("reports the claim hash alone when the transaction index is malformed", func(t *testing.T) {
		srv := newServer()
		_, err := srv.eventRepo.Save(context.Background(), &relayer.SaveEventOpts{
			Name:  relayer.EventNameMessageStatusChanged,
			Event: relayer.EventNameMessageStatusChanged,
			Data: fmt.Sprintf(
				`{"Raw":{"transactionHash": "%s", "transactionIndex": "7", "blockHash": "%s", "blockNumber": "0x10"}}`,
				claimTxHash, canonicalHash(destChainID, 16).Hex(),
			),
			ChainID:     big.NewInt(destChainID),
			DestChainID: big.NewInt(srcChainID),
			Status:      relayer.EventStatusDone,
			MsgHash:     msgHash,
		})
		assert.Nil(t, err)

		body := get(srv)

		assert.Contains(t, body, fmt.Sprintf(`"processedTxHash":"%s"`, claimTxHash))
		assert.Contains(t, body, `"claimedBy":""`)
	})

	t.Run("checks a row against the chain it is filed under", func(t *testing.T) {
		// A DONE filed under the source chain but naming a destination-chain block: the source
		// chain has no such block at that height, so the row vouches for nothing
		srv := newServer()
		saveAt(srv, relayer.EventStatusDone, claimTxHash, srcChainID, 16, canonicalHash(destChainID, 16), 1)

		body := get(srv)

		assert.Contains(t, body, `"processedTxHash":""`)
		assert.Contains(t, body, `"claimedBy":""`)
	})

	t.Run("reports the claim, not the earlier attempt that left the message retriable", func(t *testing.T) {
		// A retried message has two complete rows, and the older one is the failed attempt
		srv := newServer()
		saveIndexed(srv, relayer.EventStatusRetriable, retryTxHash, destChainID, 16)
		saveIndexed(srv, relayer.EventStatusDone, claimTxHash, destChainID, 17)

		body := get(srv)

		assert.Contains(t, body, fmt.Sprintf(`"processedTxHash":"%s"`, claimTxHash))
		assert.NotContains(t, body, retryTxHash)
	})

	t.Run("does not mistake a recall for a claim", func(t *testing.T) {
		// A recall is a status transition too, mined on the source chain, and it is not a claim
		srv := newServer()
		saveIndexed(srv, relayer.EventStatusRecalled, recallTxHash, srcChainID, 9)

		body := get(srv)

		assert.Contains(t, body, `"processedTxHash":""`)
		assert.Contains(t, body, `"claimedBy":""`)
	})

	// A DONE that a later row superseded is not the current claim. The chain cannot go from
	// DONE to anything else, so a newer non-DONE row means the DONE was orphaned by a reorg
	// of the block it was mined in, and the message was then retried, or recalled. Reorg
	// cleanup preserves both writers' status rows, so the newest canonical row counts.
	t.Run("reports nothing for a claim a later retry superseded", func(t *testing.T) {
		srv := newServer()
		saveIndexed(srv, relayer.EventStatusDone, claimTxHash, destChainID, 16)
		saveIndexed(srv, relayer.EventStatusRetriable, retryTxHash, destChainID, 17)

		body := get(srv)

		assert.Contains(t, body, `"processedTxHash":""`)
		assert.Contains(t, body, `"claimedBy":""`)
	})

	t.Run("reports nothing for a claim a later recall superseded", func(t *testing.T) {
		srv := newServer()
		saveIndexed(srv, relayer.EventStatusDone, claimTxHash, destChainID, 16)
		saveIndexed(srv, relayer.EventStatusRecalled, recallTxHash, srcChainID, 9)

		body := get(srv)

		assert.Contains(t, body, `"processedTxHash":""`)
		assert.Contains(t, body, `"claimedBy":""`)
	})

	t.Run("reports nothing when a legacy stub and its orphaned log are followed by a retry", func(t *testing.T) {
		// The rows a message claimed by an older relayer carries after a reorg: the hash-only
		// stub, the indexed DONE of the orphaned block, then the canonical RETRIABLE
		srv := newServer()
		saveStub(srv)
		saveIndexed(srv, relayer.EventStatusDone, claimTxHash, destChainID, 16)
		saveIndexed(srv, relayer.EventStatusRetriable, retryTxHash, destChainID, 17)

		body := get(srv)

		assert.Contains(t, body, `"processedTxHash":""`)
		assert.Contains(t, body, `"claimedBy":""`)
	})

	// The indexer stores the logs of one filter range from independent goroutines, so the
	// order rows were inserted in is not the order their logs sit in on the chain. The chain's
	// own order - block number, then log index - is what both writers record, so that is the
	// order that decides.
	t.Run("orders by the block the status was emitted in, not by insertion", func(t *testing.T) {
		// The claim at block 17 was stored before the failed attempt at block 16
		srv := newServer()
		saveIndexed(srv, relayer.EventStatusDone, claimTxHash, destChainID, 17)
		saveIndexed(srv, relayer.EventStatusRetriable, retryTxHash, destChainID, 16)

		body := get(srv)

		assert.Contains(t, body, fmt.Sprintf(`"claimedBy":"%s"`, relayerAddr.Hex()))
		assert.Contains(t, body, fmt.Sprintf(`"processedTxHash":"%s"`, claimTxHash))
	})

	t.Run("reads the claimer off the indexed log even when a legacy stub was stored after it", func(t *testing.T) {
		// The old processor stored its stub only once its post-transaction work was done, so
		// the indexer could commit the full log first. A stub carries no position on the chain
		// and cannot outrank a row that does
		srv := newServer()
		saveIndexed(srv, relayer.EventStatusDone, claimTxHash, destChainID, 16)
		saveStub(srv)

		body := get(srv)

		assert.Contains(t, body, fmt.Sprintf(`"claimedBy":"%s"`, relayerAddr.Hex()))
		assert.Contains(t, body, fmt.Sprintf(`"processedTxHash":"%s"`, claimTxHash))
	})

	// Coordinates do not say which fork a row is on. Reorg cleanup never removes status rows,
	// so a DONE mined on a fork the chain abandoned stays next to what the canonical fork
	// recorded instead - at a lower height, or at the same height under another block hash.
	// Only the chain can say which block is canonical at a height.
	t.Run("ignores a claim whose block a reorg replaced at a lower height", func(t *testing.T) {
		srv := newServer()
		saveAt(srv, relayer.EventStatusDone, claimTxHash, destChainID, 17, orphanedHash(destChainID, 17), 1)
		saveAt(srv, relayer.EventStatusRetriable, retryTxHash, destChainID, 16, canonicalHash(destChainID, 16), 1)

		body := get(srv)

		assert.Contains(t, body, `"processedTxHash":""`)
		assert.Contains(t, body, `"claimedBy":""`)
	})

	t.Run("ignores a claim whose block a reorg replaced at the same height", func(t *testing.T) {
		srv := newServer()
		saveAt(srv, relayer.EventStatusDone, claimTxHash, destChainID, 16, orphanedHash(destChainID, 16), 5)
		saveAt(srv, relayer.EventStatusRetriable, retryTxHash, destChainID, 16, canonicalHash(destChainID, 16), 1)

		body := get(srv)

		assert.Contains(t, body, `"processedTxHash":""`)
		assert.Contains(t, body, `"claimedBy":""`)
	})

	t.Run("reports the canonical claim past an orphaned one", func(t *testing.T) {
		// The claim was re-mined on the canonical fork after its first block was replaced
		srv := newServer()
		saveAt(srv, relayer.EventStatusDone, retryTxHash, destChainID, 17, orphanedHash(destChainID, 17), 1)
		saveAt(srv, relayer.EventStatusDone, claimTxHash, destChainID, 18, canonicalHash(destChainID, 18), 1)

		body := get(srv)

		assert.Contains(t, body, fmt.Sprintf(`"processedTxHash":"%s"`, claimTxHash))
		assert.Contains(t, body, fmt.Sprintf(`"claimedBy":"%s"`, relayerAddr.Hex()))
	})

	t.Run("reports nothing it cannot check against the chain", func(t *testing.T) {
		// A row is a claim only once the chain confirms its block; a header lookup that fails
		// leaves the question open, and an open question is not a claim
		srv := newServer()
		srv.destEthClient = &claimSenderClient{chainID: destChainID, sender: relayerAddr, headersErr: errors.New("rpc down")}
		saveIndexed(srv, relayer.EventStatusDone, claimTxHash, destChainID, 16)

		body := get(srv)

		assert.Contains(t, body, `"processedTxHash":""`)
		assert.Contains(t, body, `"claimedBy":""`)
	})

	// A recall is emitted on the source chain and vetoes a claim only while the source chain
	// still has the block it was mined in. An orphaned recall - an old destination fork
	// recorded FAILED, an old source fork proved it, both were replaced and the destination
	// then recorded a canonical DONE - must not outlive its fork.
	t.Run("does not let a recall the source chain no longer has veto a canonical claim", func(t *testing.T) {
		srv := newServer()
		saveAt(srv, relayer.EventStatusRecalled, recallTxHash, srcChainID, 16, orphanedHash(srcChainID, 16), 1)
		saveIndexed(srv, relayer.EventStatusDone, claimTxHash, destChainID, 17)

		body := get(srv)

		assert.Contains(t, body, fmt.Sprintf(`"processedTxHash":"%s"`, claimTxHash))
		assert.Contains(t, body, fmt.Sprintf(`"claimedBy":"%s"`, relayerAddr.Hex()))
	})

	t.Run("reports nothing while a recall cannot be checked against the source chain", func(t *testing.T) {
		srv := newServer()
		srv.srcEthClient = &claimSenderClient{chainID: srcChainID, sender: srcSender, headersErr: errors.New("rpc down")}
		saveIndexed(srv, relayer.EventStatusRecalled, recallTxHash, srcChainID, 16)
		saveIndexed(srv, relayer.EventStatusDone, claimTxHash, destChainID, 17)

		body := get(srv)

		assert.Contains(t, body, `"processedTxHash":""`)
		assert.Contains(t, body, `"claimedBy":""`)
	})
}

const busyChainID = 167002

// busyClient counts the header requests and the most transaction requests open at once, and
// derives a claimer from its transaction's index.
type busyClient struct {
	claimSenderClient
	headerTime          time.Duration
	mu                  sync.Mutex
	headers, open, most int
}

func (c *busyClient) HeaderByNumber(ctx context.Context, number *big.Int) (*types.Header, error) {
	c.mu.Lock()
	c.headers++
	c.mu.Unlock()

	time.Sleep(c.headerTime)

	return c.claimSenderClient.HeaderByNumber(ctx, number)
}

func (c *busyClient) TransactionByHash(ctx context.Context, hash common.Hash) (*types.Transaction, bool, error) {
	c.mu.Lock()
	c.open++
	c.most = max(c.most, c.open)
	c.mu.Unlock()

	time.Sleep(time.Millisecond)

	c.mu.Lock()
	c.open--
	c.mu.Unlock()

	return c.claimSenderClient.TransactionByHash(ctx, hash)
}

func (c *busyClient) TransactionSender(
	_ context.Context,
	_ *types.Transaction,
	_ common.Hash,
	index uint,
) (common.Address, error) {
	return common.BigToAddress(new(big.Int).SetUint64(uint64(index))), nil
}

// countingRepo counts the queries for status rows.
type countingRepo struct {
	relayer.EventRepository
	queries int
}

func (r *countingRepo) FindAllByEventAndMsgHash(
	ctx context.Context,
	event string,
	msgHashes ...string,
) ([]*relayer.Event, error) {
	r.queries++

	return r.EventRepository.FindAllByEventAndMsgHash(ctx, event, msgHashes...)
}

// claimedPage serves a page of messages from client and checks the claim of each, and that one
// query read all of them. blockOf is the block that the claim of a message sits in.
func claimedPage(t *testing.T, client ethClient, messages int, blockOf func(i int) uint64) {
	const owner = "0x0000000000000000000000000000000000000123"

	srv := newTestServer()
	srv.srcChainID = big.NewInt(167001)
	srv.destChainID = big.NewInt(busyChainID)
	srv.destEthClient = client
	repo := &countingRepo{EventRepository: srv.eventRepo}
	srv.eventRepo = repo

	hash := func(i int) string { return common.BigToHash(big.NewInt(int64(i))).Hex() }

	for i := 1; i <= messages; i++ {
		_, err := srv.eventRepo.Save(context.Background(), &relayer.SaveEventOpts{
			Event:       relayer.EventNameMessageSent,
			Data:        fmt.Sprintf(`{"Owner": "%s"}`, owner),
			ChainID:     srv.srcChainID,
			DestChainID: srv.destChainID,
			MsgHash:     hash(i),
		})
		assert.Nil(t, err)

		_, err = srv.eventRepo.Save(context.Background(), &relayer.SaveEventOpts{
			Event: relayer.EventNameMessageStatusChanged,
			Data: fmt.Sprintf(
				`{"Raw":{"transactionHash": "%s", "transactionIndex": "0x%x", "blockHash": "%s", "blockNumber": "0x%x"}}`,
				hash(1000+i), i, canonicalHash(busyChainID, blockOf(i)).Hex(), blockOf(i),
			),
			ChainID:     srv.destChainID,
			DestChainID: srv.srcChainID,
			Status:      relayer.EventStatusDone,
			MsgHash:     hash(i),
		})
		assert.Nil(t, err)
	}

	rec := httptest.NewRecorder()
	srv.ServeHTTP(rec, testutils.NewUnauthenticatedRequest(echo.GET, "/events?address="+owner, nil))

	var page struct {
		Items []relayer.Event `json:"items"`
	}

	assert.Nil(t, json.Unmarshal(rec.Body.Bytes(), &page))
	assert.Len(t, page.Items, messages)
	assert.Equal(t, 1, repo.queries)

	for i, event := range page.Items {
		assert.Equal(t, hash(i+1), event.MsgHash)
		assert.Equal(t, hash(1001+i), event.ProcessedTxHash)
		assert.Equal(t, common.BigToAddress(big.NewInt(int64(i+1))).Hex(), event.ClaimedBy)
	}
}

func Test_GetEventsByAddress_looksUpClaimsTogether(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		client := &busyClient{claimSenderClient: claimSenderClient{chainID: busyChainID}}

		claimedPage(t, client, 3*maxConcurrentClaims+1, func(i int) uint64 { return uint64(i) })

		assert.Equal(t, maxConcurrentClaims, client.most)
	})
}

func Test_GetEventsByAddress_fetchesASharedBlockOnce(t *testing.T) {
	client := &busyClient{
		claimSenderClient: claimSenderClient{chainID: busyChainID},
		headerTime:        10 * time.Millisecond,
	}

	claimedPage(t, client, maxConcurrentClaims, func(int) uint64 { return 7 })

	assert.Equal(t, 1, client.headers)
}

// The processor stores its own claim as the binding's event marshalled whole, the way the
// indexer does. That shape is a contract between geth's log codec and this package's Raw, and
// the handler tests above write their rows by hand.
func Test_claimLog_readsTheRowTheProcessorWrites(t *testing.T) {
	const msgHash = "0x789cd5dcc77d50bec34b6458af936a3bfa802f3aa8b8466c07b2c6b663c92575"

	claimTxHash := common.HexToHash("0x27a4811c18012da320c7a1bf4d788aeca068ac2e34a5f2ff73df33fa5f0e4b44")
	blockHash := canonicalHash(2, 16)

	data, err := json.Marshal(&bridge.BridgeMessageStatusChanged{
		MsgHash: common.HexToHash(msgHash),
		Status:  uint8(relayer.EventStatusDone),
		Raw: types.Log{
			Address:     common.HexToAddress("0xC4279588B8dA563D264e286E2ee7CE8c244444d6"),
			Topics:      []common.Hash{{}, common.HexToHash(msgHash)},
			Data:        []byte{},
			BlockNumber: 16,
			TxHash:      claimTxHash,
			BlockHash:   blockHash,
			Index:       3,
		},
	})
	assert.Nil(t, err)

	srv := newTestServer()
	srv.srcChainID = big.NewInt(1)
	srv.destChainID = big.NewInt(2)
	srv.srcEthClient = &claimSenderClient{chainID: 1}
	srv.destEthClient = &claimSenderClient{chainID: 2}
	// Filed the way the processor files it: under the chain the status was emitted on
	_, err = srv.eventRepo.Save(context.Background(), &relayer.SaveEventOpts{
		Name:        relayer.EventNameMessageStatusChanged,
		Event:       relayer.EventNameMessageStatusChanged,
		Data:        string(data),
		ChainID:     big.NewInt(2),
		DestChainID: big.NewInt(1),
		Status:      relayer.EventStatusDone,
		MsgHash:     msgHash,
	})
	assert.Nil(t, err)

	rows, err := srv.eventRepo.FindAllByEventAndMsgHash(
		context.Background(), relayer.EventNameMessageStatusChanged, msgHash,
	)
	assert.Nil(t, err)

	claim := srv.claimLog(context.Background(), rows, &headerHashes{})
	assert.NotNil(t, claim)
	assert.Equal(t, claimTxHash.Hex(), claim.raw.TransactionHash)
	assert.Equal(t, blockHash.Hex(), claim.raw.BlockHash)
	assert.Equal(t, int64(2), claim.chainID)
	// The first transaction in a block still names its index
	assert.Equal(t, "0x0", claim.raw.TransactionIndex)
}
