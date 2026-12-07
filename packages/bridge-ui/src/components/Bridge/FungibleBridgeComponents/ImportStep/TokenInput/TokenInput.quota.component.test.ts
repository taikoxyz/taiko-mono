/**
 * The destination chain's withdrawal quota, checked while the amount is entered. With X the
 * quota available now and Y the maximum it refills to, an amount z:
 *   - z > Y could never be claimed, so it is refused;
 *   - X < z <= Y is claimable once the quota refills, so it is allowed with a warning;
 *   - z <= X is claimable now, so nothing is shown.
 */
import { tick } from 'svelte';
import { get } from 'svelte/store';
import { vi } from 'vitest';

window.matchMedia = vi.fn().mockReturnValue({
  matches: true,
  addEventListener: vi.fn(),
  removeEventListener: vi.fn(),
}) as never;

// Interpolated values are echoed after the key, so the messages can be checked for them
vi.mock('svelte-i18n', async () => {
  const { readable } = await import('svelte/store');
  return {
    t: readable((key: string, options?: { values?: Record<string, unknown> }) =>
      options?.values ? `${key} ${JSON.stringify(options.values)}` : key,
    ),
    locale: readable('en'),
    init: vi.fn(),
    addMessages: vi.fn(),
  };
});

vi.mock('$components/TokenDropdown', async () => ({
  TokenDropdown: (await import('../../../../../tests/StubComponent.svelte')).default,
}));

const fetchBalance = vi.fn();
vi.mock('$libs/token', async (importOriginal) => ({
  ...(await importOriginal<typeof import('$libs/token')>()),
  fetchBalance: (...args: unknown[]) => fetchBalance(...args),
}));

vi.mock('$libs/util/balance', () => ({
  refreshUserBalance: vi.fn().mockResolvedValue(undefined),
  renderBalance: (balance: { formatted?: string; symbol?: string } | null | undefined) =>
    balance ? `${balance.formatted ?? '0'} ${balance.symbol ?? ''}` : '0.00',
  renderEthBalance: () => '0 ETH',
}));

const getMaxAmountToBridge = vi.fn();
vi.mock('$libs/bridge', async (importOriginal) => ({
  ...(await importOriginal<typeof import('$libs/bridge')>()),
  getMaxAmountToBridge: (...args: unknown[]) => getMaxAmountToBridge(...args),
}));

const getQuotaLimits = vi.fn();
vi.mock('$libs/bridge/checkQuota', async (importOriginal) => ({
  ...(await importOriginal<typeof import('$libs/bridge/checkQuota')>()),
  getQuotaLimits: (...args: unknown[]) => getQuotaLimits(...args),
}));

// The route these tests withdraw on, given a quota manager so the real lookup can run against it
vi.mock('$bridgeConfig', async (importOriginal) => {
  const original = await importOriginal<typeof import('$bridgeConfig')>();
  return {
    ...original,
    routingContractsMap: {
      ...original.routingContractsMap,
      1: {
        ...original.routingContractsMap[1],
        167000: { quotaManagerAddress: '0x1000000000000000000000000000000000000006' },
      },
    },
  };
});

// Hoisted: the factory below runs while the imports load, before top-level constants exist
const getTokenAddresses = vi.hoisted(() => vi.fn());
vi.mock('$libs/token/getTokenAddresses', async (importOriginal) => {
  const original = await importOriginal<typeof import('$libs/token/getTokenAddresses')>();
  getTokenAddresses.mockImplementation(original.getTokenAddresses);
  return { getTokenAddresses };
});

import {
  checkingQuota,
  destNetwork,
  enteredAmount,
  gasLimitZero,
  processingFee,
  quotaLimits,
  selectedToken,
  tokenBalance,
} from '$components/Bridge/state';
import { TokenType } from '$libs/token';
import { account } from '$stores/account';
import { ethBalance } from '$stores/balance';
import { connectedSourceChain } from '$stores/network';

import TokenInputHarness from '../../../../../tests/TokenInputHarness.svelte';

const { getQuotaLimits: lookUpQuota, QUOTA_READ_TIMEOUT_MS } =
  await vi.importActual<typeof import('$libs/bridge/checkQuota')>('$libs/bridge/checkQuota');

const USDC = 1_000_000n;
const ETH = 10n ** 18n;

const usdc = { type: TokenType.ERC20, symbol: 'USDC', name: 'USDC', decimals: 6, addresses: {} };
const eth = { type: TokenType.ETH, symbol: 'ETH', name: 'Ether', decimals: 18, addresses: {} };

let target: HTMLElement;
let component: { $destroy: () => void } | null = null;

/** Lets `ms` pass, on the test clock when one is installed */
const wait = async (ms: number) => {
  if (vi.isFakeTimers()) await vi.advanceTimersByTimeAsync(ms);
  else await new Promise((resolve) => setTimeout(resolve, ms));
  await tick();
};

const flush = () => wait(0);

/** validateAmount is debounced by 300ms behind the input event */
const settle = () => wait(350);

const type = async (value: string) => {
  const input = target.querySelector('input') as HTMLInputElement;
  input.value = value;
  input.dispatchEvent(new Event('input', { bubbles: true }));
  await settle();
};

const clickMax = async () => {
  (target.querySelector('button.max-button') as HTMLButtonElement).click();
  await flush();
};

const text = () => target.textContent ?? '';
const validInput = () => target.querySelector('[data-testid="valid-input"]')?.textContent === 'true';
const inputValue = () => (target.querySelector('input') as HTMLInputElement).value;
const warningShown = () => text().includes('bridge.alerts.quota_exceeds_available');
const refusalShown = () => text().includes('bridge.errors.quota_exceeds_max');

/** Mounts the input with a balance far above any quota in these tests */
const mount = async (token: typeof usdc | typeof eth | null, balance: bigint) => {
  selectedToken.set(token as never);
  const decimals = token?.decimals ?? 18;
  const symbol = token?.symbol ?? '';
  fetchBalance.mockResolvedValue({ value: balance, decimals, symbol, formatted: '' });
  tokenBalance.set(token ? ({ value: balance, decimals, symbol, formatted: '' } as never) : null);
  target = document.createElement('div');
  document.body.appendChild(target);
  component = new TokenInputHarness({ target, props: {} });
  await flush();
};

beforeEach(() => {
  fetchBalance.mockReset();
  getMaxAmountToBridge.mockReset();
  getQuotaLimits.mockReset().mockResolvedValue({ available: 2n * USDC, max: 10n * USDC, exactAmount: true });
  enteredAmount.set(0n);
  processingFee.set(0n);
  gasLimitZero.set(false);
  quotaLimits.set(null);
  checkingQuota.set(false);
  account.set({ address: '0x1111111111111111111111111111111111111111', isConnected: true } as never);
  connectedSourceChain.set({ id: 167000 } as never);
  destNetwork.set({ id: 1, name: 'Ethereum' } as never);
  ethBalance.set(ETH);
});

afterEach(() => {
  component?.$destroy();
  component = null;
  target.remove();
  vi.useRealTimers();
});

describe('an ERC20 withdrawal against the destination quota', () => {
  beforeEach(async () => {
    await mount(usdc, 1_000n * USDC);
  });

  it('reads the quota for the selected token on the selected route', () => {
    expect(getQuotaLimits).toHaveBeenCalledWith({
      token: expect.objectContaining({ symbol: 'USDC' }),
      srcChainId: 167000,
      destChainId: 1,
    });
  });

  it('shows nothing for an amount within the available quota', async () => {
    await type('2');

    expect(warningShown()).toBe(false);
    expect(refusalShown()).toBe(false);
    expect(validInput()).toBe(true);
  });

  it('warns, but allows, an amount above the available quota and within the maximum', async () => {
    await type('2.000001');
    expect(warningShown()).toBe(true);
    expect(validInput()).toBe(true);

    // Claimable once the quota has fully refilled
    await type('10');
    expect(warningShown()).toBe(true);
    expect(refusalShown()).toBe(false);
    expect(validInput()).toBe(true);
  });

  it('refuses an amount above the maximum quota, naming the maximum', async () => {
    await type('10.000001');

    expect(refusalShown()).toBe(true);
    expect(text()).toContain('"max":"10"');
    expect(text()).toContain('"chain":"Ethereum"');
    expect(validInput()).toBe(false);

    await type('9');
    expect(refusalShown()).toBe(false);
    expect(validInput()).toBe(true);
  });

  it('warns, rather than refuses, above the maximum for a token whose transfer fee could bring it within', async () => {
    getQuotaLimits.mockResolvedValue({ available: 2n * USDC, max: 10n * USDC, exactAmount: false });
    selectedToken.set({
      ...usdc,
      symbol: 'FEE',
      addresses: { 167000: '0x00000000000000000000000000000000000000fe' },
    } as never);
    await flush();

    await type('10.1');

    expect(refusalShown()).toBe(false);
    expect(text()).toContain('bridge.alerts.quota_may_exceed_max');
    expect(validInput()).toBe(true);
  });

  it('caps MAX at the maximum quota', async () => {
    getMaxAmountToBridge.mockResolvedValue(1_000n * USDC);

    await clickMax();

    expect(inputValue()).toBe('10');
    expect(get(enteredAmount)).toBe(10n * USDC);
  });

  it('does not read the quota again for a rebuilt copy of the same token', async () => {
    selectedToken.set({ ...usdc } as never);
    await flush();

    expect(getQuotaLimits).toHaveBeenCalledTimes(1);
  });

  it('reads the quota again when the route changes', async () => {
    getQuotaLimits.mockResolvedValue(null);
    destNetwork.set({ id: 17000, name: 'Holesky' } as never);
    await flush();

    expect(getQuotaLimits).toHaveBeenLastCalledWith(expect.objectContaining({ destChainId: 17000 }));
    await type('500');
    expect(refusalShown()).toBe(false);
    expect(validInput()).toBe(true);
  });
});

describe('a fresh load', () => {
  it('mounts before a token is selected, then reads the quota once one is', async () => {
    // The dropdown selects ETH in its own onMount, after this input has mounted: until then
    // the selection is the store's initial null
    await mount(null, 0n);
    expect(getQuotaLimits).not.toHaveBeenCalled();

    selectedToken.set(usdc as never);
    await flush();
    expect(getQuotaLimits).toHaveBeenCalledWith(expect.objectContaining({ srcChainId: 167000, destChainId: 1 }));
  });
});

describe('while the quota is unknown', () => {
  it('holds Continue until the quota for the selection has been read', async () => {
    let resolveQuota!: (value: unknown) => void;
    getQuotaLimits.mockReturnValue(new Promise((resolve) => (resolveQuota = resolve)));
    await mount(usdc, 1_000n * USDC);

    await type('500');
    expect(validInput()).toBe(false);
    // The disabled Continue is explained
    expect(text()).toContain('bridge.alerts.quota_checking');

    resolveQuota({ available: 2n * USDC, max: 10n * USDC, exactAmount: true });
    await flush();
    expect(refusalShown()).toBe(true);
    expect(validInput()).toBe(false);
    expect(text()).not.toContain('bridge.alerts.quota_checking');
  });

  it('says nothing about the quota read until an amount is entered', async () => {
    getQuotaLimits.mockReturnValue(new Promise(() => {}));
    await mount(usdc, 1_000n * USDC);

    expect(text()).not.toContain('bridge.alerts.quota_checking');
  });

  it('lets MAX wait for the quota rather than fill in an amount it refuses', async () => {
    let resolveQuota!: (value: unknown) => void;
    getQuotaLimits.mockReturnValue(new Promise((resolve) => (resolveQuota = resolve)));
    getMaxAmountToBridge.mockResolvedValue(1_000n * USDC);
    await mount(usdc, 1_000n * USDC);

    await clickMax();
    // The click is seen to be waiting, not lost
    expect(text()).toContain('bridge.alerts.quota_checking');
    resolveQuota({ available: 2n * USDC, max: 10n * USDC, exactAmount: true });
    await flush();

    expect(get(enteredAmount)).toBe(10n * USDC);
    expect(text()).not.toContain('bridge.alerts.quota_checking');
  });

  it('does not carry the MAX wait hint over to a newly selected token', async () => {
    getQuotaLimits.mockReturnValue(new Promise(() => {}));
    getMaxAmountToBridge.mockResolvedValue(1_000n * USDC);
    await mount(usdc, 1_000n * USDC);
    await clickMax();
    expect(text()).toContain('bridge.alerts.quota_checking');

    // ETH's own quota read is pending too, but no MAX was clicked for it
    selectedToken.set(eth as never);
    await flush();

    expect(get(enteredAmount)).toBe(0n);
    expect(text()).not.toContain('bridge.alerts.quota_checking');
  });

  it('drops the MAX wait hint when the balance estimate fails, since that click fills nothing', async () => {
    getQuotaLimits.mockReturnValue(new Promise(() => {}));
    getMaxAmountToBridge.mockRejectedValue(new Error('estimate failed'));
    await mount(usdc, 1_000n * USDC);

    await clickMax();

    expect(get(enteredAmount)).toBe(0n);
    expect(text()).not.toContain('bridge.alerts.quota_checking');
  });

  describe('with a lookup that never answers', () => {
    // viem's request timeout ends once the response headers arrive, so a body that stalls after
    // them leaves the read pending; here the token resolution stalls, which no request timeout covers
    beforeEach(async () => {
      vi.useFakeTimers();
      getQuotaLimits.mockImplementation(lookUpQuota);
      // Once, for the one lookup the mount starts, so the stall does not outlive these tests
      getTokenAddresses.mockReturnValueOnce(new Promise(() => {}));
      await mount(usdc, 1_000n * USDC);
    });

    it('gives up at the deadline and allows the transfer', async () => {
      await type('500');
      expect(validInput()).toBe(false);

      await wait(QUOTA_READ_TIMEOUT_MS);

      expect(get(checkingQuota)).toBe(false);
      expect(refusalShown()).toBe(false);
      expect(warningShown()).toBe(false);
      expect(validInput()).toBe(true);
    });

    it('fills in MAX once the deadline has passed', async () => {
      getMaxAmountToBridge.mockResolvedValue(1_000n * USDC);

      await clickMax();
      expect(get(enteredAmount)).toBe(0n);

      await wait(QUOTA_READ_TIMEOUT_MS);
      await settle();

      expect(inputValue()).toBe('1000');
      expect(get(enteredAmount)).toBe(1_000n * USDC);
      expect(validInput()).toBe(true);
    });
  });

  it('allows the transfer when the quota cannot be read', async () => {
    getQuotaLimits.mockRejectedValue(new Error('rpc down'));
    await mount(usdc, 1_000n * USDC);

    await type('500');

    expect(refusalShown()).toBe(false);
    expect(warningShown()).toBe(false);
    expect(validInput()).toBe(true);
  });
});

describe('an Ether withdrawal against the destination quota', () => {
  beforeEach(async () => {
    getQuotaLimits.mockResolvedValue({ available: ETH, max: ETH, exactAmount: true });
    processingFee.set(ETH / 1000n);
    await mount(eth, 100n * ETH);
  });

  it('counts the processing fee, which the claim also consumes', async () => {
    await type('0.999');
    expect(refusalShown()).toBe(false);
    expect(validInput()).toBe(true);

    await type('0.9991');
    expect(refusalShown()).toBe(true);
    // The most that can be typed, with the fee set aside
    expect(text()).toContain('"max":"0.999"');
    expect(validInput()).toBe(false);
  });

  it('shows a maximum below the display precision in full, rather than as zero', async () => {
    // The fee leaves 0.0000005 ETH of quota, which six decimals would show as "at most 0"
    processingFee.set(ETH - 500_000_000_000n);
    await flush();

    await type('0.0000006');

    expect(refusalShown()).toBe(true);
    expect(text()).toContain('"max":"0.0000005"');
  });

  it('leaves room for the processing fee when filling in MAX', async () => {
    getMaxAmountToBridge.mockResolvedValue(50n * ETH);

    await clickMax();

    expect(get(enteredAmount)).toBe(ETH - ETH / 1000n);
  });

  it('shows why MAX cannot fit when the fee alone is above the maximum, rather than filling in 0', async () => {
    processingFee.set(2n * ETH);
    getMaxAmountToBridge.mockResolvedValue(50n * ETH);
    await flush();

    await clickMax();

    expect(get(enteredAmount)).toBe(50n * ETH);
    // Says the fee is what leaves no room, rather than "at most 0"
    expect(text()).toContain('bridge.errors.quota_fee_exceeds_max');
    expect(refusalShown()).toBe(false);
    expect(validInput()).toBe(false);
  });
});
