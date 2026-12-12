import { readContract } from '@wagmi/core';
import { type Address, maxUint256, type WalletClient } from 'viem';

import { env } from '$env/dynamic/public';
import { isSmartContract } from '$libs/util/isSmartContract';
import { getLogger } from '$libs/util/logger';
import { config } from '$libs/wagmi';

import { supportsAtomicBatch } from '../atomicSend';
import { erc20PermitAbi } from './abi';
import {
  getPermitDomain,
  getVaultPermit2,
  isPermit2Deployed,
  isPermitUnusable,
  type PermitDomain,
} from './capabilities';

const log = getLogger('bridge:permit:planErc20Send');

/** How an ERC20 leaves the wallet, decided once per send from what the chain says right now */
export type ERC20SendPlan =
  /** A standing allowance for the vault covers the amount: plain `sendToken`, nothing to sign */
  | { method: 'sendToken' }
  /** Approve the vault for the exact amount and call sendToken in one atomic wallet batch */
  | { method: 'atomic'; reset: boolean }
  /** The token has EIP-2612: one signature, then `sendTokenWithPermit` */
  | { method: 'permit'; domain: PermitDomain }
  /** Permit2 already holds an allowance: one signature, then `sendTokenWithPermit2` */
  | { method: 'permit2'; permit2: Address }
  /**
   * An approval transaction comes first. To the vault for the exact amount, which is the
   * whole story on a vault without permit support; or, once, to Permit2 for everything, after
   * which every later bridge of the token is a signature away.
   */
  | { method: 'approve'; spender: Address; amount: bigint; currentAllowance: bigint; target: 'vault' | 'permit2' };

export type PlanErc20SendArgs = {
  chainId: number;
  token: Address;
  owner: Address;
  wallet?: WalletClient;
  vault: Address;
  amount: bigint;
  /** Whether the token must have a non-zero allowance reset to zero before raising it (USDT-style) */
  resetsAllowance?: boolean;
};

/**
 * @dev Whether the owner is a contract wallet, taking an unreadable answer as yes. The plain
 *      vault approval is what a contract wallet gets and what every wallet got before the
 *      permit flows, so it is the safe answer when the read fails; rejecting the whole plan
 *      over it only turned an RPC blip into an error toast.
 * @param owner The account that will send
 * @param chainId The source chain
 * @return contract_ Whether to keep the approval flow for the owner
 */
async function isContractWallet(owner: Address, chainId: number): Promise<boolean> {
  try {
    return await isSmartContract(owner, chainId);
  } catch (error) {
    log('could not read the wallet code, keeping the approval flow', error);
    return true;
  }
}

/**
 * @dev Prefer an existing allowance, then atomic execution, then the legacy approval flows.
 *
 *      1. A standing vault allowance is spent as before. It is the cheapest path, and the
 *         vault itself prefers it: an EIP-2612 permit *sets* the allowance, so it would
 *         replace a larger standing one with the amount and spend it to zero.
 *      2. When enabled, batch approval with sendToken where the wallet guarantees atomicity.
 *         No permit is needed, even on a vault that predates the permit entrypoints.
 *      3. Use a direct approval for older vaults or code-bearing accounts. A delegated
 *         account may have retired its ECDSA key.
 *      4. EIP-2612 next: no approval of anything, ever. Bridged tokens on `BridgedERC20V2`
 *         have it (USDC and TAIKO on Taiko mainnet today); those still on the V1
 *         `BridgedERC20` (USDT, DAI, WBTC, WETH) do not, and take the Permit2 route below.
 *      5. Permit2 for the rest, against an allowance the user may already hold from another
 *         app; failing that, one unlimited approval of Permit2 so it never comes up again.
 *
 *      Both the buttons and the send itself are driven off this, from the same arguments,
 *      so what the user was shown is what is sent.
 *
 * @param args The token, its owner, the vault and the amount
 * @return plan_ The flow to take
 */
export async function planErc20Send({
  chainId,
  token,
  owner,
  wallet,
  vault,
  amount,
  resetsAllowance = false,
}: PlanErc20SendArgs): Promise<ERC20SendPlan> {
  const allowanceFor = (spender: Address) =>
    readContract(config, {
      abi: erc20PermitAbi,
      address: token,
      chainId,
      functionName: 'allowance',
      args: [owner, spender],
    });

  const vaultAllowance = await allowanceFor(vault);
  if (vaultAllowance >= amount) return { method: 'sendToken' };

  if (env.PUBLIC_BRIDGE_ATOMIC_BATCH_ENABLED === 'true' && (await supportsAtomicBatch(owner, chainId, wallet))) {
    // Only the tokens the approval flow resets: any other approve() overwrites the allowance,
    // and some tokens (BNB on Ethereum) revert on a zero approval
    return { method: 'atomic', reset: resetsAllowance && vaultAllowance > 0n };
  }

  const approveVault: ERC20SendPlan = {
    method: 'approve',
    spender: vault,
    amount,
    currentAllowance: vaultAllowance,
    target: 'vault',
  };

  const permit2 = await getVaultPermit2(chainId, vault);
  if (!permit2) return approveVault;

  if (await isContractWallet(owner, chainId)) {
    log('contract wallet, keeping the approval flow');
    return approveVault;
  }

  if (!isPermitUnusable(chainId, token, owner, 'permit')) {
    const domain = await getPermitDomain(chainId, token, owner);
    if (domain) return { method: 'permit', domain };
  }

  if (!isPermitUnusable(chainId, token, owner, 'permit2') && (await isPermit2Deployed(chainId, permit2))) {
    const permit2Allowance = await allowanceFor(permit2);
    if (permit2Allowance >= amount) return { method: 'permit2', permit2 };
    return {
      method: 'approve',
      spender: permit2,
      amount: maxUint256,
      currentAllowance: permit2Allowance,
      target: 'permit2',
    };
  }

  return approveVault;
}
