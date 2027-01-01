import { connect, disconnect } from '@wagmi/core';
import { vi } from 'vitest';

vi.unmock('@wagmi/core');
const processMessage = vi.fn();
vi.mock('$libs/bridge', () => ({ bridges: { ETH: { processMessage: (args: unknown) => processMessage(args) } } }));
// Real wagmi actions with wagmi's own mock wallet, so asking for the wrong chain fails as it does in a browser
vi.mock('$libs/wagmi', async () => {
  const { createConfig, http, mock } = await import('@wagmi/core');
  const { mainnet, taiko } = await import('viem/chains');
  return {
    config: createConfig({
      chains: [mainnet, taiko],
      connectors: [mock({ accounts: ['0x1111111111111111111111111111111111111111'] })],
      transports: { [mainnet.id]: http(), [taiko.id]: http() },
    }),
  };
});

import { config } from '$libs/wagmi';
import { account } from '$stores/account';
import { connectedSourceChain } from '$stores/network';

import Claim from './Claim.svelte';
import { ClaimAction } from './Shared/types';

const SRC = 1;
const DEST = 167000;
const bridgeTx = { tokenType: 'ETH', srcChainId: SRC, destChainId: DEST, msgHash: '0x01', message: {} } as never;

afterEach(() => disconnect(config));

it.each([
  { name: 'release', action: ClaimAction.RELEASE, from: DEST, to: SRC },
  { name: 'claim', action: ClaimAction.CLAIM, from: SRC, to: DEST },
  { name: 'retry', action: ClaimAction.RETRY, from: SRC, to: DEST },
])('switches the wallet from $from to $to for a $name', async ({ action, from, to }) => {
  await connect(config, { connector: config.connectors[0], chainId: from as never });
  account.set({ address: '0x1111111111111111111111111111111111111111', isConnected: true } as never);
  connectedSourceChain.set({ id: from } as never);
  processMessage.mockReset().mockResolvedValue('0x02');
  const onError = vi.fn();
  const onSent = vi.fn();

  const component = new Claim({ target: document.body, props: { bridgeTx } });
  component.$on('error', ({ detail }) => onError(detail.error));
  component.$on('claimingTxSent', ({ detail }) => onSent(detail.txHash));
  await component.claim(action);
  component.$destroy();

  expect(onError).not.toHaveBeenCalled();
  expect(onSent).toHaveBeenCalledWith('0x02');
  expect(await processMessage.mock.calls[0][0].wallet.getChainId()).toBe(to);
});
