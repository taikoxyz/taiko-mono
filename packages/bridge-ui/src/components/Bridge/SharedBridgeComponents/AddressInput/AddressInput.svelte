<script lang="ts">
  import { createEventDispatcher } from 'svelte';
  import { t } from 'svelte-i18n';
  import type { Address } from 'viem';

  import FlatAlert from '$components/Alert/FlatAlert.svelte';
  import { Icon } from '$components/Icon';
  import { withHoverAndFocusListener } from '$libs/customActions';
  import { classNames } from '$libs/util/classNames';
  import { isValidAddress } from '$libs/util/isValidAddress';
  import { account } from '$stores/account';

  import { AddressInputState as State } from './state';

  let inputElement: HTMLInputElement;
  let inputId = `input-${crypto.randomUUID()}`;
  let isElementFocused = false;
  let isElementHovered = false;

  const dispatch = createEventDispatcher();
  const handleFocusChange = (focused: boolean) => (isElementFocused = focused);
  const handleHoverChange = (hovered: boolean) => (isElementHovered = hovered);

  export let ethereumAddress: Address | string = '';
  export let labelText = $t('inputs.address_input.label.default');
  export let isDisabled = false;
  export let quiet = false;
  export let state: State = State.DEFAULT;
  export let resettable = false;

  export let onDialog = false;

  const computeState = (addr: string): State => {
    if (!addr) return State.DEFAULT;
    if (addr.length >= 2 && !addr.startsWith('0x')) return State.INVALID;
    return addr.length < 42 ? State.TOO_SHORT : isValidAddress(addr) ? State.VALID : State.INVALID;
  };

  // Validate the Ethereum address
  export const validateAddress = (): void => {
    // Note: an empty field and text without a `0x` prefix deliberately keep the historic
    // behaviour of updating the visual state without announcing it. Consumers must not
    // treat "no event" as "still valid" - see canConfirmRecipient in RecipientStep.
    if (!ethereumAddress) {
      state = State.DEFAULT;
      return;
    }

    if (ethereumAddress.length >= 2 && !ethereumAddress.startsWith('0x')) {
      state = State.INVALID;
      return;
    }

    state = computeState(ethereumAddress);

    dispatch('input', ethereumAddress);
    dispatch('addressvalidation', { isValidEthereumAddress: state === State.VALID, addr: ethereumAddress });
  };

  // Restore a value without dispatching. A parent reverting a discarded edit already knows
  // which validation state belongs to the restored value, so re-announcing it would only
  // re-enter the validation it is undoing.
  export const setAddress = (addr: string): void => {
    ethereumAddress = addr;
    if (inputElement) inputElement.value = addr;
    state = computeState(addr);
  };

  // Clear the input field
  export const clearAddress = (): void => {
    if (inputElement) inputElement.value = '';
    ethereumAddress = '';
    state = State.DEFAULT;
  };

  const setToCurrentAddress = (): void => {
    clearAddress();
    ethereumAddress = $account?.address || '';
    validateAddress();
  };

  export const focus = (): void => inputElement.focus();

  $: defaultBorder = (() => {
    if (!onDialog || isElementFocused || isElementHovered) return '';
    return 'neutral';
  })();

  $: isWrongType = state === State.NOT_ERC20 || state === State.NOT_NFT;
  $: validState = state === State.VALID;
  $: invalidState = state === State.INVALID || isWrongType;

  $: borderState = validState ? 'success' : invalidState ? 'error' : defaultBorder;

  $: classes = classNames($$props.class, borderState);

  // No clearing on destroy. `ethereumAddress` is a bound prop, and Svelte runs on_destroy
  // before it detaches the binding, so the write reached the parent: the destination-owner
  // field in the recipient dialog is mounted conditionally, and every time it went away its
  // parent's draft was blanked while the committed store still held the owner - an empty box
  // beside a populated summary and a Confirm button nothing could re-enable. The element is
  // gone with the component; the parent owns the value.
</script>

<div class="f-col space-y-2">
  <!-- Input field and label -->
  <div class="f-between-center text-secondary-content">
    <label class="body-regular" for={inputId}>{labelText}</label>
    {#if resettable}
      <button class="link" on:click={setToCurrentAddress}>{$t('common.reset_to_wallet')}</button>
    {/if}
  </div>
  <div class="relative f-items-center">
    <input
      use:withHoverAndFocusListener={{ onFocusChange: handleFocusChange, onHoverChange: handleHoverChange }}
      id={inputId}
      disabled={isDisabled}
      bind:this={inputElement}
      type="string"
      placeholder="0x1B77..."
      bind:value={ethereumAddress}
      on:input={validateAddress}
      class="w-full input-box withValidation py-6 pr-16 px-[26px] font-bold placeholder:text-tertiary-content {classes}  !border-primary-border-dark" />
    {#if ethereumAddress}
      <button class="absolute right-6 uppercase body-bold text-secondary-content" on:click={clearAddress}>
        <Icon type="x-close-circle" fillClass="fill-primary-icon" size={24} />
      </button>
    {/if}
  </div>

  <!-- Conditional alerts -->
  {#if !quiet}
    <div class="pt-[8px]">
      {#if state === State.INVALID && ethereumAddress}
        <FlatAlert type="error" forceColumnFlow message={$t('inputs.address_input.errors.invalid')} />
      {:else if state === State.TOO_SHORT && ethereumAddress}
        <FlatAlert type="warning" forceColumnFlow message={$t('inputs.address_input.errors.too_short')} />
      {:else if state === State.VALID}
        <FlatAlert type="success" forceColumnFlow message={$t('inputs.address_input.success')} />
      {:else if state === State.NOT_NFT}
        <FlatAlert type="error" forceColumnFlow message={$t('inputs.address_input.errors.not_nft')} />
      {:else if state === State.NOT_ERC20}
        <FlatAlert type="error" forceColumnFlow message={$t('inputs.address_input.errors.not_erc20')} />
      {/if}
    </div>
  {/if}
</div>
