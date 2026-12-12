/**
 * The record of a sent bridge describes what the wallet signed, not what the stores hold
 * when the wallet returns. The prompt can sit open for minutes, and a wallet that switched
 * account or network meanwhile used to file the transaction under the new account or chain:
 * the sender's history lost it, and the receipt wait watched the wrong chain.
 *
 * The confirmation copy is direction-aware for the same reason it is chain-aware: an
 * L2 -> L1 transfer is claimed on L1, hours later, not "on Taiko" in "a few minutes".
 */
// The suite runs on the shared wagmi mock (src/tests/setup.ts): its readContract is a spy, and its
// config never starts a wallet connector, which would reach out to the WalletConnect relay
import { readContract } from '@wagmi/core';
import { mount, tick, unmount } from 'svelte';
import { get } from 'svelte/store';
import { type Address, encodeEventTopics } from 'viem';
import { vi } from 'vitest';

window.matchMedia = vi.fn().mockReturnValue({
  matches: true,
  addEventListener: vi.fn(),
  removeEventListener: vi.fn(),
}) as never;

vi.mock('svelte-i18n', async () => {
  const { readable } = await import('svelte/store');
  // Renders the values too: the strings under test are chosen by direction and carry the
  // destination chain, neither of which a key-only formatter can show
  const t = (key: string, options?: { values?: Record<string, unknown> }) =>
    options?.values ? `${key} ${JSON.stringify(options.values)}` : key;
  return { t: readable(t), locale: readable('en'), init: vi.fn(), addMessages: vi.fn() };
});
vi.mock('$env/static/public', async (importOriginal) => ({
  ...(await importOriginal<typeof import('$env/static/public')>()),
  PUBLIC_SLOW_L1_BRIDGING_WARNING: 'true',
}));
vi.mock('$chainConfig', () => ({
  chainConfig: {
    // rpcUrls: the wagmi config builds one transport per configured chain at import time
    1: {
      name: 'Ethereum',
      type: 'L1',
      rpcUrls: { default: { http: ['https://l1.rpc'] } },
      blockExplorers: { default: { url: 'https://l1.explorer' } },
    },
    2: {
      name: 'Taiko',
      type: 'L2',
      rpcUrls: { default: { http: ['https://l2.rpc'] } },
      blockExplorers: { default: { url: 'https://l2.explorer' } },
    },
  },
}));
vi.mock('$components/Bridge/SharedBridgeComponents/Actions.svelte', async () => ({
  default: (await import('../../../../tests/ActionsStub.svelte')).default,
}));

// The wallet round trip, scripted per test
const sendBridge = vi.fn();
const approveToken = vi.fn();
vi.mock('$libs/bridge/bridges', () => ({
  bridges: {
    ETH: { bridge: (...args: unknown[]) => sendBridge(...args) },
    ERC20: {
      bridge: (...args: unknown[]) => sendBridge(...args),
      approve: (...args: unknown[]) => approveToken(...args),
    },
    ERC721: { bridge: (...args: unknown[]) => sendBridge(...args) },
  },
  hasBridge: () => true,
}));
vi.mock('$libs/bridge/getBridgeArgs', () => ({
  getBridgeArgs: vi.fn(async (_token: unknown, amount: bigint, commonArgs: object) => ({
    ...commonArgs,
    amount,
    bridgeAddress: '0x1000010000000000000000000000000000000001',
  })),
}));
const recordBridgeTx = vi.fn();
vi.mock('$libs/storage/recordBridgeTx', () => ({ recordBridgeTx: (...args: unknown[]) => recordBridgeTx(...args) }));
const waitForReceipt = vi.fn();
vi.mock('$stores/pendingTransactions', () => ({
  pendingTransactions: { add: (...args: unknown[]) => waitForReceipt(...args) },
}));
vi.mock('$libs/bridge/handleBridgeErrors', () => ({ handleBridgeError: vi.fn() }));
// The background follow-up of a wallet batch, scripted per test
const trackAtomicBatch = vi.fn();
vi.mock('$libs/bridge/atomicSend', () => ({
  trackAtomicBatch: (...args: unknown[]) => trackAtomicBatch(...args),
}));
// The destination quota re-read before sending, scripted per test; no quota unless a test sets one
const getQuotaLimits = vi.fn();
vi.mock('$libs/bridge/checkQuota', async (importOriginal) => ({
  ...(await importOriginal<typeof import('$libs/bridge/checkQuota')>()),
  getQuotaLimits: (...args: unknown[]) => getQuotaLimits(...args),
}));
// The route under test, given a quota manager so the real lookup can run against it
vi.mock('$bridgeConfig', async (importOriginal) => {
  const original = await importOriginal<typeof import('$bridgeConfig')>();
  return {
    ...original,
    routingContractsMap: {
      ...original.routingContractsMap,
      1: {
        2: { ...original.routingContractsMap[1][2], quotaManagerAddress: '0x1000010000000000000000000000000000000006' },
      },
    },
  };
});
// The wallet lookup, scripted per test: it resolves to the client that signs
const connectWallet = vi.fn();
vi.mock('$libs/util/getConnectedWallet', () => ({
  getConnectedWallet: (...args: unknown[]) => connectWallet(...args),
}));
vi.mock('$libs/util/checkForPausedContracts', () => ({ isBridgePaused: vi.fn().mockResolvedValue(false) }));
vi.mock('$libs/util/balance', () => ({ refreshUserBalance: vi.fn().mockResolvedValue(undefined) }));
vi.mock('$libs/token/waitForApprovalStatus', () => ({ waitForApprovalStatus: vi.fn().mockResolvedValue(undefined) }));
// The status re-read after a failed bridge, scripted per test
const readApprovalStatus = vi.fn();
vi.mock('$libs/token/getTokenApprovalStatus', async (importOriginal) => ({
  ...(await importOriginal<typeof import('$libs/token/getTokenApprovalStatus')>()),
  getTokenApprovalStatus: (...args: unknown[]) => readApprovalStatus(...args),
}));
const successToast = vi.fn();
vi.mock('$components/NotificationToast', () => ({ successToast: (...args: unknown[]) => successToast(...args) }));
vi.mock('$components/NotificationToast/NotificationToast.svelte', () => ({
  successToast: (...args: unknown[]) => successToast(...args),
  infoToast: vi.fn(),
  warningToast: vi.fn(),
  errorToast: vi.fn(),
}));

import { erc20VaultAbi } from '$abi';
import {
  allApproved,
  destNetwork,
  destOwnerAddress,
  enteredAmount,
  erc20SendPlan,
  gasLimitZero,
  processingFee,
  quotaLimits,
  recipientAddress,
  selectedNFTs,
  selectedToken,
} from '$components/Bridge/state';
import { BridgingStatus } from '$components/Bridge/types';
import { getBridgeArgs } from '$libs/bridge/getBridgeArgs';
import { handleBridgeError } from '$libs/bridge/handleBridgeErrors';
import {
  BatchUnconfirmedError,
  BatchUnmatchedError,
  BatchUnsupportedError,
  InsufficientAllowanceError,
  PermitBridgeError,
  QuotaExceededError,
  ReceiptUnavailableError,
  SendERC20Error,
  TransactionTimeoutError,
} from '$libs/error';
import { ETHToken, TokenType } from '$libs/token';
import { ApprovalStatus } from '$libs/token/getTokenApprovalStatus';
import { ALICE, BOB, L2_A_ADDRESSES } from '$mocks';
import { account } from '$stores/account';
import { connectedSourceChain } from '$stores/network';

import ConfirmationStep from './ConfirmationStep.svelte';

const { getQuotaLimits: lookUpQuota, QUOTA_READ_TIMEOUT_MS } =
  await vi.importActual<typeof import('$libs/bridge/checkQuota')>('$libs/bridge/checkQuota');

const TX_HASH = `0x${'ab'.repeat(32)}`;

/** The log a vault leaves for a transfer to ALICE */
const tokenSent = (vault: string, from: Address = ALICE) => ({
  address: vault,
  topics: encodeEventTopics({
    abi: erc20VaultAbi,
    eventName: 'TokenSent',
    args: { msgHash: `0x${'cd'.repeat(32)}`, from, to: ALICE },
  }),
});
/** A mined receipt without a transaction-level status, as an EIP-8141 frame transaction has */
const statusless = (logs: unknown[]) =>
  new ReceiptUnavailableError('carries no status', { cause: { transactionHash: TX_HASH, status: null, logs } });

/** A token the user could switch to while a prompt is open; its bridge is not the ETH one */
const usdc = { type: TokenType.ERC20, symbol: 'USDC', name: 'USDC', decimals: 6, addresses: {} };
const USDC_ON_L2 = '0x00000000000000000000000000000000000000c0';
const PERMIT2 = '0x000000000022D473030F116dDEE9F6B43aC78BA3';
const MAX = 2n ** 256n - 1n;

let target: HTMLElement;
let component: { $destroy: () => void } | null = null;

/** Lets `ms` pass, on the test clock when one is installed */
const wait = async (ms: number) => {
  if (vi.isFakeTimers()) await vi.advanceTimersByTimeAsync(ms);
  else await new Promise((resolve) => setTimeout(resolve, ms));
  await tick();
};

const flush = () => wait(0);

/**
 * Mounts the step the way the wizard does, with its status bound, and returns every status
 * written to the binding. A write after the step is left would move the wizard's screen.
 */
const mountBound = () => {
  component?.$destroy();
  const written: BridgingStatus[] = [];
  let status = BridgingStatus.PENDING;
  const instance = mount(ConfirmationStep as never, {
    target,
    props: {
      get bridgingStatus() {
        return status;
      },
      set bridgingStatus(value: BridgingStatus) {
        status = value;
        written.push(value);
      },
    },
  });
  component = { $destroy: () => unmount(instance) };
  return written;
};

const startBridge = async () => {
  (target.querySelector('[data-testid="stub-bridge"]') as HTMLButtonElement).click();
  await flush();
};
const click = async (testId: string) => {
  (target.querySelector(`[data-testid="${testId}"]`) as HTMLButtonElement).click();
  await flush();
};

beforeEach(() => {
  vi.clearAllMocks();
  connectWallet.mockResolvedValue({ account: { address: ALICE } });
  waitForReceipt.mockImplementation(async (hash: string) => ({ transactionHash: hash, status: 'success' }));

  // An L2 -> L1 transfer of 5 wei with a 1 wei fee, signed by ALICE
  account.set({ address: ALICE, isConnected: true } as never);
  connectedSourceChain.set({ id: 2, name: 'Taiko' } as never);
  destNetwork.set({ id: 1, name: 'Ethereum' } as never);
  selectedToken.set(ETHToken as never);
  enteredAmount.set(BigInt(5));
  processingFee.set(BigInt(1));
  recipientAddress.set(null);
  destOwnerAddress.set(null);
  gasLimitZero.set(false);
  selectedNFTs.set(null);
  erc20SendPlan.set(null);
  approveToken.mockResolvedValue(TX_HASH);
  getQuotaLimits.mockResolvedValue(null);
  quotaLimits.set(null);

  target = document.createElement('div');
  document.body.appendChild(target);
  component = new ConfirmationStep({ target, props: {} });
});

afterEach(() => {
  component?.$destroy();
  component = null;
  target.remove();
  vi.useRealTimers();
  vi.mocked(readContract).mockReset();
});

describe('the local record of a sent bridge', () => {
  it('describes what the wallet signed, whatever is connected when the wallet returns', async () => {
    let resolveWallet!: (hash: string) => void;
    sendBridge.mockReturnValueOnce(new Promise<string>((resolve) => (resolveWallet = resolve)));
    await startBridge();

    // The prompt is open. The user switches account and network in the wallet, and the
    // stores follow; the token, amount and fee are changed too
    account.set({ address: BOB, isConnected: true } as never);
    connectedSourceChain.set({ id: 1, name: 'Ethereum' } as never);
    destNetwork.set({ id: 2, name: 'Taiko' } as never);
    selectedToken.set(usdc as never);
    enteredAmount.set(BigInt(999));
    processingFee.set(BigInt(7));
    await tick();

    resolveWallet(TX_HASH);
    await flush();

    // The receipt is awaited on the chain the transaction was sent on
    expect(waitForReceipt).toHaveBeenCalledWith(TX_HASH, 2);

    // And the history entry belongs to the account that sent it
    expect(recordBridgeTx).toHaveBeenCalledTimes(1);
    const [owner, record] = recordBridgeTx.mock.calls[0];
    expect(owner).toBe(ALICE);
    expect(record).toMatchObject({
      srcTxHash: TX_HASH,
      from: ALICE,
      amount: BigInt(5),
      processingFee: BigInt(1),
      symbol: 'ETH',
      decimals: 18,
      tokenType: TokenType.ETH,
      srcChainId: BigInt(2),
      destChainId: BigInt(1),
    });
  });

  it('is captured before the wallet is even looked up, so a switch during the lookup cannot split it', async () => {
    // The wallet lookup is the first await on the path; the stores can move while it is out,
    // and the wallet client it returns is bound to the chain it was asked for
    let resolveWallet!: (client: unknown) => void;
    connectWallet.mockReturnValueOnce(new Promise((resolve) => (resolveWallet = resolve)));
    sendBridge.mockResolvedValueOnce(TX_HASH);
    await startBridge();

    account.set({ address: BOB, isConnected: true } as never);
    connectedSourceChain.set({ id: 1, name: 'Ethereum' } as never);
    destNetwork.set({ id: 2, name: 'Taiko' } as never);
    selectedToken.set(usdc as never);
    enteredAmount.set(BigInt(999));
    processingFee.set(BigInt(7));
    await tick();

    resolveWallet({ account: { address: ALICE } });
    await flush();

    expect(connectWallet).toHaveBeenCalledWith(2);
    expect(waitForReceipt).toHaveBeenCalledWith(TX_HASH, 2);
    expect(recordBridgeTx.mock.calls[0][0]).toBe(ALICE);
    expect(recordBridgeTx.mock.calls[0][1]).toMatchObject({
      from: ALICE,
      amount: BigInt(5),
      processingFee: BigInt(1),
      symbol: 'ETH',
      srcChainId: BigInt(2),
      destChainId: BigInt(1),
    });
  });

  it('captures the NFTs, the destination owner and the gas option before the wallet lookup', async () => {
    // Everything the arguments are built from is read at the same moment: the NFT selection,
    // the destination owner and the zero-gas option used to be read again after the lookup,
    // by this component and by the argument builder and the bridge itself
    const nftA = {
      type: TokenType.ERC721,
      symbol: 'NFT',
      name: 'A',
      tokenId: 1,
      addresses: { 2: '0x00000000000000000000000000000000000000a1' },
    };
    const nftB = { ...nftA, tokenId: 2 };
    selectedToken.set(nftA as never);
    selectedNFTs.set([nftA] as never);
    destOwnerAddress.set(BOB);
    gasLimitZero.set(true);
    let resolveWallet!: (client: unknown) => void;
    connectWallet.mockReturnValueOnce(new Promise((resolve) => (resolveWallet = resolve)));
    sendBridge.mockResolvedValueOnce(TX_HASH);
    await startBridge();

    selectedNFTs.set([nftB] as never);
    destOwnerAddress.set(null);
    gasLimitZero.set(false);
    await tick();
    resolveWallet({ account: { address: ALICE } });
    await flush();

    expect(getBridgeArgs).toHaveBeenCalledWith(
      nftA,
      BigInt(5),
      expect.objectContaining({ destOwner: BOB, gasLimitZero: true, srcChainId: 2, destChainId: 1 }),
      [nftA],
    );
  });

  it('names the account the wallet signs with, which is the record that can be found again', async () => {
    // The screen showed ALICE, but by the time the wallet answered it was BOB who would sign:
    // the transaction goes out as BOB's, so the record and the default recipient follow it
    connectWallet.mockResolvedValueOnce({ account: { address: BOB } });
    sendBridge.mockResolvedValueOnce(TX_HASH);
    await startBridge();
    await flush();

    expect(sendBridge).toHaveBeenCalledWith(expect.objectContaining({ to: BOB }));
    expect(recordBridgeTx.mock.calls[0][0]).toBe(BOB);
    expect(recordBridgeTx.mock.calls[0][1]).toMatchObject({ from: BOB });
  });

  it('dispatches through the bridge of the token that was signed for, not of one selected meanwhile', async () => {
    // Building the arguments goes over the network too, and the bridge service is derived
    // from the selected token: a switch during that await moved the dispatch to the new
    // token's bridge while the arguments still described the old one
    let resolveArgs!: (value: unknown) => void;
    vi.mocked(getBridgeArgs).mockReturnValueOnce(new Promise((resolve) => (resolveArgs = resolve)) as never);
    sendBridge.mockResolvedValueOnce(TX_HASH);
    await startBridge();

    selectedToken.set(usdc as never);
    await tick();

    resolveArgs({ amount: BigInt(5), bridgeAddress: '0x1000010000000000000000000000000000000001' });
    await flush();

    expect(sendBridge).toHaveBeenCalledTimes(1);
    expect(recordBridgeTx.mock.calls[0][1]).toMatchObject({ symbol: 'ETH', tokenType: TokenType.ETH });
  });
});

describe('a receipt that arrives after the step was left', () => {
  type Deferred = { resolve: (receipt: unknown) => void; reject: (error: unknown) => void };

  it.each([
    ['confirms', (wait: Deferred) => wait.resolve({ transactionHash: TX_HASH, status: 'success' })],
    ['times out', (wait: Deferred) => wait.reject(new TransactionTimeoutError('timed out'))],
  ])('records a transfer whose receipt %s, without moving the wizard', async (_, settle) => {
    const written = mountBound();
    let wait!: Deferred;
    waitForReceipt.mockReturnValueOnce(new Promise((resolve, reject) => (wait = { resolve, reject })));
    sendBridge.mockResolvedValueOnce(TX_HASH);
    await startBridge();
    expect(waitForReceipt).toHaveBeenCalledWith(TX_HASH, 2);

    component?.$destroy();
    component = null;
    const before = written.length;
    settle(wait);
    await flush();

    expect(recordBridgeTx).toHaveBeenCalledWith(ALICE, expect.objectContaining({ srcTxHash: TX_HASH }));
    expect(written).toHaveLength(before);
  });
});

describe('an ERC20 receipt that carries no status', () => {
  const erc20 = { ...usdc, addresses: { 2: USDC_ON_L2 } };
  const VAULT = L2_A_ADDRESSES.erc20VaultAddress;

  beforeEach(() => {
    selectedToken.set(erc20 as never);
    vi.mocked(getBridgeArgs).mockImplementationOnce(
      async (_token, amount, commonArgs) => ({ ...commonArgs, amount, tokenVaultAddress: VAULT }) as never,
    );
    sendBridge.mockResolvedValueOnce(TX_HASH);
  });

  it('confirms the transfer when the receipt carries the vault log', async () => {
    waitForReceipt.mockRejectedValueOnce(statusless([tokenSent(VAULT)]));
    await startBridge();
    await flush();

    expect(target.textContent).toContain('bridge.actions.bridge.success.title');
    expect(recordBridgeTx).toHaveBeenCalledWith(ALICE, expect.objectContaining({ srcTxHash: TX_HASH }));
    expect(successToast).toHaveBeenCalled();
  });

  it.each([
    ['no log', []],
    ["another sender's log", [tokenSent(VAULT, BOB)]],
    ['the log of another contract', [tokenSent(USDC_ON_L2)]],
  ])('keeps a receipt with %s unknown: recorded, not reported as a success', async (_, logs) => {
    waitForReceipt.mockRejectedValueOnce(statusless(logs));
    await startBridge();
    await flush();

    expect(target.textContent).toContain('bridge.actions.bridge.timeout.title');
    expect(target.textContent).not.toContain('bridge.actions.bridge.success.title');
    expect(recordBridgeTx).toHaveBeenCalledWith(ALICE, expect.objectContaining({ srcTxHash: TX_HASH }));
  });
});

describe('the confirmation copy', () => {
  it('names the chain the funds will be claimed on', async () => {
    sendBridge.mockResolvedValueOnce(TX_HASH);
    await startBridge();
    await flush();

    expect(successToast).toHaveBeenCalledWith(
      expect.objectContaining({ message: expect.stringContaining('"chain":"Ethereum"') }),
    );
  });

  it('says an L2 -> L1 transfer takes hours when the deployment warns about slow L1 bridging', async () => {
    sendBridge.mockResolvedValueOnce(TX_HASH);
    await startBridge();
    await flush();

    expect(target.textContent).toContain('bridge.step.confirm.bridge.success.message_slow_l1 ');
    expect(target.textContent).toContain('https://l2.explorer/tx/');
  });

  it('keeps the usual copy for a transfer to L2', async () => {
    connectedSourceChain.set({ id: 1, name: 'Ethereum' } as never);
    destNetwork.set({ id: 2, name: 'Taiko' } as never);
    sendBridge.mockResolvedValueOnce(TX_HASH);
    await startBridge();
    await flush();

    expect(target.textContent).toContain('bridge.step.confirm.bridge.success.message ');
    expect(target.textContent).not.toContain('message_slow_l1');
    expect(successToast).toHaveBeenCalledWith(
      expect.objectContaining({ message: expect.stringContaining('"chain":"Taiko"') }),
    );
  });
});

describe('the ERC20 approval', () => {
  const erc20 = { ...usdc, addresses: { 2: USDC_ON_L2 } };

  beforeEach(() => selectedToken.set(erc20 as never));

  it('carries the reviewed batch choice through the wallet lookup', async () => {
    erc20SendPlan.set({ method: 'atomic', reset: false });
    sendBridge.mockResolvedValueOnce(TX_HASH);
    await startBridge();
    await flush();
    expect(sendBridge).toHaveBeenCalledWith(expect.objectContaining({ atomicReviewed: true }));
  });

  it('says when the batch also resets a partial allowance', async () => {
    erc20SendPlan.set({ method: 'atomic', reset: true });
    allApproved.set(true);
    await flush();
    expect(target.textContent).toContain('bridge.step.confirm.approved.description_atomic_reset');

    erc20SendPlan.set({ method: 'atomic', reset: false });
    await flush();
    expect(target.textContent).not.toContain('description_atomic_reset');
    expect(target.textContent).toContain('bridge.step.confirm.approved.description_atomic');
  });

  it('approves what the plan asked for: Permit2, once, for everything', async () => {
    erc20SendPlan.set({ method: 'approve', spender: PERMIT2, amount: MAX, currentAllowance: 0n, target: 'permit2' });
    await click('stub-approve');

    expect(approveToken).toHaveBeenCalledWith(
      expect.objectContaining({ tokenAddress: USDC_ON_L2, spenderAddress: PERMIT2, amount: MAX }),
    );
  });

  it('approves the vault for the entered amount when there is no plan', async () => {
    // Every vault without permit support: the flow it always had
    await click('stub-approve');

    expect(approveToken).toHaveBeenCalledWith(
      expect.objectContaining({
        tokenAddress: USDC_ON_L2,
        spenderAddress: L2_A_ADDRESSES.erc20VaultAddress,
        amount: BigInt(5),
      }),
    );
  });

  it('resets the allowance of the spender the plan is about to raise', async () => {
    erc20SendPlan.set({ method: 'approve', spender: PERMIT2, amount: MAX, currentAllowance: 3n, target: 'permit2' });
    await click('stub-reset-approval');

    expect(approveToken).toHaveBeenCalledWith(
      expect.objectContaining({ tokenAddress: USDC_ON_L2, spenderAddress: PERMIT2, amount: 0n }),
      true,
    );
  });
});

describe('after a failed ERC20 bridge', () => {
  const erc20 = { ...usdc, addresses: { 2: USDC_ON_L2 } };

  beforeEach(() => {
    selectedToken.set(erc20 as never);
    readApprovalStatus.mockResolvedValue(ApprovalStatus.APPROVAL_REQUIRED);
  });

  it('re-reads the approval status when the allowance turned out to be gone', async () => {
    // Sufficient when the status was read, spent or revoked elsewhere before the click: the
    // buttons still said "approved", and nothing else would have brought Approve back
    sendBridge.mockRejectedValueOnce(new InsufficientAllowanceError('gone'));
    await startBridge();
    await flush();

    expect(readApprovalStatus).toHaveBeenCalledWith(erc20);
  });

  it('re-reads it when the signed flow was ruled out for the token', async () => {
    sendBridge.mockRejectedValueOnce(new PermitBridgeError('permit refused'));
    await startBridge();
    await flush();

    expect(readApprovalStatus).toHaveBeenCalledWith(erc20);
  });

  it('keeps Bridge gated for the length of the re-read', async () => {
    // A signature flow had allApproved raised; left up during the re-read, Bridge stays
    // clickable under the spinner and a second click re-runs the same doomed send
    allApproved.set(true);
    let answer!: (status: unknown) => void;
    readApprovalStatus.mockReturnValue(new Promise((resolve) => (answer = resolve)));
    sendBridge.mockRejectedValueOnce(new PermitBridgeError('permit refused'));
    await startBridge();
    await flush();

    expect(get(allApproved)).toBe(false);
    answer(ApprovalStatus.APPROVAL_REQUIRED);
    await flush();
  });

  it('re-reads it when the wallet refused to batch, so Approve comes back', async () => {
    sendBridge.mockRejectedValueOnce(new BatchUnsupportedError('cannot batch'));
    await startBridge();
    await flush();

    expect(readApprovalStatus).toHaveBeenCalledWith(erc20);
  });

  it('leaves it alone on any other failure', async () => {
    sendBridge.mockRejectedValueOnce(new Error('rpc down'));
    await startBridge();
    await flush();

    expect(readApprovalStatus).not.toHaveBeenCalled();
  });
});

describe('the destination quota, read again before sending', () => {
  // The transfer under test is 5 wei of ETH with a 1 wei fee: the claim consumes 6 wei of quota

  it('refuses a transfer above the maximum quota before anything is signed', async () => {
    getQuotaLimits.mockResolvedValue({ available: 5n, max: 5n, exactAmount: true });

    await startBridge();

    expect(getQuotaLimits).toHaveBeenCalledWith({ token: ETHToken, srcChainId: 2, destChainId: 1 });
    expect(connectWallet).not.toHaveBeenCalled();
    expect(sendBridge).not.toHaveBeenCalled();
    expect(vi.mocked(handleBridgeError).mock.calls[0][0]).toBeInstanceOf(QuotaExceededError);
    // Published, so the steps behind this one show the refusal on the way back
    expect(get(quotaLimits)).toEqual({ available: 5n, max: 5n, exactAmount: true });
    expect(target.querySelector('[data-testid="stub-flags"]')?.getAttribute('data-bridging')).toBe('false');
  });

  it('sends a transfer the user was already warned is above the available quota', async () => {
    // What the review step read and showed
    quotaLimits.set({ available: 1n, max: 6n, exactAmount: true });
    getQuotaLimits.mockResolvedValue({ available: 1n, max: 6n, exactAmount: true });
    sendBridge.mockResolvedValueOnce(TX_HASH);
    await tick();
    expect(target.textContent).toContain('bridge.alerts.quota_exceeds_available');

    await startBridge();

    expect(sendBridge).toHaveBeenCalledTimes(1);
    expect(handleBridgeError).not.toHaveBeenCalled();
  });

  it('shows a shortage the final read is the first to find before signing, and sends on the next click', async () => {
    // The review step saw enough quota; another withdrawal used it up before Bridge was clicked
    quotaLimits.set({ available: 6n, max: 6n, exactAmount: true });
    getQuotaLimits.mockResolvedValue({ available: 1n, max: 6n, exactAmount: true });
    sendBridge.mockResolvedValueOnce(TX_HASH);
    await tick();
    expect(target.textContent).not.toContain('bridge.alerts.quota_exceeds_available');

    await startBridge();

    expect(connectWallet).not.toHaveBeenCalled();
    expect(sendBridge).not.toHaveBeenCalled();
    expect(target.textContent).toContain('bridge.alerts.quota_exceeds_available');
    expect(target.querySelector('[data-testid="stub-flags"]')?.getAttribute('data-bridging')).toBe('false');

    // The transfer stays available: the next click goes ahead with it
    await startBridge();

    expect(sendBridge).toHaveBeenCalledTimes(1);
    expect(handleBridgeError).not.toHaveBeenCalled();
  });

  it('pauses again for a shortage that returns after a declined signature', async () => {
    // The screen showed enough quota for the 6 wei claim
    quotaLimits.set({ available: 6n, max: 6n, exactAmount: true });
    await tick();

    // First click: the quota has dropped to 1, so the warning is shown and nothing is sent
    getQuotaLimits.mockResolvedValueOnce({ available: 1n, max: 6n, exactAmount: true });
    await startBridge();
    expect(sendBridge).not.toHaveBeenCalled();

    // Second click: it has refilled, so the send goes ahead, and the user declines to sign.
    // The screen now shows enough quota again
    getQuotaLimits.mockResolvedValueOnce({ available: 6n, max: 6n, exactAmount: true });
    sendBridge.mockRejectedValueOnce(new Error('User rejected the request.'));
    await startBridge();
    expect(sendBridge).toHaveBeenCalledTimes(1);
    expect(target.textContent).not.toContain('bridge.alerts.quota_exceeds_available');

    // Third click: it has dropped again. That is new on this screen, so it pauses again
    getQuotaLimits.mockResolvedValueOnce({ available: 1n, max: 6n, exactAmount: true });
    await startBridge();
    expect(sendBridge).toHaveBeenCalledTimes(1);
    expect(target.textContent).toContain('bridge.alerts.quota_exceeds_available');
  });

  it('pauses when the warning on screen is replaced by a more severe one', async () => {
    // A canonical token held by the source vault: the screen warns only that the quota must refill
    selectedToken.set(usdc as never);
    enteredAmount.set(BigInt(6));
    quotaLimits.set({ available: 1n, max: 10n, exactAmount: false });
    await tick();
    expect(target.textContent).toContain('bridge.alerts.quota_exceeds_available');

    // The maximum has dropped below the amount: a refill alone no longer covers it
    getQuotaLimits.mockResolvedValue({ available: 1n, max: 5n, exactAmount: false });
    sendBridge.mockResolvedValueOnce(TX_HASH);
    await startBridge();

    expect(sendBridge).not.toHaveBeenCalled();
    expect(target.textContent).toContain('bridge.alerts.quota_may_exceed_max');

    // The same warning on the next click: the user is going ahead with it
    await startBridge();
    expect(sendBridge).toHaveBeenCalledTimes(1);
  });

  it('sends a transfer above the maximum when a transfer fee could bring it within', async () => {
    // A canonical token held by the source vault, which sends what it received after the fee
    selectedToken.set(usdc as never);
    enteredAmount.set(BigInt(6));
    quotaLimits.set({ available: 5n, max: 5n, exactAmount: false });
    getQuotaLimits.mockResolvedValue({ available: 5n, max: 5n, exactAmount: false });
    sendBridge.mockResolvedValueOnce(TX_HASH);

    await startBridge();

    expect(sendBridge).toHaveBeenCalledTimes(1);
    expect(handleBridgeError).not.toHaveBeenCalled();
  });

  it('does not count the fee of a zero gas limit message, which carries none', async () => {
    gasLimitZero.set(true);
    getQuotaLimits.mockResolvedValue({ available: 5n, max: 5n, exactAmount: true });
    sendBridge.mockResolvedValueOnce(TX_HASH);

    await startBridge();

    expect(sendBridge).toHaveBeenCalledTimes(1);
  });

  it('sends when the quota cannot be read', async () => {
    getQuotaLimits.mockRejectedValue(new Error('rpc down'));
    sendBridge.mockResolvedValueOnce(TX_HASH);

    await startBridge();

    expect(sendBridge).toHaveBeenCalledTimes(1);
  });

  it('stops waiting for a quota read that never answers, and sends', async () => {
    // viem's request timeout ends once the response headers arrive; a body that stalls after
    // them leaves the read pending
    vi.useFakeTimers();
    getQuotaLimits.mockImplementation(lookUpQuota);
    vi.mocked(readContract).mockReturnValue(new Promise(() => {}));
    sendBridge.mockResolvedValueOnce(TX_HASH);

    await startBridge();
    expect(readContract).toHaveBeenCalled();
    expect(connectWallet).not.toHaveBeenCalled();

    await wait(QUOTA_READ_TIMEOUT_MS);

    expect(handleBridgeError).not.toHaveBeenCalled();
    expect(sendBridge).toHaveBeenCalledTimes(1);
  });
});

describe('a wallet batch with an unknown outcome', () => {
  const erc20 = { ...usdc, addresses: { 2: USDC_ON_L2 } };
  const SENT_AT = 1_700_000_000_000;
  const batch = { id: '0xbadc0de', chainId: 2, vault: USDC_ON_L2, from: ALICE, to: ALICE, submittedAt: SENT_AT };
  const bridgeButton = () => target.querySelector('[data-testid="stub-bridge"]');

  beforeEach(() => {
    selectedToken.set(erc20 as never);
    erc20SendPlan.set({ method: 'atomic', reset: false });
    trackAtomicBatch.mockReturnValue(new Promise(() => {}));
  });

  it('does not offer Bridge again while the batch may still land', async () => {
    sendBridge.mockRejectedValueOnce(new BatchUnconfirmedError('still pending', { batch: batch as never }));
    await startBridge();
    await flush();

    expect(bridgeButton()).toBeNull();
    expect(target.textContent).toContain('bridge.step.confirm.bridge.batch_unconfirmed.message');
    expect(readApprovalStatus).not.toHaveBeenCalled();
    expect(sendBridge).toHaveBeenCalledTimes(1);
  });

  it('follows the batch and records the transfer once it confirms', async () => {
    let settle!: (hash: string | null) => void;
    trackAtomicBatch.mockReturnValueOnce(new Promise((resolve) => (settle = resolve)));
    sendBridge.mockRejectedValueOnce(new BatchUnconfirmedError('still pending', { batch: batch as never }));
    await startBridge();
    await flush();
    expect(trackAtomicBatch).toHaveBeenCalledWith(batch);
    expect(recordBridgeTx).not.toHaveBeenCalled();

    settle(TX_HASH);
    await flush();

    expect(waitForReceipt).toHaveBeenCalledWith(TX_HASH, 2);
    // Dated when it was sent, not when the wallet got round to settling it
    expect(recordBridgeTx).toHaveBeenCalledWith(
      ALICE,
      expect.objectContaining({ srcTxHash: TX_HASH, from: ALICE, timestamp: SENT_AT }),
    );
    expect(target.textContent).toContain('bridge.actions.bridge.success.title');
  });

  it('records a transfer that confirms after the step was left, without moving the wizard', async () => {
    const written = mountBound();
    let settle!: (hash: string | null) => void;
    trackAtomicBatch.mockReturnValueOnce(new Promise((resolve) => (settle = resolve)));
    sendBridge.mockRejectedValueOnce(new BatchUnconfirmedError('still pending', { batch: batch as never }));
    await startBridge();
    await flush();

    component?.$destroy();
    component = null;
    const before = written.length;
    settle(TX_HASH);
    await flush();

    // Checked on chain like any other bridge before it is recorded
    expect(waitForReceipt).toHaveBeenCalledWith(TX_HASH, 2);
    expect(recordBridgeTx).toHaveBeenCalledWith(
      ALICE,
      expect.objectContaining({ srcTxHash: TX_HASH, timestamp: SENT_AT }),
    );
    expect(successToast).toHaveBeenCalled();
    expect(written).toHaveLength(before);
  });

  it('confirms a tracked transfer whose receipt carries no status but the vault log', async () => {
    trackAtomicBatch.mockResolvedValueOnce(TX_HASH);
    waitForReceipt.mockRejectedValueOnce(statusless([tokenSent(batch.vault)]));
    sendBridge.mockRejectedValueOnce(new BatchUnconfirmedError('still pending', { batch: batch as never }));
    await startBridge();
    await flush();

    expect(target.textContent).toContain('bridge.actions.bridge.success.title');
    expect(recordBridgeTx).toHaveBeenCalledWith(
      ALICE,
      expect.objectContaining({ srcTxHash: TX_HASH, timestamp: SENT_AT }),
    );
  });

  it('only follows a batch whose send outlasted the step, without moving the wizard', async () => {
    const written = mountBound();
    let fail!: (error: unknown) => void;
    sendBridge.mockReturnValueOnce(new Promise((_, reject) => (fail = reject)));
    await startBridge();

    component?.$destroy();
    component = null;
    const before = written.length;
    fail(new BatchUnconfirmedError('still pending', { batch: batch as never }));
    await flush();

    expect(written).toHaveLength(before);
    expect(trackAtomicBatch).toHaveBeenCalledWith(batch);
  });

  it('says so when the wallet later reports that nothing landed', async () => {
    const failure = new SendERC20Error('Atomic bridge failed');
    trackAtomicBatch.mockRejectedValueOnce(failure);
    sendBridge.mockRejectedValueOnce(new BatchUnconfirmedError('still pending', { batch: batch as never }));
    await startBridge();
    await flush();

    expect(handleBridgeError).toHaveBeenLastCalledWith(failure);
    expect(target.textContent).toContain('bridge.step.confirm.bridge.batch_failed.message');
    expect(recordBridgeTx).not.toHaveBeenCalled();
  });

  it('does not follow a batch the wallet has already settled, or say it may still confirm', async () => {
    sendBridge.mockRejectedValueOnce(new BatchUnmatchedError('no matching transfer'));
    await startBridge();
    await flush();

    expect(bridgeButton()).toBeNull();
    expect(trackAtomicBatch).not.toHaveBeenCalled();
    expect(target.textContent).toContain('bridge.step.confirm.bridge.batch_unmatched.message');
    expect(target.textContent).not.toContain('batch_unconfirmed');
  });

  it('never passes the batch choice to a token without one', async () => {
    selectedToken.set(ETHToken as never);
    sendBridge.mockResolvedValueOnce(TX_HASH);
    await startBridge();
    await flush();

    expect(sendBridge.mock.calls[0][0]).not.toHaveProperty('atomicReviewed');
  });
});
