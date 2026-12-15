/**
 * A retry the user turns down in their wallet is reported as their own cancellation, however
 * viem wraps the refusal. Only MetaMask's wording is rewrapped as a bare UserRejectedRequestError
 * on the way out (Bridge.ts); other wallets reach the dialog inside viem's TransactionExecutionError,
 * or inside the ContractFunctionExecutionError writeContract adds on top.
 */
import { tick } from 'svelte';
import {
  ContractFunctionExecutionError,
  InsufficientFundsError,
  TransactionExecutionError,
  UserRejectedRequestError,
} from 'viem';
import { vi } from 'vitest';

window.matchMedia = vi.fn().mockReturnValue({
  matches: true,
  addEventListener: vi.fn(),
  removeEventListener: vi.fn(),
}) as never;

vi.mock('svelte-i18n', async () => {
  const { readable } = await import('svelte/store');
  return { t: readable((key: string) => key), locale: readable('en'), init: vi.fn(), addMessages: vi.fn() };
});
vi.mock('$chainConfig', () => ({ chainConfig: {} }));
vi.mock('$components/NotificationToast/NotificationToast.svelte', () => ({
  errorToast: vi.fn(),
  warningToast: vi.fn(),
  infoToast: vi.fn(),
  successToast: vi.fn(),
}));
// The wallet round trip is scripted by the test
vi.mock('$components/Dialogs/Claim.svelte', async () => ({
  default: (await import('../../../tests/ClaimStub.svelte')).default,
}));
vi.mock('../Shared/ClaimPreCheck.svelte', async () => ({
  default: (await import('../../../tests/PreCheckStub.svelte')).default,
}));
vi.mock('../Shared', async () => ({
  ClaimConfirmStep: (await import('../Shared/ClaimConfirmStep.svelte')).default,
  ReviewStep: (await import('../../../tests/StubComponent.svelte')).default,
}));
// The real quota guard and error explanation run; only the reads of the quota, which reach the
// chain, are scripted, and a wallet rejection never asks for them
const getClaimQuotaVerdict = vi.hoisted(() => vi.fn());
const isClaimRefusedByQuota = vi.hoisted(() => vi.fn());
const isOutOfQuotaAboveMax = vi.hoisted(() => vi.fn());
vi.mock('$libs/bridge/checkQuota', async (importOriginal) => ({
  ...(await importOriginal<typeof import('$libs/bridge/checkQuota')>()),
  getClaimQuotaVerdict,
  isClaimRefusedByQuota,
  isOutOfQuotaAboveMax,
}));
vi.mock('../Shared/dialogTransactionFlow', () => ({ reportDialogTransaction: vi.fn() }));

import { errorToast, warningToast } from '$components/NotificationToast/NotificationToast.svelte';
import { type BridgeTransaction, MessageStatus } from '$libs/bridge';
import { ClaimQuotaVerdict } from '$libs/bridge/checkQuota';
import { TokenType } from '$libs/token';
import { account } from '$stores/account';

import { claimControl } from '../../../tests/ClaimStub.svelte';
import RetryDialog from './RetryDialog.svelte';
import { selectedRetryMethod } from './state';
import { RETRY_OPTION, RetrySteps } from './types';

const ADDRESS = '0x1111111111111111111111111111111111111111';

const bridgeTx = {
  srcTxHash: '0xaaaa',
  msgHash: '0xcccc',
  status: MessageStatus.RETRIABLE,
  msgStatus: MessageStatus.RETRIABLE,
  from: ADDRESS,
  amount: 1n,
  symbol: 'ETH',
  decimals: 18,
  srcChainId: 1n,
  destChainId: 2n,
  tokenType: TokenType.ETH,
  message: {
    srcChainId: 1n,
    destChainId: 2n,
    from: ADDRESS,
    to: ADDRESS,
    srcOwner: ADDRESS,
    destOwner: ADDRESS,
    value: 1n,
    data: '0x',
    fee: 0n,
    gasLimit: 1,
    id: 1n,
  },
} as unknown as BridgeTransaction;

const flush = async () => {
  await new Promise((resolve) => setTimeout(resolve, 0));
  await tick();
};

let target: HTMLElement;
let component: RetryDialog | null = null;

/** The Retry button of the confirm step */
const retryButton = () => target.querySelector('#actions button') as HTMLButtonElement | null;

/** Mounts open on the pre-check, which passes at once, then moves to the confirm step */
const mountAtConfirm = async (tx: BridgeTransaction = bridgeTx) => {
  component = new RetryDialog({ target, props: { bridgeTx: tx, dialogOpen: true } });
  await flush();
  component.$set({ activeStep: RetrySteps.CONFIRM });
  await flush();
  expect(retryButton()?.disabled).toBe(false);
};

const retryAndFailWith = async (error: unknown) => {
  claimControl.next = Promise.resolve({ error });
  retryButton()!.click();
  await flush();
  await flush();
};

const rejection = () => new UserRejectedRequestError(new Error('User rejected the request.'));
/** How viem's wallet send path wraps what the wallet said */
const walletSend = (cause: UserRejectedRequestError | InsufficientFundsError) =>
  new TransactionExecutionError(cause, { account: { address: ADDRESS, type: 'json-rpc' } });

beforeEach(() => {
  vi.clearAllMocks();
  getClaimQuotaVerdict.mockResolvedValue(ClaimQuotaVerdict.ALLOWED);
  isClaimRefusedByQuota.mockResolvedValue(false);
  isOutOfQuotaAboveMax.mockResolvedValue(false);
  selectedRetryMethod.set(RETRY_OPTION.CONTINUE);
  account.set({ address: ADDRESS, isConnected: true } as never);
  claimControl.next = undefined;
  target = document.createElement('div');
  document.body.appendChild(target);
});

afterEach(() => {
  component?.$destroy();
  component = null;
  target.remove();
});

describe('a retry turned down in the wallet', () => {
  it.each([
    ['as a bare UserRejectedRequestError', rejection],
    ['inside the TransactionExecutionError of a wallet send', () => walletSend(rejection())],
    [
      'inside the ContractFunctionExecutionError of writeContract',
      () =>
        new ContractFunctionExecutionError(walletSend(rejection()), {
          abi: [],
          functionName: 'retryMessage',
        }),
    ],
  ])('is reported as cancelled when it arrives %s', async (_, makeError) => {
    await mountAtConfirm();

    await retryAndFailWith(makeError());

    expect(warningToast).toHaveBeenCalledWith({ title: 'transactions.actions.claim.rejected.title' });
    expect(errorToast).not.toHaveBeenCalled();
    expect(getClaimQuotaVerdict).toHaveBeenCalledOnce(); // the guard's, before sending; none after
    expect(retryButton()?.disabled).toBe(false);
  });

  it('still reports any other failure as a failed retry', async () => {
    await mountAtConfirm();

    await retryAndFailWith(new Error('nonce too low'));

    expect(errorToast).toHaveBeenCalledWith({ title: 'bridge.errors.retry_error' });
    expect(warningToast).not.toHaveBeenCalled();
  });
});

describe('an ordinary retry above the maximum quota', () => {
  // No refill lifts it, so the dialog says what can still be done rather than asking to wait
  it.each([
    // The vault's shortfall fails only the delivery, so a final retry marks it FAILED for recall
    ['an ERC20', TokenType.ERC20, 'bridge.errors.claim.quota_above_max_retry'],
    // Ether's quota is debited once the value is delivered, so a final retry reverts as well
    ['Ether', TokenType.ETH, 'bridge.errors.claim.quota_above_max_refused'],
  ])('is refused for %s with what can still be done', async (_, tokenType, key) => {
    getClaimQuotaVerdict.mockResolvedValue(ClaimQuotaVerdict.REFUSED_ABOVE_MAX);
    await mountAtConfirm({ ...bridgeTx, tokenType });

    retryButton()!.click();
    await flush();

    expect(warningToast).toHaveBeenCalledWith({ title: `${key}.title`, message: `${key}.message` });
    expect(errorToast).not.toHaveBeenCalled();
    expect(retryButton()?.disabled).toBe(false);
  });
});

describe('a failed retry, as the quota stands now', () => {
  // The quota would refuse an ordinary retry of this message now, and the wallet lacked gas funds
  const outOfGasFunds = () => walletSend(new InsufficientFundsError({}));
  const quotaReached = {
    title: 'bridge.errors.claim.quota_reached.title',
    message: 'bridge.errors.claim.quota_reached.message',
  };
  beforeEach(() => {
    vi.spyOn(console, 'error').mockImplementation(() => {});
    isClaimRefusedByQuota.mockResolvedValue(true);
  });

  it('is not put down to the quota for a final retry, which was sent whatever the quota held', async () => {
    await mountAtConfirm();
    // Chosen on the select step, which mounting resets
    selectedRetryMethod.set(RETRY_OPTION.RETRY_ONCE);

    await retryAndFailWith(outOfGasFunds());

    expect(errorToast).toHaveBeenCalledWith({ title: 'bridge.errors.retry_error' });
    expect(errorToast).not.toHaveBeenCalledWith(quotaReached);
    expect(isClaimRefusedByQuota).not.toHaveBeenCalled();
  });

  it('is put down to the quota for a final retry the contract says failed to deliver again', async () => {
    // With recall disabled, a final retry whose delivery fails reverts with B_RETRY_FAILED
    await mountAtConfirm();
    selectedRetryMethod.set(RETRY_OPTION.RETRY_ONCE);

    await retryAndFailWith({ cause: { data: { errorName: 'B_RETRY_FAILED' } } });

    expect(errorToast).toHaveBeenCalledWith(quotaReached);
  });

  it('still reports a final retry the simulation refused for the quota', async () => {
    await mountAtConfirm();
    // Chosen on the select step, which mounting resets
    selectedRetryMethod.set(RETRY_OPTION.RETRY_ONCE);

    await retryAndFailWith({ cause: { data: { errorName: 'QM_OUT_OF_QUOTA' } } });

    expect(errorToast).toHaveBeenCalledWith(quotaReached);
  });

  it('is put down to the quota for an ordinary retry, which the quota has moved under since', async () => {
    await mountAtConfirm();

    await retryAndFailWith(outOfGasFunds());

    expect(errorToast).toHaveBeenCalledWith(quotaReached);
  });
});

describe('a retry the contract refuses for more than the maximum quota', () => {
  it('says no refill delivers it, without pointing an ERC20 to the final retry', async () => {
    // The refusal is Bridge's own Ether debit, which a final retry does not get round
    vi.spyOn(console, 'error').mockImplementation(() => {});
    isOutOfQuotaAboveMax.mockResolvedValue(true);
    await mountAtConfirm({ ...bridgeTx, tokenType: TokenType.ERC20 });

    await retryAndFailWith({ cause: { data: { errorName: 'QM_OUT_OF_QUOTA' } } });

    expect(errorToast).toHaveBeenCalledWith({
      title: 'bridge.errors.claim.quota_above_max_refused.title',
      message: 'bridge.errors.claim.quota_above_max_refused.message',
    });
    expect(warningToast).not.toHaveBeenCalled();
  });
});
