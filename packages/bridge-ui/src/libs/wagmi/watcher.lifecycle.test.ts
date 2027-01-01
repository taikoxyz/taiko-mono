/**
 * A wallet that does not answer on page load keeps the reconnection pending for good. The app
 * must follow the wallet during that wait, and a layout torn down during it must leave nothing behind.
 */
import { get } from 'svelte/store';
import { vi } from 'vitest';

const watchAccount = vi.fn();
const getAccount = vi.fn();
const unwatch = vi.fn();
// vi.mock factories are hoisted above every other statement, so the deferred promise they
// close over has to be created through vi.hoisted rather than a plain top-level `let`
const reconnection = vi.hoisted(() => {
  let resolve!: () => void;
  const promise = new Promise<void>((r) => (resolve = r));
  return { promise, resolve };
});

vi.mock('@wagmi/core', () => ({
  getAccount: () => getAccount(),
  watchAccount: (...args: unknown[]) => watchAccount(...args),
  createConfig: vi.fn(),
  http: vi.fn(),
  reconnect: vi.fn(),
}));
vi.mock('$libs/util/checkForPausedContracts', () => ({ checkForPausedContracts: vi.fn().mockResolvedValue(false) }));
vi.mock('$libs/util/isSmartContract', () => ({ isSmartContract: vi.fn().mockResolvedValue(false) }));
vi.mock('$libs/util/balance', () => ({ refreshUserBalance: vi.fn() }));
vi.mock('./client', () => ({
  config: {},
  reconnectionPromise: reconnection.promise,
}));

import { account } from '$stores/account';

import { startWatching, stopWatching } from './watcher';

const ADDRESS = '0x1111111111111111111111111111111111111111';
const connectedAccount = { address: ADDRESS, isConnected: true, chainId: 1 };

const flush = async () => await new Promise((resolve) => setTimeout(resolve, 0));

beforeEach(() => {
  watchAccount.mockReset().mockReturnValue(unwatch);
  unwatch.mockReset();
  getAccount.mockReset().mockReturnValue(connectedAccount);
  account.set(undefined as never);
});

describe('startWatching / stopWatching', () => {
  // The cases run in order: the reconnection is pending until the second one settles it
  it('follows an account that connects while the reconnection is still pending', async () => {
    startWatching();
    await flush();

    watchAccount.mock.calls[0][1].onChange(connectedAccount);
    expect(get(account)?.address).toBe(ADDRESS);

    stopWatching();
  });

  it('leaves nothing behind for a layout that was torn down while the wallet was reconnecting', async () => {
    const starting = startWatching();
    stopWatching(); // the layout unmounts before reconnection settles

    reconnection.resolve();
    await starting;
    await flush();

    expect(unwatch).toHaveBeenCalledTimes(watchAccount.mock.calls.length);
    expect(get(account)).toBeUndefined();
  });

  it('reads the account of a reconnection that settled first, and unsubscribes on stop', async () => {
    await startWatching();

    expect(get(account)?.address).toBe(ADDRESS);
    expect(watchAccount).toHaveBeenCalledTimes(1);

    stopWatching();
    expect(unwatch).toHaveBeenCalledTimes(1);
  });
});
