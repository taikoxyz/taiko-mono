import { injected, walletConnect } from '@wagmi/connectors';
import { createConfig, getPublicClient, http, reconnect } from '@wagmi/core';
import { type Chain, withTimeout } from 'viem';

import { PUBLIC_WALLETCONNECT_PROJECT_ID } from '$env/static/public';
import { chains } from '$libs/chain';

const projectId = PUBLIC_WALLETCONNECT_PROJECT_ID;

export const publicClient = async (chainId: number) => {
  return await getPublicClient(config, { chainId });
};

// Rows on /transactions can each need their own RPC read, and those all fire at once: a
// 300-transaction history was once 600 separate HTTP requests, enough to trip the RPC gateway's rate
// limiter, which answers 429 with an HTML body that viem cannot parse. Batching collapses them
// into a handful of requests. This assumes every configured RPC accepts JSON-RPC batch requests.
export const RPC_BATCH_CONFIG = { batchSize: 50, wait: 20 } as const;

export function createTransports(chains: readonly Chain[]) {
  const transports = chains.reduce(
    (acc, chain) => {
      const { id } = chain;
      const url = chain.rpcUrls.default.http[0];

      if (!url) throw new Error(`Chain ${id} has no RPC URL configured; batched transports need one per chain`);

      return { ...acc, [id]: http(url, { batch: RPC_BATCH_CONFIG }) };
    },
    {} as Record<number, ReturnType<typeof http>>,
  );

  return transports;
}

export const config = createConfig({
  chains: [...chains],
  connectors: [walletConnect({ projectId, showQrModal: false }), injected()],
  transports: createTransports(chains),
});

// wagmi waits without a limit for a browser wallet that does not answer on page load. Until the reconnection
// settles no other wallet can connect, and a late answer replaces the wallet that the user picked meanwhile.
// The limit is on each account read, because wagmi already repeats that read
for (const connector of config.connectors) {
  if (connector.type !== injected.type) continue;
  const { isAuthorized } = connector;
  const getAccounts = () => withTimeout(() => connector.getAccounts(), { timeout: 100 });
  connector.isAuthorized = () => isAuthorized.call({ ...connector, getAccounts });
}

// Export the reconnection promise so watcher can wait for it
export const reconnectionPromise = reconnect(config);
