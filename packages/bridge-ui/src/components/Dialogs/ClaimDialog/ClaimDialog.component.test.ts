/**
 * Closing the claim dialog does not cancel a claim that is already in the wallet or on chain.
 *
 * Escape, the X button and the backdrop all reset the dialog. Reset used to rewind the steps
 * and clear `claiming` whenever no transaction hash had arrived yet - which is the whole
 * window in which the wallet prompt is open - so reopening the dialog from the row offered
 * a fresh, enabled Claim button for the same message, and a user who signed both paid for a
 * second transaction that reverts.
 */
import { tick } from 'svelte';
import { ContractFunctionExecutionError, TransactionExecutionError, UserRejectedRequestError } from 'viem';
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
// The quota check reads the chain; what matters here is the guard's contract of raising the
// claiming flag and running the claim. The tests of the quota verdict itself run the real guard
// against a scripted verdict
const quotaGuard = vi.hoisted(() => ({ real: false }));
vi.mock('./quota', async (importOriginal) => {
  const actual = await importOriginal<typeof import('./quota')>();
  return {
    claimWithQuotaGuard: async (args: Parameters<typeof actual.claimWithQuotaGuard>[0]) => {
      if (quotaGuard.real) return actual.claimWithQuotaGuard(args);
      args.setClaiming(true);
      await args.claim();
    },
    showQuotaToastForClaimError: async (...args: Parameters<typeof actual.showQuotaToastForClaimError>) =>
      quotaGuard.real ? actual.showQuotaToastForClaimError(...args) : false,
  };
});
const getClaimQuotaVerdict = vi.hoisted(() => vi.fn());
const isOutOfQuotaAboveMax = vi.hoisted(() => vi.fn());
vi.mock('$libs/bridge/checkQuota', async (importOriginal) => ({
  ...(await importOriginal<typeof import('$libs/bridge/checkQuota')>()),
  getClaimQuotaVerdict,
  isOutOfQuotaAboveMax,
}));
const reportDialogTransaction = vi.fn();
vi.mock('../Shared/dialogTransactionFlow', () => ({
  reportDialogTransaction: (...args: unknown[]) => reportDialogTransaction(...args),
}));

import { errorToast, warningToast } from '$components/NotificationToast/NotificationToast.svelte';
import { type BridgeTransaction, MessageStatus } from '$libs/bridge';
import { ClaimQuotaVerdict } from '$libs/bridge/checkQuota';
import { BlockNotSyncedError, ProofGenerationError, WrongBridgeConfigError } from '$libs/error';
import { TokenType } from '$libs/token';
import { account } from '$stores/account';

import { claimControl, type ScriptedOutcome } from '../../../tests/ClaimStub.svelte';
import ClaimDialog from './ClaimDialog.svelte';
import { ClaimSteps } from './types';

const ADDRESS = '0x1111111111111111111111111111111111111111';

const bridgeTx = {
  srcTxHash: '0xaaaa',
  msgHash: '0xcccc',
  status: MessageStatus.NEW,
  msgStatus: MessageStatus.NEW,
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
let component: ClaimDialog | null = null;

/** The Claim button of the confirm step, absent on any other step */
const claimButton = () => target.querySelector('#actions button') as HTMLButtonElement | null;
const preCheck = () => target.querySelector('[data-testid="pre-check"]');
const pressEscape = () => document.dispatchEvent(new KeyboardEvent('keydown', { key: 'Escape', bubbles: true }));
const reopen = async () => {
  component!.$set({ dialogOpen: true });
  // The close-on-escape action re-attaches its listeners a macrotask after the update lands
  await tick();
  await flush();
};

/** Mounts open on the pre-check, which passes at once, then moves to the confirm step */
const mountAtConfirm = async () => {
  component = new ClaimDialog({ target, props: { bridgeTx, dialogOpen: true } });
  await flush();
  component.$set({ activeStep: ClaimSteps.CONFIRM });
  await flush();
  expect(claimButton()?.disabled).toBe(false);
};

const scriptWalletPrompt = () => {
  let resolveOutcome!: (outcome: ScriptedOutcome) => void;
  claimControl.next = new Promise<ScriptedOutcome>((resolve) => (resolveOutcome = resolve));
  return resolveOutcome;
};

const rejectedByWallet = () => ({ error: new UserRejectedRequestError(new Error('rejected')) });

beforeEach(() => {
  vi.clearAllMocks();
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

describe('closing the claim dialog while a claim is in flight', () => {
  it('keeps the claim off the table while the wallet prompt is open', async () => {
    await mountAtConfirm();
    const walletAnswers = scriptWalletPrompt();
    claimButton()!.click();
    await flush();
    expect(claimButton()?.disabled).toBe(true);

    pressEscape();
    await flush();
    await reopen();

    // Still on the confirm step, and Claim still disabled: the first request is in the wallet
    expect(preCheck()).toBeNull();
    expect(claimButton()?.disabled).toBe(true);

    walletAnswers(rejectedByWallet());
    await flush();

    // The user is looking at the dialog, so they retry from here rather than from the start
    expect(claimButton()?.disabled).toBe(false);
  });

  it('rewinds a dialog closed during the wallet prompt once the wallet rejects', async () => {
    await mountAtConfirm();
    const walletAnswers = scriptWalletPrompt();
    claimButton()!.click();
    await flush();
    pressEscape();
    await flush();

    walletAnswers(rejectedByWallet());
    await flush();
    await reopen();

    expect(preCheck()).not.toBeNull();
  });

  it('rewinds a dialog closed while its transaction was pending once that transaction fails', async () => {
    await mountAtConfirm();
    claimControl.next = Promise.resolve({ txHash: '0xdead' });
    let settle!: (outcome: 'failed') => void;
    reportDialogTransaction.mockReturnValue(new Promise((resolve) => (settle = resolve)));
    claimButton()!.click();
    await flush();

    pressEscape();
    await flush();
    await reopen();
    // On chain with the outcome unknown: nothing to offer
    expect(claimButton()?.disabled).toBe(true);
    pressEscape();
    await flush();

    settle('failed');
    await flush();
    await reopen();

    // The reverted claim is over; the next attempt starts from the pre-check, not from a
    // confirm step whose button was never re-checked
    expect(preCheck()).not.toBeNull();
  });

  it('rewinds at once when nothing is in flight', async () => {
    await mountAtConfirm();

    pressEscape();
    await flush();
    await reopen();

    expect(preCheck()).not.toBeNull();
  });
});

describe('a first claim above the maximum quota', () => {
  // The delivery can never succeed; claiming leaves the message retriable, the way toward recall
  beforeEach(() => {
    quotaGuard.real = true;
    getClaimQuotaVerdict.mockResolvedValue(ClaimQuotaVerdict.ABOVE_MAX);
  });
  afterEach(() => {
    quotaGuard.real = false;
  });

  const warnedAboveMax = () =>
    vi.mocked(warningToast).mock.calls.filter(([toast]) => toast.title === 'bridge.errors.claim.quota_above_max.title');

  it('warns on the first Claim and starts the claim on the next', async () => {
    await mountAtConfirm();
    scriptWalletPrompt();

    claimButton()!.click();
    await flush();
    expect(warnedAboveMax()).toHaveLength(1);
    // Nothing went to the wallet: Claim is offered again
    expect(claimButton()?.disabled).toBe(false);

    claimButton()!.click();
    await flush();
    expect(warnedAboveMax()).toHaveLength(1);
    expect(claimButton()?.disabled).toBe(true);
  });

  it('warns again for another message', async () => {
    await mountAtConfirm();
    claimButton()!.click();
    await flush();

    component!.$set({ bridgeTx: { ...bridgeTx, msgHash: '0xdddd' } });
    await flush();
    claimButton()!.click();
    await flush();

    expect(warnedAboveMax()).toHaveLength(2);
    expect(claimButton()?.disabled).toBe(false);
  });
});

describe('a claim refused above the maximum quota', () => {
  // A first Ether claim whose fee alone is above the maximum: every outcome debits the fee
  beforeEach(() => {
    quotaGuard.real = true;
    getClaimQuotaVerdict.mockResolvedValue(ClaimQuotaVerdict.REFUSED_ABOVE_MAX);
  });
  afterEach(() => {
    quotaGuard.real = false;
  });

  it('says no refill will deliver it, on every click', async () => {
    await mountAtConfirm();
    const refusedAboveMax = {
      title: 'bridge.errors.claim.quota_above_max_refused.title',
      message: 'bridge.errors.claim.quota_above_max_refused.message',
    };

    claimButton()!.click();
    await flush();
    claimButton()!.click();
    await flush();

    expect(vi.mocked(errorToast).mock.calls).toEqual([[refusedAboveMax], [refusedAboveMax]]);
    expect(claimButton()?.disabled).toBe(false);
  });
});

describe('a claim the contract refuses for the quota', () => {
  // The reviewer's case: a first Ether claim of 100 wei with a 5 wei fee against a full quota of
  // 99. The fee fits, so it is sent; delivered, it would debit 105, and the simulation refuses it
  const quotaRefusal = () =>
    new ContractFunctionExecutionError(
      Object.assign(new Error('reverted'), { data: { errorName: 'QM_OUT_OF_QUOTA' } }) as never,
      { abi: [], functionName: 'processMessage' },
    );
  const toastTitles = () => vi.mocked(errorToast).mock.calls.map(([toast]) => toast.title);

  beforeEach(() => {
    quotaGuard.real = true;
    vi.spyOn(console, 'error').mockImplementation(() => {});
    getClaimQuotaVerdict.mockResolvedValue(ClaimQuotaVerdict.ALLOWED);
  });
  afterEach(() => {
    quotaGuard.real = false;
  });

  const claimRefused = async () => {
    await mountAtConfirm();
    claimControl.next = Promise.resolve({ error: quotaRefusal() });
    claimButton()!.click();
    await flush();
  };

  it('says no refill delivers a claim above the maximum', async () => {
    isOutOfQuotaAboveMax.mockResolvedValue(true);

    await claimRefused();

    expect(toastTitles()).toEqual(['bridge.errors.claim.quota_above_max_refused.title']);
  });

  it('asks the user to wait for a claim within the maximum', async () => {
    isOutOfQuotaAboveMax.mockResolvedValue(false);

    await claimRefused();

    expect(toastTitles()).toEqual(['bridge.errors.claim.quota_reached.title']);
  });

  it('promises no refill when the maximum cannot be read', async () => {
    isOutOfQuotaAboveMax.mockRejectedValue(new Error('rpc down'));

    await claimRefused();

    expect(toastTitles()).toEqual(['bridge.errors.claim.quota_exceeded.title']);
  });
});

describe('a claim turned down in the wallet', () => {
  // Only MetaMask's wording is rewrapped as a bare UserRejectedRequestError (Bridge.ts); other
  // wallets' refusals arrive inside viem's own errors, writeContract's outermost
  it('is reported as cancelled, not as an unknown error, however viem wraps it', async () => {
    vi.spyOn(console, 'error').mockImplementation(() => {});
    await mountAtConfirm();
    claimControl.next = Promise.resolve({
      error: new ContractFunctionExecutionError(
        new TransactionExecutionError(rejectedByWallet().error, { account: { address: ADDRESS, type: 'json-rpc' } }),
        { abi: [], functionName: 'processMessage' },
      ),
    });

    claimButton()!.click();
    await flush();

    expect(warningToast).toHaveBeenCalledWith({ title: 'transactions.actions.claim.rejected.title' });
    expect(errorToast).not.toHaveBeenCalled();
    expect(claimButton()?.disabled).toBe(false);
  });
});

/**
 * A claim can be refused before any transaction exists: BridgeProver throws when the destination
 * chain has not synced the source block yet, or cannot build a proof against the state it has.
 * That is the same "not yet" a B_SIGNAL_NOT_RECEIVED revert reports, but it used to fall through
 * to "Unknown error - please try again", which reads as a failure rather than as a wait.
 */
describe('a claim the prover refuses before any transaction', () => {
  const notSyncedToast = {
    title: 'bridge.errors.claim.not_synced.title',
    message: 'bridge.errors.claim.not_synced.message',
  };

  const claimRefusedWith = async (error: unknown) => {
    await mountAtConfirm();
    claimControl.next = Promise.resolve({ error });
    claimButton()!.click();
    await flush();
  };

  beforeEach(() => {
    vi.spyOn(console, 'error').mockImplementation(() => {});
  });

  it('reports a source block the destination chain has not synced as not synced yet', async () => {
    await claimRefusedWith(new BlockNotSyncedError('block is not synced yet'));

    expect(warningToast).toHaveBeenCalledWith(notSyncedToast);
    expect(errorToast).not.toHaveBeenCalled();
    // Nothing was sent, so the same button serves the retry once the block has synced
    expect(claimButton()?.disabled).toBe(false);
  });

  it('reports a proof that cannot be built against the synced state the same way', async () => {
    await claimRefusedWith(new ProofGenerationError('proof will not be valid, expected storageProof to not be 0'));

    expect(warningToast).toHaveBeenCalledWith(notSyncedToast);
    expect(errorToast).not.toHaveBeenCalled();
    expect(claimButton()?.disabled).toBe(false);
  });

  it('reports a misconfiguration the prover detected as an unknown error, not as a wait', async () => {
    // The one refusal the prover knows to be permanent: the anchor keeps its checkpoints in a
    // contract other than the configured SignalService. Telling the user to wait would be a lie
    await claimRefusedWith(new WrongBridgeConfigError("Anchor's checkpointStore does NOT match SignalService"));

    expect(errorToast).toHaveBeenCalledWith({
      title: 'bridge.errors.unknown_error.title',
      message: 'bridge.errors.unknown_error.message',
    });
    expect(warningToast).not.toHaveBeenCalled();
  });

  it('still reports a failure it cannot classify as an unknown error', async () => {
    await claimRefusedWith(new Error('boom'));

    expect(errorToast).toHaveBeenCalledWith({
      title: 'bridge.errors.unknown_error.title',
      message: 'bridge.errors.unknown_error.message',
    });
    expect(warningToast).not.toHaveBeenCalled();
  });
});
