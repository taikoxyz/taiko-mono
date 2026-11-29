import { readContract } from '@wagmi/core';
import { BaseError, ContractFunctionRevertedError, encodeAbiParameters, getAbiItem, type Hash, keccak256 } from 'viem';

import { bridgeAbi } from '$abi';
import { routingContractsMap } from '$bridgeConfig';
import { ConfigError } from '$libs/error';
import { getLogger } from '$libs/util/logger';
import { config } from '$libs/wagmi';

import { contractAnswered } from './permit/capabilities';
import type { Message, MessageStatus } from './types';

const log = getLogger('bridge:getMessageStatusForMsgHash');

/** The `Message` struct, as the generated ABI declares it for `hashMessage` */
const messageStruct = getAbiItem({ abi: bridgeAbi, name: 'hashMessage' }).inputs[0];

/**
 * Temporary: the generated `bridgeAbi` does not carry `getMessageStatus` until `$abi` is
 * regenerated from a Bridge that has it. Read through `bridgeAbi` and delete this fragment once it
 * does.
 */
const getMessageStatusAbi = [
  {
    type: 'function',
    name: 'getMessageStatus',
    stateMutability: 'view',
    inputs: [messageStruct],
    outputs: [{ name: 'status_', type: 'uint8' }],
  },
] as const;

/**
 * @dev Whether a message is the one a hash was computed from, by the rule of `Bridge.hashMessage`:
 *      `keccak256(abi.encode("TAIKO_MESSAGE", _message))`.
 *
 *      `getMessageStatus` hashes the message it is handed and cannot know which message the caller
 *      means. Asked about a body that is not the one behind `msgHash`, it answers for some other
 *      message: a RETRIABLE or FAILED kept under the real hash is lost, and DONE can come from the
 *      source chain and ID alone. The hash is known here, so the bridge is only asked about a
 *      message that reproduces it. A body that cannot be encoded at all is not that message either.
 *
 * @param message The message a row carries
 * @param msgHash The hash the row is identified by
 * @return matches_ Whether the bridge would compute `msgHash` from `message`
 */
const hashesTo = (message: Message, msgHash: Hash): boolean => {
  try {
    const hash = keccak256(encodeAbiParameters([{ type: 'string' }, messageStruct], ['TAIKO_MESSAGE', message]));
    return hash.toLowerCase() === msgHash.toLowerCase();
  } catch {
    return false;
  }
};

/**
 * @dev Whether a failed read is the bridge reverting with no revert data, which is how a call to a
 *      function it does not have comes back.
 *
 *      A revert the contract raises itself carries data: a custom error's selector, an
 *      `Error(string)`, a panic. That is the bridge refusing the call, not lacking the function,
 *      and it is not what this answers yes to. Neither is anything `contractAnswered` does not
 *      take for the contract's answer in the first place, such as an RPC that could not be
 *      reached. A call that returned no data at all counts as empty, like a revert without data.
 *
 *      The limit: empty revert data does not prove the function is missing. A bare `revert()`, a
 *      `require` without a reason, a call that ran out of gas, and a node or gateway that does not
 *      pass the revert data on all look the same from here. And a node that reports the revert
 *      with `data: null` under code 3 is not seen as a revert at all: viem throws a TypeError of
 *      its own while reading that error, which is left to the caller like any other failure.
 *
 *      Where viem keeps the data depends on the code the node reported the revert under. Under
 *      3 and -32603 it builds a ContractFunctionRevertedError and discards the node's error:
 *      data it could decode is in `data`, and data the ABI cannot name leaves the decoding
 *      failure in `cause`. Under any other code the node's error stays the innermost cause, with
 *      the bytes in its `data`, bare or wrapped in an object.
 *
 * @param error What readContract rejected with
 * @return empty_ Whether the contract answered and sent back no revert data
 */
const revertedWithoutData = (error: unknown): boolean => {
  if (!(error instanceof BaseError) || !contractAnswered(error)) return false;

  const reverted = error.walk((cause) => cause instanceof ContractFunctionRevertedError);
  if (reverted instanceof ContractFunctionRevertedError) {
    return reverted.data === undefined && (reverted as { cause?: unknown }).cause === undefined;
  }

  const innermost: unknown = error.walk();
  const data = typeof innermost === 'object' && innermost !== null ? (innermost as { data?: unknown }).data : undefined;
  const bytes = typeof data === 'object' && data !== null ? (data as { data?: unknown }).data : data;
  return bytes === undefined || bytes === null || bytes === '' || bytes === '0x';
};

/**
 * @dev The status of a message on its destination bridge.
 *
 *      `messageStatus(msgHash)` alone does not say whether a message has been delivered. A bridge
 *      with the processed-ID bitmap writes no `messageStatus` entry for a message `processMessage`
 *      delivers: it sets a bit for the message's source chain and ID instead, and the hash reads
 *      NEW forever. `getMessageStatus(message)` is the bridge's own answer across both records, in
 *      one call, so it is what is asked whenever the row carries the message the hash belongs to.
 *
 *      A bridge that predates `getMessageStatus` reverts the call with no revert data, and
 *      `messageStatus(msgHash)` is then the whole answer, as it always was. That is the only
 *      failure read this way. A revert that carries data is the bridge's own refusal, and an RPC
 *      that could not be reached is no answer at all: both reject here exactly as a failed
 *      `messageStatus` read does, so a delivered message is never offered for claiming because a
 *      read went wrong. See `revertedWithoutData` for what an empty revert cannot tell apart.
 *
 * @param msgHash The message hash
 * @param message The message the row carries. A row without one, or with one that does not hash to
 *                `msgHash`, is answered by `messageStatus` alone
 * @param srcChainId The chain the message was sent from
 * @param destChainId The chain the message is delivered on
 * @return status_ The message status
 */
export const getMessageStatusForMsgHash = async ({
  msgHash,
  message,
  srcChainId,
  destChainId,
}: {
  msgHash: Hash;
  message: Maybe<Message>;
  srcChainId: number;
  destChainId: number;
}): Promise<MessageStatus> => {
  // Gets the status of the message from the destination bridge contract
  const destRoute = routingContractsMap[destChainId]?.[srcChainId];
  if (!destRoute) {
    throw new ConfigError(`No bridge route configured from chain ${destChainId} to chain ${srcChainId}`);
  }
  const destBridge = { address: destRoute.bridgeAddress, chainId: destChainId };

  if (message && !hashesTo(message, msgHash)) {
    console.warn('Message does not hash to its msgHash, reading its status by hash alone', { msgHash, message });
  } else if (message) {
    try {
      return await readContract(config, {
        ...destBridge,
        abi: getMessageStatusAbi,
        functionName: 'getMessageStatus',
        args: [message],
      });
    } catch (error) {
      if (!revertedWithoutData(error)) throw error;
      // Until the bridge is upgraded this is every read, so it is traced rather than warned about
      log('getMessageStatus reverted without data, reading messageStatus instead', { msgHash, destChainId, error });
    }
  }

  return readContract(config, {
    ...destBridge,
    abi: bridgeAbi,
    functionName: 'messageStatus',
    args: [msgHash],
  });
};
