import { RecallDisabledError, RecallStatusUnknownError } from '$libs/error';

const MESSAGE_NOT_RECEIVED_ERRORS = ['B_NOT_RECEIVED', 'B_SIGNAL_NOT_RECEIVED'];
// Each name with its 4-byte selector, which is all a wallet that cannot decode the revert passes on
const QUOTA_MANAGER_OUT_OF_QUOTA_ERRORS = ['QM_OUT_OF_QUOTA', '0x51d8fe3a']; // bytes4(keccak256("QM_OUT_OF_QUOTA()"))
const RETRY_FAILED_ERRORS = ['B_RETRY_FAILED', '0x161e3ead']; // bytes4(keccak256("B_RETRY_FAILED()"))

function collectErrorTexts(error: unknown): string[] {
  if (!error || typeof error !== 'object') {
    return [];
  }

  const maybeError = error as {
    message?: unknown;
    shortMessage?: unknown;
    details?: unknown;
    reason?: unknown;
    signature?: unknown;
    metaMessages?: unknown;
    data?: { errorName?: unknown } | unknown;
    cause?: unknown;
  };

  const currentTexts = [
    maybeError.message,
    maybeError.shortMessage,
    maybeError.details,
    maybeError.reason,
    maybeError.signature,
    ...(Array.isArray(maybeError.metaMessages) ? maybeError.metaMessages : []),
    typeof maybeError.data === 'string' ? maybeError.data : undefined,
    typeof maybeError.data === 'object' && maybeError.data && 'errorName' in maybeError.data
      ? maybeError.data.errorName
      : undefined,
  ].filter((value): value is string => typeof value === 'string');

  return [...currentTexts, ...collectErrorTexts(maybeError.cause)];
}

export function isMessageNotReceivedError(error: unknown): boolean {
  const haystacks = collectErrorTexts(error);
  return haystacks.some((text) => MESSAGE_NOT_RECEIVED_ERRORS.some((needle) => text.includes(needle)));
}

export function isQuotaManagerOutOfQuotaError(error: unknown): boolean {
  const haystacks = collectErrorTexts(error);
  return haystacks.some((text) => QUOTA_MANAGER_OUT_OF_QUOTA_ERRORS.some((needle) => text.includes(needle)));
}

/**
 * Whether Bridge.retryMessage reverted because the message call failed again: on a final retry,
 * only when recall is disabled, as with recall enabled the message is marked FAILED instead.
 */
export function isRetryFailedError(error: unknown): boolean {
  const haystacks = collectErrorTexts(error);
  return haystacks.some((text) => RETRY_FAILED_ERRORS.some((needle) => text.includes(needle)));
}

/** Classify recall failures without confusing B_RETRY_FAILED with a disabled recall path. */
export function getRecallErrorKey(error: unknown): string | null {
  if (error instanceof RecallStatusUnknownError) return 'bridge.errors.recall.unknown';
  if (
    error instanceof RecallDisabledError ||
    collectErrorTexts(error).some((text) => text.includes('B_RECALL_DISABLED'))
  ) {
    return 'bridge.errors.recall.disabled';
  }
  return null;
}
