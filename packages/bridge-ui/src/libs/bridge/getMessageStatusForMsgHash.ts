import { readContract } from '@wagmi/core';
import type { Hash } from 'viem';

import { bridgeAbi } from '$abi';
import { routingContractsMap } from '$bridgeConfig';
import { ConfigError } from '$libs/error';
import { getLogger } from '$libs/util/logger';
import { config } from '$libs/wagmi';

import { messageHashesTo, messageStruct } from './messageHash';
import type { Message, MessageStatus } from './types';

const log = getLogger('bridge:getMessageStatusForMsgHash');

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
 * The bridges that have answered `getMessageStatus`, as `chainId:address`. Held in this module's
 * memory only, never in storage: it starts empty on every page load and is learned again from the
 * first answer.
 *
 * It decides what a failed `getMessageStatus` read means. Until a bridge has answered once, it may
 * predate the function, and `messageStatus` is then the authoritative read, so any failure falls
 * back to it. Once it has answered, it is taken to have the function for good: the bridge's upgrade
 * check is there to keep it on every later implementation. Its `messageStatus` reads NEW for a
 * message it delivered, so from then on a failure is only a failure.
 */
const bridgesWithGetMessageStatus = new Set<string>();

/** Message hashes already reported as not matching their message: a polled row is read every tick */
const reportedMismatches = new Set<string>();

/**
 * @dev Forgets which bridges have answered `getMessageStatus` and which mismatches were reported.
 *      For tests, which share this module's memory between cases.
 */
export const resetMessageStatusMemory = () => {
  bridgesWithGetMessageStatus.clear();
  reportedMismatches.clear();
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
 *      A bridge that predates `getMessageStatus` cannot answer it, and `messageStatus(msgHash)` is
 *      then the whole answer, as it always was. How such a bridge fails the call differs from one
 *      RPC to the next, so the failure is not interpreted: until a bridge has answered
 *      `getMessageStatus` once, any failure of that read falls back to `messageStatus`, and an RPC
 *      that is really down fails that read too. After its first answer the bridge is known to have
 *      the function, and every failure rejects with no fallback, exactly as a failed
 *      `messageStatus` read does. What a bridge has answered is remembered per chain and bridge
 *      address, in module memory only: see `bridgesWithGetMessageStatus`.
 *
 *      The limit of that: in a page that has not yet had an answer from an upgraded bridge, one
 *      failed `getMessageStatus` read is answered by `messageStatus`, which can read NEW for a
 *      delivered message until the next read succeeds.
 *
 *      A message that does not hash to `msgHash` is never sent to the bridge, which would answer
 *      for a different message. Its status is read from `messageStatus(msgHash)` alone, as it is
 *      for a row with no message. Read that way, any status other than NEW is the message's own,
 *      but NEW only says that nothing is recorded under the hash, which is also true of a message
 *      the bitmap delivered. No claim may be offered on such an answer: `isTransactionProcessable`
 *      is false for a row whose message is not the one its hash belongs to.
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
    throw new ConfigError(
      `No destination bridge configured for the route from chain ${srcChainId} to chain ${destChainId}`,
    );
  }
  const destBridge = { address: destRoute.bridgeAddress, chainId: destChainId };
  const bridgeKey = `${destChainId}:${destBridge.address}`.toLowerCase();

  if (message && !messageHashesTo(message, msgHash)) {
    const reported = msgHash.toLowerCase();
    if (!reportedMismatches.has(reported)) {
      reportedMismatches.add(reported);
      console.warn('Message does not hash to its msgHash, reading its status by hash alone', { msgHash, message });
    }
  } else if (message) {
    try {
      const status = await readContract(config, {
        ...destBridge,
        abi: getMessageStatusAbi,
        functionName: 'getMessageStatus',
        args: [message],
      });
      bridgesWithGetMessageStatus.add(bridgeKey);
      return status;
    } catch (error) {
      if (bridgesWithGetMessageStatus.has(bridgeKey)) throw error;
      // Until the bridge is upgraded this is every read, so it is traced rather than warned about
      log('getMessageStatus failed on a bridge that has not answered it yet, reading messageStatus instead', {
        msgHash,
        destChainId,
        error,
      });
    }
  }

  return readContract(config, {
    ...destBridge,
    abi: bridgeAbi,
    functionName: 'messageStatus',
    args: [msgHash],
  });
};
