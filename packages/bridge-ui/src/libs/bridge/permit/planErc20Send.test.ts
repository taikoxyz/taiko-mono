/**
 * The plan is what both the buttons and the send are driven off, so its order is the
 * product's order: spend a standing allowance, use an atomic wallet batch when enabled
 * and supported, sign a permit where the token has one, sign through Permit2 for the rest.
 */
import { type Address, maxUint256, type WalletClient } from 'viem';
import { vi } from 'vitest';

import { ALICE } from '$mocks';

const { publicEnv } = vi.hoisted(() => ({ publicEnv: {} as Record<string, string | undefined> }));
vi.mock('$env/dynamic/public', () => ({ env: publicEnv }));
const readContract = vi.fn();
vi.mock('@wagmi/core', () => ({ readContract: (...args: unknown[]) => readContract(...args) }));
vi.mock('$libs/wagmi', () => ({ config: {} }));
const isSmartContract = vi.fn();
vi.mock('$libs/util/isSmartContract', () => ({ isSmartContract: (...args: unknown[]) => isSmartContract(...args) }));
const getVaultPermit2 = vi.fn();
const getPermitDomain = vi.fn();
const isPermit2Deployed = vi.fn();
const isPermitUnusable = vi.fn();
vi.mock('./capabilities', () => ({
  getVaultPermit2: (...args: unknown[]) => getVaultPermit2(...args),
  getPermitDomain: (...args: unknown[]) => getPermitDomain(...args),
  isPermit2Deployed: (...args: unknown[]) => isPermit2Deployed(...args),
  isPermitUnusable: (...args: unknown[]) => isPermitUnusable(...args),
}));

import { resetAtomicBatchSupport } from '../atomicSend';
import { planErc20Send } from './planErc20Send';

const VAULT = '0x1000010000000000000000000000000000000002' as Address;
const PERMIT2 = '0x000000000022D473030F116dDEE9F6B43aC78BA3' as Address;
const TOKEN = '0x2260FAC5E5542a773Aa44fBCfeDf7C193bc2C599' as Address;
const DOMAIN = { name: 'Token', version: '1', chainId: 1, verifyingContract: TOKEN };
const args = { chainId: 1, token: TOKEN, owner: ALICE, vault: VAULT, amount: 100n };

/** Scripts the two allowance reads by spender */
const allowances = ({ vault = 0n, permit2 = 0n }: { vault?: bigint; permit2?: bigint }) => {
  readContract.mockImplementation(async (_config: unknown, { args: [, spender] }: { args: [Address, Address] }) =>
    spender === VAULT ? vault : permit2,
  );
};

beforeEach(() => {
  vi.clearAllMocks();
  resetAtomicBatchSupport();
  delete publicEnv.PUBLIC_BRIDGE_ATOMIC_BATCH_ENABLED;
  allowances({});
  getVaultPermit2.mockResolvedValue(PERMIT2);
  isSmartContract.mockResolvedValue(false);
  getPermitDomain.mockResolvedValue(null);
  isPermit2Deployed.mockResolvedValue(true);
  isPermitUnusable.mockReturnValue(false);
});

describe('planErc20Send', () => {
  it('spends a standing vault allowance without asking anything else', async () => {
    publicEnv.PUBLIC_BRIDGE_ATOMIC_BATCH_ENABLED = 'true';
    allowances({ vault: 100n });

    expect(await planErc20Send(args)).toEqual({ method: 'sendToken' });
    expect(getVaultPermit2).not.toHaveBeenCalled();
  });

  it.each([undefined, 'false', '', '1'])(
    'skips wallet capability checks and keeps permits when the flag is %s',
    async (flag) => {
      publicEnv.PUBLIC_BRIDGE_ATOMIC_BATCH_ENABLED = flag;
      const request = vi.fn().mockResolvedValue({ '0x1': { atomic: { status: 'supported' } } });
      const wallet = { account: { address: ALICE }, chain: { id: 1 }, request } as unknown as WalletClient;
      getPermitDomain.mockResolvedValue(DOMAIN);

      expect(await planErc20Send({ ...args, wallet })).toEqual({ method: 'permit', domain: DOMAIN });
      expect(request).not.toHaveBeenCalled();
    },
  );

  it('prefers an atomic vault approval over permits, including for accounts with code', async () => {
    publicEnv.PUBLIC_BRIDGE_ATOMIC_BATCH_ENABLED = 'true';
    const request = vi.fn().mockResolvedValue({ '0x1': { atomic: { status: 'supported' } } });
    const wallet = { account: { address: ALICE }, chain: { id: 1 }, request } as unknown as WalletClient;
    isSmartContract.mockResolvedValue(true);
    getPermitDomain.mockResolvedValue(DOMAIN);
    allowances({ vault: 1n, permit2: maxUint256 });

    expect(await planErc20Send({ ...args, wallet, resetsAllowance: true })).toEqual({ method: 'atomic', reset: true });
    expect(request).toHaveBeenCalledWith(
      { method: 'wallet_getCapabilities', params: [ALICE, ['0x1']] },
      { retryCount: 0 },
    );
    expect(getVaultPermit2).not.toHaveBeenCalled();
    expect(getPermitDomain).not.toHaveBeenCalled();
    expect(readContract).toHaveBeenCalledTimes(1);
  });

  it('resets a partial allowance in the batch only for a token that needs it', async () => {
    // Any other approve() overwrites the allowance, and some tokens revert on approve(0)
    publicEnv.PUBLIC_BRIDGE_ATOMIC_BATCH_ENABLED = 'true';
    const request = vi.fn().mockResolvedValue({ '0x1': { atomic: { status: 'supported' } } });
    const wallet = { account: { address: ALICE }, chain: { id: 1 }, request } as unknown as WalletClient;
    allowances({ vault: 1n });

    expect(await planErc20Send({ ...args, wallet })).toEqual({ method: 'atomic', reset: false });
    expect(await planErc20Send({ ...args, wallet, resetsAllowance: true })).toEqual({ method: 'atomic', reset: true });
    allowances({ vault: 0n });
    expect(await planErc20Send({ ...args, wallet, resetsAllowance: true })).toEqual({ method: 'atomic', reset: false });
  });

  it('reads chain IDs as numbers, as EIP-5792 writes them with leading zeros', async () => {
    publicEnv.PUBLIC_BRIDGE_ATOMIC_BATCH_ENABLED = 'true';
    const request = vi.fn().mockResolvedValue({ '0x01': { atomic: { status: 'supported' } } });
    const wallet = { account: { address: ALICE }, chain: { id: 1 }, request } as unknown as WalletClient;

    expect(await planErc20Send({ ...args, wallet })).toEqual({ method: 'atomic', reset: false });
  });

  it('checks support on the source chain and never upgrades a wallet to batch calls', async () => {
    publicEnv.PUBLIC_BRIDGE_ATOMIC_BATCH_ENABLED = 'true';
    const request = vi.fn();
    const wallet = { account: { address: ALICE }, chain: { id: 1 }, request } as unknown as WalletClient;
    const supported = { atomic: { status: 'supported' } };
    isSmartContract.mockResolvedValue(true);
    for (const answer of [{ '0x2': supported }, { '0x0': supported, '0x1': { atomic: { status: 'ready' } } }, {}]) {
      resetAtomicBatchSupport();
      request.mockResolvedValueOnce(answer);
      expect(await planErc20Send({ ...args, wallet })).toMatchObject({ method: 'approve', target: 'vault' });
    }
    resetAtomicBatchSupport();
    request.mockRejectedValueOnce(new Error('method unavailable'));
    expect(await planErc20Send({ ...args, wallet })).toMatchObject({ method: 'approve', target: 'vault' });
    resetAtomicBatchSupport();
    request.mockResolvedValueOnce({ '0x0': supported });
    expect(await planErc20Send({ ...args, wallet })).toEqual({ method: 'atomic', reset: false });
  });

  it("keeps the wallet's answer for the session, so a slow read cannot flip the plan", async () => {
    vi.useFakeTimers();
    try {
      publicEnv.PUBLIC_BRIDGE_ATOMIC_BATCH_ENABLED = 'true';
      const request = vi.fn().mockResolvedValue({ '0x1': { atomic: { status: 'supported' } } });
      const wallet = { account: { address: ALICE }, chain: { id: 1 }, request } as unknown as WalletClient;

      expect(await planErc20Send({ ...args, wallet })).toEqual({ method: 'atomic', reset: false });
      await vi.advanceTimersByTimeAsync(60 * 60_000);
      request.mockRejectedValue(new Error('timed out'));
      expect(await planErc20Send({ ...args, wallet })).toEqual({ method: 'atomic', reset: false });
      expect(request).toHaveBeenCalledTimes(1);
    } finally {
      vi.useRealTimers();
    }
  });

  it('asks again a while after a capability request that got no answer', async () => {
    vi.useFakeTimers();
    try {
      publicEnv.PUBLIC_BRIDGE_ATOMIC_BATCH_ENABLED = 'true';
      const request = vi.fn().mockRejectedValueOnce(new Error('timed out'));
      const wallet = { account: { address: ALICE }, chain: { id: 1 }, request } as unknown as WalletClient;

      expect((await planErc20Send({ ...args, wallet })).method).not.toBe('atomic');
      expect((await planErc20Send({ ...args, wallet })).method).not.toBe('atomic');
      expect(request).toHaveBeenCalledTimes(1);

      await vi.advanceTimersByTimeAsync(10_000);
      request.mockResolvedValueOnce({ '0x1': { atomic: { status: 'supported' } } });
      expect(await planErc20Send({ ...args, wallet })).toEqual({ method: 'atomic', reset: false });
      expect(request).toHaveBeenCalledTimes(2);
    } finally {
      vi.useRealTimers();
    }
  });

  it('keeps the exact-amount vault approval on a vault without permit support', async () => {
    getVaultPermit2.mockResolvedValue(null);

    expect(await planErc20Send(args)).toEqual({
      method: 'approve',
      spender: VAULT,
      amount: 100n,
      currentAllowance: 0n,
      target: 'vault',
    });
    expect(getPermitDomain).not.toHaveBeenCalled();
  });

  it('keeps the vault approval for a contract wallet', async () => {
    // permit recovers an ECDSA signer, which a contract wallet is not
    isSmartContract.mockResolvedValue(true);
    getPermitDomain.mockResolvedValue(DOMAIN);

    expect(await planErc20Send(args)).toMatchObject({ method: 'approve', target: 'vault' });
    expect(isSmartContract).toHaveBeenCalledWith(ALICE, 1);
  });

  it('keeps the vault approval when the wallet code cannot be read, rather than failing the plan', async () => {
    // The plain approval is what every wallet got before; an RPC blip is not a reason to
    // fail the status read, and the safe assumption about an unreadable wallet is "contract"
    isSmartContract.mockRejectedValue(new Error('rpc down'));
    getPermitDomain.mockResolvedValue(DOMAIN);

    expect(await planErc20Send(args)).toMatchObject({ method: 'approve', target: 'vault' });
  });

  it('signs an EIP-2612 permit for a token that has one', async () => {
    getPermitDomain.mockResolvedValue(DOMAIN);
    allowances({ permit2: maxUint256 }); // an open Permit2 allowance changes nothing

    expect(await planErc20Send(args)).toEqual({ method: 'permit', domain: DOMAIN });
    expect(getPermitDomain).toHaveBeenCalledWith(1, TOKEN, ALICE);
  });

  it('signs through Permit2 when it already holds an allowance', async () => {
    allowances({ permit2: 100n });

    expect(await planErc20Send(args)).toEqual({ method: 'permit2', permit2: PERMIT2 });
  });

  it('asks for one unlimited Permit2 approval otherwise', async () => {
    allowances({ permit2: 40n });

    expect(await planErc20Send(args)).toEqual({
      method: 'approve',
      spender: PERMIT2,
      amount: maxUint256,
      currentAllowance: 40n,
      target: 'permit2',
    });
  });

  it('falls back to the vault approval where Permit2 has no code', async () => {
    isPermit2Deployed.mockResolvedValue(false);

    expect(await planErc20Send(args)).toMatchObject({ method: 'approve', spender: VAULT, target: 'vault' });
  });

  it('skips a flow the chain already rejected for the token', async () => {
    getPermitDomain.mockResolvedValue(DOMAIN);
    allowances({ permit2: 100n });
    isPermitUnusable.mockImplementation(
      (_chainId: number, _token: Address, _owner: Address, method: string) => method === 'permit',
    );

    expect(await planErc20Send(args)).toEqual({ method: 'permit2', permit2: PERMIT2 });
    expect(getPermitDomain).not.toHaveBeenCalled();
    // Asked for this wallet: what was ruled out was its signing, not the token's
    expect(isPermitUnusable).toHaveBeenCalledWith(1, TOKEN, ALICE, 'permit');

    isPermitUnusable.mockReturnValue(true);
    expect(await planErc20Send(args)).toMatchObject({ method: 'approve', target: 'vault' });
  });
});
