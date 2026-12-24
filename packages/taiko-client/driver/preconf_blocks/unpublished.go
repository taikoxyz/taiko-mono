package preconfblocks

import (
	"context"
	"fmt"
	"math/big"
	"slices"
	"time"

	"github.com/ethereum-optimism/optimism/op-node/p2p"
	"github.com/ethereum-optimism/optimism/op-service/eth"
	"github.com/ethereum/go-ethereum"
	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/log"
)

// unpublishedRetryInterval defines how often this node tries again to publish the blocks it could not sign.
const unpublishedRetryInterval = 2 * time.Second

// signBlock signs the hash of a block that this node built.
func (s *PreconfBlockAPIServer) signBlock(
	ctx context.Context,
	envelope *eth.ExecutionPayloadEnvelope,
) (*[65]byte, error) {
	signature, err := s.p2pSigner.Sign(
		ctx,
		p2p.SigningDomainBlocksV1,
		s.rpc.L2.ChainID,
		envelope.ExecutionPayload.BlockHash.Bytes(),
	)
	if err != nil {
		return nil, fmt.Errorf("failed to sign payload: %w", err)
	}
	return signature, nil
}

// storeSignature persists the block's signature to its L1 origin, so this node can answer requests for the
// block, and caches the envelope, so orphan handling does not rely on receiving our own gossip. The caller
// holds s.mutex.
func (s *PreconfBlockAPIServer) storeSignature(
	ctx context.Context,
	envelope *eth.ExecutionPayloadEnvelope,
	signature *[65]byte,
) error {
	blockID := new(big.Int).SetUint64(uint64(envelope.ExecutionPayload.BlockNumber))
	if _, err := s.rpc.L2Engine.SetL1OriginSignature(ctx, blockID, *signature); err != nil {
		return fmt.Errorf("failed to update L1 origin signature: %w", err)
	}
	envelope.Signature = signature
	s.tryPutEnvelopeIntoCache(envelope, s.p2pNode.Host().ID())
	return nil
}

// keepUnpublished keeps an inserted block that could not be signed for PublishUnpublishedBlocksLoop. The
// caller holds s.mutex.
func (s *PreconfBlockAPIServer) keepUnpublished(envelope *eth.ExecutionPayloadEnvelope) {
	s.dropUnpublished(envelope.ExecutionPayload.BlockHash)
	// The builder was told that this block failed, and peers mark the epoch in which they receive an end of
	// sequencing block, so a late block never ends the sequencing.
	late := *envelope
	late.EndOfSequencing = nil
	s.unpublished = append(s.unpublished, &late)
}

// dropUnpublished forgets an unpublished block. The caller holds s.mutex.
func (s *PreconfBlockAPIServer) dropUnpublished(hash common.Hash) {
	s.unpublished = slices.DeleteFunc(s.unpublished, func(envelope *eth.ExecutionPayloadEnvelope) bool {
		return envelope.ExecutionPayload.BlockHash == hash
	})
}

// nextUnpublished returns the oldest unpublished block, or nil. It first drops the blocks that must not be
// published any more: those that another block replaced, and those that peers already derive from L1. The
// caller holds s.mutex.
func (s *PreconfBlockAPIServer) nextUnpublished(ctx context.Context) (*eth.ExecutionPayloadEnvelope, error) {
	for len(s.unpublished) > 0 {
		payload := s.unpublished[0].ExecutionPayload
		blockID := uint64(payload.BlockNumber)

		headL1Origin, err := s.rpc.L2.HeadL1Origin(ctx)
		if err != nil && err.Error() != ethereum.NotFound.Error() {
			return nil, fmt.Errorf("failed to fetch head L1 origin: %w", err)
		}
		canonical, err := s.rpc.L2.HeaderByNumber(ctx, new(big.Int).SetUint64(blockID))
		if err != nil && err.Error() != ethereum.NotFound.Error() {
			return nil, fmt.Errorf("failed to fetch canonical header: %w", err)
		}

		derived := headL1Origin != nil && blockID <= headL1Origin.BlockID.Uint64()
		if !derived && canonical != nil && canonical.Hash() == payload.BlockHash {
			return s.unpublished[0], nil
		}

		log.Info("Dropping unpublished preconfirmation block", "blockID", blockID, "hash", payload.BlockHash)
		s.dropUnpublished(payload.BlockHash)
	}
	return nil, nil
}

// PublishUnpublishedBlocksLoop is a goroutine that signs and publishes the blocks that BuildPreconfBlock
// inserted but could not sign. Peers cannot import any later block without them.
func (s *PreconfBlockAPIServer) PublishUnpublishedBlocksLoop(ctx context.Context) {
	ticker := time.NewTicker(unpublishedRetryInterval)
	defer ticker.Stop()

	for {
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
			if err := s.publishUnpublishedBlocks(ctx); err != nil {
				log.Warn("Failed to publish an earlier preconfirmation block, will retry", "error", err)
			}
		}
	}
}

// publishUnpublishedBlocks publishes the unpublished blocks, oldest first, until one fails.
func (s *PreconfBlockAPIServer) publishUnpublishedBlocks(ctx context.Context) error {
	for {
		s.mutex.Lock()
		envelope, err := s.nextUnpublished(ctx)
		s.mutex.Unlock()
		if err != nil || envelope == nil {
			return err
		}

		// The signer is called without the lock, so one that does not answer blocks neither the building nor
		// the import of other blocks.
		if envelope.Signature == nil {
			signature, err := s.signBlock(ctx, envelope)
			if err != nil {
				return err
			}

			s.mutex.Lock()
			next, err := s.nextUnpublished(ctx)
			if err == nil && next == envelope {
				err = s.storeSignature(ctx, envelope, signature)
			}
			s.mutex.Unlock()
			if err != nil {
				return err
			}
			if next != envelope {
				continue
			}
		}

		if err := s.p2pNode.GossipOut().PublishL2Payload(ctx, envelope, s.p2pSigner); err != nil {
			return fmt.Errorf("failed to propagate the preconfirmation block: %w", err)
		}

		payload := envelope.ExecutionPayload
		s.mutex.Lock()
		s.dropUnpublished(payload.BlockHash)
		s.mutex.Unlock()
		log.Info("Published an earlier preconfirmation block", "blockID", payload.BlockNumber, "hash", payload.BlockHash)
	}
}
