<script lang="ts">
  import { onMount } from 'svelte';
  import { t } from 'svelte-i18n';

  import { Alert } from '$components/Alert';
  import {
    allApproved,
    computingBalance,
    destNetwork,
    enteredAmount,
    erc20SendPlan,
    errorComputingBalance,
    insufficientAllowance,
    insufficientBalance,
    needsApprovalReset,
    recipientAddress,
    selectedToken,
    tokenBalance,
    validatingAmount,
  } from '$components/Bridge/state';
  import ActionButton from '$components/Button/ActionButton.svelte';
  import { Icon } from '$components/Icon';
  import { TokenType } from '$libs/token';
  import { tokenNeedsAllowanceReset } from '$libs/token/approvalReset';
  import { getTokenApprovalStatus } from '$libs/token/getTokenApprovalStatus';
  import { account, connectedSourceChain } from '$stores';

  export let approve: () => Promise<void>;
  export let bridge: () => Promise<void>;
  export let resetApproval: () => Promise<void>;

  export let approving = false;
  export let bridging = false;
  export let resetting = false;

  export let disabled = false;

  export let checking = false;

  function onApproveClick() {
    approving = true;
    approve().finally(() => {
      approving = false;
    });
  }

  function onBridgeClick() {
    // The bridge() implementation owns the `bridging` flag: setting it here would leave
    // it stuck when bridge() returns early on a failed precondition
    bridge();
  }

  const onResetApproveClick = async () => {
    resetting = true;
    await resetApproval();
    resetting = false;
  };

  onMount(async () => {
    if ($selectedToken) {
      $allApproved = false;
      checking = true;

      try {
        await getTokenApprovalStatus($selectedToken);
      } catch (error) {
        // Left to throw, this kept `checking` raised for good: a permanent spinner with
        // Approve and Bridge both disabled on the one step that sends. The read already
        // lowered allApproved on its way out, which is the conservative answer.
        console.error('Could not read the approval status', error);
      } finally {
        checking = false;
      }
    }
  });

  $: isValidBalance =
    isETH || isERC20 || isERC1155 ? $tokenBalance && $tokenBalance.value > 0n : isERC721 ? true : false;

  // Basic conditions so we can even start the bridging process
  $: hasAddress = $recipientAddress || $account?.address ? true : false;
  $: hasNetworks = $connectedSourceChain?.id && $destNetwork?.id;
  $: hasBalance = !$insufficientBalance && !$computingBalance && !$errorComputingBalance && isValidBalance;

  $: canDoNothing = !hasAddress || !hasNetworks || !hasBalance || !$selectedToken || disabled;

  // Conditions to disable/enable buttons
  $: disableApprove =
    checking ||
    (isERC20
      ? canDoNothing || $insufficientBalance || $validatingAmount || approving || $allApproved || !$enteredAmount
      : isERC721
        ? $allApproved || approving
        : isERC1155
          ? $allApproved || approving
          : approving);

  $: isERC20 = $selectedToken?.type === TokenType.ERC20;
  $: isERC721 = $selectedToken?.type === TokenType.ERC721;
  $: isERC1155 = $selectedToken?.type === TokenType.ERC1155;
  $: isETH = $selectedToken?.type === TokenType.ETH;

  $: validApprovalStatus = $allApproved;

  // What the plan made the buttons for: Bridge asks for a signature instead of an approval,
  // or Approve is the one-time Permit2 approval rather than the vault's exact amount
  $: atomicFlow = isERC20 && $erc20SendPlan?.method === 'atomic';
  $: signatureFlow = isERC20 && ($erc20SendPlan?.method === 'permit' || $erc20SendPlan?.method === 'permit2');
  $: permit2Approval = isERC20 && $erc20SendPlan?.method === 'approve' && $erc20SendPlan.target === 'permit2';

  // USDT-style tokens must reset a non-zero allowance before raising it
  $: resetRequired = tokenNeedsAllowanceReset($selectedToken, $connectedSourceChain?.id) && $needsApprovalReset;

  $: commonConditions =
    validApprovalStatus &&
    !bridging &&
    hasAddress &&
    hasNetworks &&
    hasBalance &&
    $selectedToken &&
    !$validatingAmount &&
    !$insufficientBalance &&
    $allApproved;

  $: erc20ConditionsSatisfied =
    commonConditions && !canDoNothing && !$insufficientAllowance && $tokenBalance && $enteredAmount;

  $: erc721ConditionsSatisfied = commonConditions;

  $: erc1155ConditionsSatisfied = commonConditions && $enteredAmount && $enteredAmount > 0;

  $: ethConditionsSatisfied = commonConditions && $enteredAmount && $enteredAmount > 0;

  $: disableReset = !resetRequired || resetting;

  $: disableBridge = isERC20
    ? !erc20ConditionsSatisfied
    : isERC721
      ? !erc721ConditionsSatisfied
      : isERC1155
        ? !erc1155ConditionsSatisfied
        : isETH
          ? !ethConditionsSatisfied
          : commonConditions;
</script>

<div class="f-col w-full gap-4">
  {#if $selectedToken && !isETH}
    {#if resetRequired}
      <Alert type="info">{$t('bridge.usdt_approval.info')}</Alert>
      <ActionButton priority="primary" disabled={disableReset} loading={resetting} on:click={onResetApproveClick}>
        {#if resetting}
          <span class="body-bold">{$t('bridge.button.resetting')}</span>
        {:else if $allApproved}
          <div class="f-items-center">
            <Icon type="check" />
            <span class="body-bold">{$t('bridge.button.reset')}</span>
          </div>
        {:else if checking}
          <span class="body-bold">{$t('bridge.button.validating')}</span>
        {:else}
          <span class="body-bold">{$t('bridge.button.reset_approval')}</span>
        {/if}
      </ActionButton>
    {:else}
      {#if permit2Approval && !$allApproved}
        <Alert type="info">
          {$t('bridge.permit2_approval.info', { values: { token: $selectedToken.symbol } })}
        </Alert>
      {/if}
      <ActionButton
        priority="primary"
        disabled={disableApprove}
        loading={approving || $validatingAmount || checking}
        on:click={onApproveClick}>
        {#if approving}
          <span class="body-bold">{$t('bridge.button.approving')}</span>
        {:else if $allApproved}
          <div class="f-items-center">
            <Icon type="check" />
            <span class="body-bold"
              >{$t(
                atomicFlow
                  ? 'bridge.button.atomic_approval'
                  : signatureFlow
                    ? 'bridge.button.no_approval_needed'
                    : 'bridge.button.approved',
              )}</span>
          </div>
        {:else if checking}
          <span class="body-bold">{$t('bridge.button.validating')}</span>
        {:else}
          <span class="body-bold">{$t('bridge.button.approve')}</span>
        {/if}
      </ActionButton>
    {/if}
  {/if}
  <ActionButton priority="primary" disabled={disableBridge} loading={bridging} on:click={onBridgeClick}>
    {#if bridging}
      <span class="body-bold">{$t('bridge.button.bridging')}</span>
    {:else}
      <span class="body-bold">{$t('bridge.button.bridge')}</span>
    {/if}
  </ActionButton>
</div>
