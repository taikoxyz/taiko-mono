package preconfblocks

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"math/big"
	"slices"
	"time"

	"github.com/ethereum-optimism/optimism/op-node/p2p"
	"github.com/ethereum-optimism/optimism/op-service/eth"
	"github.com/ethereum/go-ethereum"
	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/core/types"
	"github.com/ethereum/go-ethereum/log"
)

// unpublishedRetryInterval defines how often this node tries again to publish the blocks it kept.
const unpublishedRetryInterval = 2 * time.Second

// errBlockReplaced is returned for a block that is not canonical any more once it is signed.
var errBlockReplaced = errors.New("the preconfirmation block was replaced while the signer answered")

// signedMessage is the p2p.Signer of a gossip message that is already signed, so that publishing it does not
// call the real signer.
type signedMessage struct{ signature *[65]byte }

func (m signedMessage) Sign(context.Context, [32]byte, *big.Int, []byte) (*[65]byte, error) {
	return m.signature, nil
}

func (signedMessage) Close() error { return nil }

// sign signs a message about a block that this node built: the block's hash, or the gossip message that
// carries the block.
func (s *PreconfBlockAPIServer) sign(ctx context.Context, message []byte) (*[65]byte, error) {
	signature, err := s.p2pSigner.Sign(ctx, p2p.SigningDomainBlocksV1, s.rpc.L2.ChainID, message)
	if err != nil {
		return nil, fmt.Errorf("failed to sign payload: %w", err)
	}
	return signature, nil
}

// signGossip signs the gossip message that carries a block.
func (s *PreconfBlockAPIServer) signGossip(
	ctx context.Context,
	envelope *eth.ExecutionPayloadEnvelope,
) (*[65]byte, error) {
	var message bytes.Buffer
	if _, err := envelope.MarshalSSZ(&message); err != nil {
		return nil, fmt.Errorf("failed to encode the preconfirmation block: %w", err)
	}
	return s.sign(ctx, message.Bytes())
}

// ifCanonical runs f if the block is still canonical, or returns errBlockReplaced. The blocks derived from L1 are
// inserted without s.mutex, so f runs while no block can be inserted.
func (s *PreconfBlockAPIServer) ifCanonical(ctx context.Context, header *types.Header, f func() error) error {
	return s.chainSyncer.WithoutInsertions(func() error {
		canonical, err := s.rpc.L2.HeaderByNumber(ctx, header.Number)
		if err != nil && err.Error() != ethereum.NotFound.Error() {
			return fmt.Errorf("failed to fetch canonical header: %w", err)
		}
		if canonical == nil || canonical.Hash() != header.Hash() {
			return errBlockReplaced
		}
		return f()
	})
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

// keepUnpublished keeps an inserted block that could not be published for PublishUnpublishedBlocksLoop. The
// caller holds s.mutex.
func (s *PreconfBlockAPIServer) keepUnpublished(envelope *eth.ExecutionPayloadEnvelope) {
	s.dropUnpublished(envelope.ExecutionPayload.BlockHash)
	s.unpublished = append(s.unpublished, envelope)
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

// endsCurrentEpoch tells whether this block ended the sequencing of the current epoch. Peers mark the epoch in
// which they receive an end of sequencing block, so in any other epoch the block must not carry that mark.
func (s *PreconfBlockAPIServer) endsCurrentEpoch(hash common.Hash) bool {
	if s.rpc.L1Beacon == nil {
		return false
	}
	ended, ok := s.sequencingEndedForEpochCache.Get(s.rpc.L1Beacon.CurrentEpoch())
	return ok && ended == hash
}

// PublishUnpublishedBlocksLoop is a goroutine that signs and publishes the blocks that BuildPreconfBlock
// inserted but could not publish. Peers cannot import any later block without them.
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
//
// A block needs two signatures: one of its hash, and then one of the gossip message that carries the first.
// Each pass makes one of them. It calls the signer without the lock, so a signer that does not answer blocks
// neither the building nor the import of other blocks. In the meantime the block can be replaced and the epoch
// can end, so the signature is used only if the block is still the next one to publish, with the same message.
func (s *PreconfBlockAPIServer) publishUnpublishedBlocks(ctx context.Context) error {
	for {
		s.mutex.Lock()
		envelope, err := s.nextUnpublished(ctx)
		s.mutex.Unlock()
		if err != nil || envelope == nil {
			return err
		}

		hash := envelope.ExecutionPayload.BlockHash
		endOfSequencing := s.endsCurrentEpoch(hash)
		late := *envelope
		late.EndOfSequencing = &endOfSequencing

		var signature *[65]byte
		if envelope.Signature == nil {
			signature, err = s.sign(ctx, hash.Bytes())
		} else {
			signature, err = s.signGossip(ctx, &late)
		}
		if err != nil {
			return err
		}

		s.mutex.Lock()
		err = s.chainSyncer.WithoutInsertions(func() error {
			next, err := s.nextUnpublished(ctx)
			if err != nil || next != envelope || s.endsCurrentEpoch(hash) != endOfSequencing {
				return err
			}
			if envelope.Signature == nil {
				return s.storeSignature(ctx, envelope, signature)
			}
			if err := s.p2pNode.GossipOut().PublishL2Payload(ctx, &late, signedMessage{signature}); err != nil {
				return fmt.Errorf("failed to propagate the preconfirmation block: %w", err)
			}
			s.dropUnpublished(hash)
			log.Info(
				"Published an earlier preconfirmation block",
				"blockID", uint64(envelope.ExecutionPayload.BlockNumber),
				"hash", hash,
			)
			return nil
		})
		s.mutex.Unlock()
		if err != nil {
			return err
		}
	}
}
