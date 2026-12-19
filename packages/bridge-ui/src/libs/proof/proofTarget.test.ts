import { getPublicClient, readContract } from '@wagmi/core';

import { signalServiceAbi } from '$abi';
import { routingContractsMap } from '$bridgeConfig';
import { BlockNotSyncedError, ClientError } from '$libs/error';
import { getProofTarget } from '$libs/proof/proofTarget';
import { config } from '$libs/wagmi';
import { BLOCK_NUMBER_1, L1_CHAIN_ID, L2_CHAIN_ID } from '$mocks';

vi.mock('@wagmi/core');
vi.mock('$customToken');
vi.mock('$libs/chain', async (importOriginal) => {
  const actual = await importOriginal<typeof import('$libs/chain')>();
  return {
    ...actual,
    isL2Chain: (chainId: number) => chainId === 2, // L2_CHAIN_ID
  };
});

describe('getProofTarget()', () => {
  afterEach(() => {
    vi.mocked(getPublicClient).mockReset();
    vi.mocked(readContract).mockReset();
  });

  describe('destination L1', () => {
    it('targets the latest CheckpointSaved block', async () => {
      // Given
      const mockClient = {
        getBlockNumber: vi.fn().mockResolvedValue(100000n),
        getContractEvents: vi.fn().mockResolvedValue([{ args: { blockNumber: BLOCK_NUMBER_1 } }]),
      };
      vi.mocked(getPublicClient).mockReturnValue(mockClient as unknown as ReturnType<typeof getPublicClient>);

      // When
      const target = await getProofTarget(L2_CHAIN_ID, L1_CHAIN_ID);

      // Then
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
      // Given
      const mockClient = {
        getBlockNumber: vi.fn().mockResolvedValue(100000n),
        getContractEvents: vi.fn().mockResolvedValue([]),
      };
      vi.mocked(getPublicClient).mockReturnValue(mockClient as unknown as ReturnType<typeof getPublicClient>);

      // When / Then
      await expect(getProofTarget(L2_CHAIN_ID, L1_CHAIN_ID)).rejects.toThrow(BlockNotSyncedError);
    });

    it('throws ClientError when there is no client for the destination', async () => {
      // Given
      vi.mocked(getPublicClient).mockReturnValue(null as unknown as ReturnType<typeof getPublicClient>);

      // When / Then
      await expect(getProofTarget(L2_CHAIN_ID, L1_CHAIN_ID)).rejects.toThrow(ClientError);
    });
  });

  describe('destination L2', () => {
    it('targets the anchor block the destination has reached', async () => {
      // Given
      vi.mocked(readContract).mockResolvedValueOnce({ anchorBlockNumber: BLOCK_NUMBER_1 });

      // When
      const target = await getProofTarget(L1_CHAIN_ID, L2_CHAIN_ID);

      // Then
      expect(target).toEqual({ kind: 'checkpoint', blockNumber: BLOCK_NUMBER_1, blockId: BLOCK_NUMBER_1 });
      expect(readContract).toHaveBeenCalledWith(config, {
        address: routingContractsMap[L2_CHAIN_ID][L1_CHAIN_ID].anchorForkRouter,
        abi: expect.any(Array),
        functionName: 'getBlockState',
        chainId: L2_CHAIN_ID,
      });
    });
  });
});
