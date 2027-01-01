<script lang="ts">
  import { switchChain } from '@wagmi/core';
  import { log } from 'debug';
  import { createEventDispatcher } from 'svelte';
  import type { Hash } from 'viem';

  import { bridges, type BridgeTransaction } from '$libs/bridge';
  import { NotConnectedError } from '$libs/error';
  import { getConnectedWallet } from '$libs/util/getConnectedWallet';
  import { config } from '$libs/wagmi';
  import { account } from '$stores/account';
  import { connectedSourceChain } from '$stores/network';

  import { selectedRetryMethod } from './RetryDialog/state';
  import { RETRY_OPTION } from './RetryDialog/types';
  import { ClaimAction } from './Shared/types';

  const dispatch = createEventDispatcher();

  export let bridgeTx: BridgeTransaction;

  async function ensureCorrectChain(action: ClaimAction): Promise<number> {
    const currentChainId = Number($connectedSourceChain.id);
    const txDestChain = Number(bridgeTx.destChainId);
    const txSrcChain = Number(bridgeTx.srcChainId);

    let isCorrectChain: boolean;
    let expectedChainId: number;

    if (action === ClaimAction.RELEASE) {
      // If we are releasing, we need to be on the source chain
      expectedChainId = txSrcChain;
    } else {
      expectedChainId = txDestChain;
    }

    isCorrectChain = currentChainId === expectedChainId;

    log(`Are we on the correct chain? ${isCorrectChain}`);

    if (!isCorrectChain) {
      await switchChain(config, { chainId: expectedChainId });
    }

    return expectedChainId;
  }

  export const claim = async (action: ClaimAction, force: boolean = false, skipMessageStatusCheck: boolean = false) => {
    try {
      // Inside the try so it reaches the error dispatch below: every dialog already
      // handles NotConnectedError there, and a rejection here would instead leave the
      // caller's claiming/releasing flag stuck
      if (!$account?.address) {
        throw new NotConnectedError('User is not connected');
      }

      const { msgHash, message } = bridgeTx;

      if (!msgHash || !message) {
        throw new Error('Missing msgHash or message');
      }

      // Step 1: make sure the user is on the correct chain
      const chainId = await ensureCorrectChain(action);

      // Step 2: Find out the type of bridge: ETHBridge, ERC20Bridge, etc
      const bridge = bridges[bridgeTx.tokenType];

      // Step 3: get the user's wallet
      const wallet = await getConnectedWallet(chainId);

      // Step 4: Call claim() method on the bridge
      let txHash: Hash;
      // The retry-once choice only applies to an actual retry: the store is shared and a
      // leftover value must never turn a plain claim into a final attempt
      if (action === ClaimAction.RETRY && $selectedRetryMethod === RETRY_OPTION.RETRY_ONCE) {
        log('Claiming with lastAttempt flag');
        txHash = await bridge.processMessage({ wallet, bridgeTx, lastAttempt: true });
      } else {
        txHash = await bridge.processMessage({ wallet, bridgeTx }, force, skipMessageStatusCheck);
      }

      dispatch('claimingTxSent', { txHash, action });
    } catch (err) {
      dispatch('error', { error: err, action });
    }
  };
</script>
