<script lang="ts">
  import { t } from 'svelte-i18n';
  import { formatUnits, parseUnits } from 'viem';

  import { Alert, FlatAlert } from '$components/Alert';
  import {
    destNetwork,
    gasLimitZero,
    processingFee,
    quotaLimits,
    quotaStatus,
    selectedToken,
  } from '$components/Bridge/state';
  import { getMaxAmountWithinQuota, QuotaStatus } from '$libs/bridge/checkQuota';
  import { isToken } from '$libs/token/isToken';
  import { truncateDecimalString } from '$libs/util/truncateDecimal';

  /** A one-line alert for under the amount box, rather than a full-width one */
  export let flat = false;

  $: maxAmount = isToken($selectedToken)
    ? getMaxAmountWithinQuota({
        tokenType: $selectedToken.type,
        fee: $processingFee,
        gasLimitZero: $gasLimitZero,
        limits: $quotaLimits,
      })
    : null;

  /**
   * @dev Truncated rather than rounded, so the amount shown is never above what the quota allows.
   *      A cap below the truncation's precision is shown in full rather than as zero, as MAX does.
   */
  const renderAmount = (amount: bigint, decimals: number) => {
    const exact = formatUnits(amount, decimals);
    const truncated = truncateDecimalString(exact, 6);
    return parseUnits(truncated, decimals) > 0n ? truncated : exact;
  };

  $: renderedMax =
    maxAmount !== null && isToken($selectedToken) ? renderAmount(maxAmount, $selectedToken.decimals) : '';

  $: chain = $destNetwork?.name ?? '';

  // A cap of zero means Ether's processing fee alone takes the whole maximum, so no amount fits
  // with this fee, and "at most 0" would not say why
  $: exceedsMaxMessage =
    maxAmount === 0n
      ? $t('bridge.errors.quota_fee_exceeds_max', { values: { chain } })
      : $t('bridge.errors.quota_exceeds_max', {
          values: { chain, max: renderedMax, symbol: $selectedToken?.symbol ?? '' },
        });

  $: exceedsAvailableMessage = $t('bridge.alerts.quota_exceeds_available', { values: { chain } });

  $: mayExceedMaxMessage = $t('bridge.alerts.quota_may_exceed_max', {
    values: { chain, max: renderedMax, symbol: $selectedToken?.symbol ?? '' },
  });
</script>

<!-- One branch per status: the alerts read their type once, when they mount -->
{#if $quotaStatus === QuotaStatus.EXCEEDS_MAX}
  {#if flat}
    <FlatAlert type="error" message={exceedsMaxMessage} class="relative" />
  {:else}
    <Alert type="error">{exceedsMaxMessage}</Alert>
  {/if}
{:else if $quotaStatus === QuotaStatus.MAY_EXCEED_MAX}
  {#if flat}
    <FlatAlert type="warning" message={mayExceedMaxMessage} class="relative" />
  {:else}
    <Alert type="warning">{mayExceedMaxMessage}</Alert>
  {/if}
{:else if $quotaStatus === QuotaStatus.EXCEEDS_AVAILABLE}
  {#if flat}
    <FlatAlert type="warning" message={exceedsAvailableMessage} class="relative" />
  {:else}
    <Alert type="warning">{exceedsAvailableMessage}</Alert>
  {/if}
{/if}
