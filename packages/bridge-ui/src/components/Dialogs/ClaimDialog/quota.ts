import {
  type ClaimAttempt,
  ClaimQuotaVerdict,
  getClaimQuotaVerdict,
  isClaimRefusedByQuota,
  isOutOfQuotaAboveMax,
} from '$libs/bridge/checkQuota';
import { isUserRejection } from '$libs/bridge/permit';
import type { BridgeTransaction } from '$libs/bridge/types';

import { isQuotaManagerOutOfQuotaError, isRetryFailedError } from './error';

type QuotaToastDeps = {
  /** A shortage the refill will cover: tells the user to wait */
  showQuotaReachedToast: () => void;
  onQuotaCheckError?: (error: unknown) => void;
  /**
   * A refusal no refill lifts: the guard's ClaimQuotaVerdict.REFUSED_ABOVE_MAX, or a
   * QM_OUT_OF_QUOTA for more than the maximum. Without it the dialog shows the quota-reached
   * message before sending, and the quota-exceeded one for a failure
   */
  showQuotaRefusedAboveMaxToast?: () => void;
  /** A QM_OUT_OF_QUOTA whose maximum could not be read: promises no refill */
  showQuotaExceededToast?: () => void;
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

/**
 * @dev Explains the contract's own QM_OUT_OF_QUOTA: as a wait for the refill only when the claim
 *      is within the maximum, which is read within the usual deadline. A claim above it is told
 *      no refill delivers it, and one whose maximum cannot be read is promised nothing.
 */
async function showOutOfQuotaToast(
  bridgeTx: BridgeTransaction,
  { showQuotaReachedToast, onQuotaCheckError, showQuotaRefusedAboveMaxToast, showQuotaExceededToast }: QuotaToastDeps,
): Promise<void> {
  const showQuotaExceeded = showQuotaExceededToast ?? showQuotaReachedToast;
  let aboveMax: boolean;
  try {
    aboveMax = await isOutOfQuotaAboveMax(bridgeTx);
  } catch (quotaError) {
    onQuotaCheckError?.(quotaError);
    showQuotaExceeded();
    return;
  }
  if (aboveMax) (showQuotaRefusedAboveMaxToast ?? showQuotaExceeded)();
  else showQuotaReachedToast();
}

/**
 * @dev Explains a failed claim or retry as a quota failure where it is one, and shows so.
 * @param error What the attempt failed with
 * @param bridgeTx The transfer that was claimed or retried
 * @param deps How the dialog shows the explanation
 * @param attempt What was sent
 * @return shown_ True when the failure was explained as a quota failure
 */
export async function showQuotaToastForClaimError(
  error: unknown,
  bridgeTx: BridgeTransaction,
  deps: QuotaToastDeps,
  { lastAttempt = false }: ClaimAttempt = {},
): Promise<boolean> {
  // The user turning the request down in their wallet is their own answer, never a quota
  // failure, however the quota stands
  if (isUserRejection(error)) return false;

  if (isQuotaManagerOutOfQuotaError(error)) {
    await showOutOfQuotaToast(bridgeTx, deps);
    return true;
  }

  // A final retry is sent whatever the quota holds, so the quota as it stands now explains only
  // the contract's own verdict that the delivery failed again (B_RETRY_FAILED, recall disabled).
  // A wallet, gas or transport failure says nothing about the quota
  if (lastAttempt && !isRetryFailedError(error)) return false;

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
  showQuotaRefusedAboveMaxToast,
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
  if (verdict === ClaimQuotaVerdict.REFUSED_ABOVE_MAX && showQuotaRefusedAboveMaxToast) {
    showQuotaRefusedAboveMaxToast();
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
