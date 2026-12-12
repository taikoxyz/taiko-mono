import {
  type Address,
  encodeEventTopics,
  encodeFunctionData,
  type Hash,
  type Hex,
  isAddressEqual,
  isHash,
  toHex,
  type WalletClient,
} from 'viem';

import { erc20Abi, erc20VaultAbi } from '$abi';
import { pendingTransaction } from '$config';
import { BatchUnconfirmedError, SendERC20Error } from '$libs/error';
import { getConnectedWallet } from '$libs/util/getConnectedWallet';

import type { ERC20BridgeTransferOp } from './types';

// The pinned viem's experimental actions implement the old EIP-5792 draft.
// Use the final v2 wire format, including mandatory atomicity and an opaque batch ID.
type Capabilities = Record<Hex, { atomic?: { status: string } }>;
type Call = { to: Address; data: Hex; value?: Hex };
type BatchStatus = {
  id: string;
  chainId: Hex;
  atomic: boolean;
  status: number;
  receipts?: { transactionHash: Hash; status: Hex; logs: { address: Address; topics: Hex[] }[] }[];
};

async function withTimeout<T>(request: Promise<T>, ms: number): Promise<T> {
  let timer: ReturnType<typeof setTimeout>;
  const timeout = new Promise<never>((_, reject) => {
    timer = setTimeout(() => reject(new Error('Wallet request timed out')), ms);
  });
  return Promise.race([request, timeout]).finally(() => clearTimeout(timer));
}

/** Only opt in for a wallet that already supports atomic execution. "ready" would require an upgrade. */
export async function supportsAtomicBatch(owner: Address, chainId: number, wallet?: WalletClient): Promise<boolean> {
  try {
    const client = wallet ?? (await getConnectedWallet(chainId));
    if (client.chain?.id !== chainId || !client.account || !isAddressEqual(client.account.address, owner)) return false;
    const chain = toHex(chainId);
    const capabilities = await withTimeout(
      client.request<{ Parameters: [Address, Hex[]]; ReturnType: Capabilities }>(
        { method: 'wallet_getCapabilities', params: [owner, [chain]] },
        { retryCount: 0 },
      ),
      3000,
    );
    const local = Object.entries(capabilities).find(([id]) => id.toLowerCase() === chain)?.[1];
    return (local?.atomic ?? capabilities['0x0']?.atomic)?.status === 'supported';
  } catch {
    // Legacy connectors may not implement wallet_getCapabilities.
    return false;
  }
}

/** Request a single atomic group. The wallet chooses the execution mechanism, e.g. EIP-8141 SENDER frames. */
export async function sendAtomicBatch(
  wallet: WalletClient,
  chainId: number,
  vault: Address,
  op: ERC20BridgeTransferOp,
  reset: boolean,
): Promise<Hash> {
  if (!wallet.account || wallet.chain?.id !== chainId) throw new Error('Wallet or source chain changed');
  const from = wallet.account.address;
  const chain = toHex(chainId);
  const approve = (amount: bigint): Call => ({
    to: op.token,
    data: encodeFunctionData({ abi: erc20Abi, functionName: 'approve', args: [vault, amount] }),
  });
  const calls: Call[] = [
    // Also supports tokens that cannot raise a nonzero allowance directly.
    ...(reset ? [approve(0n)] : []),
    approve(op.amount),
    {
      to: vault,
      data: encodeFunctionData({ abi: erc20VaultAbi, functionName: 'sendToken', args: [op] }),
      value: toHex(op.fee),
    },
  ];
  const batch = { version: '2.0.0', from, chainId: chain, atomicRequired: true, calls };

  // Never retry a write or downgrade it to a standalone approval on a lost response.
  const result = await wallet.request<{ Parameters: [typeof batch]; ReturnType: { id: string } }>(
    { method: 'wallet_sendCalls', params: [batch] },
    { retryCount: 0 },
  );
  const id = result?.id;
  if (!id || typeof id !== 'string') throw new BatchUnconfirmedError();

  const deadline = Date.now() + pendingTransaction.waitTimeout;
  while (Date.now() < deadline) {
    const status = await withTimeout(
      wallet.request<{ Parameters: [string]; ReturnType: BatchStatus }>({
        method: 'wallet_getCallsStatus',
        params: [id],
      }),
      deadline - Date.now(),
    ).catch((cause) => {
      // Once the wallet has returned an ID, even a rejected status request leaves the write pending.
      throw new BatchUnconfirmedError('Wallet status unavailable', { cause });
    });
    if (status.id !== id || status.chainId?.toLowerCase() !== chain) throw new BatchUnconfirmedError();
    if (status.status >= 100 && status.status < 200) {
      await new Promise((resolve) => setTimeout(resolve, 2000));
      continue;
    }
    if (status.status === 400 || status.status === 500) throw new SendERC20Error('Atomic bridge failed');

    // EIP-5792 allows multiple receipts even for atomic batches. Track the vault's
    // TokenSent transaction, never an approval hash or the wallet's batch ID.
    const topics = encodeEventTopics({ abi: erc20VaultAbi, eventName: 'TokenSent', args: { from, to: op.to } });
    const receipts = status.receipts;
    if (status.status !== 200 || status.atomic !== true || !receipts?.every((r) => r.status === '0x1')) {
      throw new BatchUnconfirmedError();
    }
    const receipt = receipts.find((r) =>
      r.logs.some(
        (log) =>
          isAddressEqual(log.address, vault) &&
          topics.every((topic, i) => topic === null || log.topics[i]?.toLowerCase() === topic),
      ),
    );
    if (!receipt || !isHash(receipt.transactionHash)) throw new BatchUnconfirmedError();
    return receipt.transactionHash;
  }
  throw new BatchUnconfirmedError();
}
