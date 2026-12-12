import type { SubmittedBatch } from '$libs/bridge/types';

export class NotConnectedError extends Error {
  name = 'NotConnectedError';
}

export class RecallDisabledError extends Error {
  name = 'RecallDisabledError';
}

export class RecallStatusUnknownError extends Error {
  name = 'RecallStatusUnknownError';
}

export class TokenMintedError extends Error {
  name = 'TokenMintedError';
}

export class InsufficientBalanceError extends Error {
  name = 'InsufficientBalanceError';
}

export class InsufficientAllowanceError extends Error {
  name = 'InsufficientAllowanceError';
}

export class NotApprovedError extends Error {
  name = 'NotApprovedError';
}

export class NoAllowanceRequiredError extends Error {
  name = 'NoAllowanceRequiredError';
}

export class NoApprovalRequiredError extends Error {
  name = 'NoApprovalRequiredError';
}

export class NoTokenAddressError extends Error {
  name = 'NoTokenAddressError';
}

export class NoTokenError extends Error {
  name = 'NoTokenError';
}

export class FailedTransactionError extends Error {
  name = 'FailedTransactionError';
}

export class SendMessageError extends Error {
  name = 'SendMessageError';
}

export class SendPlanChangedError extends Error {
  name = 'SendPlanChangedError';
}

/**
 * The wallet may hold an atomic batch whose outcome is not known yet. Never answered with a
 * second send. `batch` is set while the wallet may still settle it, so it can be followed.
 */
export class BatchUnconfirmedError extends Error {
  name = 'BatchUnconfirmedError';
  readonly batch?: SubmittedBatch;

  constructor(message = 'Wallet batch outcome unknown', options?: ErrorOptions & { batch?: SubmittedBatch }) {
    super(message, options);
    this.batch = options?.batch;
  }
}

/**
 * The wallet reported on the batch, but its report does not show this transfer: another batch
 * or chain, or a settled batch without the vault's log. Asking again would not change it.
 */
export class BatchUnmatchedError extends BatchUnconfirmedError {
  name = 'BatchUnmatchedError';
}

/** The wallet refused the atomic batch outright. Nothing was sent, and the approval flow takes over. */
export class BatchUnsupportedError extends Error {
  name = 'BatchUnsupportedError';
}

export class SendERC20Error extends Error {
  name = 'SendERC20Error';
}

export class SendERC721Error extends Error {
  name = 'SendERC721Error';
}

export class SendERC1155Error extends Error {
  name = 'SendERC1155Error';
}

export class ApproveError extends Error {
  name = 'ApproveError';
}

/**
 * A signature-based send - `sendTokenWithPermit` or `sendTokenWithPermit2` - that the chain
 * rejected. The flow is ruled out for the token for the session and the approval path is
 * offered instead; a user rejection of the signature prompt is not this.
 */
export class PermitBridgeError extends Error {
  name = 'PermitBridgeError';
}

export class RevertedWithoutMessageError extends Error {
  name = 'RevertedWithoutMessageError';
}

export class RevertedWithFailedError extends Error {
  name = 'RevertedWithFailedError';
}

export class MintError extends Error {
  name = 'MintError';
}

export class BlockNotSyncedError extends Error {
  name = 'BlockNotSyncedError';
}

export class PendingBlockError extends Error {
  name = 'PendingBlockError';
}

export class ProofGenerationError extends Error {
  name = 'ProofGenerationError';
}

export class InvalidProofError extends Error {
  name = 'InvalidProofError';
}

export class WrongBridgeConfigError extends Error {
  name = 'WrongBridgeConfigError';
}

export class MessageStatusError extends Error {
  name = 'MessageStatusError';
}

export class WrongOwnerError extends Error {
  name = 'WrongOwnerError';
}

export class WrongChainError extends Error {
  name = 'WrongChainError';
}

export class BridgeTxPollingError extends Error {
  name = 'BridgeTxPollingError';
}

export class ProcessMessageError extends Error {
  name = 'ProcessMessageError';
}

export class RetryError extends Error {
  name = 'RetryError';
}

export class ReleaseError extends Error {
  name = 'ReleaseError';
}

export class UnknownTokenTypeError extends Error {
  name = 'UnknownTokenTypeError';
}

export class BridgePausedError extends Error {
  name = 'BridgePausedError';
}

export class FilterLogsError extends Error {
  name = 'FilterLogsError';
}

export class NoCanonicalInfoFoundError extends Error {
  name = 'NoCanonicalInfoFoundError';
}

export class NoBridgedInfoFoundError extends Error {
  name = 'NoBridgedInfoFoundError';
}

export class NoTokenInfoFoundError extends Error {
  name = 'NoTokenInfoFoundError';
}

export class FetchMetadataError extends Error {
  name = 'FetchMetadataError';
}
export class NoMetadataFoundError extends Error {
  name = 'NoMetadataFoundError';
}

export class InvalidParametersProvidedError extends Error {
  name = 'InvalidParametersProvidedError';
}

export class InvalidMessageError extends Error {
  name = 'InvalidMessageError';
}

export class InternalError extends Error {
  name = 'InternalError';
}

export class ConfigError extends Error {
  name = 'ConfigError';
}

export class IpfsError extends Error {
  name = 'IpfsError';
}

export class ClientError extends Error {
  name = 'ClientError';
}
/**
 * The transfer is above the destination chain's maximum withdrawal quota for its token, so no
 * claim could ever succeed. Raised before anything is signed.
 */
export class QuotaExceededError extends Error {
  name = 'QuotaExceededError';
}

export class QuotaReadTimeoutError extends Error {
  name = 'QuotaReadTimeoutError';
}

export class TransactionTimeoutError extends Error {
  name = 'TransactionTimeoutError';
}

/**
 * The receipt could not be read - the wait itself failed, not the transaction.
 *
 * Distinct from FailedTransactionError, which means a receipt came back reverted. An RPC
 * that drops the connection says nothing about a transaction that is still in the mempool,
 * and callers that cannot tell the two apart re-offer an action already under way.
 */
export class ReceiptUnavailableError extends Error {
  name = 'ReceiptUnavailableError';
}

/**
 * The relayer answered every page it was asked for, but the history is longer than the page
 * cap allows. Distinct from a relayer that failed, because the two need opposite messages:
 * this one is routine and complete up to the cap, and reporting it as "the relayer did not
 * respond" both misdescribes it and makes a real outage indistinguishable from it.
 */
export class RelayerHistoryTruncatedError extends Error {
  name = 'RelayerHistoryTruncatedError';
}
