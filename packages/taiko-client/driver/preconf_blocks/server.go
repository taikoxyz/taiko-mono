package preconfblocks

import (
	"context"
	"errors"
	"fmt"
	"maps"
	"math/big"
	"net/http"
	"slices"
	"sync"
	"time"

	"github.com/ethereum-optimism/optimism/op-node/p2p"
	"github.com/ethereum-optimism/optimism/op-service/eth"
	"github.com/ethereum/go-ethereum"
	"github.com/ethereum/go-ethereum/accounts/abi/bind"
	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/core/rawdb"
	"github.com/ethereum/go-ethereum/core/types"
	"github.com/ethereum/go-ethereum/log"
	"github.com/ethereum/go-ethereum/rlp"
	"github.com/gorilla/websocket"
	lru "github.com/hashicorp/golang-lru/v2"
	"github.com/holiman/uint256"
	echojwt "github.com/labstack/echo-jwt/v4"
	"github.com/labstack/echo/v4"
	"github.com/labstack/echo/v4/middleware"
	"github.com/libp2p/go-libp2p/core/peer"
	"github.com/prometheus/client_golang/prometheus"

	"github.com/taikoxyz/taiko-mono/packages/taiko-client/bindings/encoding"
	"github.com/taikoxyz/taiko-mono/packages/taiko-client/bindings/metadata"
	shastaBindings "github.com/taikoxyz/taiko-mono/packages/taiko-client/bindings/shasta"
	"github.com/taikoxyz/taiko-mono/packages/taiko-client/internal/metrics"
	"github.com/taikoxyz/taiko-mono/packages/taiko-client/pkg/preconf"
	"github.com/taikoxyz/taiko-mono/packages/taiko-client/pkg/rpc"
	"github.com/taikoxyz/taiko-mono/packages/taiko-client/pkg/utils"
	validator "github.com/taikoxyz/taiko-mono/packages/taiko-client/prover/anchor_tx_validator"
)

var (
	errSlotOutsideSequencingWindow = errors.New("slot outside current and next operator sequencing windows")
	wsUpgrader                     = websocket.Upgrader{CheckOrigin: func(r *http.Request) bool { return true }}
)

const requestSyncMargin = uint64(128) // Margin for requesting sync, to avoid requesting very old blocks.
// monitorLatestProposalOnChainInterval defines how often we reconcile the cached proposal with on-chain state.
const monitorLatestProposalOnChainInterval = 10 * time.Second

// shutdownImminenceMarginSlots is the number of upcoming L1 slots CanShutdown
// treats as already in-window: shutdown is refused not only while the current
// slot is inside one of this operator's sequencing ranges, but also when a
// range starts within this many slots. The margin must cover replacing the
// pod (rescheduling plus execution-client and driver boot, observed 30-60s)
// and the preconfer client's own reconnect time, so a restart triggered just
// before a hand-over cannot leave the operator unable to sequence when its
// window opens. Eight 12s slots ≈ 96s.
const shutdownImminenceMarginSlots = uint64(8)

// maxP2PDecompressedTxListBytes is the maximum decompressed size of the transactions list in a
// preconfirmation payload received from the P2P network, the same limit taiko-client-rs uses.
const maxP2PDecompressedTxListBytes = 8 * 1024 * 1024

const (
	l1SlotSeconds  = 12
	l1EpochSeconds = 32 * l1SlotSeconds
)

type pendingGossip struct {
	blockID   uint64
	expiresAt uint64
}

type preconfBlockChainSyncer interface {
	// InsertPreconfBlocksFromEnvelopes inserts the envelopes in order. When an insertion fails, it returns
	// the headers of the blocks inserted before it with the error.
	InsertPreconfBlocksFromEnvelopes(context.Context, []*preconf.Envelope, bool) ([]*types.Header, error)
	// WithoutInsertions runs the function while neither an L1 nor a preconfirmation block can be inserted.
	WithoutInsertions(func() error) error
}

type gossipSubTopicPeerLister interface {
	ListPeers(string) []peer.ID
}

// @title Taiko Preconfirmation Block Server API
// @version 1.0
// @termsOfService http://swagger.io/terms/

// @contact.name API Support
// @contact.url https://community.taiko.xyz/
// @contact.email info@taiko.xyz

// @license.name MIT
// @license.url https://github.com/taikoxyz/taiko-mono/blob/main/LICENSE
// PreconfBlockAPIServer represents a preconfirmation block server instance.
type PreconfBlockAPIServer struct {
	echo                          *echo.Echo
	rpc                           *rpc.Client
	chainSyncer                   preconfBlockChainSyncer
	anchorValidator               *validator.AnchorTxValidator
	highestUnsafeL2PayloadBlockID uint64
	pendingGossip                 map[common.Hash]pendingGossip
	// P2P network for preconfirmation block propagation
	p2pNode             *p2p.NodeP2P
	p2pSigner           p2p.Signer
	gossipSubTopicPeers gossipSubTopicPeerLister
	// WebSocket server for preconfirmation block notifications
	ws *webSocketSever
	// Lookahead information for the current and next operator
	lookahead   *Lookahead
	statusMutex sync.Mutex
	// Cache
	envelopesCache               *envelopeQueue
	blockRequestsCache           *lru.Cache[common.Hash, struct{}]
	sequencingEndedForEpochCache *lru.Cache[uint64, common.Hash]
	responseSeenCache            *lru.Cache[common.Hash, time.Time]
	// Blocks this node inserted but could not sign yet, oldest first
	unpublished []*eth.ExecutionPayloadEnvelope
	// Address of this node's preconfirmation operator
	preconfOperatorAddress common.Address
	// Last seen proposal
	latestSeenProposalCh chan *encoding.LastSeenProposal
	latestSeenProposal   *encoding.LastSeenProposal

	// Sync readiness gate for preconfirmation inserts.
	syncReady bool

	// Mutex for P2P message handlers
	mutex sync.Mutex
}

// New creates a new preconfirmation block server instance, and starts the server.
func New(
	cors string,
	jwtSecret []byte,
	preconfOperatorAddress common.Address,
	taikoAnchorAddress common.Address,
	chainSyncer preconfBlockChainSyncer,
	cli *rpc.Client,
	latestSeenProposalCh chan *encoding.LastSeenProposal,
) (*PreconfBlockAPIServer, error) {
	anchorValidator, err := validator.New(
		taikoAnchorAddress,
		cli.L2.ChainID,
		cli,
	)
	if err != nil {
		return nil, fmt.Errorf("failed to initialize anchor validator: %w", err)
	}

	// lru.New fails only for a size that is not positive.
	blockRequestsCache, _ := lru.New[common.Hash, struct{}](maxTrackedPayloads)
	endOfSequencingCache, _ := lru.New[uint64, common.Hash](maxTrackedPayloads)
	responseSeenCache, _ := lru.New[common.Hash, time.Time](maxTrackedPayloads)

	head, err := cli.L2.BlockByNumber(context.Background(), nil)
	if err != nil {
		return nil, fmt.Errorf("failed to get L2 head block: %w", err)
	}

	server := &PreconfBlockAPIServer{
		echo:                          echo.New(),
		anchorValidator:               anchorValidator,
		chainSyncer:                   chainSyncer,
		ws:                            &webSocketSever{rpc: cli, clients: make(map[*websocket.Conn]struct{})},
		rpc:                           cli,
		envelopesCache:                newEnvelopeQueue(),
		pendingGossip:                 make(map[common.Hash]pendingGossip),
		preconfOperatorAddress:        preconfOperatorAddress,
		lookahead:                     &Lookahead{},
		blockRequestsCache:            blockRequestsCache,
		sequencingEndedForEpochCache:  endOfSequencingCache,
		latestSeenProposalCh:          latestSeenProposalCh,
		responseSeenCache:             responseSeenCache,
		highestUnsafeL2PayloadBlockID: head.NumberU64(),
	}

	server.echo.HideBanner = true
	server.echo.Use(middleware.RequestID(), middleware.CORSWithConfig(middleware.CORSConfig{
		AllowOrigins:     []string{cors},
		AllowCredentials: true,
	}))
	server.configureRoutes()
	if jwtSecret != nil {
		server.echo.Use(echojwt.WithConfig(echojwt.Config{
			Skipper:    jwtSkipPath,
			SigningKey: jwtSecret,
		}))
	}

	return server, nil
}

func (s *PreconfBlockAPIServer) SetP2PNode(p2pNode *p2p.NodeP2P) {
	s.p2pNode = p2pNode
	s.gossipSubTopicPeers = p2pNode.GossipSub()
}

func (s *PreconfBlockAPIServer) SetP2PSigner(p2pSigner p2p.Signer) {
	s.p2pSigner = p2pSigner
}

func (s *PreconfBlockAPIServer) SetSyncReady(ready bool) {
	s.mutex.Lock()
	defer s.mutex.Unlock()

	if s.syncReady == ready {
		log.Debug("Preconfirmation insert readiness unchanged", "ready", ready)
		return
	}

	s.syncReady = ready
	log.Info("Preconfirmation insert readiness updated", "ready", ready)
}

// jwtSkipPath returns true for routes that bypass JWT authentication.
// All other routes (POST /preconfBlocks, GET /ws, ...) remain authenticated
// when a JWT secret is configured.
func jwtSkipPath(c echo.Context) bool {
	switch c.Path() {
	case "/", "/healthz", "/status":
		return true
	}
	return false
}

func (s *PreconfBlockAPIServer) Start(port uint64) error {
	return s.echo.Start(fmt.Sprintf(":%v", port))
}

func (s *PreconfBlockAPIServer) Shutdown(ctx context.Context) error {
	return s.echo.Shutdown(ctx)
}

func (s *PreconfBlockAPIServer) configureRoutes() {
	s.echo.GET("/", s.HealthCheck)
	s.echo.GET("/healthz", s.HealthCheck)
	s.echo.GET("/status", s.GetStatus)
	s.echo.POST("/preconfBlocks", s.BuildPreconfBlock)

	s.echo.GET("/ws", s.ws.handleWebSocket)
}

// observeDuration records the time from this call until the returned function runs.
func observeDuration(name string, histogram prometheus.Histogram) func() {
	start := time.Now()
	return func() {
		elapsedMs := time.Since(start).Milliseconds()
		histogram.Observe(float64(elapsedMs) / 1_000)
		log.Debug(name+" completed", "elapsed", fmt.Sprintf("%dms", elapsedMs))
	}
}

// payloadFields returns the log fields that name the sender and the block of a payload.
func payloadFields(payload *eth.ExecutionPayload, from peer.ID) []any {
	return []any{
		"peer", from,
		"blockID", uint64(payload.BlockNumber),
		"hash", payload.BlockHash.Hex(),
		"parentHash", payload.ParentHash.Hex(),
	}
}

// OnUnsafeL2Payload implements the p2p.GossipIn interface.
func (s *PreconfBlockAPIServer) OnUnsafeL2Payload(
	ctx context.Context,
	from peer.ID,
	msg *eth.ExecutionPayloadEnvelope,
) error {
	s.mutex.Lock()
	defer s.mutex.Unlock()

	return s.handleUnsafeL2Payload(ctx, from, msg)
}

// handleUnsafeL2Payload handles a payload from a peer or from the cache. The caller holds s.mutex.
func (s *PreconfBlockAPIServer) handleUnsafeL2Payload(
	ctx context.Context,
	from peer.ID,
	msg *eth.ExecutionPayloadEnvelope,
) error {
	defer observeDuration("OnUnsafeL2Payload", metrics.DriverPreconfOnUnsafeL2PayloadDuration)()

	// Ignore the message if it is from the current P2P node, when `from` is empty,
	// it means the message is for importing the pending blocks from the cache after
	// a new L2 EE chain has just finished a beacon-sync.
	if from != "" && s.p2pNode.Host().ID() == from {
		log.Debug("Ignore the message from the current P2P node", "peer", from)
		return nil
	}

	if msg == nil || msg.ExecutionPayload == nil {
		log.Warn("Empty preconfirmation block payload", "peer", from)
		metrics.DriverPreconfInvalidEnvelopeCounter.Inc()
		return nil
	}

	var signature [65]byte
	if msg.Signature != nil {
		signature = *msg.Signature
	}

	fields := payloadFields(msg.ExecutionPayload, from)
	log.Info("📢 New preconfirmation block payload from P2P network", append(fields,
		"timestamp", uint64(msg.ExecutionPayload.Timestamp),
		"coinbase", msg.ExecutionPayload.FeeRecipient.Hex(),
		"gasUsed", uint64(msg.ExecutionPayload.GasUsed),
		"endOfSequencing", msg.EndOfSequencing != nil && *msg.EndOfSequencing,
		"isForcedInclusion", msg.IsForcedInclusion != nil && *msg.IsForcedInclusion,
		"headerDifficulty", msg.HeaderDifficulty,
		"signature", common.Bytes2Hex(signature[:]),
	)...)
	metrics.DriverPreconfEnvelopeCounter.Inc()

	if err := s.validateP2PExecutionPayload(from, msg.ExecutionPayload); err != nil {
		log.Warn("Invalid preconfirmation block payload", append(fields, "error", err)...)
		metrics.DriverPreconfInvalidEnvelopeCounter.Inc()
		return nil
	}
	s.trackPendingGossip(msg.ExecutionPayload, from)

	if !s.syncReady {
		log.Info("Preconfirmation block server not ready to insert blocks, caching the payload", fields...)
		s.tryPutEnvelopeIntoCache(msg, from)
		return nil
	}

	progress, err := s.rpc.L2ExecutionEngineSyncProgress(ctx)
	if err != nil {
		return fmt.Errorf("failed to get L2 execution engine sync progress: %w", err)
	}

	if progress.IsSyncing() {
		s.tryPutEnvelopeIntoCache(msg, from)
		return nil
	}

	// Ensure the preconfirmation block number is greater than the current head L1 origin block ID.
	headL1Origin, err := s.checkMessageBlockNumber(ctx, msg)
	if err != nil {
		return fmt.Errorf("failed to check message block number: %w", err)
	}

	quit, err := s.TryImportingPayload(ctx, headL1Origin, msg, from)
	if err != nil {
		return fmt.Errorf("failed to try importing payload: %w", err)
	}
	if quit {
		return nil
	}

	s.tryPutEnvelopeIntoCache(msg, from)

	// If the envelope is an end of sequencing message, we need to notify the clients.
	if msg.EndOfSequencing != nil && *msg.EndOfSequencing && s.rpc.L1Beacon != nil {
		s.sequencingEndedForEpochCache.Add(s.rpc.L1Beacon.CurrentEpoch(), msg.ExecutionPayload.BlockHash)
		s.ws.pushEndOfSequencingNotification()
	}

	return nil
}

// OnUnsafeL2Response implements the p2p.GossipIn interface.
func (s *PreconfBlockAPIServer) OnUnsafeL2Response(
	ctx context.Context,
	from peer.ID,
	msg *eth.ExecutionPayloadEnvelope,
) error {
	s.mutex.Lock()
	defer s.mutex.Unlock()

	defer observeDuration("OnUnsafeL2Response", metrics.DriverPreconfOnL2UnsafeResponseDuration)()

	// The signature of a response covers only its block hash. Forced inclusion is disabled, so the
	// flag of a response is ignored.
	msg.IsForcedInclusion = nil

	s.responseSeenCache.Add(msg.ExecutionPayload.BlockHash, time.Now().UTC())

	// Ignore the message if it is from the current P2P node, when `from` is empty,
	// it means the message is for importing the pending blocks from the cache after
	// a new L2 EE chain has just finished a beacon-sync.
	if from != "" && s.p2pNode.Host().ID() == from {
		log.Debug("Ignore the message from the current P2P node", "peer", from)
		return nil
	}

	metrics.DriverPreconfOnL2UnsafeResponseCounter.Inc()

	if s.envelopesCache.hasExact(uint64(msg.ExecutionPayload.BlockNumber), msg.ExecutionPayload.BlockHash) {
		log.Debug(
			"Ignore already cached preconfirmation block response",
			"peer", from,
			"blockID", uint64(msg.ExecutionPayload.BlockNumber),
			"hash", msg.ExecutionPayload.BlockHash.Hex(),
		)
		return nil
	}

	fields := payloadFields(msg.ExecutionPayload, from)
	if err := s.validateP2PExecutionPayload(from, msg.ExecutionPayload); err != nil {
		log.Warn("Invalid preconfirmation block payload response", append(fields, "error", err)...)
		metrics.DriverPreconfInvalidEnvelopeCounter.Inc()
		return nil
	}

	if !s.syncReady {
		log.Info("Preconfirmation block server not ready to insert blocks, caching the payload", fields...)
		s.tryPutEnvelopeIntoCache(msg, from)
		return nil
	}

	head, err := s.rpc.L2.HeaderByHash(ctx, msg.ExecutionPayload.BlockHash)
	if err != nil && err.Error() != ethereum.NotFound.Error() {
		return fmt.Errorf("failed to fetch header by hash: %w", err)
	}
	if head != nil {
		log.Debug(
			"Ignore already inserted preconfirmation response block",
			"peer", from,
			"blockID", uint64(msg.ExecutionPayload.BlockNumber),
			"hash", msg.ExecutionPayload.BlockHash.Hex(),
		)
		s.tryPutEnvelopeIntoCache(msg, from)
		return nil
	}

	log.Info("🔔 New preconfirmation block payload response from P2P network", append(fields,
		"timestamp", uint64(msg.ExecutionPayload.Timestamp),
		"coinbase", msg.ExecutionPayload.FeeRecipient.Hex(),
		"gasUsed", uint64(msg.ExecutionPayload.GasUsed),
		"transactions", len(msg.ExecutionPayload.Transactions),
	)...)

	// Ensure the preconfirmation block number is greater than the current head L1 origin block ID.
	headL1Origin, err := s.checkMessageBlockNumber(ctx, msg)
	if err != nil {
		return fmt.Errorf("failed to check message block number: %w", err)
	}

	cached, err := s.TryImportingPayload(ctx, headL1Origin, msg, from)
	if err != nil {
		return fmt.Errorf("failed to try importing payload: %w", err)
	}

	if !cached {
		s.tryPutEnvelopeIntoCache(msg, from)
	}

	return nil
}

// OnUnsafeL2Request implements the p2p.GossipIn interface.
func (s *PreconfBlockAPIServer) OnUnsafeL2Request(
	ctx context.Context,
	from peer.ID,
	hash common.Hash,
) error {
	s.mutex.Lock()
	defer s.mutex.Unlock()

	defer observeDuration("OnUnsafeL2Request", metrics.DriverPreconfOnL2UnsafeRequestDuration)()

	if from != "" && s.p2pNode.Host().ID() == from {
		log.Debug("Ignore the message from the current P2P node", "peer", from)
		return nil
	}

	log.Info("🔊 New preconfirmation block request from P2P network", "peer", from, "hash", hash.Hex())

	metrics.DriverPreconfOnL2UnsafeRequestCounter.Inc()

	headL1Origin, err := s.rpc.L2.HeadL1Origin(ctx)
	if err != nil && err.Error() != ethereum.NotFound.Error() {
		return fmt.Errorf("failed to fetch head L1 origin: %w", err)
	}

	block, err := s.rpc.L2.BlockByHash(ctx, hash)
	if err != nil {
		log.Debug(
			"Failed to fetch preconfirmation request block by hash",
			"peer", from,
			"hash", hash.Hex(),
			"error", err,
		)
		return fmt.Errorf("failed to fetch preconfirmation request block by hash: %w", err)
	}

	if headL1Origin != nil && block.NumberU64() <= headL1Origin.BlockID.Uint64() {
		log.Debug(
			"Ignore the message for outdated block",
			"peer", from,
			"blockID", block.NumberU64(),
			"hash", block.Hash().Hex(),
			"parentHash", block.ParentHash().Hex(),
		)

		return nil
	}

	l1Origin, err := s.rpc.L2.L1OriginByID(ctx, block.Number())
	if err != nil {
		log.Warn(
			"Failed to fetch L1 origin for the block",
			"peer", from,
			"blockID", block.NumberU64(),
			"hash", block.Hash().Hex(),
			"error", err,
		)
		return fmt.Errorf("failed to fetch L1 origin for the block: %w", err)
	}

	log.Info(
		"Fetched L1 Origin",
		"blockID", l1Origin.BlockID.Uint64(),
		"l2BlockHash", l1Origin.L2BlockHash.Hex(),
		"l1BlockHash", l1Origin.L1BlockHash.Hex(),
		"l1OriginBlockID", l1Origin.BlockID.Uint64(),
		"l1OriginIsForcedInclusion", l1Origin.IsForcedInclusion,
		"l1OriginBlockHeight", l1Origin.L1BlockHeight.Uint64(),
		"l1OriginSignature", common.Bytes2Hex(l1Origin.Signature[:]),
	)

	sig := l1Origin.Signature
	if sig == [65]byte{} {
		log.Warn(
			"Empty L1 origin signature, unable to propagate block",
			"peer", from,
			"blockID", block.NumberU64(),
			"hash", block.Hash().Hex(),
			"parentHash", block.ParentHash().Hex(),
			"l1OriginBlockID", l1Origin.BlockID.Uint64(),
		)

		return nil
	}

	// we have the block, now wait a deterministic jitter before responding.
	// this will reduce "response storms" when many nodes receive the request for the block.
	wait := deterministicJitter(s.p2pNode.Host().ID(), hash, 1*time.Second)
	timer := time.NewTimer(wait)
	defer timer.Stop()
	select {
	case <-timer.C:
		// If any response for this hash was seen recently, skip ours.
		if ts, ok := s.responseSeenCache.Get(hash); ok && time.Since(ts) < 10*time.Second {
			log.Debug(
				"Skip responding; recent response already seen",
				"peer", from,
				"hash", hash.Hex(),
			)
			return nil
		}
	case <-ctx.Done():
		return ctx.Err()
	}

	endOfSequencing := false
	for _, epoch := range s.sequencingEndedForEpochCache.Keys() {
		if hash, ok := s.sequencingEndedForEpochCache.Get(epoch); ok && hash == block.Hash() {
			endOfSequencing = true
			break
		}
	}

	envelope, err := blockToEnvelope(block, &endOfSequencing, &l1Origin.IsForcedInclusion, &sig)
	if err != nil {
		return fmt.Errorf("failed to convert block to envelope: %w", err)
	}

	log.Info(
		"Publish preconfirmation block response",
		"blockID", block.NumberU64(),
		"hash", hash.Hex(),
		"signature", common.Bytes2Hex(sig[:]),
	)

	if err := s.p2pNode.GossipOut().PublishL2RequestResponse(ctx, envelope, s.p2pSigner); err != nil {
		log.Warn(
			"Failed to publish preconfirmation block response",
			"hash", hash.Hex(),
			"blockID", uint64(envelope.ExecutionPayload.BlockNumber),
			"error", err,
		)
	}

	s.tryPutEnvelopeIntoCache(envelope, from)

	s.responseSeenCache.Add(hash, time.Now().UTC())

	return nil
}

// OnUnsafeL2EndOfSequencingRequest implements the p2p.GossipIn interface.
func (s *PreconfBlockAPIServer) OnUnsafeL2EndOfSequencingRequest(
	ctx context.Context,
	from peer.ID,
	epoch uint64,
) error {
	s.mutex.Lock()
	defer s.mutex.Unlock()

	defer observeDuration("OnUnsafeL2EndOfSequencingRequest", metrics.DriverPreconfOnEndOfSequencingRequestDuration)()

	if from != "" && s.p2pNode.Host().ID() == from {
		log.Debug("Ignore the message from the current P2P node", "peer", from)
		return nil
	}

	// Only respond if you are the current sequencer, *not* the active sequencer in the slot.
	if s.preconfOperatorAddress.Hex() != s.lookahead.CurrOperator.Hex() {
		log.Debug("Ignore the message from the current P2P node, not current operator", "peer", from)
		return nil
	}

	log.Info(
		"🔕 New end of sequencing preconfirmation block request from P2P network",
		"peer", from,
		"epoch", epoch,
	)

	metrics.DriverPreconfOnEndOfSequencingRequestCounter.Inc()

	hash, ok := s.sequencingEndedForEpochCache.Get(epoch)
	if !ok {
		return fmt.Errorf("failed to find the end of sequencing block for the given epoch: %d", epoch)
	}

	block, err := s.rpc.L2.BlockByHash(ctx, hash)
	if err != nil {
		log.Warn(
			"Failed to fetch the end of sequencing block by hash",
			"peer", from,
			"hash", hash.Hex(),
			"error", err,
		)
		return fmt.Errorf("failed to fetch the end of sequencing block by hash: %w", err)
	}

	l1Origin, err := s.rpc.L2.L1OriginByID(ctx, block.Number())
	if err != nil {
		log.Warn(
			"Failed to fetch L1 origin for the block",
			"peer", from,
			"blockID", block.NumberU64(),
			"hash", block.Hash().Hex(),
			"error", err,
		)
		return fmt.Errorf("failed to fetch L1 origin for the block: %w", err)
	}

	sig := l1Origin.Signature

	// Skip responding if we cannot provide a valid L1 origin signature (consistent with OnUnsafeL2Request)
	if sig == [65]byte{} {
		log.Warn(
			"Empty L1 origin signature, unable to propagate end-of-sequencing block",
			"peer", from,
			"epoch", epoch,
			"blockID", block.NumberU64(),
			"hash", block.Hash().Hex(),
		)
		return nil
	}

	endOfSequencing := true
	envelope, err := blockToEnvelope(block, &endOfSequencing, &l1Origin.IsForcedInclusion, &sig)
	if err != nil {
		return fmt.Errorf("failed to convert the end of sequencing block to envelope: %w", err)
	}

	log.Info(
		"Publish end of sequencing preconfirmation block response",
		"peer", from,
		"epoch", epoch,
		"blockID", block.NumberU64(),
		"hash", hash.Hex(),
	)

	if err := s.p2pNode.GossipOut().PublishL2RequestResponse(ctx, envelope, s.p2pSigner); err != nil {
		log.Warn(
			"Failed to publish end of sequencing preconfirmation block response",
			"peer", from,
			"error", err,
			"epoch", epoch,
			"blockID", uint64(envelope.ExecutionPayload.BlockNumber),
			"hash", hash.Hex(),
		)
	}

	s.tryPutEnvelopeIntoCache(envelope, from)

	return nil
}

// ImportMissingAncientsFromCache tries to import cached envelopes from the cached payload queue, if we can't
// find all the missing ancients and import them, an error will be returned.
func (s *PreconfBlockAPIServer) ImportMissingAncientsFromCache(
	ctx context.Context,
	currentPayload *preconf.Envelope,
	headL1Origin *rawdb.L1Origin,
) error {
	var headL1OriginBlockId uint64
	if headL1Origin != nil {
		headL1OriginBlockId = headL1Origin.BlockID.Uint64()
	}

	log.Debug(
		"Importing missing ancients from the cache",
		"blockID", uint64(currentPayload.Payload.BlockNumber),
		"hash", currentPayload.Payload.BlockHash.Hex(),
		"headL1OriginBlockID", headL1OriginBlockId,
	)

	payloadsToImport := make([]*preconf.Envelope, 0)
	for {
		if headL1Origin != nil && currentPayload.Payload.ParentHash == headL1Origin.L2BlockHash {
			log.Debug(
				"Reached canonical chain head, skip searching for ancients in cache",
				"currentNumber", uint64(currentPayload.Payload.BlockNumber),
				"currentHash", currentPayload.Payload.ParentHash.Hex(),
			)
			break
		}

		parentNum := uint64(currentPayload.Payload.BlockNumber - 1)
		parentPayload := s.envelopesCache.get(parentNum, currentPayload.Payload.ParentHash)
		if parentPayload == nil {
			// If the parent payload is not found in the cache and chain is not syncing,
			// we publish a request to the P2P network.
			if !s.blockRequestsCache.Contains(currentPayload.Payload.ParentHash) {
				progress, err := s.rpc.L2ExecutionEngineSyncProgress(ctx)
				if err != nil {
					return fmt.Errorf("failed to get L2 execution engine sync progress: %w", err)
				}

				if progress.IsSyncing() {
					log.Debug("Parent payload not in the cache, but the node is syncing, skip publishing L2Request")
					return nil
				}

				tip := progress.HighestOriginBlockID.Uint64()

				switch {
				case tip >= requestSyncMargin && parentNum <= tip-requestSyncMargin:
					log.Debug(
						"Skipping request for very old block",
						"tip", tip,
						"margin", requestSyncMargin,
					)
				case !s.hasPreconfBlockRequestPeers():
					// Skipping here leaves `blockRequestsCache` untouched on purpose, so a later
					// inbound payload can drive this walk again once a peer can answer.
					log.Info(
						"No peers on preconfirmation block request topic, skip publishing L2Request",
						"blockID", parentNum,
						"hash", currentPayload.Payload.ParentHash.Hex(),
					)
				default:
					log.Info(
						"Publishing preconfirmation block request",
						"blockID", parentNum,
						"hash", currentPayload.Payload.ParentHash.Hex(),
					)

					if err := s.p2pNode.GossipOut().PublishL2Request(ctx, currentPayload.Payload.ParentHash); err != nil {
						log.Warn(
							"Failed to publish preconfirmation block request",
							"blockID", parentNum,
							"hash", currentPayload.Payload.BlockHash.Hex(),
							"error", err,
						)
					} else {
						s.blockRequestsCache.Add(currentPayload.Payload.ParentHash, struct{}{})
					}
				}
			}

			return fmt.Errorf(
				"failed to find parent payload in the cache, number %d, hash %s",
				currentPayload.Payload.BlockNumber-1,
				currentPayload.Payload.ParentHash.Hex(),
			)
		}

		payloadsToImport = slices.Insert(payloadsToImport, 0, parentPayload)
		s.blockRequestsCache.Remove(parentPayload.Payload.BlockHash)

		parentHeader, err := s.rpc.L2.HeaderByNumber(ctx, new(big.Int).SetUint64(uint64(parentPayload.Payload.BlockNumber)))
		if err != nil && err.Error() != ethereum.NotFound.Error() {
			return fmt.Errorf("failed to fetch parent header: %w", err)
		}

		if parentHeader == nil || parentHeader.Hash() != parentPayload.Payload.BlockHash {
			log.Debug(
				"Parent block not in L2 canonical chain, continue to search cached envelopes",
				"blockID", uint64(parentPayload.Payload.BlockNumber),
				"hash", parentPayload.Payload.BlockHash.Hex(),
			)
			if headL1Origin != nil && uint64(parentPayload.Payload.BlockNumber) <= headL1Origin.BlockID.Uint64() {
				return fmt.Errorf(
					"missing parent block ID (%d) is less than or equal to the current head L1 origin block ID (%d)",
					parentPayload.Payload.BlockNumber,
					headL1Origin.BlockID,
				)
			}
			currentPayload = parentPayload
			continue
		}

		break
	}

	if len(payloadsToImport) == 0 {
		return fmt.Errorf(
			"no missing ancients to import: block %d builds on the head L1 origin block %d",
			currentPayload.Payload.BlockNumber,
			headL1OriginBlockId,
		)
	}

	log.Info(
		"Found all missing ancient envelopes in the cache, start importing",
		"count", len(payloadsToImport),
		"startBlockID", uint64(payloadsToImport[0].Payload.BlockNumber),
		"startBlockHash", payloadsToImport[0].Payload.BlockHash.Hex(),
		"endBlockID", uint64(payloadsToImport[len(payloadsToImport)-1].Payload.BlockNumber),
		"endBlockHash", payloadsToImport[len(payloadsToImport)-1].Payload.BlockHash.Hex(),
	)

	if _, err := s.insertPreconfBlocksFromEnvelopes(ctx, payloadsToImport, true); err != nil {
		return fmt.Errorf("failed to insert ancient preconfirmation blocks from cache: %w", err)
	}

	metrics.DriverImportedPreconBlocksFromCacheCounter.Add(float64(len(payloadsToImport)))

	return nil
}

// hasPreconfBlockRequestPeers reports whether any connected peer is subscribed to the
// preconfirmation block request topic. Publishing to a topic nobody listens on still succeeds,
// and would consume the `blockRequestsCache` slot for that parent hash, so the caller skips the
// request instead of burning it on a message no one receives.
//
// The topic string mirrors `preconfBlocksRequestTopic` in the op-node fork, which does not
// export it.
func (s *PreconfBlockAPIServer) hasPreconfBlockRequestPeers() bool {
	topic := fmt.Sprintf("/taiko/%s/0/requestPreconfBlocks", s.rpc.L2.ChainID.String())
	return len(s.gossipSubTopicPeers.ListPeers(topic)) > 0
}

// ImportChildBlocksFromCache tries to import the longest cached child envelopes from the cached payload queue.
func (s *PreconfBlockAPIServer) ImportChildBlocksFromCache(
	ctx context.Context,
	currentPayload *preconf.Envelope,
) error {
	childPayloads := s.envelopesCache.getChildren(
		uint64(currentPayload.Payload.BlockNumber),
		currentPayload.Payload.BlockHash,
	)
	if len(childPayloads) == 0 {
		return nil
	}

	endBlockID := uint64(childPayloads[len(childPayloads)-1].Payload.BlockNumber)
	log.Info(
		"Found available child envelopes in the cache, start importing",
		"count", len(childPayloads),
		"startBlockID", uint64(childPayloads[0].Payload.BlockNumber),
		"startBlockHash", childPayloads[0].Payload.BlockHash.Hex(),
		"endBlockID", endBlockID,
		"endBlockHash", childPayloads[len(childPayloads)-1].Payload.BlockHash.Hex(),
	)

	if headers, err := s.insertPreconfBlocksFromEnvelopes(ctx, childPayloads, true); err != nil {
		// An envelope that does not build its block hash has been removed from the cache, so search
		// again from the last block imported before it.
		var mismatch *preconf.BlockHashMismatchError
		if !errors.As(err, &mismatch) {
			return fmt.Errorf("failed to insert child preconfirmation blocks from cache: %w", err)
		}
		if len(headers) > 0 {
			currentPayload = childPayloads[len(headers)-1]
			s.updateHighestUnsafeL2Payload(uint64(currentPayload.Payload.BlockNumber))
			metrics.DriverImportedPreconBlocksFromCacheCounter.Add(float64(len(headers)))
		}
		return s.ImportChildBlocksFromCache(ctx, currentPayload)
	}

	s.updateHighestUnsafeL2Payload(endBlockID)

	metrics.DriverImportedPreconBlocksFromCacheCounter.Add(float64(len(childPayloads)))

	return nil
}

func (s *PreconfBlockAPIServer) ValidateExecutionPayload(payload *eth.ExecutionPayload) error {
	return s.validateExecutionPayload(payload, utils.Decompress)
}

// validateP2PExecutionPayload validates an execution payload passed to a P2P gossip handler. When
// it comes from a peer, its decompressed transactions list must not exceed
// maxP2PDecompressedTxListBytes. An empty from marks a replay from the local cache, which also holds
// payloads built through the preconfirmation API, so those are validated as by
// ValidateExecutionPayload; payloads from peers enter that cache only after passing this check.
func (s *PreconfBlockAPIServer) validateP2PExecutionPayload(
	from peer.ID,
	payload *eth.ExecutionPayload,
) error {
	if from == "" {
		return s.ValidateExecutionPayload(payload)
	}

	return s.validateExecutionPayload(payload, func(b []byte) ([]byte, error) {
		return utils.DecompressWithLimit(b, maxP2PDecompressedTxListBytes)
	})
}

// validateExecutionPayload validates the execution payload, using the given function to
// decompress its transactions list.
func (s *PreconfBlockAPIServer) validateExecutionPayload(
	payload *eth.ExecutionPayload,
	decompress func([]byte) ([]byte, error),
) error {
	if payload.Timestamp == 0 {
		return errors.New("non-zero timestamp is required")
	}
	if payload.FeeRecipient == (common.Address{}) {
		return errors.New("empty L2 fee recipient")
	}
	if payload.GasLimit == 0 {
		return errors.New("non-zero gas limit is required")
	}
	u256BaseFee := uint256.Int(payload.BaseFeePerGas)
	if u256BaseFee.ToBig().Cmp(common.Big0) == 0 {
		return errors.New("non-zero base fee per gas is required")
	}
	if err := encoding.ValidateShastaExtraData(payload.ExtraData); err != nil {
		return err
	}
	if len(payload.Transactions) != 1 {
		return fmt.Errorf("only one transaction list is allowed")
	}
	if len(payload.Transactions[0]) > (eth.MaxBlobDataSize * eth.MaxBlobsPerBlobTx) {
		return errors.New("compressed transactions size exceeds max blob data size")
	}

	var txs types.Transactions
	b, err := decompress(payload.Transactions[0])
	if err != nil {
		return fmt.Errorf("invalid zlib bytes for transactions: %w", err)
	}

	if err := rlp.DecodeBytes(b, &txs); err != nil {
		return fmt.Errorf("invalid RLP bytes for transactions: %w", err)
	}
	if len(txs) == 0 {
		return errors.New("empty transactions list, missing anchor transaction")
	}

	if err := s.anchorValidator.ValidateAnchorTx(txs[0]); err != nil {
		return fmt.Errorf("invalid anchor transaction: %w", err)
	}

	log.Debug(
		"Decoded transactions list for preconfirmation block",
		"transactions", len(txs),
		"blockID", uint64(payload.BlockNumber),
		"blockHash", payload.BlockHash.Hex(),
		"parentHash", payload.ParentHash.Hex(),
		"timestamp", uint64(payload.Timestamp),
		"coinbase", payload.FeeRecipient.Hex(),
	)

	return nil
}

// ImportPendingBlocksFromCache tries to insert pending blocks from the cache,
// if there is no payload in the cache, it will skip the operation.
func (s *PreconfBlockAPIServer) ImportPendingBlocksFromCache(ctx context.Context) error {
	s.mutex.Lock()
	defer s.mutex.Unlock()

	latestPayload := s.envelopesCache.getLatestEnvelope()
	if latestPayload == nil {
		log.Info("No envelopes in cache, skip importing from cache")
		return nil
	}

	log.Info(
		"Found pending envelopes in the cache, try importing",
		"latestPayloadNumber", uint64(latestPayload.Payload.BlockNumber),
		"latestPayloadBlockHash", latestPayload.Payload.BlockHash.Hex(),
		"latestPayloadParentHash", latestPayload.Payload.ParentHash.Hex(),
	)

	return s.handleUnsafeL2Payload(ctx, "", &eth.ExecutionPayloadEnvelope{
		ExecutionPayload:  latestPayload.Payload,
		Signature:         latestPayload.Signature,
		IsForcedInclusion: &latestPayload.IsForcedInclusion,
		HeaderDifficulty:  latestPayload.HeaderDifficulty,
	})
}

// P2PSequencerAddress implements the p2p.GossipRuntimeConfig interface.
func (s *PreconfBlockAPIServer) P2PSequencerAddress() common.Address {
	operatorAddress, err := s.rpc.GetPreconfWhiteListOperator(nil)
	if err != nil || operatorAddress == (common.Address{}) {
		log.Debug("Failed to get current preconfirmation whitelist operator address", "error", err)
		return common.Address{}
	}

	log.Debug("Current operator address for epoch as P2P sequencer", "address", operatorAddress.Hex())

	return operatorAddress
}

// P2PSequencerAddresses implements the p2p.PreconfGossipRuntimeConfig interface.
func (s *PreconfBlockAPIServer) P2PSequencerAddresses() []common.Address {
	s.statusMutex.Lock()
	defer s.statusMutex.Unlock()

	log.Debug(
		"Operator addresses as P2P sequencer",
		"current", s.lookahead.CurrOperator.Hex(),
		"next", s.lookahead.NextOperator.Hex(),
	)

	return []common.Address{
		s.lookahead.CurrOperator,
		s.lookahead.NextOperator,
	}
}

func (s *PreconfBlockAPIServer) UpdateLookahead(lookahead *Lookahead) {
	s.statusMutex.Lock()
	defer s.statusMutex.Unlock()

	s.lookahead = lookahead
}

// CheckLookaheadHandover returns nil if globalSlot (absolute L1 slot) falls inside
// this operator's current or next scheduled sequencing window.
func (s *PreconfBlockAPIServer) CheckLookaheadHandover(globalSlot uint64) error {
	s.statusMutex.Lock()
	defer s.statusMutex.Unlock()

	for _, r := range slices.Concat(s.lookahead.CurrRanges, s.lookahead.NextRanges) {
		if globalSlot >= r.Start && globalSlot < r.End {
			return nil
		}
	}

	log.Debug(
		"Slot out of sequencing window",
		"slot", globalSlot,
		"currRanges", s.lookahead.CurrRanges,
		"nextRanges", s.lookahead.NextRanges,
	)

	return errSlotOutsideSequencingWindow
}

// canShutdownLocked reports whether this pod can receive SIGTERM at globalSlot: none of this operator's sequencing
// ranges is open or starts within shutdownImminenceMarginSlots. The caller holds s.statusMutex.
func (s *PreconfBlockAPIServer) canShutdownLocked(globalSlot uint64) bool {
	for _, r := range slices.Concat(s.lookahead.CurrRanges, s.lookahead.NextRanges) {
		if globalSlot+shutdownImminenceMarginSlots >= r.Start && globalSlot < r.End {
			return false
		}
	}
	return true
}

// PutPayloadsCache puts the given payload into the payload cache queue, should ONLY be used in testing.
func (s *PreconfBlockAPIServer) PutPayloadsCache(payload *preconf.Envelope) {
	s.envelopesCache.put(payload)
}

// GetSequencingEndedForEpoch returns the last block's hash for the given epoch.
func (s *PreconfBlockAPIServer) GetSequencingEndedForEpoch(epoch uint64) (common.Hash, bool) {
	return s.sequencingEndedForEpochCache.Get(epoch)
}

func (s *PreconfBlockAPIServer) LatestSeenProposalEventLoop(ctx context.Context) {
	ticker := time.NewTicker(monitorLatestProposalOnChainInterval)
	defer ticker.Stop()

	for {
		select {
		case <-ctx.Done():
			log.Info("Stopping latest batch seen event loop")
			return
		case proposal := <-s.latestSeenProposalCh:
			s.recordLatestSeenProposal(proposal)
		case <-ticker.C:
			s.monitorLatestProposalOnChain(ctx)
		}
	}
}

// monitorLatestProposalOnChain refreshes the latest proposal from L1 if the cached proposal reorgs.
func (s *PreconfBlockAPIServer) monitorLatestProposalOnChain(ctx context.Context) {
	proposal := s.latestSeenProposal
	if proposal == nil {
		return
	}

	s.monitorProposalOnChain(ctx, proposal)
}

func (s *PreconfBlockAPIServer) monitorProposalOnChain(ctx context.Context, proposal *encoding.LastSeenProposal) {
	header, err := s.rpc.L1.HeaderByNumber(ctx, proposal.GetRawBlockHeight())
	if err != nil {
		log.Error("Failed to get L1 header for proposal", "blockNumber", proposal.GetRawBlockHeight(), "err", err)
		return
	}
	if header.Hash() != proposal.GetRawBlockHash() {
		s.handleProposalReorg(ctx, proposal.GetProposalID())
	}
}

func (s *PreconfBlockAPIServer) handleProposalReorg(ctx context.Context, latestSeenProposalID *big.Int) {
	log.Warn("Proposal reorg detected", "latestSeenProposalID", latestSeenProposalID)

	coreState, err := s.rpc.GetCoreState(&bind.CallOpts{Context: ctx})
	if err != nil {
		log.Error("Failed to get core state from inbox", "err", err)
		return
	}

	recordedProposal, err := s.rpc.GetProposalByID(
		ctx,
		new(big.Int).Sub(coreState.NextProposalId, common.Big1),
	)
	if err != nil {
		log.Error(
			"Proposal not found in cache",
			"proposalId", new(big.Int).Sub(coreState.NextProposalId, common.Big1),
			"err", err,
		)
		return
	}

	blockID, err := s.rpc.L2Engine.LastBlockIDByBatchID(ctx, recordedProposal.Id)
	if err != nil {
		log.Error(
			"Failed to get last block in batch for proposal",
			"proposalId", recordedProposal.Id,
			"err", err,
		)
		return
	}

	if err := s.rpc.L2Engine.SetHeadL1Origin(ctx, blockID.ToInt()); err != nil {
		log.Error(
			"Failed to reset head L1 origin after proposal reorg",
			"proposalId", recordedProposal.Id,
			"blockID", blockID,
			"err", err,
		)
		return
	}

	header, err := s.rpc.L1.HeaderByHash(ctx, recordedProposal.Raw.BlockHash)
	if err != nil {
		log.Error(
			"Failed to get L1 header for proposal event",
			"proposalId", recordedProposal.Id,
			"blockHash", recordedProposal.Raw.BlockHash.Hex(),
			"err", err,
		)
		return
	}

	s.recordLatestSeenProposal(&encoding.LastSeenProposal{
		TaikoProposalMetadataShasta: metadata.NewTaikoProposalMetadataShasta(
			&shastaBindings.ShastaInboxClientProposed{
				Id:                             recordedProposal.Id,
				Proposer:                       recordedProposal.Proposer,
				EndOfSubmissionWindowTimestamp: recordedProposal.EndOfSubmissionWindowTimestamp,
				BasefeeSharingPctg:             recordedProposal.BasefeeSharingPctg,
				Sources:                        recordedProposal.Sources,
				Raw:                            recordedProposal.Raw,
			},
			header.Time,
		),
		// Known proposals do not constitute a real reorg; the inserter will detect
		// and signal a PreconfChainReorged if the payload actually changes.
		PreconfChainReorged: false,
		LastBlockID:         blockID.ToInt().Uint64(),
	})
}

func (s *PreconfBlockAPIServer) recordLatestSeenProposal(proposal *encoding.LastSeenProposal) {
	s.mutex.Lock()
	defer s.mutex.Unlock()

	log.Info(
		"Received latest proposal seen in event",
		"proposalId", proposal.GetEventData().Id,
		"lastBlockId", proposal.LastBlockID,
	)

	s.latestSeenProposal = proposal

	if proposal.LastBlockID != 0 {
		metrics.DriverLastSeenBlockInProposalGauge.Set(float64(proposal.LastBlockID))
	}

	if s.latestSeenProposal.PreconfChainReorged {
		s.setUnsafeHead(proposal.LastBlockID)
		log.Info(
			"Latest block ID seen in event is reorged, reset the highest unsafe L2 payload block ID",
			"proposalId", proposal.GetEventData().Id,
			"highestUnsafeL2PayloadBlockID", s.highestUnsafeL2PayloadBlockID,
		)

		metrics.DriverReorgsByProposalCounter.Inc()
	} else if proposal.LastBlockID > s.highestUnsafeL2PayloadBlockID {
		// Always keep highestUnsafeL2PayloadBlockID in sync with the canonical chain tip.
		log.Info(
			"Advancing highest unsafe L2 payload block ID to canonical tip",
			"proposalId", proposal.GetEventData().Id,
			"previousHighestUnsafeL2PayloadBlockID", s.highestUnsafeL2PayloadBlockID,
			"newHighestUnsafeL2PayloadBlockID", proposal.LastBlockID,
		)
		s.setUnsafeHead(proposal.LastBlockID)
	}
}

// TryImportingPayload tries to import the given payload into the L2 EE chain.
// If the parent block is not in the canonical chain, it will try to find all the missing ancients from the cache
// and import them. If it can't find all the missing ancients, it will cache the payload.
// If the block already exists in the canonical chain, it will ignore the message.
func (s *PreconfBlockAPIServer) TryImportingPayload(
	ctx context.Context,
	headL1Origin *rawdb.L1Origin,
	msg *eth.ExecutionPayloadEnvelope,
	from peer.ID,
) (bool, error) {
	fields := payloadFields(msg.ExecutionPayload, from)
	parentInCanonical, err := s.rpc.L2.HeaderByNumber(
		ctx,
		new(big.Int).SetUint64(uint64(msg.ExecutionPayload.BlockNumber-1)),
	)
	if err != nil && err.Error() != ethereum.NotFound.Error() {
		return false, fmt.Errorf("failed to fetch parent header by number: %w", err)
	}

	if parentInCanonical == nil || parentInCanonical.Hash() != msg.ExecutionPayload.ParentHash {
		log.Info(
			"Parent block not in L2 canonical / fork chain",
			"peer", from,
			"blockID", uint64(msg.ExecutionPayload.BlockNumber),
			"hash", msg.ExecutionPayload.BlockHash.Hex(),
			"parentHash", msg.ExecutionPayload.ParentHash,
		)

		if err := s.ImportMissingAncientsFromCache(ctx, envelopeFromMessage(msg), headL1Origin); err != nil {
			log.Info(
				"Unable to find all the missing ancients from the cache, cache the current payload",
				append(fields, "reason", err)...,
			)

			s.tryPutEnvelopeIntoCache(msg, from)

			return true, nil
		}
	}

	header, err := s.rpc.L2.HeaderByNumber(ctx, new(big.Int).SetUint64(uint64(msg.ExecutionPayload.BlockNumber)))
	if err != nil && err.Error() != ethereum.NotFound.Error() {
		return false, fmt.Errorf("failed to fetch header by hash: %w", err)
	}

	if header != nil {
		if header.Hash() == msg.ExecutionPayload.BlockHash {
			log.Info("Preconfirmation block already exists", fields...)
			s.reachBlock(msg.ExecutionPayload.BlockHash, uint64(msg.ExecutionPayload.BlockNumber))
			return true, nil
		} else {
			log.Info("Preconfirmation block already exists with different hash", append(fields,
				"headerHash", header.Hash().Hex(),
				"headerParentHash", header.ParentHash.Hex(),
			)...)
		}
	}

	if _, err := s.insertPreconfBlocksFromEnvelopes(
		ctx,
		[]*preconf.Envelope{envelopeFromMessage(msg)},
		false,
	); err != nil {
		return false, fmt.Errorf("failed to insert preconfirmation block from P2P network: %w", err)
	}

	// If the block number is less than or equal to the highest unsafe L2 payload block ID,
	// we also need to update the highest unsafe L2 payload block ID.
	if header != nil && uint64(msg.ExecutionPayload.BlockNumber) <= header.Number.Uint64() {
		log.Info(
			"Preconfirmation block is reorging",
			"blockID", uint64(msg.ExecutionPayload.BlockNumber),
			"hash", msg.ExecutionPayload.BlockHash.Hex(),
			"parentHash", msg.ExecutionPayload.ParentHash.Hex(),
			"headerHash", header.Hash().Hex(),
			"headerParentHash", header.ParentHash.Hex(),
		)
		s.updateHighestUnsafeL2Payload(uint64(msg.ExecutionPayload.BlockNumber))
	}

	if err := s.ImportChildBlocksFromCache(ctx, envelopeFromMessage(msg)); err != nil {
		return false, fmt.Errorf("failed to try importing child blocks from cache: %w", err)
	}

	return false, nil
}

func envelopeFromMessage(msg *eth.ExecutionPayloadEnvelope) *preconf.Envelope {
	return &preconf.Envelope{
		Payload:           msg.ExecutionPayload,
		Signature:         msg.Signature,
		IsForcedInclusion: msg.IsForcedInclusion != nil && *msg.IsForcedInclusion,
		HeaderDifficulty:  msg.HeaderDifficulty,
	}
}

func (s *PreconfBlockAPIServer) updateHighestUnsafeL2Payload(blockID uint64) {
	if blockID > s.highestUnsafeL2PayloadBlockID {
		log.Info(
			"Updating highest unsafe L2 payload block ID",
			"blockID", blockID,
			"currentHighestUnsafeL2PayloadBlockID", s.highestUnsafeL2PayloadBlockID,
		)
	} else {
		log.Info(
			"Reorging highest unsafe L2 payload blockID",
			"blockID", blockID,
			"currentHighestUnsafeL2PayloadBlockID", s.highestUnsafeL2PayloadBlockID,
		)
	}
	s.setUnsafeHead(blockID)
	metrics.DriverHighestPreconfUnsafePayloadGauge.Set(float64(blockID))
}

func (s *PreconfBlockAPIServer) setUnsafeHead(blockID uint64) {
	s.statusMutex.Lock()
	defer s.statusMutex.Unlock()

	s.highestUnsafeL2PayloadBlockID = blockID
}

// retirePendingGossip drops pending gossip at or below a block that this node built as the
// sequencer.
func (s *PreconfBlockAPIServer) retirePendingGossip(blockID uint64) {
	s.statusMutex.Lock()
	defer s.statusMutex.Unlock()

	maps.DeleteFunc(s.pendingGossip, func(_ common.Hash, pending pendingGossip) bool {
		return pending.blockID <= blockID
	})
}

// reachBlock records a block on this node's chain. It raises the unsafe head to the block first, so
// /status never drops below the chain, then retires the block's pending gossip. A broadcast at the
// same height on another fork stays, since that fork may still replace this node's chain.
func (s *PreconfBlockAPIServer) reachBlock(hash common.Hash, blockID uint64) {
	if blockID > s.highestUnsafeL2PayloadBlockID {
		s.updateHighestUnsafeL2Payload(blockID)
	}

	s.statusMutex.Lock()
	defer s.statusMutex.Unlock()

	delete(s.pendingGossip, hash)
}

// retireConfirmedGossip drops pending gossip at or below the head L1 origin whose block is
// canonical. A record at a height that holds another block may come from an L1 chain that this
// node has not derived yet, so it stays.
func (s *PreconfBlockAPIServer) retireConfirmedGossip(ctx context.Context, headL1Origin uint64) {
	s.statusMutex.Lock()
	covered := make(map[common.Hash]uint64)
	for hash, pending := range s.pendingGossip {
		if pending.blockID <= headL1Origin {
			covered[hash] = pending.blockID
		}
	}
	s.statusMutex.Unlock()

	for hash, blockID := range covered {
		header, err := s.rpc.L2.HeaderByNumber(ctx, new(big.Int).SetUint64(blockID))
		if err == nil && header.Hash() == hash {
			s.reachBlock(hash, blockID)
		}
	}
}

func (s *PreconfBlockAPIServer) trackPendingGossip(payload *eth.ExecutionPayload, from peer.ID) {
	s.statusMutex.Lock()
	defer s.statusMutex.Unlock()

	now := uint64(time.Now().Unix())
	blockID, timestamp := uint64(payload.BlockNumber), uint64(payload.Timestamp)
	if from == "" || timestamp > now+l1SlotSeconds || timestamp+l1EpochSeconds <= now {
		return
	}
	maps.DeleteFunc(s.pendingGossip, func(_ common.Hash, pending pendingGossip) bool {
		return pending.expiresAt <= now
	})
	s.pendingGossip[payload.BlockHash] = pendingGossip{blockID: blockID, expiresAt: timestamp + l1EpochSeconds}
}

func (s *PreconfBlockAPIServer) tryPutEnvelopeIntoCache(msg *eth.ExecutionPayloadEnvelope, from peer.ID) {
	id := uint64(msg.ExecutionPayload.BlockNumber)
	h := msg.ExecutionPayload.BlockHash
	if s.envelopesCache.hasExact(id, h) {
		return
	}

	if err := encoding.ValidateShastaExtraData(msg.ExecutionPayload.ExtraData); err != nil {
		log.Warn("Skipping cache for invalid preconfirmation extra data", "blockID", id, "blockHash", h.Hex(), "error", err)
		return
	}

	log.Info(
		"Envelope is cached",
		"peer", from,
		"blockID", id,
		"blockHash", h.Hex(),
		"parentHash", msg.ExecutionPayload.ParentHash.Hex(),
	)

	s.envelopesCache.put(envelopeFromMessage(msg))
}

func (s *PreconfBlockAPIServer) insertPreconfBlocksFromEnvelopes(
	ctx context.Context,
	envelopes []*preconf.Envelope,
	fromCache bool,
) ([]*types.Header, error) {
	headers, err := s.chainSyncer.InsertPreconfBlocksFromEnvelopes(ctx, envelopes, fromCache)
	for _, header := range headers {
		s.reachBlock(header.Hash(), header.Number.Uint64())
	}

	// Drop a cached envelope whose payload does not build its block hash, so later imports from
	// the cache do not pick it again.
	var mismatch *preconf.BlockHashMismatchError
	if errors.As(err, &mismatch) {
		log.Warn(
			"Removing preconfirmation envelope from cache",
			"blockID", mismatch.BlockID,
			"hash", mismatch.Expected.Hex(),
			"builtHash", mismatch.Actual.Hex(),
		)
		s.envelopesCache.remove(mismatch.BlockID, mismatch.Expected)
	}

	return headers, err
}

type webSocketSever struct {
	rpc     *rpc.Client
	clients map[*websocket.Conn]struct{}
	mutex   sync.Mutex
}

func (s *webSocketSever) handleWebSocket(c echo.Context) error {
	conn, err := wsUpgrader.Upgrade(c.Response(), c.Request(), nil)
	if err != nil {
		return fmt.Errorf("failed to upgrade WebSocket connection: %w", err)
	}
	s.recordClient(conn)

	defer func() {
		s.releaseClient(conn)
		conn.Close()
	}()

	// Keep reading until the client disconnects.
	for {
		if _, _, err := conn.ReadMessage(); err != nil {
			break
		}
	}
	return nil
}

func (s *webSocketSever) recordClient(conn *websocket.Conn) {
	s.mutex.Lock()
	defer s.mutex.Unlock()

	s.clients[conn] = struct{}{}
}

func (s *webSocketSever) releaseClient(conn *websocket.Conn) {
	s.mutex.Lock()
	defer s.mutex.Unlock()

	delete(s.clients, conn)
}

func (s *webSocketSever) pushEndOfSequencingNotification() {
	s.mutex.Lock()
	defer s.mutex.Unlock()

	for conn := range s.clients {
		if err := conn.WriteJSON(
			map[string]interface{}{"currentEpoch": s.rpc.L1Beacon.CurrentEpoch(), "endOfSequencing": true},
		); err != nil {
			conn.Close()
			delete(s.clients, conn)
		}
	}
}
