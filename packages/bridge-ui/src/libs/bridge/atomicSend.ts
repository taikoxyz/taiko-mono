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
import { BatchUnconfirmedError, BatchUnsupportedError, SendERC20Error } from '$libs/error';
import { getConnectedWallet } from '$libs/util/getConnectedWallet';

import { isUserRejection } from './permit/sendFailure';
import type { ERC20BridgeTransferOp, SubmittedBatch } from './types';

// The pinned viem's experimental actions implement the old EIP-5792 draft.
// Use the final v2 wire format, including mandatory atomicity and an opaque batch ID.
type Capabilities = Record<Hex, { atomic?: { status: string } }>;
type Call = { to: Address; data: Hex; value?: Hex };
type BatchStatus = {
  id?: string;
  chainId?: Hex;
  atomic?: boolean;
  status: number;
  receipts?: { transactionHash: Hash; status: Hex; logs: { address: Address; topics: Hex[] }[] }[];
};

/** How long a wallet capability answer is reused. Every status read plans the send again. */
const CAPABILITY_TTL = 10_000;
/** How often the confirm step polls a pending batch */
const POLL_INTERVAL = 2_000;
/** How long, and how often, a batch is followed in the background after the confirm step stops waiting */
const TRACK_TIMEOUT = 60 * 60_000;
const TRACK_INTERVAL = 10_000;
/** Consecutive failed status reads after which the background tracker gives up */
const TRACK_MAX_FAILURES = 5;

/**
 * JSON-RPC (-32700 to -32600), EIP-1474 (-32000 to -32006), execution reverted (3), EIP-1193
 * and EIP-5792 codes a wallet answers a refused request with. Each one proves nothing was
 * submitted. A dropped connection (4900, 4901), a timeout or an SDK's own error code may
 * follow a batch the wallet already took, so those are never treated as a refusal.
 */
const REFUSED = new Set([
  -32700, -32600, -32601, -32602, -32603, -32000, -32001, -32002, -32003, -32004, -32005, -32006, 3, 4100, 4200, 5700,
  5710, 5720, 5740, 5750, 5760,
]);

/** Refusals that say the wallet cannot batch for this account, whatever the batch holds */
const CANNOT_BATCH = new Set([-32601, -32602, -32004, 4200, 5700, 5710, 5740, 5750, 5760]);

const capabilityAnswers = new Map<string, { expires: number; supported: Promise<boolean> }>();
const unusable = new Set<string>();
const keyOf = (chainId: number, owner: Address) => `${chainId}:${owner.toLowerCase()}`;

const sleep = (ms: number) => new Promise((resolve) => setTimeout(resolve, ms));

/**
 * @dev Bounds a wallet read. The request itself is not aborted: the wallet RPC has no way to
 *      cancel it, and a late answer to a read is simply dropped. Writes are never bounded.
 */
async function withTimeout<T>(request: Promise<T>, ms: number): Promise<T> {
  let timer: ReturnType<typeof setTimeout>;
  const timeout = new Promise<never>((_, reject) => {
    timer = setTimeout(() => reject(new Error('Wallet request timed out')), ms);
  });
  return Promise.race([request, timeout]).finally(() => clearTimeout(timer));
}

/**
 * @dev The JSON-RPC code the wallet answered with, if it answered. viem maps a code it does not
 *      know to -1 and keeps the wallet's own error as the cause, so the chain is walked.
 */
function walletErrorCode(error: unknown): number | undefined {
  let cause = error;
  for (let depth = 0; depth < 32 && cause !== null && typeof cause === 'object'; depth++) {
    const { code } = cause as { code?: unknown };
    if (typeof code === 'number' && Number.isInteger(code) && code !== -1) return code;
    cause = (cause as { cause?: unknown }).cause;
  }
  return undefined;
}

/**
 * @dev What a failed wallet_sendCalls means. A user rejection is passed on as is. A refusal
 *      proves nothing was sent: a capability refusal rules batching out for the session so the
 *      next plan falls through to the approval flows, and any other refusal is a plain failure
 *      a retry may fix. Anything else may have followed a submitted batch and stays unconfirmed.
 */
function submissionFailure(error: unknown, chainId: number, owner: Address): unknown {
  if (isUserRejection(error)) return error;
  const code = walletErrorCode(error);
  if (code !== undefined && CANNOT_BATCH.has(code)) {
    markAtomicBatchUnusable(chainId, owner);
    return new BatchUnsupportedError('Wallet cannot batch this transfer', { cause: error });
  }
  if (code !== undefined && REFUSED.has(code)) {
    return new SendERC20Error('Wallet refused the atomic bridge', { cause: error });
  }
  return new BatchUnconfirmedError('Wallet batch outcome unknown', { cause: error });
}

/**
 * @dev Rules out atomic batching for an account on a chain for the rest of the session, after
 *      the wallet refused a batch it had reported support for.
 */
function markAtomicBatchUnusable(chainId: number, owner: Address) {
  const key = keyOf(chainId, owner);
  unusable.add(key);
  capabilityAnswers.delete(key);
}

/** @dev Forgets cached capability answers and refusals. For tests, which otherwise share them. */
export function resetAtomicBatchSupport() {
  capabilityAnswers.clear();
  unusable.clear();
}

async function readAtomicCapability(client: WalletClient, owner: Address, chainId: number): Promise<boolean> {
  try {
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

/** Only opt in for a wallet that already supports atomic execution. "ready" would require an upgrade. */
export async function supportsAtomicBatch(owner: Address, chainId: number, wallet?: WalletClient): Promise<boolean> {
  const key = keyOf(chainId, owner);
  if (unusable.has(key)) return false;
  let client: WalletClient;
  try {
    client = wallet ?? (await getConnectedWallet(chainId));
  } catch {
    return false;
  }
  if (client.chain?.id !== chainId || !client.account || !isAddressEqual(client.account.address, owner)) return false;

  // Shared by the status reads and the send, which plan within seconds of each other. A
  // wallet that changes its answer meanwhile refuses the batch, which rules batching out.
  const cached = capabilityAnswers.get(key);
  if (cached && cached.expires > Date.now()) return cached.supported;
  const supported = readAtomicCapability(client, owner, chainId);
  capabilityAnswers.set(key, { expires: Date.now() + CAPABILITY_TTL, supported });
  return supported;
}

/** @dev One status read, bounded. Reads are idempotent, so the transport may retry them. */
const readBatchStatus = (batch: SubmittedBatch, ms: number) =>
  withTimeout(
    batch.wallet.request<{ Parameters: [string]; ReturnType: BatchStatus }>({
      method: 'wallet_getCallsStatus',
      params: [batch.id],
    }),
    ms,
  );

/**
 * @dev The vault transaction of a settled batch, or null while it is pending.
 *
 *      Only the vault's own successful TokenSent log proves the transfer. EIP-5792 allows
 *      several receipts even for an atomic batch, and a wallet may report the batch as
 *      non-atomic or partially reverted (600). The approval hash and the batch ID are never
 *      tracked. 400 (not included) and 500 (reverted completely) leave nothing on chain.
 *
 * @throws SendERC20Error when nothing of the batch landed
 * @throws BatchUnconfirmedError when it settled without a transfer this can recognise
 */
function settledTxHash(batch: SubmittedBatch, status: BatchStatus): Hash | null {
  const chain = toHex(batch.chainId);
  // Fields older drafts did not return are not required, but another batch or chain is not this one
  if (
    (status.id !== undefined && status.id !== batch.id) ||
    (status.chainId !== undefined && status.chainId.toLowerCase() !== chain)
  ) {
    throw new BatchUnconfirmedError('Wallet reported another batch');
  }
  if (status.status >= 100 && status.status < 200) return null;
  if (status.status === 400 || status.status === 500) throw new SendERC20Error('Atomic bridge failed');

  const topics = encodeEventTopics({
    abi: erc20VaultAbi,
    eventName: 'TokenSent',
    args: { from: batch.from, to: batch.to },
  });
  const receipt = status.receipts?.find(
    (r) =>
      r.status === '0x1' &&
      r.logs.some(
        (log) =>
          isAddressEqual(log.address, batch.vault) &&
          topics.every((topic, i) => topic === null || log.topics[i]?.toLowerCase() === topic),
      ),
  );
  if (!receipt || !isHash(receipt.transactionHash)) {
    throw new BatchUnconfirmedError('Wallet batch settled without a matching transfer');
  }
  return receipt.transactionHash;
}

/**
 * @dev Waits for the wallet to settle a batch, for as long as a plain transaction is waited on.
 *      A batch still pending, or a status the wallet would not give, carries the batch on the
 *      error so it can be followed in the background.
 */
async function waitForAtomicBatch(batch: SubmittedBatch): Promise<Hash> {
  const deadline = Date.now() + pendingTransaction.waitTimeout;
  while (Date.now() < deadline) {
    const status = await readBatchStatus(batch, deadline - Date.now()).catch((cause) => {
      // Once the wallet has returned an ID, even a rejected status request leaves the write pending.
      throw new BatchUnconfirmedError('Wallet status unavailable', { cause, batch });
    });
    const txHash = settledTxHash(batch, status);
    if (txHash) return txHash;
    await sleep(POLL_INTERVAL);
  }
  throw new BatchUnconfirmedError('Wallet batch still pending', { batch });
}

/**
 * @dev Follows a batch the confirm step stopped waiting on, until the wallet settles it. Sends
 *      nothing. Gives up quietly after TRACK_TIMEOUT, after TRACK_MAX_FAILURES failed status
 *      reads in a row, or on a settled batch it cannot read: the warning already shown stands.
 * @param batch The batch the wallet accepted
 * @return txHash_ The vault transaction once the wallet reports it, or null
 * @throws SendERC20Error when the wallet reports that nothing of the batch landed
 */
export async function trackAtomicBatch(batch: SubmittedBatch): Promise<Hash | null> {
  const deadline = Date.now() + TRACK_TIMEOUT;
  let failures = 0;
  while (Date.now() < deadline) {
    await sleep(TRACK_INTERVAL);
    let status: BatchStatus;
    try {
      status = await readBatchStatus(batch, TRACK_INTERVAL);
      failures = 0;
    } catch {
      if (++failures >= TRACK_MAX_FAILURES) return null;
      continue;
    }
    try {
      const txHash = settledTxHash(batch, status);
      if (txHash) return txHash;
    } catch (error) {
      if (error instanceof BatchUnconfirmedError) return null;
      throw error;
    }
  }
  return null;
}

/** Request a single atomic group. The wallet chooses the execution mechanism, e.g. EIP-8141 SENDER frames. */
export async function sendAtomicBatch(
  wallet: WalletClient,
  chainId: number,
  vault: Address,
  op: ERC20BridgeTransferOp,
  reset: boolean,
): Promise<Hash> {
  // Checked before anything is requested, so this is a plain failure
  if (!wallet.account || wallet.chain?.id !== chainId) throw new SendERC20Error('Wallet or source chain changed');
  const from = wallet.account.address;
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
  const batch = { version: '2.0.0', from, chainId: toHex(chainId), atomicRequired: true, calls };

  // Never retry a write or downgrade it to a standalone approval on a lost response. Not bounded
  // by a timeout either: the wallet's prompt stays open for as long as the user takes to read it.
  let result: { id: string } | string;
  try {
    result = await wallet.request<{ Parameters: [typeof batch]; ReturnType: { id: string } | string }>(
      { method: 'wallet_sendCalls', params: [batch] },
      { retryCount: 0 },
    );
  } catch (error) {
    throw submissionFailure(error, chainId, from);
  }
  // The final EIP-5792 answer is { id }. Earlier drafts returned the ID alone.
  const id = typeof result === 'string' ? result : result?.id;
  if (!id || typeof id !== 'string') throw new BatchUnconfirmedError('Wallet returned no batch ID');

  return waitForAtomicBatch({ wallet, chainId, id, vault, from, to: op.to });
}
