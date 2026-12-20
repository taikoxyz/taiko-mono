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
  blockNumber: bigint;
  /** HopProof.blockId: the checkpoint height, or the Etna L2 header timestamp */
  blockId: bigint;
};

export async function getProofTarget(srcChainId: number, destChainId: number): Promise<ProofTarget> {
  if (!isL2Chain(destChainId)) return latestCheckpoint(srcChainId, destChainId);

  const client = getPublicClient(config, { chainId: destChainId });
  if (!client) throw new ClientError('Could not get public client');

  // viem 2.9 leaves the EIP-4788 field out of its Block type, but its formatter passes it through.
  // An Etna header carries its L1 anchor block's state root there; earlier headers carry zero or nothing.
  const head = await client.getBlock();
  const { parentBeaconBlockRoot } = head as typeof head & { parentBeaconBlockRoot?: Hash };
  const hasEtnaLength = size(head.extraData) === 29;
  if (parentBeaconBlockRoot && hexToBigInt(parentBeaconBlockRoot) !== 0n) {
    // [100 | generation (6) | anchor block number (6) | miss bitmap (16)]
    if (!hasEtnaLength || hexToNumber(slice(head.extraData, 0, 1)) !== 100) {
      throw new ProofGenerationError(`Invalid Etna extraData at block ${head.number}`);
    }
    return { kind: 'etna', blockNumber: hexToBigInt(slice(head.extraData, 7, 13)), blockId: head.timestamp };
  }
  if (hasEtnaLength) {
    throw new ProofGenerationError(`Missing or zero Etna parentBeaconBlockRoot at block ${head.number}`);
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
