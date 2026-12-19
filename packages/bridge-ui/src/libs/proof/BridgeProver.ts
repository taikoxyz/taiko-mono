import { getPublicClient, readContract } from '@wagmi/core';
import {
  type Address,
  BlockNotFoundError,
  encodeAbiParameters,
  encodeFunctionData,
  encodePacked,
  type Hash,
  type Hex,
  hexToBigInt,
  keccak256,
  numberToHex,
} from 'viem';

import { signalServiceAbi } from '$abi';
import { routingContractsMap } from '$bridgeConfig';
import { type BridgeTransaction, MessageStatus } from '$libs/bridge';
import { BlockNotSyncedError, ClientError, ProofGenerationError, WrongBridgeConfigError } from '$libs/error';
import { getLogger } from '$libs/util/logger';
import { config } from '$libs/wagmi';

import { anchorGetBlockStateAbi, signalServiceGetStateRootAbi } from './constants';
import { getProofTarget, type ProofTarget } from './proofTarget';
import { CacheOption, type ClientWithEthGetProofRequest, type GetProofArgs, type HopProof } from './types';

const log = getLogger('proof:Prover');

export class BridgeProver {
  async getSignalSlot(chainId: number, contractAddress: Address, msgHash: Hex) {
    return keccak256(
      encodePacked(['string', 'uint64', 'address', 'bytes32'], ['SIGNAL', BigInt(chainId), contractAddress, msgHash]),
    );
  }

  async getSignalForFailedMessage(msgHash: Hash): Promise<Hash> {
    const resultBigInt = BigInt(msgHash) ^ BigInt(MessageStatus.FAILED);
    return ('0x' + resultBigInt.toString(16).padStart(64, '0')) as Hash;
  }

  async getEncodedSignalProof({ bridgeTx }: { bridgeTx: BridgeTransaction }) {
    const { blockNumber, message, msgHash } = bridgeTx;
    if (!message) throw new ProofGenerationError('Message is not defined');
    if (!blockNumber) throw new ProofGenerationError('Block number is not defined');

    const srcChainId = Number(message.srcChainId);
    const destChainId = Number(message.destChainId);
    const target = await getProofTarget(srcChainId, destChainId);
    log('proof target', target);

    if (target.blockNumber < hexToBigInt(blockNumber)) {
      throw new BlockNotSyncedError('block is not synced yet');
    }

    return this.proveSignal({ srcChainId, destChainId, signal: msgHash, target });
  }

  async getEncodedSignalProofForRecall({ bridgeTx }: { bridgeTx: BridgeTransaction }) {
    const { message, msgHash } = bridgeTx;
    if (!message) throw new ProofGenerationError('Message is not defined');

    const { srcChainId, destChainId } = message;
    // bridgeTx.blockNumber is a source-chain height, while the FAILED signal proven here lives on
    // the destination chain at an unknown block, so there is no block number to gate on: comparing
    // the two chains' heights can permanently block a legitimate recall. getProof() below still
    // rejects the proof while the signal is absent from the synced destination state.
    const target = await getProofTarget(Number(destChainId), Number(srcChainId));

    return this.proveSignal({
      srcChainId: Number(destChainId),
      destChainId: Number(srcChainId),
      signal: await this.getSignalForFailedMessage(msgHash),
      target,
    });
  }

  /**
   * @param srcChainId The chain that holds the signal
   * @param destChainId The chain that verifies the proof
   */
  private async proveSignal({
    srcChainId,
    destChainId,
    signal,
    target,
  }: {
    srcChainId: number;
    destChainId: number;
    signal: Hash;
    target: ProofTarget;
  }): Promise<Hex> {
    const rootHash = await this.getDestinationRoot(srcChainId, destChainId, target);

    const srcClient = getPublicClient(config, { chainId: srcChainId });
    if (!srcClient) throw new ClientError('Could not get public client');

    const block = await srcClient.getBlock({ blockNumber: target.blockNumber });
    if (!block?.hash || block.number === null) {
      throw new BlockNotFoundError({ blockNumber: target.blockNumber });
    }
    if (block.stateRoot !== rootHash) {
      throw new ProofGenerationError(
        `State root mismatch: destination has ${rootHash} but source block ${target.blockNumber} has ${block.stateRoot}`,
      );
    }

    const { bridgeAddress, signalServiceAddress } = routingContractsMap[srcChainId][destChainId];
    const ethProof = await this.getProof({
      chainId: BigInt(srcChainId),
      blockNumber: target.blockNumber,
      key: await this.getSignalSlot(srcChainId, bridgeAddress, signal),
      signalServiceAddress,
    });

    const encodedProof = this.encodeHopProofs([
      {
        chainId: BigInt(destChainId),
        blockId: target.blockId,
        rootHash,
        cacheOption: CacheOption.CACHE_NOTHING,
        accountProof: ethProof.accountProof,
        storageProof: ethProof.storageProof[0].proof,
      },
    ]);

    await this.verifyProofPreFlight({ srcChainId, destChainId, msgHash: signal, encodedProof });

    return encodedProof;
  }

  /** The source state root the destination chain verifies a proof at `target` against */
  private async getDestinationRoot(srcChainId: number, destChainId: number, target: ProofTarget): Promise<Hash> {
    const destSignalService = routingContractsMap[destChainId][srcChainId].signalServiceAddress;

    try {
      // getCheckpoint reads checkpoints alone, so it cannot resolve an Etna timestamp id
      if (target.kind === 'etna') {
        return await readContract(config, {
          address: destSignalService,
          abi: signalServiceGetStateRootAbi,
          functionName: 'getStateRoot',
          args: [target.blockId],
          chainId: destChainId,
        });
      }

      const checkpoint = await readContract(config, {
        address: destSignalService,
        abi: signalServiceAbi,
        functionName: 'getCheckpoint',
        args: [Number(target.blockId)],
        chainId: destChainId,
      });
      return checkpoint.stateRoot;
    } catch (error) {
      log('Destination root NOT found', { target, error });

      // Diagnostic: an anchor that keeps its checkpoints in a contract other than the configured
      // SignalService is a deployment mismatch no later checkpoint can cure. It gets its own class
      // so the dialogs do not report it as the transient "cannot prove this yet" thrown below
      const anchorAddress = routingContractsMap[destChainId][srcChainId].anchorForkRouter;
      if (anchorAddress) {
        const checkpointStore = await readContract(config, {
          address: anchorAddress,
          abi: anchorGetBlockStateAbi,
          functionName: 'checkpointStore',
          chainId: destChainId,
        }).catch(() => undefined);
        if (checkpointStore && checkpointStore.toLowerCase() !== destSignalService.toLowerCase()) {
          throw new WrongBridgeConfigError(
            `Anchor's checkpointStore (${checkpointStore}) does NOT match SignalService (${destSignalService})`,
          );
        }
      }

      throw new ProofGenerationError(
        `No state root found on SignalService (${destSignalService}) for block id ${target.blockId}`,
      );
    }
  }

  encodeHopProofs = (hopProofs: HopProof[]) => {
    const params = [
      {
        type: 'tuple[]',
        name: 'hops',
        components: [
          { name: 'chainId', type: 'uint64' },
          { name: 'blockId', type: 'uint64' },
          { name: 'rootHash', type: 'bytes32' },
          { name: 'cacheOption', type: 'uint8' },
          { name: 'accountProof', type: 'bytes[]' },
          { name: 'storageProof', type: 'bytes[]' },
        ],
      },
    ];

    const values = hopProofs.map((hp) => [
      hp.chainId,
      hp.blockId,
      hp.rootHash,
      hp.cacheOption,
      hp.accountProof,
      hp.storageProof,
    ]);

    return encodeAbiParameters(params, [values]);
  };

  async getProof(args: GetProofArgs) {
    const { chainId, blockNumber, key, signalServiceAddress } = args;

    const client = getPublicClient(config, { chainId: Number(chainId) });
    if (!client) throw new ClientError('Could not get public client');

    const ethProof = await (client as ClientWithEthGetProofRequest).request({
      method: 'eth_getProof',
      params: [signalServiceAddress, [key], numberToHex(blockNumber)],
    });

    // Compared as a number, not as the string `0x0`: a node that answers `0x00` or a
    // zero-padded word for an empty slot was slipping past a text comparison, and an empty
    // storageProof array threw a TypeError on the index instead of the error this is for
    const [slot] = ethProof.storageProof ?? [];
    if (!slot || hexToBigInt(slot.value) === 0n) {
      throw new ProofGenerationError('proof will not be valid, expected storageProof to not be 0');
    }

    return ethProof;
  }

  async verifyProofPreFlight({
    srcChainId,
    destChainId,
    msgHash,
    encodedProof,
  }: {
    srcChainId: number;
    destChainId: number;
    msgHash: Hash;
    encodedProof: Hex;
  }) {
    const destSignalService = routingContractsMap[destChainId][srcChainId].signalServiceAddress;
    const bridgeAddress = routingContractsMap[srcChainId][destChainId].bridgeAddress;

    try {
      const client = getPublicClient(config, { chainId: destChainId });
      if (!client) return;

      await client.call({
        to: destSignalService,
        data: encodeFunctionData({
          abi: signalServiceAbi,
          functionName: 'verifySignalReceived',
          args: [BigInt(srcChainId), bridgeAddress, msgHash, encodedProof],
        }),
      });
      log('Pre-flight: verifySignalReceived succeeded');
    } catch (error) {
      log('Pre-flight: verifySignalReceived failed (non-blocking)', error);
    }
  }
}
