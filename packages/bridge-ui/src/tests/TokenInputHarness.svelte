<script lang="ts">
  import TokenInput from '$components/Bridge/FungibleBridgeComponents/ImportStep/TokenInput/TokenInput.svelte';

  // What ImportStep turns into the Continue button's enabled state
  let validInput = false;
</script>

<TokenInput bind:validInput />
<span data-testid="valid-input">{validInput}</span>
