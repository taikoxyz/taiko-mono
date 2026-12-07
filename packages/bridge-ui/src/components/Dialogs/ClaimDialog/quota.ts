import { type ClaimAttempt, isClaimBlockedByQuota } from '$libs/bridge/checkQuota';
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
  };

export async function showQuotaToastIfClaimIsBlocked(
  bridgeTx: BridgeTransaction,
  { showQuotaReachedToast, onQuotaCheckError }: QuotaToastDeps,
  attempt: ClaimAttempt = {},
): Promise<boolean> {
  try {
    if (await isClaimBlockedByQuota(bridgeTx, attempt)) {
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
  if (isQuotaManagerOutOfQuotaError(error)) {
    deps.showQuotaReachedToast();
    return true;
  }

  return showQuotaToastIfClaimIsBlocked(bridgeTx, deps);
}

export async function claimWithQuotaGuard({
  bridgeTx,
  claim,
  setClaiming,
  showQuotaReachedToast,
  onQuotaCheckError,
  lastAttempt,
}: ClaimWithQuotaGuardArgs): Promise<void> {
  setClaiming(true);

  if (await showQuotaToastIfClaimIsBlocked(bridgeTx, { showQuotaReachedToast, onQuotaCheckError }, { lastAttempt })) {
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
