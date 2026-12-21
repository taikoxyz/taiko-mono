/**
 * A batch the confirm step stopped waiting on is followed in the background until the wallet
 * settles it. The tracker only reads: it never sends, and it gives up quietly rather than
 * turning a wallet it cannot read into a verdict.
 */
import { type Address, encodeEventTopics, type Hex, type WalletClient } from 'viem';
import { vi } from 'vitest';

import { erc20VaultAbi } from '$abi';
import { SendERC20Error } from '$libs/error';
import { ALICE, BOB } from '$mocks';

vi.mock('$libs/wagmi', () => ({ config: {} }));
vi.mock('$libs/util/getConnectedWallet', () => ({ getConnectedWallet: vi.fn() }));

import { trackAtomicBatch } from './atomicSend';

const VAULT = '0x0000000000000000000000000000000000000456' as Address;
const id = '0xbadc0de';
const txHash = `0x${'11'.repeat(32)}` as Hex;
const topics = encodeEventTopics({
  abi: erc20VaultAbi,
  eventName: 'TokenSent',
  args: { msgHash: `0x${'22'.repeat(32)}`, from: ALICE, to: BOB },
});
const receipt = { status: '0x1', transactionHash: txHash, logs: [{ address: VAULT, topics }] };
const pending = { id, chainId: '0x1', status: 100, atomic: true };
const confirmed = { ...pending, status: 200, receipts: [receipt] };

const request = vi.fn();
const batch = {
  wallet: { request } as unknown as WalletClient,
  chainId: 1,
  id,
  vault: VAULT,
  from: ALICE,
  to: BOB,
  submittedAt: 0,
};

/** Runs the tracker on the test clock until it settles */
const track = async (ms: number) => {
  const result = trackAtomicBatch(batch).then(
    (value) => ({ value }),
    (error) => ({ error }),
  );
  await vi.advanceTimersByTimeAsync(ms);
  return result;
};

beforeEach(() => {
  vi.useFakeTimers();
  request.mockReset();
});
afterEach(() => vi.useRealTimers());

describe('trackAtomicBatch', () => {
  it('reads at once, for a batch that settled while the confirm step was giving up', async () => {
    request.mockResolvedValueOnce(confirmed);
    expect(await track(0)).toEqual({ value: txHash });
    expect(request).toHaveBeenCalledTimes(1);
  });

  it('follows a pending batch until the vault transfer confirms', async () => {
    request.mockResolvedValueOnce(pending).mockResolvedValueOnce(pending).mockResolvedValueOnce(confirmed);
    expect(await track(30_000)).toEqual({ value: txHash });
    expect(request).toHaveBeenCalledTimes(3);
    expect(request.mock.calls.every(([{ method }]) => method === 'wallet_getCallsStatus')).toBe(true);
  });

  it('rides out a few failed status reads', async () => {
    request
      .mockRejectedValueOnce(new Error('offline'))
      .mockRejectedValueOnce(new Error('offline'))
      .mockResolvedValueOnce(pending)
      .mockRejectedValueOnce(new Error('offline'))
      .mockResolvedValueOnce(confirmed);
    expect(await track(50_000)).toEqual({ value: txHash });
  });

  it('waits out a wallet that does not know the batch yet, then gives up after thirty failed reads', async () => {
    // After a lost response the prompt may still be open: the wallet answers 5730 until it is confirmed
    request.mockRejectedValueOnce(new Error('unknown bundle id')).mockResolvedValueOnce(confirmed);
    expect(await track(20_000)).toEqual({ value: txHash });

    request.mockReset().mockRejectedValue(new Error('unknown bundle id'));
    expect(await track(300_000)).toEqual({ value: null });
    expect(request).toHaveBeenCalledTimes(30);
  });

  it('keeps following a status outside EIP-5792, or an empty answer, until the transfer shows', async () => {
    request
      .mockResolvedValueOnce({ ...pending, status: 'PENDING' })
      .mockResolvedValueOnce(null)
      .mockResolvedValueOnce(confirmed);
    expect(await track(30_000)).toEqual({ value: txHash });
    expect(request).toHaveBeenCalledTimes(3);
  });

  it('gives up quietly on a status it cannot read, without saying nothing landed', async () => {
    request.mockResolvedValueOnce({ ...confirmed, receipts: [{ ...receipt, logs: [{ address: 'nope', topics }] }] });
    expect(await track(10_000)).toEqual({ value: null });
  });

  it('reports a batch that left nothing on chain', async () => {
    request.mockResolvedValueOnce({ ...pending, status: 400 });
    const { error } = (await track(10_000)) as { error: unknown };
    expect(error).toBeInstanceOf(SendERC20Error);
  });

  it('gives up on a settled batch without a recognisable transfer', async () => {
    request.mockResolvedValueOnce({ ...confirmed, receipts: [] });
    expect(await track(10_000)).toEqual({ value: null });
  });

  it('stops after an hour', async () => {
    request.mockResolvedValue(pending);
    expect(await track(60 * 60_000)).toEqual({ value: null });
    expect(request.mock.calls.length).toBeLessThanOrEqual(361);
  });
});
