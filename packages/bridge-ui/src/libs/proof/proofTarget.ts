import { getPublicClient, readContract } from '@wagmi/core';
import { type Hash, hexToBigInt, hexToNumber, size, slice } from 'viem';

import { signalServiceAbi } from '$abi';
import { routingContractsMap } from '$bridgeConfig';
import { isL2Chain } from '$libs/chain';
import { BlockNotSyncedError, ClientError, ProofGenerationError } from '$libs/error';
import { config } from '$libs/wagmi';

import { anchorGetBlockStateAbi, MAX_CHECKPOINT_SEARCH_BLOCKS } from './constants';

export type ProofTarget = {
  kind: 'checkpoint' | 'etna';
  /** The source block whose state the proof opens, the eth_getProof height */
  blockNumber: bigint;
  /** HopProof.blockId: the checkpoint height, or the Etna L2 header timestamp */
  blockId: bigint;
};

/**
 * The latest source state the destination chain can verify a signal proof against.
 *
 * @param srcChainId The chain that holds the signal
 * @param destChainId The chain that verifies it
 */
export async function getProofTarget(srcChainId: number, destChainId: number): Promise<ProofTarget> {
  if (!isL2Chain(destChainId)) return latestCheckpoint(srcChainId, destChainId);

  const client = getPublicClient(config, { chainId: destChainId });
  if (!client) throw new ClientError('Could not get public client');

  // viem 2.9 leaves the EIP-4788 field out of its Block type, but its formatter passes it through.
  // An Etna header carries its L1 anchor block's state root there; every earlier header has zero.
  const head = await client.getBlock();
  const { parentBeaconBlockRoot } = head as typeof head & { parentBeaconBlockRoot?: Hash };
  if (parentBeaconBlockRoot && hexToBigInt(parentBeaconBlockRoot) !== 0n) {
    // [100 | generation (6) | anchor block number (6) | miss bitmap (16)]
    if (size(head.extraData) !== 29 || hexToNumber(slice(head.extraData, 0, 1)) !== 100) {
      throw new ProofGenerationError(`Invalid Etna extraData at block ${head.number}`);
    }
    // The destination stored this head's root under its timestamp, which getStateRoot resolves
    return { kind: 'etna', blockNumber: hexToBigInt(slice(head.extraData, 7, 13)), blockId: head.timestamp };
  }

  const anchorAddress = routingContractsMap[destChainId][srcChainId].anchorForkRouter;
  if (!anchorAddress) throw new ClientError('No anchor address configured for this route');

  const blockState = await readContract(config, {
    address: anchorAddress,
    abi: anchorGetBlockStateAbi,
    functionName: 'getBlockState',
    chainId: destChainId,
  });
  const blockNumber = BigInt(blockState.anchorBlockNumber);
  return { kind: 'checkpoint', blockNumber, blockId: blockNumber };
}

async function latestCheckpoint(srcChainId: number, destChainId: number): Promise<ProofTarget> {
  const signalService = routingContractsMap[destChainId][srcChainId].signalServiceAddress;
  const client = getPublicClient(config, { chainId: destChainId });
  if (!client) throw new ClientError('Could not get public client');

  const currentBlock = await client.getBlockNumber();
  const fromBlock = currentBlock > MAX_CHECKPOINT_SEARCH_BLOCKS ? currentBlock - MAX_CHECKPOINT_SEARCH_BLOCKS : 0n;
  const logs = await client.getContractEvents({
    address: signalService,
    abi: signalServiceAbi,
    eventName: 'CheckpointSaved',
    fromBlock,
    toBlock: currentBlock,
  });

  if (logs.length === 0) throw new BlockNotSyncedError('No checkpoints found');
  const blockNumber = BigInt(logs[logs.length - 1].args.blockNumber!);
  return { kind: 'checkpoint', blockNumber, blockId: blockNumber };
}
