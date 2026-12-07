import { readContract } from '@wagmi/core';
import { type Address, decodeAbiParameters, decodeFunctionData, zeroAddress } from 'viem';

import { erc20VaultAbi, quotaManagerAbi } from '$abi';
import { routingContractsMap } from '$bridgeConfig';
import { QuotaReadTimeoutError } from '$libs/error';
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
  /** What a claim can consume right now: `QuotaManager.availableQuota(token, 0)`, never above max */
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
 *      For an amount being entered: an empty amount stays quiet. A received message is charged even
 *      at zero (see getClaimCharge), so the claim check does not come through here.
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
 *      the fee for Ether. For a token whose transfer fee may shrink what arrives (exactAmount
 *      false), MAX still stops at the maximum: that fee is unknown here, so only an amount up to
 *      the maximum is sure to fit. Entering more by hand only warns (MAY_EXCEED_MAX).
 * @return max_ The cap, or null when no quota applies
 */
export function getMaxAmountWithinQuota({ limits, ...feeArgs }: QuotaFeeArgs): bigint | null {
  if (!limits) return null;
  const max = limits.max - quotaFee(feeArgs);
  return max > 0n ? max : 0n;
}

type CanonicalToken = { chainId: number; address: Address };

/** The QuotaManager key a token is metered under, and whether the amount metered is the amount sent */
type QuotaToken = { address: Address; exactAmount: boolean };

/**
 * @dev The QuotaManager key for an ERC20 on its destination chain. The vault meters the token it
 *      transfers or mints there (ERC20Vault.onMessageInvocation, via _transferTokens): the
 *      canonical token when the destination is its canonical chain, otherwise the bridged token
 *      deployed there. Shared by the send-time and claim-time checks so the two agree.
 * @param canonical The canonical token
 * @param srcChainId The chain the transfer is sent from
 * @param destChainId The chain the transfer is claimed on
 * @param bridgedOnDest The bridged token on the destination, null or zero when none is deployed
 * @return quotaToken_ The key and whether the amount metered is exactly the amount sent, or null
 *         for a bridged token not yet deployed: the claim deploys it, and a new token has no
 *         quota configured
 */
function erc20QuotaToken(
  canonical: CanonicalToken,
  srcChainId: number,
  destChainId: number,
  bridgedOnDest: Maybe<Address>,
): QuotaToken | null {
  // Off its canonical chain the source vault burns exactly the amount sent; on it, the vault holds
  // the token and sends what it received
  const exactAmount = canonical.chainId !== srcChainId;
  if (canonical.chainId === destChainId) return { address: canonical.address, exactAmount };
  return bridgedOnDest && bridgedOnDest !== zeroAddress ? { address: bridgedOnDest, exactAmount } : null;
}

/**
 * @dev The QuotaManager key for a token on its destination chain, with the canonical token
 *      resolved from the token's addresses.
 * @return quotaToken_ The key and whether the amount metered is exactly the amount sent, or null
 *         when quota does not apply to the token
 */
async function getQuotaTokenOnDest(token: Token, srcChainId: number, destChainId: number): Promise<QuotaToken | null> {
  if (token.type === TokenType.ETH) return { address: zeroAddress, exactAmount: true };
  if (token.type !== TokenType.ERC20) return null;

  const info = await getTokenAddresses({ token, srcChainId, destChainId });
  if (!info?.canonical) return null;
  const bridgedOnDest = info.bridged?.chainId === destChainId ? info.bridged.address : null;
  return erc20QuotaToken(info.canonical, srcChainId, destChainId, bridgedOnDest);
}

/**
 * @dev The QuotaManager the destination's Bridge and ERC20Vault consult for transfers from
 *      `srcChainId`. Both take it as an optional immutable and skip quota entirely while it is the
 *      zero address (Bridge._consumeEtherQuota, ERC20Vault._consumeTokenQuota), so a route
 *      configured with the zero address, an empty address or none at all has no quota.
 * @param srcChainId The chain the transfer is sent from
 * @param destChainId The chain the transfer is claimed on
 * @return quotaManager_ The address, or null when the route has no quota manager
 */
function getQuotaManagerAddress(srcChainId: number, destChainId: number): Address | null {
  const address = routingContractsMap[destChainId]?.[srcChainId]?.quotaManagerAddress;
  return address && !/^0x0*$/i.test(address) ? address : null;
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
  quotaToken: QuotaToken,
  destChainId: number,
): Promise<QuotaLimits | null> {
  const read = { address: quotaManagerAddress, abi: quotaManagerAbi, chainId: destChainId } as const;
  // The struct's own `available` is as of its last update; availableQuota adds the refill since
  const [tokenQuota, available] = await Promise.all([
    readContract(config, { ...read, functionName: 'tokenQuota', args: [quotaToken.address] }),
    readContract(config, { ...read, functionName: 'availableQuota', args: [quotaToken.address, 0n] }),
  ]);
  // The public getter of `struct Quota { uint48 updatedAt; uint104 quota; uint104 available; }`,
  // which viem decodes positionally. Typed by the ABI rather than cast
  const [, max] = tokenQuota;

  // QuotaManager treats a zero quota as "not rate-limited"
  if (max === 0n) return null;
  // Two reads may land on different blocks; the contract never reports more than the maximum
  return {
    available: available < max ? available : max,
    max,
    exactAmount: quotaToken.exactAmount,
  };
}

/**
 * How long a whole quota lookup may take, token resolution included. viem's own request timeout
 * ends once the response headers arrive, and the amount form, the Bridge button and the Claim and
 * Retry buttons all wait on a lookup, so each carries its own deadline
 */
export const QUOTA_READ_TIMEOUT_MS = 10_000;

/**
 * @dev Bounds an optional quota lookup by QUOTA_READ_TIMEOUT_MS. Only the wait is bounded: a
 *      lookup still running at the deadline settles unobserved.
 * @param lookup The lookup, already started
 * @return result_ The lookup's result; rejects with QuotaReadTimeoutError at the deadline
 */
async function withQuotaDeadline<T>(lookup: Promise<T>): Promise<T> {
  let timer: ReturnType<typeof setTimeout> | undefined;
  const deadline = new Promise<never>((_, reject) => {
    timer = setTimeout(
      () => reject(new QuotaReadTimeoutError(`Quota lookup took longer than ${QUOTA_READ_TIMEOUT_MS}ms`)),
      QUOTA_READ_TIMEOUT_MS,
    );
  });
  try {
    return await Promise.race([lookup, deadline]);
  } finally {
    clearTimeout(timer);
  }
}

type QuotaLookupArgs = { token: Token; srcChainId: number; destChainId: number };

/**
 * @dev Reads the destination quota a transfer of `token` from `srcChainId` would be claimed against.
 *      Rejects with QuotaReadTimeoutError once QUOTA_READ_TIMEOUT_MS has passed; callers treat a
 *      rejection as no quota known, as for any other failed read.
 * @return limits_ Null when the route has no quota manager, or the token has no quota (unlimited)
 */
export async function getQuotaLimits(args: QuotaLookupArgs): Promise<QuotaLimits | null> {
  return withQuotaDeadline(lookUpQuotaLimits(args));
}

/**
 * @dev The lookup behind getQuotaLimits, without its deadline.
 * @return limits_ As getQuotaLimits
 */
async function lookUpQuotaLimits({ token, srcChainId, destChainId }: QuotaLookupArgs): Promise<QuotaLimits | null> {
  const quotaManagerAddress = getQuotaManagerAddress(srcChainId, destChainId);
  if (!quotaManagerAddress) return null;

  const quotaToken = await getQuotaTokenOnDest(token, srcChainId, destChainId);
  if (!quotaToken) return null;

  return readQuotaLimits(quotaManagerAddress, quotaToken, destChainId);
}

/**
 * @dev Whether a message has been processed once and failed delivery, so that claiming it again
 *      is a Bridge.retryMessage rather than a Bridge.processMessage.
 */
function isRetriable(bridgeTx: BridgeTransaction): boolean {
  // msgStatus is read from the destination Bridge, whose status decides which function runs;
  // status can be the relayer's or a stored copy
  return (bridgeTx.msgStatus ?? bridgeTx.status) === MessageStatus.RETRIABLE;
}

/** What a claim or retry must be able to debit from the destination quota to go through */
type ClaimCharge = { quotaToken: QuotaToken; amount: bigint };

/**
 * @dev What a claim or retry of `bridgeTx` must be able to debit, and under which QuotaManager
 *      key. Both come from the message itself: for an ERC20 the canonical token and amount are
 *      decoded as ERC20Vault.onMessageInvocation decodes them, rather than inferred from addresses
 *      or taken from the amount entered when sending.
 *
 *      For Ether, Bridge.processMessage debits value plus fee when the message call succeeds, but
 *      only the fee when it fails and the message stays RETRIABLE, as when a recipient contract
 *      cannot accept the value yet: `_consumeEtherQuota(status_ == DONE ? value + fee : fee)`. Which of the two happens is the contract simulation's to find,
 *      so a first claim is only charged the fee here. Bridge.retryMessage debits the value, only
 *      when the retry succeeds.
 * @return charge_ The key and amount, or null when quota does not apply to the claim
 */
async function getClaimCharge(
  bridgeTx: BridgeTransaction,
  srcChainId: number,
  destChainId: number,
): Promise<ClaimCharge | null> {
  const { message } = bridgeTx;
  if (bridgeTx.tokenType === TokenType.ETH) {
    const amount = isRetriable(bridgeTx) ? (message?.value ?? bridgeTx.amount) : (message?.fee ?? 0n);
    return { quotaToken: { address: zeroAddress, exactAmount: true }, amount };
  }
  // Without its message a transfer cannot be claimed at all
  if (bridgeTx.tokenType !== TokenType.ERC20 || !message) return null;

  const { args } = decodeFunctionData({ abi: onMessageInvocationAbi, data: message.data });
  const [ctoken, , , amount] = decodeAbiParameters(erc20InvocationParameters, args[0]);
  const canonical = { chainId: Number(ctoken.chainId), address: ctoken.addr };
  // Only a token whose canonical chain is not the destination is released as a bridged token
  const bridgedOnDest =
    canonical.chainId === destChainId ? null : await readBridgedToken(canonical, srcChainId, destChainId);
  const quotaToken = erc20QuotaToken(canonical, srcChainId, destChainId, bridgedOnDest);
  if (!quotaToken) return null;
  // The message carries what the source vault received, after any transfer fee: exactly what the
  // destination meters
  return { quotaToken: { ...quotaToken, exactAmount: true }, amount };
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

/** What the user is about to send for a message */
export type ClaimAttempt = {
  /** A final retry, Bridge.retryMessage with `_isLastAttempt` set */
  lastAttempt?: boolean;
};

/** What the destination quota makes of a claim or retry before it is sent */
export enum ClaimQuotaVerdict {
  /** No quota applies, the charge fits, or the outcome is the contract simulation's to find */
  ALLOWED = 'ALLOWED',
  /** The quota cannot cover the charge now but will once it refills: the attempt can only fail, so it waits */
  REFUSED = 'REFUSED',
  /**
   * A first claim of an ERC20 above the token's maximum quota, which no refill can ever deliver.
   * The vault's quota refusal fails only the delivery, leaving the message RETRIABLE without
   * debiting the token's quota, and a final retry then marks it FAILED for recall on the source
   * chain. The owner is warned, and may proceed to start that path
   */
  ABOVE_MAX = 'ABOVE_MAX',
  /**
   * Any other charge above the maximum quota, which no refill lifts: an ordinary retry, whose
   * delivery can only fail and revert, or a first Ether claim whose fee alone is above it, as every
   * outcome debits the fee. For an ERC20, the final retry still has a way through toward recall
   */
  REFUSED_ABOVE_MAX = 'REFUSED_ABOVE_MAX',
}

/**
 * @dev What the destination quota makes of a claim or retry of `bridgeTx`. A final retry always
 *      has a way through: it delivers, or with recall enabled it marks the message FAILED,
 *      debiting nothing, so the owner can recall it on the source chain. It is left to the
 *      contract simulation, as is whatever depends on the message call (see getClaimCharge).
 *      Rejects with QuotaReadTimeoutError once QUOTA_READ_TIMEOUT_MS has passed, like any other
 *      failed read.
 * @param bridgeTx The transfer about to be claimed or retried
 * @param attempt What is about to be sent
 * @return verdict_ ALLOWED when no quota applies or the charge fits the quota available now
 */
export async function getClaimQuotaVerdict(
  bridgeTx: BridgeTransaction,
  { lastAttempt = false }: ClaimAttempt = {},
): Promise<ClaimQuotaVerdict> {
  if (lastAttempt) return ClaimQuotaVerdict.ALLOWED;
  return withQuotaDeadline(lookUpClaimVerdict(bridgeTx));
}

/**
 * @dev Whether the destination quota refuses a claim or retry of `bridgeTx` now, until it refills:
 *      what explains a failed attempt as a wait for the quota. A charge above the maximum is not
 *      refused this way, as no refill would help. A first ERC20 claim above it never fails the
 *      transaction at all: the vault's shortfall fails only the delivery and leaves the message
 *      RETRIABLE.
 * @param bridgeTx The transfer that was claimed or retried
 * @param attempt What was sent
 * @return refused_ False when no quota applies, the charge fits the quota available now, or the
 *         charge is above the maximum
 */
export async function isClaimRefusedByQuota(bridgeTx: BridgeTransaction, attempt: ClaimAttempt = {}): Promise<boolean> {
  return (await getClaimQuotaVerdict(bridgeTx, attempt)) === ClaimQuotaVerdict.REFUSED;
}

/**
 * @dev After Bridge has reverted with QM_OUT_OF_QUOTA, whether the Ether it would have debited is
 *      above the Ether quota's maximum, so that no refill delivers the claim. Bridge itself debits
 *      only Ether, under the zero address: value plus fee for a first claim whose message call
 *      succeeds, the value for a retry that succeeds. An ERC20's own quota is consumed inside the
 *      message call, whose failure never reverts the claim. Rejects with QuotaReadTimeoutError
 *      once QUOTA_READ_TIMEOUT_MS has passed, like any other failed read.
 * @param bridgeTx The transfer whose claim or retry the quota refused
 * @return aboveMax_ False when the route meters no Ether, or the debit fits the maximum
 */
export async function isOutOfQuotaAboveMax(bridgeTx: BridgeTransaction): Promise<boolean> {
  return withQuotaDeadline(lookUpOutOfQuotaAboveMax(bridgeTx));
}

/**
 * @dev The lookup behind isOutOfQuotaAboveMax, without its deadline.
 * @return aboveMax_ As isOutOfQuotaAboveMax
 */
async function lookUpOutOfQuotaAboveMax(bridgeTx: BridgeTransaction): Promise<boolean> {
  const destChainId = Number(bridgeTx.destChainId);
  const quotaManagerAddress = getQuotaManagerAddress(Number(bridgeTx.srcChainId), destChainId);
  if (!quotaManagerAddress) return false;

  const limits = await readQuotaLimits(quotaManagerAddress, { address: zeroAddress, exactAmount: true }, destChainId);
  if (!limits) return false;

  const { message } = bridgeTx;
  // An ERC20 message's value is the Ether it carries besides the token, normally none
  const value = message?.value ?? (bridgeTx.tokenType === TokenType.ETH ? bridgeTx.amount : 0n);
  const debited = isRetriable(bridgeTx) ? value : value + (message?.fee ?? 0n);
  return debited > limits.max;
}

/**
 * @dev The lookup behind getClaimQuotaVerdict, without its deadline.
 * @return verdict_ As getClaimQuotaVerdict
 */
async function lookUpClaimVerdict(bridgeTx: BridgeTransaction): Promise<ClaimQuotaVerdict> {
  const srcChainId = Number(bridgeTx.srcChainId);
  const destChainId = Number(bridgeTx.destChainId);
  const quotaManagerAddress = getQuotaManagerAddress(srcChainId, destChainId);
  if (!quotaManagerAddress) return ClaimQuotaVerdict.ALLOWED;

  const charge = await getClaimCharge(bridgeTx, srcChainId, destChainId);
  // Nothing charged always fits, so the quota need not be read: a first Ether claim with no fee
  if (!charge || charge.amount === 0n) return ClaimQuotaVerdict.ALLOWED;

  const limits = await readQuotaLimits(quotaManagerAddress, charge.quotaToken, destChainId);
  // Unlike an amount being entered, a received message is charged even when its amount is zero:
  // an empty Ether delivery still debits its fee
  if (!limits || charge.amount <= limits.available) return ClaimQuotaVerdict.ALLOWED;
  if (charge.amount <= limits.max) return ClaimQuotaVerdict.REFUSED;
  const firstErc20Claim = bridgeTx.tokenType === TokenType.ERC20 && !isRetriable(bridgeTx);
  return firstErc20Claim ? ClaimQuotaVerdict.ABOVE_MAX : ClaimQuotaVerdict.REFUSED_ABOVE_MAX;
}
