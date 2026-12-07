import { readContract } from '@wagmi/core';
import { type Address, decodeAbiParameters, decodeFunctionData, zeroAddress } from 'viem';

import { erc20VaultAbi, quotaManagerAbi } from '$abi';
import { routingContractsMap } from '$bridgeConfig';
import { getTokenAddresses } from '$libs/token/getTokenAddresses';
import { type Token, TokenType } from '$libs/token/types';
import { config } from '$libs/wagmi';

import { type BridgeTransaction, MessageStatus } from './types';
import { erc20InvocationParameters, onMessageInvocationAbi } from './vaultInvocation';

/** Where an amount stands against the destination chain's quota for its token */
export enum QuotaStatus {
  /** Within the quota available right now, or no quota applies to the route or token */
  OK = 'OK',
  /** Above what is available right now but within the maximum: claimable once the quota refills */
  EXCEEDS_AVAILABLE = 'EXCEEDS_AVAILABLE',
  /** Above the maximum quota: no claim on the destination can ever succeed */
  EXCEEDS_MAX = 'EXCEEDS_MAX',
}

export type QuotaLimits = {
  /** What a claim can consume right now: `QuotaManager.availableQuota(token, 0)` */
  available: bigint;
  /** The quota once fully refilled: `QuotaManager.tokenQuota(token).quota` */
  max: bigint;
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
  if (charged > limits.max) return QuotaStatus.EXCEEDS_MAX;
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

type CanonicalToken = { chainId: number; address: Address };

/**
 * @dev The QuotaManager key for an ERC20 on its destination chain. The vault meters the token it
 *      transfers or mints there (ERC20Vault.onMessageInvocation, via _transferTokens): the
 *      canonical token when the destination is its canonical chain, otherwise the bridged token
 *      deployed there. Shared by the send-time and claim-time checks so the two agree.
 * @param canonical The canonical token
 * @param destChainId The chain the transfer is claimed on
 * @param bridgedOnDest The bridged token on the destination, null or zero when none is deployed
 * @return token_ The address, or null for a bridged token not yet deployed: the claim deploys it,
 *         and a new token has no quota configured
 */
function erc20QuotaToken(
  canonical: CanonicalToken,
  destChainId: number,
  bridgedOnDest: Maybe<Address>,
): Address | null {
  if (canonical.chainId === destChainId) return canonical.address;
  return bridgedOnDest && bridgedOnDest !== zeroAddress ? bridgedOnDest : null;
}

/**
 * @dev The QuotaManager key for a token on its destination chain, with the canonical token
 *      resolved from the token's addresses.
 * @return token_ The address, or null when quota does not apply to the token
 */
async function getQuotaTokenOnDest(token: Token, srcChainId: number, destChainId: number): Promise<Address | null> {
  if (token.type === TokenType.ETH) return zeroAddress;
  if (token.type !== TokenType.ERC20) return null;

  const info = await getTokenAddresses({ token, srcChainId, destChainId });
  if (!info?.canonical) return null;
  const bridgedOnDest = info.bridged?.chainId === destChainId ? info.bridged.address : null;
  return erc20QuotaToken(info.canonical, destChainId, bridgedOnDest);
}

/**
 * @dev Reads a token's quota from the destination chain's QuotaManager.
 * @param quotaManagerAddress The QuotaManager on the destination chain
 * @param quotaToken The key the token is metered under
 * @param destChainId The destination chain
 * @return limits_ Null when the token has no quota (unlimited)
 */
async function readQuotaLimits(
  quotaManagerAddress: Address,
  quotaToken: Address,
  destChainId: number,
): Promise<QuotaLimits | null> {
  const read = { address: quotaManagerAddress, abi: quotaManagerAbi, chainId: destChainId } as const;
  const [tokenQuota, available] = await Promise.all([
    readContract(config, { ...read, functionName: 'tokenQuota', args: [quotaToken] }),
    readContract(config, { ...read, functionName: 'availableQuota', args: [quotaToken, 0n] }),
  ]);
  const [, max] = tokenQuota as readonly [number, bigint, bigint];

  // QuotaManager treats a zero quota as "not rate-limited"
  if (max === 0n) return null;
  // Two reads may land on different blocks; the contract never reports more than the maximum
  return { available: (available as bigint) < max ? (available as bigint) : max, max };
}

/**
 * @dev Reads the destination quota a transfer of `token` from `srcChainId` would be claimed against.
 * @return limits_ Null when the route has no quota manager, or the token has no quota (unlimited)
 */
export async function getQuotaLimits({
  token,
  srcChainId,
  destChainId,
}: {
  token: Token;
  srcChainId: number;
  destChainId: number;
}): Promise<QuotaLimits | null> {
  const quotaManagerAddress = routingContractsMap[destChainId]?.[srcChainId]?.quotaManagerAddress;
  if (!quotaManagerAddress) return null;

  const quotaToken = await getQuotaTokenOnDest(token, srcChainId, destChainId);
  if (!quotaToken) return null;

  return readQuotaLimits(quotaManagerAddress, quotaToken, destChainId);
}

/**
 * @dev The QuotaManager key a claim of `bridgeTx` is metered under. For an ERC20 the canonical
 *      token comes from the message itself, decoded as ERC20Vault.onMessageInvocation decodes it,
 *      rather than inferred from addresses.
 * @return token_ The address, or null when quota does not apply to the claim
 */
async function getClaimQuotaToken(
  bridgeTx: BridgeTransaction,
  srcChainId: number,
  destChainId: number,
): Promise<Address | null> {
  if (bridgeTx.tokenType === TokenType.ETH) return zeroAddress;
  // Without its message a transfer cannot be claimed at all
  if (bridgeTx.tokenType !== TokenType.ERC20 || !bridgeTx.message) return null;

  const { args } = decodeFunctionData({ abi: onMessageInvocationAbi, data: bridgeTx.message.data });
  const [ctoken] = decodeAbiParameters(erc20InvocationParameters, args[0]);
  const canonical = { chainId: Number(ctoken.chainId), address: ctoken.addr };
  // Only a token whose canonical chain is not the destination is released as a bridged token
  const bridgedOnDest =
    canonical.chainId === destChainId ? null : await readBridgedToken(canonical, srcChainId, destChainId);
  return erc20QuotaToken(canonical, destChainId, bridgedOnDest);
}

/**
 * @dev Reads the bridged token the destination ERC20Vault has deployed for `canonical`, the one
 *      ERC20Vault._getOrDeployBridgedToken would mint.
 * @return token_ The address, zero when none is deployed, or null on a route without a vault
 */
async function readBridgedToken(
  canonical: CanonicalToken,
  srcChainId: number,
  destChainId: number,
): Promise<Address | null> {
  const erc20VaultAddress = routingContractsMap[destChainId]?.[srcChainId]?.erc20VaultAddress;
  if (!erc20VaultAddress) return null;
  return (await readContract(config, {
    address: erc20VaultAddress,
    abi: erc20VaultAbi,
    functionName: 'canonicalToBridged',
    args: [BigInt(canonical.chainId), canonical.address],
    chainId: destChainId,
  })) as Address;
}

/**
 * @dev The processing fee a claim of `bridgeTx` debits from the Ether quota. Bridge.processMessage
 *      debits value plus fee, whoever processes the message: the fee goes to the relayer or back
 *      to the owner, and leaves the bridge either way. Bridge.retryMessage debits only the value,
 *      since the fee left when the message first went RETRIABLE.
 */
function getClaimFee(bridgeTx: BridgeTransaction): bigint {
  if ((bridgeTx.msgStatus ?? bridgeTx.status) === MessageStatus.RETRIABLE) return 0n;
  return bridgeTx.message?.fee ?? 0n;
}

/**
 * @dev Whether claiming `bridgeTx` now would exceed the destination quota, so that the claim
 *      would revert with QM_OUT_OF_QUOTA. Applies the same quota key and fee rule as the
 *      send-time check.
 * @param bridgeTx The transfer about to be claimed or retried
 * @return blocked_ False when no quota applies or the claim fits the quota available now
 */
export async function isClaimBlockedByQuota(bridgeTx: BridgeTransaction): Promise<boolean> {
  const srcChainId = Number(bridgeTx.srcChainId);
  const destChainId = Number(bridgeTx.destChainId);
  const quotaManagerAddress = routingContractsMap[destChainId]?.[srcChainId]?.quotaManagerAddress;
  if (!quotaManagerAddress) return false;

  const quotaToken = await getClaimQuotaToken(bridgeTx, srcChainId, destChainId);
  if (!quotaToken) return false;

  const status = getQuotaStatus({
    amount: bridgeTx.amount,
    limits: await readQuotaLimits(quotaManagerAddress, quotaToken, destChainId),
    tokenType: bridgeTx.tokenType,
    fee: getClaimFee(bridgeTx),
    // A sent message's fee is what processMessage debits, whatever its gas limit
    gasLimitZero: false,
  });
  return status !== QuotaStatus.OK;
}
