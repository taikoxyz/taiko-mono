import { encodeAbiParameters, getAbiItem, type Hash, keccak256 } from 'viem';

import { bridgeAbi } from '$abi';

import type { Message } from './types';

/** The `Message` struct, as the generated ABI declares it for `hashMessage` */
export const messageStruct = getAbiItem({ abi: bridgeAbi, name: 'hashMessage' }).inputs[0];

/**
 * @dev Whether a message is the one a hash was computed from, by the rule of `Bridge.hashMessage`:
 *      `keccak256(abi.encode("TAIKO_MESSAGE", _message))`.
 *
 *      The bridge identifies a message by that hash and by nothing else. Every call that takes the
 *      message itself, `getMessageStatus` and `processMessage` alike, hashes what it is handed and
 *      cannot know which message the caller means. A row whose body is not the message behind its
 *      `msgHash` therefore cannot be asked about by message, and cannot be claimed either: the
 *      bridge would look for a message nobody sent. A body that cannot be encoded at all is not
 *      that message either.
 *
 * @param message The message a row carries
 * @param msgHash The hash the row is identified by
 * @return matches_ Whether the bridge would compute `msgHash` from `message`
 */
export const messageHashesTo = (message: Message, msgHash: Hash): boolean => {
  try {
    const hash = keccak256(encodeAbiParameters([{ type: 'string' }, messageStruct], ['TAIKO_MESSAGE', message]));
    return hash.toLowerCase() === msgHash.toLowerCase();
  } catch {
    return false;
  }
};
