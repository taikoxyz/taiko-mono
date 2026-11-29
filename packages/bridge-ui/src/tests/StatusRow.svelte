<!-- A transaction row reduced to its status cell, the part that offers the claim action. Stands in
     for the real rows in component tests, which need chain config the environment does not generate. -->
<script lang="ts">
  import Status from '$components/Transactions/Status/Status.svelte';
  import type { BridgeTransaction, MessageStatus } from '$libs/bridge';

  export let bridgeTx: BridgeTransaction;
  export let bridgeTxStatus: Maybe<MessageStatus>;
  export let handleTransactionRemoved: () => void = () => {};
</script>

<div data-testid="row">
  <Status {bridgeTx} bind:bridgeTxStatus on:transactionRemoved={handleTransactionRemoved} />
</div>
