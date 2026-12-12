import { get } from 'svelte/store';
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
import { BatchUnconfirmedError, BatchUnmatchedError, BatchUnsupportedError, SendERC20Error } from '$libs/error';
import { getConnectedWallet } from '$libs/util/getConnectedWallet';
import { account } from '$stores/account';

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
  /** A number in EIP-5792 v2. Older drafts and some wallets answer otherwise, which is not a settlement. */
  status: unknown;
  receipts?: { transactionHash: Hash; status?: Hex; logs?: { address: Address; topics: Hex[] }[] }[];
};

/**
 * How long a capability request the wallet did not answer counts as "unsupported". An answer,
 * "unsupported" or "ready" included, is kept for the session: a wallet upgraded meanwhile is
 * asked again after a reload.
 */
const CAPABILITY_RETRY_AFTER = 10_000;
/** How often the confirm step polls a pending batch */
const POLL_INTERVAL = 2_000;
/** Consecutive failed status reads after which the confirm step stops waiting. One can fail in passing. */
const POLL_MAX_FAILURES = 3;
/** How long, and how often, a batch is followed in the background after the confirm step stops waiting */
const TRACK_TIMEOUT = 60 * 60_000;
const TRACK_INTERVAL = 10_000;
/**
 * Consecutive failed status reads after which the background tracker gives up. Generous: after
 * a lost response the wallet may not know the batch (5730) until the user confirms the prompt.
 */
const TRACK_MAX_FAILURES = 30;

/**
 * Codes a wallet refuses a request with before anything is sent: a malformed or unknown request
 * (-32700 to -32602), EIP-1474's transaction rejected, method not supported, limit exceeded and
 * version unsupported (-32003 to -32006), execution reverted (3), and the EIP-1193 and EIP-5792
 * refusals. A dropped connection (4900, 4901), a timeout or an SDK's own code may follow a batch
 * the wallet already took, so those are never a refusal. Nor is EIP-5792's duplicate ID (5720):
 * the ID is generated for this one request, so a wallet that knows it already holds the batch.
 */
const REFUSED = new Set([
  -32700, -32600, -32601, -32602, -32003, -32004, -32005, -32006, 3, 4100, 4200, 5700, 5710, 5740, 5750, 5760,
]);

/**
 * Generic internal and server errors, and EIP-1474's resource unavailable, which go-ethereum
 * also answers a timed-out request with. They can follow a broadcast, so they count as a refusal
 * only when they report that the batch would revert, as a wallet's simulation does.
 */
const REFUSED_IF_REVERTED = new Set([-32603, -32000, -32002]);

/** Refusals that say the wallet cannot batch for this account, whatever the batch holds */
const CANNOT_BATCH = new Set([-32601, -32602, -32004, 4200, 5700, 5710, 5740, 5750, 5760]);

const capabilityAnswers = new Map<string, { expires: number; supported: Promise<boolean> }>();
const unusable = new Set<string>();
/** Per connector as well: the same address can be connected through a wallet that batches and one that does not */
const keyOf = (chainId: number, owner: Address) =>
  `${get(account)?.connector?.uid ?? ''}:${chainId}:${owner.toLowerCase()}`;

/** @dev Whether a hex chain ID names the chain. Compared as numbers: EIP-5792's own example writes 0x01. */
const isChain = (hex: unknown, chainId: number) =>
  typeof hex === 'string' && /^0x[0-9a-f]+$/i.test(hex) && BigInt(hex) === BigInt(chainId);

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

/** @dev Whether any error in the cause chain says the call would revert */
function reportsRevert(error: unknown): boolean {
  let cause = error;
  for (let depth = 0; depth < 32 && cause !== null && typeof cause === 'object'; depth++) {
    const { message, details } = cause as { message?: unknown; details?: unknown };
    if ([message, details].some((text) => typeof text === 'string' && /revert/i.test(text))) return true;
    cause = (cause as { cause?: unknown }).cause;
  }
  return false;
}

/**
 * @dev What a failed wallet_sendCalls means. A user rejection is passed on as is. A refusal
 *      proves nothing was sent: a capability refusal rules batching out for the session so the
 *      next plan falls through to the approval flows, and any other refusal is a plain failure
 *      a retry may fix. Anything else may have followed a submitted batch and stays unconfirmed.
 */
function submissionFailure(error: unknown, batch: SubmittedBatch): unknown {
  if (isUserRejection(error)) return error;
  const code = walletErrorCode(error);
  if (code !== undefined && CANNOT_BATCH.has(code)) {
    markAtomicBatchUnusable(batch.chainId, batch.from);
    return new BatchUnsupportedError('Wallet cannot batch this transfer', { cause: error });
  }
  if (code !== undefined && (REFUSED.has(code) || (REFUSED_IF_REVERTED.has(code) && reportsRevert(error)))) {
    return new SendERC20Error('Wallet refused the atomic bridge', { cause: error });
  }
  // Followed under the app's own ID, which the wallet must use if it took the batch
  return new BatchUnconfirmedError('Wallet batch outcome unknown', { cause: error, batch });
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

/** @return supported_ The wallet's answer, or undefined if it gave none */
async function readAtomicCapability(
  client: WalletClient,
  owner: Address,
  chainId: number,
): Promise<boolean | undefined> {
  try {
    const capabilities = await withTimeout(
      client.request<{ Parameters: [Address, Hex[]]; ReturnType: Capabilities }>(
        { method: 'wallet_getCapabilities', params: [owner, [toHex(chainId)]] },
        { retryCount: 0 },
      ),
      3000,
    );
    const entries = Object.entries(capabilities ?? {});
    const local = entries.find(([id]) => isChain(id, chainId))?.[1];
    const anyChain = entries.find(([id]) => isChain(id, 0))?.[1];
    return (local?.atomic ?? anyChain?.atomic)?.status === 'supported';
  } catch {
    // Legacy connectors may not implement wallet_getCapabilities, and a slow one may time out.
    return undefined;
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
  // The client's chain is the one asked for, not the wallet's: the request names the chain instead
  if (!client.account || !isAddressEqual(client.account.address, owner)) return false;

  // Shared by the status reads and the send. An answer is kept for the session, so a slow read
  // cannot flip the plan between the review and the send. No answer is retried after a while.
  // A wallet that changes its mind refuses the batch, which rules batching out.
  const cached = capabilityAnswers.get(key);
  if (cached && cached.expires > Date.now()) return cached.supported;
  const entry = { expires: Date.now() + CAPABILITY_RETRY_AFTER, supported: Promise.resolve(false) };
  entry.supported = readAtomicCapability(client, owner, chainId).then((answer) => {
    if (answer !== undefined) entry.expires = Infinity;
    return answer ?? false;
  });
  capabilityAnswers.set(key, entry);
  return entry.supported;
}

/** @dev One status read, bounded. Reads are idempotent, so the transport may retry them. An empty answer is a failed read. */
const readBatchStatus = (batch: SubmittedBatch, ms: number) =>
  withTimeout(
    batch.wallet.request<{ Parameters: [string]; ReturnType: BatchStatus | null }>({
      method: 'wallet_getCallsStatus',
      params: [batch.id],
    }),
    ms,
  ).then((status) => {
    if (status === null || typeof status !== 'object') throw new Error('Wallet returned no batch status');
    return status;
  });

/**
 * @dev Whether a status code is in one of EIP-5792's settled classes: confirmed (2xx), not
 *      included (4xx), reverted (5xx) and partially reverted (6xx). Pending (1xx), and a status
 *      outside them, such as an older draft's string, says the batch may still change.
 */
const isSettled = (code: unknown): code is number =>
  typeof code === 'number' && Number.isInteger(code) && code >= 200 && code < 700 && (code < 300 || code >= 400);

/**
 * @dev The transaction carrying the vault's TokenSent log for this transfer, if any receipt has it.
 *
 *      The log is the proof, not the receipt's status. A reverted call leaves no logs, and an
 *      EIP-8141 batch that fails discards the logs of its frames. How a wallet folds per-frame
 *      statuses into one EIP-5792 receipt status is unspecified, so a 0x0 from a frame outside
 *      the batch must not hide a transfer that happened. EIP-5792 allows several receipts even
 *      for an atomic batch. The approval hash and the batch ID are never tracked.
 */
function transferTxHash(batch: SubmittedBatch, status: BatchStatus): Hash | null {
  const topics = encodeEventTopics({
    abi: erc20VaultAbi,
    eventName: 'TokenSent',
    args: { from: batch.from, to: batch.to },
  });
  const receipt = status.receipts?.find((r) =>
    r.logs?.some(
      (log) =>
        isAddressEqual(log.address, batch.vault) &&
        topics.every((topic, i) => topic === null || log.topics[i]?.toLowerCase() === topic),
    ),
  );
  return receipt && isHash(receipt.transactionHash) ? receipt.transactionHash : null;
}

/**
 * @dev The vault transaction of a settled batch, or null while it may still change.
 *
 *      A batch that carries the transfer is a transfer, whatever its status says: non-atomic,
 *      partially reverted (600), or any 2xx. Without it, every 4xx means the batch was not
 *      included and will not be retried, and 500 means it reverted completely, so nothing
 *      landed. A 500 is taken at its word only with the receipts that show it. A pending
 *      status, or one this does not know, is followed further. Any other settled status without
 *      a transfer this can recognise is left unconfirmed rather than offered again.
 *
 * @throws SendERC20Error when nothing of the batch landed
 * @throws BatchUnmatchedError when it settled without a transfer this can recognise
 */
function settledTxHash(batch: SubmittedBatch, status: BatchStatus): Hash | null {
  // Fields older drafts did not return are not required, but another batch or chain is not this one.
  // The ID is opaque, but a hex ID may come back in another case.
  if (
    (status.id !== undefined && String(status.id).toLowerCase() !== batch.id.toLowerCase()) ||
    (status.chainId !== undefined && !isChain(status.chainId, batch.chainId))
  ) {
    throw new BatchUnmatchedError('Wallet reported another batch');
  }
  const txHash = transferTxHash(batch, status);
  if (txHash) return txHash;

  const code = status.status;
  if (!isSettled(code)) return null;
  if ((code >= 400 && code < 500) || (code === 500 && status.receipts?.length)) {
    throw new SendERC20Error('Atomic bridge failed');
  }
  throw new BatchUnmatchedError('Wallet batch settled without a matching transfer');
}

/**
 * @dev Waits for the wallet to settle a batch, for as long as a plain transaction is waited on.
 *      A batch still pending, or a status the wallet would not give, carries the batch on the
 *      error so it can be followed in the background.
 */
async function waitForAtomicBatch(batch: SubmittedBatch): Promise<Hash> {
  const deadline = Date.now() + pendingTransaction.waitTimeout;
  let failures = 0;
  while (Date.now() < deadline) {
    let status: BatchStatus;
    try {
      status = await readBatchStatus(batch, deadline - Date.now());
      failures = 0;
    } catch (cause) {
      // Once the wallet has returned an ID, even a rejected status request leaves the write pending.
      if (++failures >= POLL_MAX_FAILURES || Date.now() + POLL_INTERVAL >= deadline) {
        throw new BatchUnconfirmedError('Wallet status unavailable', { cause, batch });
      }
      await sleep(POLL_INTERVAL);
      continue;
    }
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
  // Read at once: the batch may have settled while the confirm step was giving up on it
  for (;;) {
    let status: BatchStatus | undefined;
    try {
      status = await readBatchStatus(batch, TRACK_INTERVAL);
      failures = 0;
    } catch {
      if (++failures >= TRACK_MAX_FAILURES) return null;
    }
    if (status) {
      try {
        const txHash = settledTxHash(batch, status);
        if (txHash) return txHash;
      } catch (error) {
        if (error instanceof BatchUnconfirmedError) return null;
        throw error;
      }
    }
    if (Date.now() + TRACK_INTERVAL > deadline) return null;
    await sleep(TRACK_INTERVAL);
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
  // Checked before anything is requested, so this is a plain failure. The chain is not checked
  // here: the client's chain is the one asked for. The request names it, and EIP-5792 requires
  // the wallet to send on it or refuse (5710).
  if (!wallet.account) throw new SendERC20Error('Wallet is not connected');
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
  // The app's own ID, which the wallet must keep (EIP-5792). The batch can then be followed even
  // when the wallet's answer is lost.
  const id = toHex(crypto.getRandomValues(new Uint8Array(32)));
  const request = { version: '2.0.0', id, from, chainId: toHex(chainId), atomicRequired: true, calls };
  const submitted: SubmittedBatch = { wallet, chainId, id, vault, from, to: op.to, submittedAt: Date.now() };

  // Never retry a write or downgrade it to a standalone approval on a lost response. Not bounded
  // by a timeout either: the wallet's prompt stays open for as long as the user takes to read it.
  let result: { id: string } | string;
  try {
    result = await wallet.request<{ Parameters: [typeof request]; ReturnType: { id: string } | string }>(
      { method: 'wallet_sendCalls', params: [request] },
      { retryCount: 0 },
    );
  } catch (error) {
    throw submissionFailure(error, submitted);
  }
  // The final EIP-5792 answer is { id }. Earlier drafts returned the ID alone. A wallet that
  // answers with an ID of its own is followed by that one.
  const returned = typeof result === 'string' ? result : result?.id;
  return waitForAtomicBatch(typeof returned === 'string' && returned ? { ...submitted, id: returned } : submitted);
}
