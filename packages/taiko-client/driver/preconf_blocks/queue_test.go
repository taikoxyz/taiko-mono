package preconfblocks

import (
	"github.com/ethereum-optimism/optimism/op-service/eth"
	"github.com/ethereum/go-ethereum/common"

	"github.com/taikoxyz/taiko-mono/packages/taiko-client/internal/testutils"
	"github.com/taikoxyz/taiko-mono/packages/taiko-client/pkg/preconf"
)

func (s *PreconfBlockAPIServerTestSuite) TestCacheGet() {
	cache := newEnvelopeQueue()
	s.Nil(cache.get(uint64(testutils.RandomPort()), testutils.RandomHash()))
	s.False(cache.hasExact(uint64(testutils.RandomPort()), testutils.RandomHash()))

	payload := &preconf.Envelope{
		Payload: &eth.ExecutionPayload{
			BlockNumber: eth.Uint64Quantity(uint64(testutils.RandomPort())),
			BlockHash:   testutils.RandomHash(),
		},
		HeaderDifficulty: common.Big1,
	}
	cache.put(payload)
	payloadCached := cache.get(uint64(payload.Payload.BlockNumber), payload.Payload.BlockHash)
	s.Equal(payload, payloadCached)
	s.True(cache.hasExact(uint64(payload.Payload.BlockNumber), payload.Payload.BlockHash))
	// Another envelope at the same height does not hide this one.
	fork := &preconf.Envelope{Payload: &eth.ExecutionPayload{BlockNumber: payload.Payload.BlockNumber}}
	cache.put(fork)
	s.Equal(payload, cache.get(uint64(payload.Payload.BlockNumber), payload.Payload.BlockHash))
}

func (s *PreconfBlockAPIServerTestSuite) TestCacheGetLongestChildren() {
	cache := newEnvelopeQueue()
	currentPayload := &preconf.Envelope{
		Payload: &eth.ExecutionPayload{
			BlockNumber: eth.Uint64Quantity(uint64(testutils.RandomPort())),
			BlockHash:   testutils.RandomHash(),
		},
		HeaderDifficulty: common.Big1,
	}

	createFork := func(currentPayload *preconf.Envelope, len int) []*preconf.Envelope {
		payloads := make([]*preconf.Envelope, len)
		parent := currentPayload
		for i := 0; i < len; i++ {
			payload := &preconf.Envelope{
				Payload: &eth.ExecutionPayload{
					BlockNumber: eth.Uint64Quantity(uint64(currentPayload.Payload.BlockNumber) + uint64(i+1)),
					BlockHash:   testutils.RandomHash(),
					ParentHash:  parent.Payload.BlockHash,
				},
				HeaderDifficulty: common.Big1,
			}
			payloads[i] = payload
			parent = payload
			cache.put(payload)
		}
		return payloads
	}

	// The longest fork is neither the first nor the last one cached.
	createFork(currentPayload, 5)
	longest := createFork(currentPayload, 8)
	createFork(currentPayload, 6)

	// Search for the longest fork
	longestFork := cache.getChildren(uint64(currentPayload.Payload.BlockNumber), currentPayload.Payload.BlockHash)
	s.Equal(longest, longestFork)
}

func (s *PreconfBlockAPIServerTestSuite) TestCacheRemove() {
	cache := newEnvelopeQueue()

	envelopes := make([]*preconf.Envelope, 3)
	for i := range envelopes {
		envelopes[i] = &preconf.Envelope{
			Payload: &eth.ExecutionPayload{
				BlockNumber: eth.Uint64Quantity(uint64(i + 1)),
				BlockHash:   testutils.RandomHash(),
			},
		}
		cache.put(envelopes[i])
	}

	cache.remove(uint64(envelopes[1].Payload.BlockNumber), envelopes[1].Payload.BlockHash)
	s.False(cache.hasExact(uint64(envelopes[1].Payload.BlockNumber), envelopes[1].Payload.BlockHash))
	s.True(cache.hasExact(uint64(envelopes[0].Payload.BlockNumber), envelopes[0].Payload.BlockHash))
	s.True(cache.hasExact(uint64(envelopes[2].Payload.BlockNumber), envelopes[2].Payload.BlockHash))
	s.Equal(envelopes[2], cache.getLatestEnvelope())

	// Removing an envelope that is not cached leaves the queue unchanged.
	cache.remove(uint64(envelopes[1].Payload.BlockNumber), envelopes[1].Payload.BlockHash)
	s.True(cache.hasExact(uint64(envelopes[0].Payload.BlockNumber), envelopes[0].Payload.BlockHash))
	s.True(cache.hasExact(uint64(envelopes[2].Payload.BlockNumber), envelopes[2].Payload.BlockHash))
}
