import { BaseError, UserRejectedRequestError } from 'viem';

import {
  type ClaimAttempt,
  ClaimQuotaVerdict,
  getClaimQuotaVerdict,
  isClaimRefusedByQuota,
} from '$libs/bridge/checkQuota';
import type { BridgeTransaction } from '$libs/bridge/types';

import { isQuotaManagerOutOfQuotaError } from './error';

type QuotaToastDeps = {
  showQuotaReachedToast: () => void;
  onQuotaCheckError?: (error: unknown) => void;
};

type ClaimWithQuotaGuardArgs = QuotaToastDeps &
  ClaimAttempt & {
    bridgeTx: BridgeTransaction;
    claim: () => Promise<void>;
    setClaiming: (claiming: boolean) => void;
    /**
     * Warns that a first ERC20 claim is above the token's maximum quota (ClaimQuotaVerdict.ABOVE_MAX)
     * and can only proceed toward recall. A dialog that does not offer it refuses such a claim
     * like any other the quota stands in the way of
     */
    showQuotaAboveMaxToast?: () => void;
    /** The above-maximum warning has been shown for this message, and the user is proceeding past it */
    aboveMaxAcknowledged?: boolean;
  };

/**
 * @dev Whether an error is the user turning the request down in their wallet: their own answer,
 *      never a quota failure, however the quota stands.
 */
function isWalletRejection(error: unknown): boolean {
  if (error instanceof UserRejectedRequestError) return true;
  return error instanceof BaseError && !!error.walk((cause) => cause instanceof UserRejectedRequestError);
}

export async function showQuotaToastIfClaimIsRefused(
  bridgeTx: BridgeTransaction,
  { showQuotaReachedToast, onQuotaCheckError }: QuotaToastDeps,
): Promise<boolean> {
  try {
    if (await isClaimRefusedByQuota(bridgeTx)) {
      showQuotaReachedToast();
      return true;
    }
  } catch (quotaError) {
    onQuotaCheckError?.(quotaError);
  }
  return false;
}

export async function showQuotaToastForClaimError(
  error: unknown,
  bridgeTx: BridgeTransaction,
  deps: QuotaToastDeps,
): Promise<boolean> {
  if (isWalletRejection(error)) return false;

  if (isQuotaManagerOutOfQuotaError(error)) {
    deps.showQuotaReachedToast();
    return true;
  }

  return showQuotaToastIfClaimIsRefused(bridgeTx, deps);
}

/**
 * @dev Reads what the quota makes of a claim about to be sent, and shows what stops it. A failed
 *      read stops nothing.
 * @return stopped_ True when the claim is not to be sent now
 */
async function quotaStopsClaim({
  bridgeTx,
  showQuotaReachedToast,
  onQuotaCheckError,
  lastAttempt,
  showQuotaAboveMaxToast,
  aboveMaxAcknowledged,
}: Omit<ClaimWithQuotaGuardArgs, 'claim' | 'setClaiming'>): Promise<boolean> {
  let verdict: ClaimQuotaVerdict;
  try {
    verdict = await getClaimQuotaVerdict(bridgeTx, { lastAttempt });
  } catch (quotaError) {
    onQuotaCheckError?.(quotaError);
    return false;
  }

  if (verdict === ClaimQuotaVerdict.ABOVE_MAX && showQuotaAboveMaxToast) {
    if (aboveMaxAcknowledged) return false;
    showQuotaAboveMaxToast();
    return true;
  }
  if (verdict !== ClaimQuotaVerdict.ALLOWED) {
    showQuotaReachedToast();
    return true;
  }
  return false;
}

export async function claimWithQuotaGuard({ claim, setClaiming, ...guard }: ClaimWithQuotaGuardArgs): Promise<void> {
  setClaiming(true);

  if (await quotaStopsClaim(guard)) {
    setClaiming(false);
    return;
  }

  try {
    await claim();
  } catch (error) {
    // claim() normally reports through its own events; a throw escaping it would
    // otherwise leave the dialog's claiming flag stuck on
    setClaiming(false);
    throw error;
  }
}
