import { type Address, encodeEventTopics, isAddress, isAddressEqual } from 'viem';

import { erc20VaultAbi } from '$abi';

/** What a bridged ERC20 transfer is known by in the vault's TokenSent log */
export type ERC20Transfer = { vault: Address; from: Address; to: Address };

/**
 * @dev Whether logs carry the vault's TokenSent event for this transfer.
 *
 *      The log is the proof of a transfer, not a receipt's status: a reverted call leaves no
 *      logs, and an EIP-8141 batch that fails discards the logs of its frames, while a frame
 *      transaction has no status of its own. Logs come from a wallet or a node, so anything
 *      that is not shaped like a log is skipped rather than trusted or thrown on.
 *
 * @param logs The logs of one receipt
 * @param transfer The vault, sender and recipient of the transfer
 * @return found_ Whether the transfer's log is among them
 */
export function hasTokenSentLog(logs: unknown, { vault, from, to }: ERC20Transfer): boolean {
  if (!Array.isArray(logs)) return false;
  const topics = encodeEventTopics({ abi: erc20VaultAbi, eventName: 'TokenSent', args: { from, to } });
  return logs.some((log: { address?: unknown; topics?: unknown } | null) => {
    const address = log?.address;
    const logTopics = log?.topics;
    return (
      typeof address === 'string' &&
      isAddress(address, { strict: false }) &&
      isAddressEqual(address, vault) &&
      Array.isArray(logTopics) &&
      topics.every((topic, i) => topic === null || String(logTopics[i]).toLowerCase() === topic)
    );
  });
}
