import { readContract } from '@wagmi/core';
import { getAbiItem, type Hash } from 'viem';

import { bridgeAbi } from '$abi';
import { routingContractsMap } from '$bridgeConfig';
import { config } from '$libs/wagmi';

import { contractAnswered } from './permit/capabilities';
import type { Message, MessageStatus } from './types';

/**
 * Temporary: the generated `bridgeAbi` does not carry `getMessageStatus` until `$abi` is
 * regenerated from a Bridge that has it. Read through `bridgeAbi` and delete this fragment once it
 * does. Its one argument is the `Message` struct, taken here from `hashMessage`, which the
 * generated ABI already declares with it.
 */
const getMessageStatusAbi = [
  {
    type: 'function',
    name: 'getMessageStatus',
    stateMutability: 'view',
    inputs: getAbiItem({ abi: bridgeAbi, name: 'hashMessage' }).inputs,
    outputs: [{ name: 'status_', type: 'uint8' }],
  },
] as const;

/**
 * @dev The status of a message on its destination bridge.
 *
 *      `messageStatus(msgHash)` alone does not say whether a message has been delivered. A bridge
 *      with the processed-ID bitmap writes no `messageStatus` entry for a message `processMessage`
 *      delivers: it sets a bit for the message's source chain and ID instead, and the hash reads
 *      NEW forever. `getMessageStatus(message)` is the bridge's own answer across both records, in
 *      one call, so it is what is asked whenever the row carries the message.
 *
 *      A bridge that predates `getMessageStatus` reverts the call, and `messageStatus(msgHash)` is
 *      then the whole answer, as it always was. Only the contract refusing the call is read that
 *      way: an RPC that could not be reached rejects here exactly as a failed `messageStatus` read
 *      does, so a delivered message is never offered for claiming because a read went missing.
 *
 * @param msgHash The message hash
 * @param message The message the hash belongs to. The bridge hashes the message it is given, so
 *                this must be that message; without one, `messageStatus` is all there is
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

  if (message) {
    try {
      return await readContract(config, {
        ...destBridge,
        abi: getMessageStatusAbi,
        functionName: 'getMessageStatus',
        args: [message],
      });
    } catch (error) {
      if (!contractAnswered(error)) throw error;
    }
  }

  return readContract(config, {
    ...destBridge,
    abi: bridgeAbi,
    functionName: 'messageStatus',
    args: [msgHash],
  });
};
