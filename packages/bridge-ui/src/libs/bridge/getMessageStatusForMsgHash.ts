import { readContract } from '@wagmi/core';
import { encodeAbiParameters, getAbiItem, type Hash, keccak256 } from 'viem';

import { bridgeAbi } from '$abi';
import { routingContractsMap } from '$bridgeConfig';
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
 * @dev The status of a message on its destination bridge.
 *
 *      `messageStatus(msgHash)` alone does not say whether a message has been delivered. A bridge
 *      with the processed-ID bitmap writes no `messageStatus` entry for a message `processMessage`
 *      delivers: it sets a bit for the message's source chain and ID instead, and the hash reads
 *      NEW forever. `getMessageStatus(message)` is the bridge's own answer across both records, in
 *      one call, so it is what is asked whenever the row carries the message the hash belongs to.
 *
 *      A bridge that predates `getMessageStatus` reverts the call, and `messageStatus(msgHash)` is
 *      then the whole answer, as it always was. Only the contract refusing the call is read that
 *      way: an RPC that could not be reached rejects here exactly as a failed `messageStatus` read
 *      does, so a delivered message is never offered for claiming because a read went missing.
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
  const destBridge = {
    address: routingContractsMap[destChainId][srcChainId].bridgeAddress,
    chainId: destChainId,
  };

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
      if (!contractAnswered(error)) throw error;
      // Until the bridge is upgraded this is every read, so it is traced rather than warned about
      log('getMessageStatus reverted, reading messageStatus instead', { msgHash, destChainId, error });
    }
  }

  return readContract(config, {
    ...destBridge,
    abi: bridgeAbi,
    functionName: 'messageStatus',
    args: [msgHash],
  });
};
