<script lang="ts">
  import { createEventDispatcher } from 'svelte';
  import { t } from 'svelte-i18n';
  import type { Hash } from 'viem';

  import { CloseButton } from '$components/Button';
  import { DesktopOrLarger } from '$components/DesktopOrLarger';
  import { DialogStep, DialogStepper } from '$components/Dialogs/Stepper';
  import { errorToast, warningToast } from '$components/NotificationToast/NotificationToast.svelte';
  import { OnAccount } from '$components/OnAccount';
  import type { BridgeTransaction } from '$libs/bridge';
  import { isUserRejection } from '$libs/bridge/permit';
  import { closeOnEscapeOrOutsideClick } from '$libs/customActions';
  import { TokenType } from '$libs/token';
  import { getLogger } from '$libs/util/logger';

  import Claim from '../Claim.svelte';
  import { getRecallErrorKey } from '../ClaimDialog/error';
  import { claimWithQuotaGuard, showQuotaToastForClaimError } from '../ClaimDialog/quota';
  import { ClaimConfirmStep, ReviewStep } from '../Shared';
  import ClaimPreCheck from '../Shared/ClaimPreCheck.svelte';
  import { reportDialogTransaction } from '../Shared/dialogTransactionFlow';
  import { createResetGate } from '../Shared/resetGate';
  import { ClaimAction } from '../Shared/types';
  import RetryStepNavigation from './RetryStepNavigation.svelte';
  import RetryOptionStep from './RetrySteps/RetryOptionStep.svelte';
  import { selectedRetryMethod } from './state';
  import { INITIAL_STEP, RETRY_OPTION, RetrySteps } from './types';

  export let dialogOpen = false;

  export let bridgeTx: BridgeTransaction;

  export let loading = false;

  export let activeStep: RetrySteps = INITIAL_STEP;

  const log = getLogger('RetryDialog');
  const dispatch = createEventDispatcher();

  const dialogId = `dialog-${crypto.randomUUID()}`;

  let canContinue = false;
  let retrying: boolean;
  /**
   * A retry transaction is on chain and its outcome is not known yet. With `retrying` this
   * is what holds the reset gate below closed, so reopening the dialog cannot offer a second
   * retry for a message whose first retry may still confirm.
   */
  let retryTxPending = false;
  let retryDone = false;
  /** The attempt in flight is a final retry (Bridge.retryMessage with `_isLastAttempt` set) */
  let sentAsLastAttempt = false;
  let ClaimComponent: Claim;
  let isDesktopOrLarger = false;

  let hideContinueButton = false;

  let txHash: Hash;

  const showQuotaReachedToast = () => {
    errorToast({
      title: $t('bridge.errors.claim.quota_reached.title'),
      message: $t('bridge.errors.claim.quota_reached.message'),
    });
  };

  // An ordinary retry above the maximum quota. An ERC20's final retry marks the message FAILED
  // for recall, as the vault's shortfall fails only the delivery; Ether's quota is debited once
  // the value is delivered, so its final retry reverts on the shortfall too
  const showQuotaRefusedAboveMaxToast = () => {
    const key =
      bridgeTx.tokenType === TokenType.ERC20
        ? 'bridge.errors.claim.quota_above_max_retry'
        : 'bridge.errors.claim.quota_above_max_refused';
    warningToast({ title: $t(`${key}.title`), message: $t(`${key}.message`) });
  };

  // A retry the contract refused for more than the maximum quota. That refusal is Bridge's own
  // Ether debit, so no final retry gets round it, whatever the token
  const showQuotaAboveMaxFailureToast = () => {
    errorToast({
      title: $t('bridge.errors.claim.quota_above_max_refused.title'),
      message: $t('bridge.errors.claim.quota_above_max_refused.message'),
    });
  };

  // The contract refused the retry for the quota, and its maximum could not be read
  const showQuotaExceededToast = () => {
    errorToast({
      title: $t('bridge.errors.claim.quota_exceeded.title'),
      message: $t('bridge.errors.claim.quota_exceeded.message'),
    });
  };

  const logQuotaCheckError = (quotaError: unknown) => {
    console.error('Failed to check claim quota', quotaError);
  };

  const handleRetryError = async (event: CustomEvent<{ error: unknown }>) => {
    const err = event.detail.error;
    const recallErrorKey = getRecallErrorKey(err);
    if (recallErrorKey) {
      warningToast({
        title: $t(`${recallErrorKey}.title`),
        message: `${$t(`${recallErrorKey}.message`)} ${$t('transactions.retry.final_attempt_not_submitted')}`,
      });
      retrying = false;
      resetGate.settle();
      return;
    }
    if (
      !(await showQuotaToastForClaimError(
        err,
        bridgeTx,
        {
          showQuotaReachedToast,
          onQuotaCheckError: logQuotaCheckError,
          showQuotaRefusedAboveMaxToast: showQuotaAboveMaxFailureToast,
          showQuotaExceededToast,
        },
        { lastAttempt: sentAsLastAttempt },
      ))
    ) {
      console.error(err);
      // Every non-quota failure needs user-visible feedback, not just a console line. viem
      // wraps a wallet's refusal in errors of its own, so the whole cause chain is searched
      if (isUserRejection(err)) {
        warningToast({ title: $t('transactions.actions.claim.rejected.title') });
      } else {
        errorToast({ title: $t('bridge.errors.retry_error') });
      }
    }
    retrying = false;
    resetGate.settle();
  };

  const handleAccountChange = () => {
    reset();
  };

  /**
   * Closing the dialog or switching accounts cancels neither a retry awaiting the wallet's
   * signature nor one already on chain. Rewinding the steps here - and clearing `retrying`,
   * as this used to - handed the user a fresh Retry button for that same message as soon as
   * the dialog was reopened from the row, while the first request was still in the wallet.
   * The gate refuses the rewind while the retry is in flight and applies it once the attempt
   * has settled; `retrying` itself is only ever lowered by the error and outcome handlers.
   */
  const resetGate = createResetGate({
    inFlight: () => retrying || retryTxPending,
    isOpen: () => dialogOpen,
    rewind: () => {
      activeStep = INITIAL_STEP;
      $selectedRetryMethod = RETRY_OPTION.CONTINUE;
      retryDone = false;
    },
  });

  const reset = () => {
    resetGate.request();
  };

  const closeDialog = () => {
    dialogOpen = false;
    reset();
  };

  export const handleClaimClick = async () => {
    // Read once, as the attempt is sent, for the guard and for explaining a failure alike
    sentAsLastAttempt = $selectedRetryMethod === RETRY_OPTION.RETRY_ONCE;
    await claimWithQuotaGuard({
      bridgeTx,
      claim: () => ClaimComponent.claim(ClaimAction.RETRY),
      setClaiming: (value) => (retrying = value),
      showQuotaReachedToast,
      onQuotaCheckError: logQuotaCheckError,
      // As Claim.svelte decides it: a final retry can still end the message for recall when the
      // quota refuses delivery, so the quota does not stop it before simulation
      lastAttempt: sentAsLastAttempt,
      showQuotaRefusedAboveMaxToast,
    });
    // The attempt settled without a transaction - the quota refused it, or the error handler
    // has already reported it - unless one is pending now, which the gate leaves alone
    resetGate.settle();
  };

  const handleRetryTxSent = async (event: CustomEvent<{ txHash: Hash }>) => {
    const { txHash: transactionHash } = event.detail;
    txHash = transactionHash;
    log('handle retry tx sent', txHash);
    retrying = true;
    retryTxPending = true;

    const outcome = await reportDialogTransaction({
      txHash,
      chainId: Number(bridgeTx.destChainId),
      t: $t,
      failureTitleKey: 'bridge.errors.retry_error',
    });

    // A wait that gave up leaves the transaction live and may yet process the message.
    // Lowering the flags would re-enable Retry for it, so the dialog stays as it is
    if (outcome === 'pending') return;

    retrying = false;
    retryTxPending = false;
    if (outcome !== 'failed') {
      retryDone = true;
      dispatch('retryDone');
    }
    // A close refused while the transaction was pending is applied now
    resetGate.settle();
  };
</script>

<dialog
  id={dialogId}
  class="modal {isDesktopOrLarger ? '' : 'modal-bottom'}"
  class:modal-open={dialogOpen}
  use:closeOnEscapeOrOutsideClick={{ enabled: dialogOpen, callback: closeDialog, uuid: dialogId }}>
  <div class="modal-box relative px-6 py-[35px] w-full bg-neutral-background absolute">
    <div class="w-full f-between-center">
      <CloseButton onClick={closeDialog} />
      <h3 class="title-body-bold">{$t('transactions.retry.steps.title')}</h3>
    </div>
    <div class="h-sep mx-[-24px] mt-[20px]"></div>

    <div class="w-full h-full f-col">
      <DialogStepper>
        <DialogStep
          stepIndex={RetrySteps.CHECK}
          currentStepIndex={activeStep}
          isActive={activeStep === RetrySteps.CHECK}>{$t('transactions.claim.steps.pre_check.title')}</DialogStep>
        <DialogStep
          stepIndex={RetrySteps.SELECT}
          currentStepIndex={activeStep}
          isActive={activeStep === RetrySteps.SELECT}>{$t('transactions.retry.steps.select.title')}</DialogStep>
        <DialogStep
          stepIndex={RetrySteps.REVIEW}
          currentStepIndex={activeStep}
          isActive={activeStep === RetrySteps.REVIEW}>{$t('common.review')}</DialogStep>
        <DialogStep
          stepIndex={RetrySteps.CONFIRM}
          currentStepIndex={activeStep}
          isActive={activeStep === RetrySteps.CONFIRM}>{$t('common.confirm')}</DialogStep>
      </DialogStepper>

      {#if activeStep === RetrySteps.CHECK}
        <ClaimPreCheck tx={bridgeTx} bind:canContinue bind:hideContinueButton on:closeDialog={closeDialog} />
      {:else if activeStep === RetrySteps.SELECT}
        <RetryOptionStep {bridgeTx} bind:canContinue />
      {:else if activeStep === RetrySteps.REVIEW}
        <ReviewStep bind:tx={bridgeTx} />
      {:else if activeStep === RetrySteps.CONFIRM}
        <ClaimConfirmStep
          {bridgeTx}
          bind:txHash
          on:claim={handleClaimClick}
          bind:claiming={retrying}
          bind:canClaim={canContinue}
          bind:claimingDone={retryDone} />
      {/if}
      <div class="f-col text-left self-end h-full w-full">
        <div class="f-col gap-4 mt-[20px]">
          <RetryStepNavigation
            bind:activeStep
            bind:canContinue
            bind:loading
            bind:retrying
            on:closeDialog={closeDialog}
            bind:retryDone />
        </div>
      </div>
    </div>
  </div>
  <button aria-label={$t('common.close')} class="overlay-backdrop" data-modal-uuid={dialogId}></button>
</dialog>

<Claim bind:bridgeTx bind:this={ClaimComponent} on:error={handleRetryError} on:claimingTxSent={handleRetryTxSent} />

<OnAccount change={handleAccountChange} />

<DesktopOrLarger bind:is={isDesktopOrLarger} />
