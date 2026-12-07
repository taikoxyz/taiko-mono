<script lang="ts">
  import { t } from 'svelte-i18n';
  import { formatUnits } from 'viem';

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

  // Truncated rather than rounded, so the amount shown is never above what the quota allows
  $: renderedMax =
    maxAmount !== null && isToken($selectedToken)
      ? truncateDecimalString(formatUnits(maxAmount, $selectedToken.decimals), 6)
      : '';

  $: chain = $destNetwork?.name ?? '';

  $: exceedsMaxMessage = $t('bridge.errors.quota_exceeds_max', {
    values: { chain, max: renderedMax, symbol: $selectedToken?.symbol ?? '' },
  });

  $: exceedsAvailableMessage = $t('bridge.alerts.quota_exceeds_available', { values: { chain } });
</script>

<!-- One branch per status: the alerts read their type once, when they mount -->
{#if $quotaStatus === QuotaStatus.EXCEEDS_MAX}
  {#if flat}
    <FlatAlert type="error" message={exceedsMaxMessage} class="relative" />
  {:else}
    <Alert type="error">{exceedsMaxMessage}</Alert>
  {/if}
{:else if $quotaStatus === QuotaStatus.EXCEEDS_AVAILABLE}
  {#if flat}
    <FlatAlert type="warning" message={exceedsAvailableMessage} class="relative" />
  {:else}
    <Alert type="warning">{exceedsAvailableMessage}</Alert>
  {/if}
{/if}
