import { getPublicClient, readContract } from '@wagmi/core';
import { concat, type Hex, numberToHex, zeroHash } from 'viem';

import { signalServiceAbi } from '$abi';
import { routingContractsMap } from '$bridgeConfig';
import { BlockNotSyncedError, ClientError, ProofGenerationError } from '$libs/error';
import { getProofTarget } from '$libs/proof/proofTarget';
import { config } from '$libs/wagmi';
import { BLOCK_NUMBER_1, L1_CHAIN_ID, L2_CHAIN_ID } from '$mocks';

vi.mock('@wagmi/core');
vi.mock('$customToken');
vi.mock('$libs/chain', async (importOriginal) => {
  const actual = await importOriginal<typeof import('$libs/chain')>();
  return {
    ...actual,
    isL2Chain: (chainId: number) => chainId === 2,
  };
});

describe('getProofTarget()', () => {
  afterEach(() => {
    vi.mocked(getPublicClient).mockReset();
    vi.mocked(readContract).mockReset();
  });

  describe('destination L1', () => {
    it('targets the latest CheckpointSaved block', async () => {
      const mockClient = {
        getBlockNumber: vi.fn().mockResolvedValue(100000n),
        getContractEvents: vi.fn().mockResolvedValue([{ args: { blockNumber: BLOCK_NUMBER_1 } }]),
      };
      vi.mocked(getPublicClient).mockReturnValue(mockClient as unknown as ReturnType<typeof getPublicClient>);

      const target = await getProofTarget(L2_CHAIN_ID, L1_CHAIN_ID);

      expect(target).toEqual({ kind: 'checkpoint', blockNumber: BLOCK_NUMBER_1, blockId: BLOCK_NUMBER_1 });
      expect(mockClient.getContractEvents).toHaveBeenCalledWith({
        address: routingContractsMap[L1_CHAIN_ID][L2_CHAIN_ID].signalServiceAddress,
        abi: signalServiceAbi,
        eventName: 'CheckpointSaved',
        fromBlock: expect.any(BigInt),
        toBlock: 100000n,
      });
    });

    it('throws BlockNotSyncedError when no checkpoints are found', async () => {
      const mockClient = {
        getBlockNumber: vi.fn().mockResolvedValue(100000n),
        getContractEvents: vi.fn().mockResolvedValue([]),
      };
      vi.mocked(getPublicClient).mockReturnValue(mockClient as unknown as ReturnType<typeof getPublicClient>);

      await expect(getProofTarget(L2_CHAIN_ID, L1_CHAIN_ID)).rejects.toThrow(BlockNotSyncedError);
    });

    it('throws ClientError when there is no client for the destination', async () => {
      vi.mocked(getPublicClient).mockReturnValue(null as unknown as ReturnType<typeof getPublicClient>);

      await expect(getProofTarget(L2_CHAIN_ID, L1_CHAIN_ID)).rejects.toThrow(ClientError);
    });
  });

  describe('destination L2', () => {
    const UNZEN_EXTRA_DATA = '0x6400000000dde0';
    const ETNA_EXTRA_DATA = concat([
      numberToHex(100, { size: 1 }),
      numberToHex(3, { size: 6 }),
      numberToHex(24_123_456, { size: 6 }),
      numberToHex(2n ** 128n - 1n, { size: 16 }),
    ]);
    const L1_STATE_ROOT = '0x7d4b5c2a1e6f0938b2c4d6e8f0a1b3c5d7e9f1a3b5c7d9e1f3a5b7c9d1e3f5a7';
    const HEAD_TIMESTAMP = 1_797_640_000n;

    const destinationHead = (head: { extraData: Hex; parentBeaconBlockRoot?: Hex }) => {
      const mockClient = {
        getBlock: vi.fn().mockResolvedValue({ number: 1_234_567n, timestamp: HEAD_TIMESTAMP, ...head }),
      };
      vi.mocked(getPublicClient).mockReturnValue(mockClient as unknown as ReturnType<typeof getPublicClient>);
    };

    it('targets the anchor block of an Unzen head, whose beacon root is zero', async () => {
      destinationHead({ extraData: UNZEN_EXTRA_DATA, parentBeaconBlockRoot: zeroHash });
      vi.mocked(readContract).mockResolvedValueOnce({ anchorBlockNumber: BLOCK_NUMBER_1 });

      const target = await getProofTarget(L1_CHAIN_ID, L2_CHAIN_ID);

      expect(target).toEqual({ kind: 'checkpoint', blockNumber: BLOCK_NUMBER_1, blockId: BLOCK_NUMBER_1 });
      expect(readContract).toHaveBeenCalledWith(config, {
        address: routingContractsMap[L2_CHAIN_ID][L1_CHAIN_ID].anchorForkRouter,
        abi: expect.any(Array),
        functionName: 'getBlockState',
        chainId: L2_CHAIN_ID,
      });
    });

    it('targets the anchor block when the head carries no beacon root field', async () => {
      destinationHead({ extraData: UNZEN_EXTRA_DATA });
      vi.mocked(readContract).mockResolvedValueOnce({ anchorBlockNumber: BLOCK_NUMBER_1 });

      const target = await getProofTarget(L1_CHAIN_ID, L2_CHAIN_ID);

      expect(target).toEqual({ kind: 'checkpoint', blockNumber: BLOCK_NUMBER_1, blockId: BLOCK_NUMBER_1 });
    });

    it('targets the Etna anchor block from extraData and the head timestamp, without reading the Anchor', async () => {
      destinationHead({ extraData: ETNA_EXTRA_DATA, parentBeaconBlockRoot: L1_STATE_ROOT });

      const target = await getProofTarget(L1_CHAIN_ID, L2_CHAIN_ID);

      expect(target).toEqual({ kind: 'etna', blockNumber: 24_123_456n, blockId: HEAD_TIMESTAMP });
      expect(readContract).not.toHaveBeenCalled();
    });

    it.each([undefined, zeroHash])('rejects Etna extraData with beacon root %s', async (parentBeaconBlockRoot) => {
      destinationHead({ extraData: ETNA_EXTRA_DATA, parentBeaconBlockRoot });
      vi.mocked(readContract).mockResolvedValueOnce({ anchorBlockNumber: BLOCK_NUMBER_1 });

      await expect(getProofTarget(L1_CHAIN_ID, L2_CHAIN_ID)).rejects.toThrow(ProofGenerationError);
      expect(readContract).not.toHaveBeenCalled();
    });

    it.each<[string, Hex]>([
      ['an Unzen length', UNZEN_EXTRA_DATA],
      ['a first byte other than 100', `0x65${ETNA_EXTRA_DATA.slice(4)}`],
    ])('throws ProofGenerationError for an Etna head whose extraData has %s', async (_, extraData) => {
      destinationHead({ extraData, parentBeaconBlockRoot: L1_STATE_ROOT });

      await expect(getProofTarget(L1_CHAIN_ID, L2_CHAIN_ID)).rejects.toThrow(ProofGenerationError);
    });
  });
});
