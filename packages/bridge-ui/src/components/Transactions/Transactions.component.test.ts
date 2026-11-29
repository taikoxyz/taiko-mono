/**
 * Refreshing an open transaction list must put the claim action back on a transfer whose
 * destination status went from DONE to NEW.
 *
 * The destination bridge answers DONE for a message while another message occupies its ID, and a
 * row that has seen DONE is not polled. If that ID is later cleared, the genuine message reads NEW
 * again, and the row on screen has no way to find out: only loading the list again asks the
 * bridge. So the Refresh button has to do exactly that, and the rows it brings back have to start
 * from the new answer and be polled again.
 */
import { tick } from 'svelte';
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
vi.mock('@wagmi/core');
vi.mock('$components/NotificationToast', () => ({
  warningToast: vi.fn(),
  errorToast: vi.fn(),
  successToast: vi.fn(),
  infoToast: vi.fn(),
}));

// The rows' status cell is the real one: it is what shows the claim action and starts the poller
vi.mock('$components/Transactions/Rows', async () => {
  const Row = (await import('../../tests/StatusRow.svelte')).default;
  return { FungibleTransactionRow: Row, NftTransactionRow: Row };
});
vi.mock('$components/ChainSelectors/ChainSelector.svelte', async () => ({
  default: (await import('../../tests/StubComponent.svelte')).default,
}));
// The Refresh button carries nothing but this icon, so the stub is what the test finds it by
vi.mock('$components/Icon/RotatingIcon.svelte', async () => ({
  default: (await import('../../tests/StubComponent.svelte')).default,
}));

const fetchTransactions = vi.fn();
vi.mock('$libs/bridge', async (importOriginal) => ({
  ...(await importOriginal<typeof import('$libs/bridge')>()),
  fetchTransactions: (...args: unknown[]) => fetchTransactions(...args),
}));
vi.mock('$libs/bridge/isTransactionProcessable', () => ({
  isTransactionProcessable: vi.fn().mockResolvedValue(true),
}));
vi.mock('$libs/bridge/recall', () => ({ getRecallState: vi.fn().mockResolvedValue('enabled') }));
vi.mock('$libs/util/checkForPausedContracts', () => ({ isBridgePaused: vi.fn().mockResolvedValue(false) }));

const startPolling = vi.fn();
vi.mock('$libs/polling/messageStatusPoller', async (importOriginal) => ({
  ...(await importOriginal<typeof import('$libs/polling/messageStatusPoller')>()),
  startPolling: (...args: unknown[]) => startPolling(...args),
}));

import { type BridgeTransaction, MessageStatus } from '$libs/bridge';
import { MOCK_BRIDGE_TX_1 } from '$mocks';
import { account } from '$stores/account';

import Transactions from './Transactions.svelte';

const ADDRESS = '0x1111111111111111111111111111111111111111';

/** The same transfer as the list loads it, with whatever the destination bridge answers at the time */
const transfer = (msgStatus: MessageStatus) =>
  ({
    ...MOCK_BRIDGE_TX_1,
    srcTxHash: '0xtx',
    msgHash: '0xmsg',
    tokenType: 'ETH',
    msgStatus,
    status: msgStatus,
  }) as unknown as BridgeTransaction;

let target: HTMLElement;
let component: { $destroy: () => void } | null = null;
/** The pollers handed out, by the row they were started for */
let pollers: { row: BridgeTransaction; destroyed: boolean }[] = [];

const flush = async () => {
  for (let i = 0; i < 5; i++) {
    await new Promise((resolve) => setTimeout(resolve, 0));
    await tick();
  }
};

/** The one transfer on screen */
const row = () => target.querySelector('[data-testid="row"]') as HTMLElement;

const claimButton = () =>
  Array.from(row().querySelectorAll('button')).find(
    (button) => button.textContent?.trim() === 'transactions.button.claim',
  );

const refreshButton = () => target.querySelector('button [data-testid="stub"]')?.closest('button') as HTMLButtonElement;

beforeEach(() => {
  fetchTransactions.mockReset();
  pollers = [];
  // As the real poller does: a row that already reads DONE is not polled at all
  startPolling.mockReset().mockImplementation((row: BridgeTransaction) => {
    if (row.msgStatus === MessageStatus.DONE) return undefined;
    const poller = { row, destroyed: false };
    pollers.push(poller);
    return { emitter: { on: vi.fn() }, destroy: () => (poller.destroyed = true) };
  });
  account.set({ address: ADDRESS, isConnected: true } as never);
  target = document.createElement('div');
  document.body.appendChild(target);
});

afterEach(() => {
  component?.$destroy();
  component = null;
  target.remove();
});

describe('refreshing the transaction list', () => {
  it('offers the claim again for a transfer the bridge reported DONE and now reports NEW', async () => {
    // Given: the list is open on a transfer the destination bridge answers DONE for
    let bridgeAnswers = MessageStatus.DONE;
    fetchTransactions.mockImplementation(async () => ({
      mergedTransactions: [transfer(bridgeAnswers)],
      outdatedLocalTransactions: [],
      error: undefined,
      failedCount: 0,
    }));

    component = new Transactions({ target, props: {} });
    await flush();

    expect(fetchTransactions).toHaveBeenCalledTimes(1);
    expect(target.querySelectorAll('[data-testid="row"]')).toHaveLength(1);
    expect(row().textContent).toContain('transactions.status.claimed.name');
    expect(claimButton()).toBeUndefined();
    // Nothing is watching this row: no later change on the bridge can reach it
    expect(pollers).toHaveLength(0);

    // When: the ID is cleared on the destination, and the user presses Refresh
    bridgeAnswers = MessageStatus.NEW;
    refreshButton().click();
    await flush();

    // Then: the list was loaded again, and the row it brought back starts from the new answer
    expect(fetchTransactions).toHaveBeenCalledTimes(2);
    expect(target.querySelectorAll('[data-testid="row"]')).toHaveLength(1);
    expect(row().textContent).not.toContain('transactions.status.claimed.name');
    expect(claimButton()).toBeDefined();
    // ...and is polled again, so the claim that follows is seen without another refresh
    expect(pollers).toHaveLength(1);
    expect(pollers[0].row.msgStatus).toBe(MessageStatus.NEW);
    expect(pollers[0].destroyed).toBe(false);
  });
});
