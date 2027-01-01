import { injected, walletConnect } from '@wagmi/connectors';
import { createConfig, getPublicClient, http, reconnect } from '@wagmi/core';
import type { Chain } from 'viem';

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
      // Pass the resolved URL, never undefined: viem 2.9.31 shared one batch scheduler between
      // transports built without a URL, which sent one chain's reads to another chain's endpoint.
      // An explicit URL does not depend on how viem keys its batches.
      const url = chain.rpcUrls.default.http[0];

      // Fail while the config is built, not at the first read: checkForPausedContracts treats an
      // unreadable `paused` as paused, so a chain without an endpoint would show every user an
      // uncloseable "bridge is paused" modal.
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

// Export the reconnection promise so watcher can wait for it
export const reconnectionPromise = reconnect(config);
