import { readContract } from '@wagmi/core';
import { type Address, zeroAddress } from 'viem';

import { quotaManagerAbi } from '$abi';
import { routingContractsMap } from '$bridgeConfig';
import { QuotaReadTimeoutError } from '$libs/error';
import { getTokenAddresses } from '$libs/token/getTokenAddresses';
import { type Token, TokenType } from '$libs/token/types';
import { config } from '$libs/wagmi';

import type { BridgeTransaction } from './types';

function getQuotaToken(bridgeTx: BridgeTransaction): Address | null {
  if (bridgeTx.tokenType === TokenType.ETH) return zeroAddress;
  if (bridgeTx.tokenType === TokenType.ERC20) return bridgeTx.canonicalTokenAddress ?? null;
  return null;
}

export async function isClaimBlockedByQuota(bridgeTx: BridgeTransaction): Promise<boolean> {
  const srcChainId = Number(bridgeTx.srcChainId);
  const destChainId = Number(bridgeTx.destChainId);
  const quotaManagerAddress = routingContractsMap[destChainId]?.[srcChainId]?.quotaManagerAddress;
  if (!quotaManagerAddress) return false;

  const token = getQuotaToken(bridgeTx);
  if (!token) return false;

  const availableQuota = (await readContract(config, {
    address: quotaManagerAddress,
    abi: quotaManagerAbi,
    functionName: 'availableQuota',
    args: [token, 0n],
    chainId: destChainId,
  })) as bigint;

  return bridgeTx.amount > availableQuota;
}

/** Where an amount stands against the destination chain's quota for its token */
export enum QuotaStatus {
  /** Within the quota available right now, or no quota applies to the route or token */
  OK = 'OK',
  /** Above what is available right now but within the maximum: claimable once the quota refills */
  EXCEEDS_AVAILABLE = 'EXCEEDS_AVAILABLE',
  /** Above the maximum quota: no claim on the destination can ever succeed */
  EXCEEDS_MAX = 'EXCEEDS_MAX',
  /**
   * Above the maximum quota as entered, but the destination meters what the source vault
   * received, which a token charging a transfer fee makes smaller. Whether it can be claimed is
   * not known, so it is a warning rather than a refusal
   */
  MAY_EXCEED_MAX = 'MAY_EXCEED_MAX',
}

// How much each status warns of: a refill covers EXCEEDS_AVAILABLE, only a transfer fee can cover
// MAY_EXCEED_MAX, and nothing covers EXCEEDS_MAX
const QUOTA_SEVERITY: Record<QuotaStatus, number> = {
  [QuotaStatus.OK]: 0,
  [QuotaStatus.EXCEEDS_AVAILABLE]: 1,
  [QuotaStatus.MAY_EXCEED_MAX]: 2,
  [QuotaStatus.EXCEEDS_MAX]: 3,
};

/**
 * @dev Whether a fresh status warns of more than the one on screen did.
 * @param status The status just read
 * @param shown The status the user had on screen
 * @return worse_ True when the fresh status is new or more severe
 */
export function isQuotaWarningWorse(status: QuotaStatus, shown: QuotaStatus): boolean {
  return QUOTA_SEVERITY[status] > QUOTA_SEVERITY[shown];
}

export type QuotaLimits = {
  /** What a claim can consume right now: `QuotaManager.availableQuota(token, 0)` */
  available: bigint;
  /** The quota once fully refilled: `QuotaManager.tokenQuota(token).quota` */
  max: bigint;
  /**
   * Whether the destination meters exactly the amount sent. True for Ether and for a token the
   * source vault burns; false for a token the source vault holds, where the message carries the
   * vault's actual balance increase (ERC20Vault._handleMessage) and a transfer fee lowers it
   */
  exactAmount: boolean;
};

type QuotaFeeArgs = {
  tokenType: TokenType;
  /** The processing fee the message is meant to carry */
  fee: bigint;
  /** A zero gas limit message carries no fee, whatever the fee field says */
  gasLimitZero: boolean;
  limits: Maybe<QuotaLimits>;
};

/**
 * @dev The part of the processing fee a claim debits from the token's quota. An Ether claim
 *      debits value plus fee from the Ether quota (Bridge.processMessage); an ERC20 claim debits
 *      only the token amount from the token's quota.
 */
function quotaFee({ tokenType, fee, gasLimitZero }: Omit<QuotaFeeArgs, 'limits'>): bigint {
  return tokenType === TokenType.ETH && !gasLimitZero ? fee : 0n;
}

/**
 * @dev Classifies an amount against the destination quota. Matches QuotaManager.consumeQuota,
 *      which reverts only when the available quota is below the amount.
 * @return status_ OK when there are no limits, the amount is zero, or it fits the available quota
 */
export function getQuotaStatus({ amount, limits, ...feeArgs }: QuotaFeeArgs & { amount: bigint }): QuotaStatus {
  if (!limits || amount <= 0n) return QuotaStatus.OK;
  const charged = amount + quotaFee(feeArgs);
  if (charged > limits.max) return limits.exactAmount ? QuotaStatus.EXCEEDS_MAX : QuotaStatus.MAY_EXCEED_MAX;
  if (charged > limits.available) return QuotaStatus.EXCEEDS_AVAILABLE;
  return QuotaStatus.OK;
}

/**
 * @dev The largest amount the destination quota could ever let through: the maximum quota, less
 *      the fee for Ether.
 * @return max_ The cap, or null when no quota applies
 */
export function getMaxAmountWithinQuota({ limits, ...feeArgs }: QuotaFeeArgs): bigint | null {
  if (!limits) return null;
  const max = limits.max - quotaFee(feeArgs);
  return max > 0n ? max : 0n;
}

/**
 * @dev The QuotaManager key for a token on its destination chain. The vault meters the token it
 *      transfers or mints there (ERC20Vault.onMessageInvocation): the canonical token when the
 *      destination is its canonical chain, otherwise the bridged token deployed there.
 * @return quotaToken_ The address and whether the amount metered is exactly the amount sent, or
 *         null when quota does not apply to the token
 */
async function getQuotaTokenOnDest(
  token: Token,
  srcChainId: number,
  destChainId: number,
): Promise<{ address: Address; exactAmount: boolean } | null> {
  if (token.type === TokenType.ETH) return { address: zeroAddress, exactAmount: true };
  if (token.type !== TokenType.ERC20) return null;

  const info = await getTokenAddresses({ token, srcChainId, destChainId });
  if (!info?.canonical) return null;
  // Off its canonical chain the source vault burns exactly the amount sent; on it, the vault holds
  // the token and sends what it received
  const exactAmount = info.canonical.chainId !== srcChainId;
  if (info.canonical.chainId === destChainId) return { address: info.canonical.address, exactAmount };
  // A bridged token not yet deployed on the destination has no quota configured for it
  if (info.bridged?.chainId === destChainId && info.bridged.address !== zeroAddress) {
    return { address: info.bridged.address, exactAmount };
  }
  return null;
}

/**
 * How long the whole quota lookup may take, token resolution included. viem's own request timeout
 * ends once the response headers arrive, and the amount form and the Bridge button both wait on
 * this lookup, so it carries its own deadline
 */
export const QUOTA_READ_TIMEOUT_MS = 10_000;

type QuotaLookupArgs = { token: Token; srcChainId: number; destChainId: number };

/**
 * @dev Reads the destination quota a transfer of `token` from `srcChainId` would be claimed against.
 *      Rejects with QuotaReadTimeoutError once QUOTA_READ_TIMEOUT_MS has passed; callers treat a
 *      rejection as no quota known, as for any other failed read.
 * @return limits_ Null when the route has no quota manager, or the token has no quota (unlimited)
 */
export async function getQuotaLimits(args: QuotaLookupArgs): Promise<QuotaLimits | null> {
  let timer: ReturnType<typeof setTimeout> | undefined;
  const deadline = new Promise<never>((_, reject) => {
    timer = setTimeout(
      () => reject(new QuotaReadTimeoutError(`Quota lookup took longer than ${QUOTA_READ_TIMEOUT_MS}ms`)),
      QUOTA_READ_TIMEOUT_MS,
    );
  });
  try {
    return await Promise.race([readQuotaLimits(args), deadline]);
  } finally {
    clearTimeout(timer);
  }
}

/**
 * @dev The lookup behind getQuotaLimits, without its deadline.
 * @return limits_ As getQuotaLimits
 */
async function readQuotaLimits({ token, srcChainId, destChainId }: QuotaLookupArgs): Promise<QuotaLimits | null> {
  const quotaManagerAddress = routingContractsMap[destChainId]?.[srcChainId]?.quotaManagerAddress;
  if (!quotaManagerAddress) return null;

  const quotaToken = await getQuotaTokenOnDest(token, srcChainId, destChainId);
  if (!quotaToken) return null;

  const read = { address: quotaManagerAddress, abi: quotaManagerAbi, chainId: destChainId } as const;
  const [tokenQuota, available] = await Promise.all([
    readContract(config, { ...read, functionName: 'tokenQuota', args: [quotaToken.address] }),
    readContract(config, { ...read, functionName: 'availableQuota', args: [quotaToken.address, 0n] }),
  ]);
  const [, max] = tokenQuota as readonly [number, bigint, bigint];

  // QuotaManager treats a zero quota as "not rate-limited"
  if (max === 0n) return null;
  // Two reads may land on different blocks; the contract never reports more than the maximum
  return {
    available: (available as bigint) < max ? (available as bigint) : max,
    max,
    exactAmount: quotaToken.exactAmount,
  };
}
