package preconfblocks

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"math/big"
	"net/http"
	"time"

	"github.com/ethereum-optimism/optimism/op-service/eth"
	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/common/hexutil"
	"github.com/ethereum/go-ethereum/consensus/taiko"
	"github.com/ethereum/go-ethereum/core"
	"github.com/ethereum/go-ethereum/core/types"
	"github.com/ethereum/go-ethereum/log"
	"github.com/holiman/uint256"
	"github.com/labstack/echo/v4"

	"github.com/taikoxyz/taiko-mono/packages/taiko-client/bindings/encoding"
	"github.com/taikoxyz/taiko-mono/packages/taiko-client/internal/metrics"
	"github.com/taikoxyz/taiko-mono/packages/taiko-client/pkg/preconf"
	"github.com/taikoxyz/taiko-mono/packages/taiko-client/pkg/utils"
)

// ExecutableData is the data necessary to execute an EL payload.
type ExecutableData struct {
	ParentHash   common.Hash    `json:"parentHash"`
	FeeRecipient common.Address `json:"feeRecipient"`
	Number       uint64         `json:"blockNumber"`
	GasLimit     uint64         `json:"gasLimit"`
	Timestamp    uint64         `json:"timestamp"`
	// Transactions list with RLP encoded at first, then zlib compressed.
	Transactions  hexutil.Bytes `json:"transactions"`
	ExtraData     hexutil.Bytes `json:"extraData"`
	BaseFeePerGas uint64        `json:"baseFeePerGas"`
}

type BuildPreconfBlockRequestBody struct {
	// @param ExecutableData engine.ExecutableData the data necessary to execute an EL payload.
	ExecutableData    *ExecutableData `json:"executableData"`
	EndOfSequencing   *bool           `json:"endOfSequencing"`
	IsForcedInclusion *bool           `json:"isForcedInclusion"`
}

type BuildPreconfBlockResponseBody struct {
	// @param blockHeader types.Header of the preconfirmation block
	BlockHeader *types.Header `json:"blockHeader"`
}

// BuildPreconfBlock inserts the requested preconfirmation block and gossips it.
//
//		@Summary 	    Insert a preconfirmation block to the L2 execution engine.
//		@Description	Insert a preconfirmation block to the L2 execution engine, if the preconfirmation block creation
//		@Description	body in request are valid, it will insert the corresponding
//	 	@Description	preconfirmation block to the backend L2 execution engine and return a success response.
//		@Param  		request body BuildPreconfBlockRequestBody true "preconfirmation block creation request body"
//		@Accept	  	json
//		@Produce	json
//		@Success	200		{object} BuildPreconfBlockResponseBody
//		@Router		/preconfBlocks [post]
func (s *PreconfBlockAPIServer) BuildPreconfBlock(c echo.Context) error {
	s.mutex.Lock()
	defer s.mutex.Unlock()

	defer observeDuration("BuildPreconfBlock", metrics.DriverPreconfBuildPreconfBlockDuration)()

	// make a new context, we don't want to cancel the request if the caller times out.
	ctx := context.Background()

	progress, err := s.rpc.L2ExecutionEngineSyncProgress(ctx)
	if err != nil {
		return s.returnError(c, http.StatusBadRequest, err)
	}
	if progress.IsSyncing() {
		return s.returnError(c, http.StatusBadRequest, errors.New("l2 execution engine is syncing"))
	}
	if !s.syncReady {
		return s.returnError(
			c,
			http.StatusBadRequest,
			errors.New("preconfirmation block server is not ready to insert blocks"),
		)
	}

	reqBody := new(BuildPreconfBlockRequestBody)
	if err := c.Bind(reqBody); err != nil {
		return s.returnError(c, http.StatusUnprocessableEntity, err)
	}
	if reqBody.ExecutableData == nil {
		return s.returnError(c, http.StatusBadRequest, errors.New("executable data is required"))
	}

	parent, err := s.rpc.L2.BlockByHash(ctx, reqBody.ExecutableData.ParentHash)
	if err != nil {
		return s.returnError(c, http.StatusInternalServerError, err)
	}

	if s.latestSeenProposal != nil &&
		bytes.HasPrefix(parent.Transactions()[0].Data(), taiko.AnchorV4Selector) {
		parentProposalID, err := core.DecodeShastaProposalID(parent.Extra())
		if err != nil {
			return s.returnError(c, http.StatusBadRequest, fmt.Errorf("failed to get parent block proposal ID: %w", err))
		}

		latestProposalID := s.latestSeenProposal.GetEventData().Id
		if parentProposalID.Cmp(latestProposalID) < 0 {
			return s.returnError(c, http.StatusBadRequest,
				fmt.Errorf(
					"latestProposalIDSeenInEvent: %v, parentProposalID: %v",
					latestProposalID,
					parentProposalID,
				),
			)
		}
	}

	var (
		endOfSequencing   = reqBody.EndOfSequencing != nil && *reqBody.EndOfSequencing
		isForcedInclusion = reqBody.IsForcedInclusion != nil && *reqBody.IsForcedInclusion
	)

	log.Info(
		"🏗️ New preconfirmation block building request",
		"blockID", reqBody.ExecutableData.Number,
		"coinbase", reqBody.ExecutableData.FeeRecipient.Hex(),
		"timestamp", reqBody.ExecutableData.Timestamp,
		"gasLimit", reqBody.ExecutableData.GasLimit,
		"baseFeePerGas", utils.WeiToEther(new(big.Int).SetUint64(reqBody.ExecutableData.BaseFeePerGas)),
		"extraData", common.Bytes2Hex(reqBody.ExecutableData.ExtraData),
		"parentHash", reqBody.ExecutableData.ParentHash.Hex(),
		"endOfSequencing", endOfSequencing,
		"isForcedInclusion", isForcedInclusion,
	)

	// Check that the current L1 slot falls inside this operator's sequencing window
	// (current or next, covering the handover window). An end of sequencing block ends the epoch of that slot.
	var epoch uint64
	if s.rpc.L1Beacon != nil {
		slot := s.rpc.L1Beacon.CurrentSlot()
		if err := s.CheckLookaheadHandover(slot); err != nil {
			return s.returnError(c, http.StatusBadRequest, err)
		}
		epoch = slot / s.rpc.L1Beacon.SlotsPerEpoch
	}

	mixHash := encoding.CalculateShastaMixHash(
		parent.Difficulty(),
		new(big.Int).SetUint64(reqBody.ExecutableData.Number),
	)

	executablePayload := &eth.ExecutionPayload{
		ParentHash:    reqBody.ExecutableData.ParentHash,
		FeeRecipient:  reqBody.ExecutableData.FeeRecipient,
		PrevRandao:    eth.Bytes32(mixHash[:]),
		BlockNumber:   eth.Uint64Quantity(reqBody.ExecutableData.Number),
		GasLimit:      eth.Uint64Quantity(reqBody.ExecutableData.GasLimit),
		Timestamp:     eth.Uint64Quantity(reqBody.ExecutableData.Timestamp),
		ExtraData:     eth.BytesMax32(reqBody.ExecutableData.ExtraData),
		BaseFeePerGas: eth.Uint256Quantity(*uint256.NewInt(reqBody.ExecutableData.BaseFeePerGas)),
		Transactions:  []eth.Data{reqBody.ExecutableData.Transactions},
	}

	if err := s.ValidateExecutionPayload(executablePayload); err != nil {
		return s.returnError(c, http.StatusBadRequest, err)
	}

	var (
		headers   []*types.Header
		envelopes = []*preconf.Envelope{{Payload: executablePayload, Signature: nil, IsForcedInclusion: isForcedInclusion}}
	)

	if headers, err = s.insertPreconfBlocksFromEnvelopes(ctx, envelopes, false); err != nil {
		return s.returnError(c, http.StatusInternalServerError, err)
	}

	header := headers[0]

	// always update the highest unsafe L2 payload block ID.
	// it's either higher than the existing one, or we reorged.
	s.updateHighestUnsafeL2Payload(header.Number.Uint64())
	s.retirePendingGossip(header.Number.Uint64())

	// Propagate the preconfirmation block to the P2P network, if the current server
	// connects to the P2P network.
	if s.p2pNode != nil && s.p2pSigner != nil {
		log.Info(
			"Gossiping unsafe L2 payload",
			"blockID", header.Number,
			"hash", header.Hash(),
			"extraData", common.Bytes2Hex(header.Extra),
			"endOfSequencing", endOfSequencing,
			"isForcedInclusion", isForcedInclusion,
		)

		env := headerToEnvelope(
			header,
			[]eth.Data{reqBody.ExecutableData.Transactions},
			reqBody.EndOfSequencing,
			&isForcedInclusion,
			nil,
		)

		signature, err := s.sign(ctx, header.Hash())
		if err == nil {
			err = s.ifCanonical(ctx, header, func() error { return s.storeSignature(ctx, env, signature) })
		}
		if err != nil {
			log.Warn(
				"Failed to sign the preconfirmation block payload, will retry",
				"blockHash", header.Hash(),
				"blockID", header.Number.Uint64(),
			)
			s.keepUnpublished(env)
			return s.returnError(c, http.StatusInternalServerError, err)
		}

		signature, gossipErr := s.p2pNode.GossipOut().SignL2Payload(ctx, env, s.p2pSigner)
		err = s.ifCanonical(ctx, header, func() error {
			// Peers would mark the new epoch as ended, so the block goes out without that mark later.
			if gossipErr == nil && endOfSequencing && s.rpc.L1Beacon != nil && s.rpc.L1Beacon.CurrentEpoch() != epoch {
				gossipErr = fmt.Errorf("epoch %d ended before the signer answered", epoch)
			}
			if gossipErr == nil {
				gossipErr = s.p2pNode.GossipOut().PublishSignedL2Payload(ctx, env, signature)
			}
			return nil
		})
		if err != nil {
			// The block was or may have been replaced, so it must not count as built. The retry checks it again.
			s.keepUnpublished(env)
			return s.returnError(c, http.StatusInternalServerError, err)
		}
		if gossipErr != nil {
			log.Warn("Failed to propagate the preconfirmation block to the P2P network, will retry", "error", gossipErr)
			s.keepUnpublished(env)
		} else {
			s.dropUnpublished(header.Hash())
		}
	} else {
		log.Info(
			"P2P network / signer is disabled, skip propagating the preconfirmation block",
			"blockID", header.Number,
			"hash", header.Hash(),
			"mixDigest", common.Bytes2Hex(header.MixDigest[:]),
			"extraData", common.Bytes2Hex(header.Extra),
		)
	}

	if endOfSequencing && s.rpc.L1Beacon != nil {
		s.sequencingEndedForEpochCache.Add(epoch, header.Hash())
		log.Info(
			"End of sequencing block marker created",
			"blockID", header.Number.Uint64(),
			"hash", header.Hash().Hex(),
			"epoch", epoch,
		)
	}

	metrics.DriverL2PreconfBlocksFromRPCGauge.Inc()

	return c.JSON(http.StatusOK, BuildPreconfBlockResponseBody{BlockHeader: header})
}

// HealthCheck is the endpoints for probes.
//
//	@Summary		Get current server health status
//	@ID			   	health-check
//	@Accept			json
//	@Produce		json
//	@Success		200	{object} string
//	@Router			/healthz [get]
func (s *PreconfBlockAPIServer) HealthCheck(c echo.Context) error {
	return c.NoContent(http.StatusOK)
}

type Status struct {
	// @param lookahead the current lookahead information.
	Lookahead *Lookahead `json:"lookahead"`
	// @param totalCached uint64 the total number of cached envelopes after the start of the server.
	TotalCached uint64 `json:"totalCached"`
	// HighestUnsafeL2PayloadBlockID includes fresh broadcasts waiting for a parent.
	HighestUnsafeL2PayloadBlockID uint64 `json:"highestUnsafeL2PayloadBlockID"`
	// @param whether the current epoch has received an end of sequencing block marker
	EndOfSequencingBlockHash string `json:"endOfSequencingBlockHash"`
	// CanShutdown is true when the server is safe to receive SIGTERM, i.e.,
	// not the active or imminent preconfer for the current L1 slot.
	CanShutdown bool `json:"canShutdown"`
}

// GetStatus returns the current status of the preconfirmation block server.
//
//	@Summary		Get current preconfirmation block server status
//	@Accept			json
//	@Produce		json
//	@Success		200	{object} Status
//	@Router			/status [get]
func (s *PreconfBlockAPIServer) GetStatus(c echo.Context) error {
	s.statusMutex.Lock()
	defer s.statusMutex.Unlock()

	now := uint64(time.Now().Unix())
	highest := s.highestUnsafeL2PayloadBlockID
	for _, pending := range s.pendingGossip {
		if pending.expiresAt > now {
			highest = max(highest, pending.blockID)
		}
	}

	var (
		endOfSequencingBlockHash common.Hash
		currentSlot              uint64
	)
	if s.rpc.L1Beacon != nil {
		endOfSequencingBlockHash, _ = s.sequencingEndedForEpochCache.Get(s.rpc.L1Beacon.CurrentEpoch())
		currentSlot = s.rpc.L1Beacon.CurrentSlot()
	}
	canShutdown := s.canShutdownLocked(currentSlot)

	if s.rpc.L1Beacon != nil {
		log.Debug(
			"Get preconfirmation block server status",
			"currOperator", s.lookahead.CurrOperator.Hex(),
			"nextOperator", s.lookahead.NextOperator.Hex(),
			"currRanges", s.lookahead.CurrRanges,
			"nextRanges", s.lookahead.NextRanges,
			"totalCached", s.envelopesCache.getTotalCached(),
			"highestUnsafeL2PayloadBlockID", highest,
			"endOfSequencingBlockHash", endOfSequencingBlockHash.Hex(),
			"currEpoch", s.rpc.L1Beacon.CurrentEpoch(),
			"canShutdown", canShutdown,
		)
	}

	return c.JSON(http.StatusOK, Status{
		Lookahead:                     s.lookahead,
		TotalCached:                   s.envelopesCache.getTotalCached(),
		HighestUnsafeL2PayloadBlockID: highest,
		EndOfSequencingBlockHash:      endOfSequencingBlockHash.Hex(),
		CanShutdown:                   canShutdown,
	})
}

func (s *PreconfBlockAPIServer) returnError(c echo.Context, statusCode int, err error) error {
	log.Error("Preconfirmation block request error", "status", statusCode, "error", err.Error())

	return c.JSON(statusCode, map[string]string{"error": err.Error()})
}
