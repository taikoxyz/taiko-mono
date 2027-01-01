/**
 * Some wallets do not answer the first requests of a page. These cases run the real wagmi with scripted
 * wallets, because what matters is the connection state that wagmi is left with.
 */
import { connect, disconnect, getAccount } from '@wagmi/core';
import { vi } from 'vitest';

vi.unmock('@wagmi/core');
vi.mock('@wagmi/connectors', async () => {
  const { injected, mock } = await import('@wagmi/core');
  return { injected, walletConnect: () => mock({ accounts: ['0x3333333333333333333333333333333333333333'] }) };
});
vi.mock('$libs/chain', () => ({ chains: [{ id: 1, rpcUrls: { default: { http: ['https://l1.example/'] } } }] }));

const ALICE = '0x1111111111111111111111111111111111111111';
const BOB = '0x2222222222222222222222222222222222222222';
const never = new Promise<never>(() => {});

let announce: (() => void)[] = [];

/** A browser wallet. `accounts` gets the number of the eth_accounts request, from 1, and can hold back its answer */
const addWallet = (
  name: string,
  address: string,
  accounts: (request: number) => Promise<unknown> | void,
  authorized = true,
) => {
  let requests = 0;
  const provider = {
    on: () => {},
    removeListener: () => {},
    request: async ({ method }: { method: string }) => {
      if (method === 'eth_chainId') return '0x1';
      if (method === 'wallet_requestPermissions') {
        authorized = true;
        return [{ caveats: [{ type: 'restrictReturnedAccounts', value: [address] }] }];
      }
      await accounts(++requests);
      return authorized ? [address] : [];
    },
  };
  const detail = { info: { uuid: name, name, icon: 'data:,', rdns: name }, provider };
  const listener = () => window.dispatchEvent(new CustomEvent('eip6963:announceProvider', { detail }));
  window.addEventListener('eip6963:requestProvider', listener);
  announce.push(listener);
};

const loadPage = async (lastUsed: string) => {
  localStorage.setItem('wagmi.recentConnectorId', JSON.stringify(lastUsed));
  vi.resetModules();
  return import('./client');
};

beforeEach(() => localStorage.clear());
afterEach(() => {
  announce.forEach((listener) => window.removeEventListener('eip6963:requestProvider', listener));
  announce = [];
});

it('reconnects a wallet that leaves the first request without an answer', async () => {
  addWallet('alice', ALICE, (request) => (request === 1 ? never : undefined));

  const { config, reconnectionPromise } = await loadPage('alice');
  await reconnectionPromise;

  expect(getAccount(config)).toMatchObject({ address: ALICE, status: 'connected' });
});

it('reconnects the last wallet although another one never answers', async () => {
  addWallet('bob', BOB, () => never);
  addWallet('alice', ALICE, () => {});

  const { config, reconnectionPromise } = await loadPage('alice');
  await reconnectionPromise;

  expect(getAccount(config)).toMatchObject({ address: ALICE, status: 'connected' });
});

it('gives up on a wallet that refuses three requests', async () => {
  addWallet('alice', ALICE, (request) => (request <= 3 ? Promise.reject(new Error('locked')) : undefined));

  const { config, reconnectionPromise } = await loadPage('alice');
  await reconnectionPromise;

  expect(getAccount(config).status).toBe('disconnected');
});

it('keeps the wallet that the user picked when the last one answers late', async () => {
  let answer!: () => void;
  const late = new Promise<void>((resolve) => (answer = resolve));
  addWallet('alice', ALICE, () => late);
  addWallet('bob', BOB, () => {}, false);

  const { config, reconnectionPromise } = await loadPage('alice');
  await new Promise((resolve) => setTimeout(resolve, 1000));
  await connect(config, { connector: config.connectors.find(({ id }) => id === 'bob')! });
  answer();
  await reconnectionPromise;

  expect(getAccount(config).address).toBe(BOB);
  await disconnect(config);
  expect(getAccount(config).status).toBe('disconnected');
});
