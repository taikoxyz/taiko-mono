/**
 * A transaction row must not leave listeners on the shared per-hash poller.
 *
 * onMount awaits an RPC before it starts polling. If the row is unmounted during that
 * await, onDestroy runs while `polling` is still undefined and therefore cleans up
 * nothing; the suspended callback then resumes, attaches handlers, and nobody ever
 * removes them - so the emitter keeps a subscriber and polling never stops.
 */
import { tick } from 'svelte';
import { vi } from 'vitest';

vi.mock('svelte-i18n', async () => {
  const { readable } = await import('svelte/store');
  return { t: readable((key: string) => key), locale: readable('en'), init: vi.fn(), addMessages: vi.fn() };
});

const isTransactionProcessable = vi.fn();
const getRecallState = vi.fn();
vi.mock('$libs/bridge/recall', () => ({ getRecallState: (...args: unknown[]) => getRecallState(...args) }));
vi.mock('$libs/util/checkForPausedContracts', () => ({ isBridgePaused: vi.fn().mockResolvedValue(false) }));
vi.mock('$libs/bridge/isTransactionProcessable', () => ({
  isTransactionProcessable: (...args: unknown[]) => isTransactionProcessable(...args),
}));

const startPolling = vi.fn();
vi.mock('$libs/polling/messageStatusPoller', async (importOriginal) => ({
  ...(await importOriginal<typeof import('$libs/polling/messageStatusPoller')>()),
  startPolling: (...args: unknown[]) => startPolling(...args),
}));

import { MessageStatus } from '$libs/bridge/types';
import { MOCK_BRIDGE_TX_1 } from '$mocks';
import { account } from '$stores/account';
import { connectedSourceChain } from '$stores/network';

import Status from './Status.svelte';

const bridgeTx = { ...MOCK_BRIDGE_TX_1, msgStatus: 0, srcTxHash: '0x1' as const, msgHash: '0x2' as const };

const flush = async () => {
  await new Promise((resolve) => setTimeout(resolve, 0));
  await tick();
};

/** A stand-in for the shared per-hash poller, tracking what is attached to it */
const makePoller = () => {
  const listeners: Record<string, unknown[]> = {};
  const emitter = {
    on: (event: string, handler: unknown) => {
      (listeners[event] ??= []).push(handler);
    },
  };
  return {
    listeners,
    handle: {
      emitter,
      destroy: (handlers: Record<string, unknown>) => {
        for (const [event, handler] of Object.entries(handlers)) {
          listeners[event] = (listeners[event] ?? []).filter((h) => h !== handler);
        }
      },
    },
    attachedCount: () => Object.values(listeners).reduce((total, l) => total + l.length, 0),
  };
};

let target: HTMLElement;

beforeEach(() => {
  isTransactionProcessable.mockReset();
  getRecallState.mockReset().mockResolvedValue('enabled');
  startPolling.mockReset();
  account.set({ address: '0xaaaa', isConnected: true } as never);
  connectedSourceChain.set({ id: 1 } as never);
  target = document.createElement('div');
  document.body.appendChild(target);
});

afterEach(() => target.remove());

describe('Terminal message status after polling', () => {
  it.each([
    { processable: null, status: MessageStatus.DONE, label: 'claimed' },
    { processable: false, status: MessageStatus.DONE, label: 'claimed' },
    { processable: true, status: MessageStatus.DONE, label: 'claimed' },
    { processable: null, status: MessageStatus.RECALLED, label: 'released' },
    { processable: false, status: MessageStatus.RECALLED, label: 'released' },
  ])('shows $label when processability is $processable', async ({ processable, status, label }) => {
    isTransactionProcessable.mockResolvedValue(false);
    const poller = makePoller();
    startPolling.mockReturnValue(poller.handle);
    const component = new Status({ target, props: { bridgeTx: { ...bridgeTx }, bridgeTxStatus: MessageStatus.NEW } });
    await flush();
    expect(target.textContent).toContain('transactions.status.processing.name');

    const onStatus = poller.listeners.status[0] as (status: MessageStatus) => void;
    (poller.listeners.processable[0] as (value: boolean | null) => void)(processable);
    if (status === MessageStatus.RECALLED) onStatus(MessageStatus.FAILED);
    onStatus(status);
    await flush();

    expect(target.textContent).toContain(`transactions.status.${label}.name`);
    expect(target.querySelector('button')).toBeNull();
    component.$destroy();
  });
});

describe('FAILED message recall availability', () => {
  it('shows a neutral loading message until the first capability read settles', async () => {
    let resolve!: (state: string) => void;
    getRecallState.mockReturnValue(new Promise((done) => (resolve = done)));
    isTransactionProcessable.mockResolvedValue(true);
    startPolling.mockReturnValue(makePoller().handle);
    const component = new Status({
      target,
      props: { bridgeTx: { ...bridgeTx, msgStatus: 3, srcChainId: 1n, destChainId: 2n }, bridgeTxStatus: 3 },
    });
    await flush();
    expect(target.textContent).toContain('transactions.status.checking_recall');
    expect(target.textContent).not.toContain('bridge.errors.recall.unknown.message');
    resolve('unknown');
    await flush();
    expect(target.textContent).toContain('bridge.errors.recall.unknown.message');
    component.$destroy();
  });

  it.each(['enabled', 'disabled'])('preserves the last known %s state after a background timeout', async (state) => {
    getRecallState.mockResolvedValue(state);
    isTransactionProcessable.mockResolvedValue(true);
    const poller = makePoller();
    startPolling.mockReturnValue(poller.handle);
    const component = new Status({
      target,
      props: { bridgeTx: { ...bridgeTx, msgStatus: 3, srcChainId: 1n, destChainId: 2n }, bridgeTxStatus: 3 },
    });
    await flush();
    const expected = state === 'enabled' ? 'transactions.button.release' : 'bridge.errors.recall.disabled.message';
    expect(target.textContent).toContain(expected);
    getRecallState.mockResolvedValue('unknown');
    (poller.listeners.status[0] as (status: number) => void)(3);
    await flush();
    expect(target.textContent).toContain(expected);
    expect(target.textContent).not.toContain('bridge.errors.recall.unknown.message');
    component.$destroy();
  });

  it.each(['enabled', 'unknown'])(
    'uses the click-time %s result independently of an overlapping background answer',
    async (state) => {
      isTransactionProcessable.mockResolvedValue(true);
      const poller = makePoller();
      startPolling.mockReturnValue(poller.handle);
      const component = new Status({
        target,
        props: { bridgeTx: { ...bridgeTx, msgStatus: 3, srcChainId: 1n, destChainId: 2n }, bridgeTxStatus: 3 },
      });
      const openModal = vi.fn();
      component.$on('openModal', openModal);
      await flush();
      let resolveClick!: (state: string) => void;
      getRecallState.mockReturnValueOnce(new Promise((done) => (resolveClick = done)));
      target.querySelector('button')!.click();
      await flush();
      (poller.listeners.status[0] as (status: number) => void)(3);
      await flush();
      resolveClick(state);
      await flush();
      expect(openModal).toHaveBeenCalledTimes(state === 'enabled' ? 1 : 0);
      expect(getRecallState).toHaveBeenCalledWith(1, 2, { fresh: true });
      component.$destroy();
    },
  );

  it('does not open Release for a different transaction after a pending click-time read', async () => {
    isTransactionProcessable.mockResolvedValue(true);
    startPolling.mockReturnValue(makePoller().handle);
    const failedTx = { ...bridgeTx, msgStatus: 3, srcChainId: 1n, destChainId: 2n };
    const component = new Status({ target, props: { bridgeTx: failedTx, bridgeTxStatus: 3 } });
    const openModal = vi.fn();
    component.$on('openModal', openModal);
    await flush();
    let resolveClick!: (state: string) => void;
    getRecallState.mockReturnValueOnce(new Promise((done) => (resolveClick = done)));
    target.querySelector('button')!.click();
    await flush();
    component.$set({ bridgeTx: { ...failedTx, msgHash: '0x3' } });
    await flush();
    resolveClick('enabled');
    await flush();
    expect(openModal).not.toHaveBeenCalled();
    component.$destroy();
  });

  it('keeps the last availability visible during one background read per unchanged status poll', async () => {
    isTransactionProcessable.mockResolvedValue(true);
    const poller = makePoller();
    startPolling.mockReturnValue(poller.handle);
    const component = new Status({
      target,
      props: { bridgeTx: { ...bridgeTx, msgStatus: 3, srcChainId: 1n, destChainId: 2n }, bridgeTxStatus: 3 },
    });
    await flush();
    getRecallState.mockClear();
    let resolve!: (state: string) => void;
    getRecallState.mockImplementation(
      () =>
        new Promise((done) => {
          resolve = done;
        }),
    );
    (poller.listeners.status[0] as (status: number) => void)(3);
    await flush();
    expect(target.querySelector('button')?.textContent).toContain('transactions.button.release');
    expect(getRecallState).toHaveBeenCalledOnce();
    resolve('disabled');
    await flush();
    expect(target.querySelector('button')).toBeNull();
    component.$destroy();
  });

  it.each(['disabled', 'unknown'])('replaces Release with an explanation when recall is %s', async (state) => {
    getRecallState.mockResolvedValue(state);
    isTransactionProcessable.mockResolvedValue(true);
    startPolling.mockReturnValue(makePoller().handle);
    const component = new Status({
      target,
      props: { bridgeTx: { ...bridgeTx, msgStatus: 3, srcChainId: 1n, destChainId: 2n }, bridgeTxStatus: 3 },
    });
    await flush();
    expect(target.querySelector('button')).toBeNull();
    expect(target.textContent).toContain(`bridge.errors.recall.${state}.message`);
    component.$destroy();
  });

  it('restores Release when a later poll reports recall enabled', async () => {
    getRecallState.mockResolvedValue('disabled');
    isTransactionProcessable.mockResolvedValue(true);
    const poller = makePoller();
    startPolling.mockReturnValue(poller.handle);
    const component = new Status({
      target,
      props: { bridgeTx: { ...bridgeTx, msgStatus: 3, srcChainId: 1n, destChainId: 2n }, bridgeTxStatus: 3 },
    });
    await flush();
    expect(target.querySelector('button')).toBeNull();
    getRecallState.mockResolvedValue('enabled');
    (poller.listeners.status[0] as (status: number) => void)(3);
    await flush();
    expect(target.querySelector('button')?.textContent).toContain('transactions.button.release');
    component.$destroy();
  });
});

describe('Status row polling lifecycle', () => {
  it('detaches its listeners on a normal unmount', async () => {
    const poller = makePoller();
    startPolling.mockReturnValue(poller.handle);
    isTransactionProcessable.mockResolvedValue(true);

    const component = new Status({ target, props: { bridgeTx, bridgeTxStatus: null } });
    await flush();
    expect(poller.attachedCount()).toBe(2);

    component.$destroy();
    expect(poller.attachedCount()).toBe(0);
  });

  it('does not attach listeners when unmounted during the initial processability read', async () => {
    const poller = makePoller();
    startPolling.mockReturnValue(poller.handle);

    let resolveRead!: (value: boolean) => void;
    isTransactionProcessable.mockReturnValue(new Promise<boolean>((resolve) => (resolveRead = resolve)));

    const component = new Status({ target, props: { bridgeTx, bridgeTxStatus: null } });
    await tick();

    // Unmounted while the read is still pending: onDestroy sees no poller yet
    component.$destroy();

    resolveRead(true);
    await flush();

    // Nothing may be left subscribed to the shared emitter
    expect(poller.attachedCount()).toBe(0);
  });

  it('does not even join the poller after teardown', async () => {
    const poller = makePoller();
    startPolling.mockReturnValue(poller.handle);

    let resolveRead!: (value: boolean) => void;
    isTransactionProcessable.mockReturnValue(new Promise<boolean>((resolve) => (resolveRead = resolve)));

    const component = new Status({ target, props: { bridgeTx, bridgeTxStatus: null } });
    await tick();
    component.$destroy();

    resolveRead(true);
    await flush();

    // Joining would restart the interval for a row nobody is looking at
    expect(startPolling).not.toHaveBeenCalled();
  });
});

/**
 * The manual claim entry exists for zero-fee messages, which no relayer will ever pick up. It must
 * not replace the pending status while the destination chain is merely known not to have synced
 * the message yet - that claim fails, and the next checkpoint fixes it without the user acting.
 */
describe('Status row manual claim entry', () => {
  const zeroFeeTx = { msgStatus: 0, srcTxHash: '0x1', msgHash: '0x2', processingFee: 0n } as never;

  const render = async (processable: boolean | null) => {
    startPolling.mockReturnValue(makePoller().handle);
    isTransactionProcessable.mockResolvedValue(processable);

    const component = new Status({ target, props: { bridgeTx: zeroFeeTx, bridgeTxStatus: null } });
    await flush();
    return component;
  };

  it('shows the pending status while the message is known not to be synced yet', async () => {
    await render(false);

    expect(target.textContent).toContain('transactions.status.processing.name');
    expect(target.textContent).not.toContain('transactions.button.try_claim');
  });

  it('offers the manual claim once processability could not be determined', async () => {
    await render(null);

    expect(target.textContent).toContain('transactions.button.try_claim');
  });

  it('offers the ordinary claim once the message is processable', async () => {
    await render(true);

    expect(target.textContent).toContain('transactions.button.claim');
    expect(target.textContent).not.toContain('transactions.button.try_claim');
  });
});
