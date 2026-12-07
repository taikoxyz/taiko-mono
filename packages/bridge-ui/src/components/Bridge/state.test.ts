/**
 * The ERC20 send plan is read for one token and does not outlive the selection. It is cleared
 * the moment the selection moves - synchronously, so nothing can act on a plan for a token
 * that is no longer selected - and kept across a refresh that rebuilds the same token.
 */
import { get } from 'svelte/store';
import { vi } from 'vitest';

vi.mock('$bridgeConfig');
vi.mock('@wagmi/core');

import type { Chain } from 'viem';

import { QuotaStatus } from '$libs/bridge/checkQuota';
import { type Token, TokenType } from '$libs/token';
import { connectedSourceChain } from '$stores/network';

import {
  destNetwork,
  enteredAmount,
  erc20SendPlan,
  gasLimitZero,
  processingFee,
  quotaLimits,
  quotaStatus,
  selectedToken,
} from './state';

const usdc = {
  type: TokenType.ERC20,
  symbol: 'USDC',
  name: 'USD Coin',
  decimals: 6,
  addresses: { 1: '0x0000000000000000000000000000000000000aaa' },
} as Token;
const usdt = {
  ...usdc,
  symbol: 'USDT',
  name: 'Tether',
  addresses: { 1: '0x0000000000000000000000000000000000000bbb' },
} as Token;
const plan = { method: 'sendToken' } as const;

beforeEach(() => {
  selectedToken.set(null);
  erc20SendPlan.set(null);
});

describe('erc20SendPlan', () => {
  it('is cleared the moment the selection moves to another token', () => {
    selectedToken.set(usdc);
    erc20SendPlan.set(plan);

    selectedToken.set(usdt);

    expect(get(erc20SendPlan)).toBeNull();
  });

  it('survives a refresh that rebuilds the same token', () => {
    selectedToken.set(usdc);
    erc20SendPlan.set(plan);

    selectedToken.set({ ...usdc });

    expect(get(erc20SendPlan)).toEqual(plan);
  });

  it('is cleared when the selection is dropped', () => {
    selectedToken.set(usdc);
    erc20SendPlan.set(plan);

    selectedToken.set(null);

    expect(get(erc20SendPlan)).toBeNull();
  });
});

describe('quotaStatus', () => {
  const eth = { type: TokenType.ETH, symbol: 'ETH', name: 'Ether', decimals: 18, addresses: {} } as Token;
  const limits = { available: 40n, max: 100n, exactAmount: true };

  beforeEach(() => {
    enteredAmount.set(0n);
    processingFee.set(0n);
    gasLimitZero.set(false);
    quotaLimits.set(null);
  });

  it('follows the entered amount against the quota', () => {
    selectedToken.set(usdc);
    quotaLimits.set(limits);

    enteredAmount.set(40n);
    expect(get(quotaStatus)).toBe(QuotaStatus.OK);
    enteredAmount.set(41n);
    expect(get(quotaStatus)).toBe(QuotaStatus.EXCEEDS_AVAILABLE);
    enteredAmount.set(101n);
    expect(get(quotaStatus)).toBe(QuotaStatus.EXCEEDS_MAX);
  });

  it('follows a fee changed after the amount was entered, for Ether', () => {
    selectedToken.set(eth);
    quotaLimits.set(limits);
    enteredAmount.set(95n);
    expect(get(quotaStatus)).toBe(QuotaStatus.EXCEEDS_AVAILABLE);

    processingFee.set(6n);
    expect(get(quotaStatus)).toBe(QuotaStatus.EXCEEDS_MAX);

    gasLimitZero.set(true);
    expect(get(quotaStatus)).toBe(QuotaStatus.EXCEEDS_AVAILABLE);
  });

  it('drops the quota of a token the user has switched away from', () => {
    selectedToken.set(usdc);
    quotaLimits.set(limits);

    selectedToken.set({ ...usdc });
    expect(get(quotaLimits)).toEqual(limits);

    selectedToken.set(usdt);
    expect(get(quotaLimits)).toBeNull();
  });

  it('drops the quota of a route the user has moved away from, wherever the move was made', () => {
    const chain = (id: number) => ({ id }) as Chain;
    selectedToken.set(usdc);
    connectedSourceChain.set(chain(167000));
    destNetwork.set(chain(1));
    quotaLimits.set(limits);

    // The same route, rebuilt
    connectedSourceChain.set(chain(167000));
    destNetwork.set(chain(1));
    expect(get(quotaLimits)).toEqual(limits);

    destNetwork.set(chain(2));
    expect(get(quotaLimits)).toBeNull();

    quotaLimits.set(limits);
    connectedSourceChain.set(chain(3));
    expect(get(quotaLimits)).toBeNull();
  });
});
