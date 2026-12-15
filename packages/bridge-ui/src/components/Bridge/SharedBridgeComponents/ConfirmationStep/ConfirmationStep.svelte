<script lang="ts">
  import { onDestroy, onMount } from 'svelte';
  import { t } from 'svelte-i18n';
  import { type Address, type Hash, type Hex, isHash } from 'viem';

  import { routingContractsMap } from '$bridgeConfig';
  import { chainConfig } from '$chainConfig';
  import Actions from '$components/Bridge/SharedBridgeComponents/Actions.svelte';
  import QuotaAlert from '$components/Bridge/SharedBridgeComponents/QuotaAlert.svelte';
  import {
    allApproved,
    bridgeService,
    destNetwork,
    destOwnerAddress,
    enteredAmount,
    erc20SendPlan,
    gasLimitZero,
    processingFee,
    quotaLimits,
    quotaStatus,
    recipientAddress,
    selectedNFTs,
    selectedToken,
  } from '$components/Bridge/state';
  import { BridgingStatus } from '$components/Bridge/types';
  import { Icon, type IconType } from '$components/Icon';
  import { successToast } from '$components/NotificationToast';
  import { infoToast, warningToast } from '$components/NotificationToast/NotificationToast.svelte';
  import Spinner from '$components/Spinner/Spinner.svelte';
  import {
    type ApproveArgs,
    type BridgeArgs,
    bridges,
    type BridgeTransaction,
    type ERC20BridgeArgs,
    MessageStatus,
    type NFTApproveArgs,
  } from '$libs/bridge';
  import { trackAtomicBatch } from '$libs/bridge/atomicSend';
  import {
    getQuotaLimits,
    getQuotaStatus,
    isQuotaWarningWorse,
    type QuotaLimits,
    QuotaStatus,
  } from '$libs/bridge/checkQuota';
  import type { ERC20Bridge } from '$libs/bridge/ERC20Bridge';
  import type { ERC721Bridge } from '$libs/bridge/ERC721Bridge';
  import type { ERC1155Bridge } from '$libs/bridge/ERC1155Bridge';
  import { getBridgeArgs } from '$libs/bridge/getBridgeArgs';
  import { handleBridgeError } from '$libs/bridge/handleBridgeErrors';
  import { type ERC20Transfer, hasTokenSentLog } from '$libs/bridge/tokenSentLog';
  import { isSlowL1Bridging } from '$libs/chain';
  import {
    BatchUnconfirmedError,
    BatchUnmatchedError,
    BatchUnsupportedError,
    BridgePausedError,
    InsufficientAllowanceError,
    PermitBridgeError,
    QuotaExceededError,
    ReceiptUnavailableError,
    SendPlanChangedError,
    TransactionTimeoutError,
  } from '$libs/error';
  import { recordBridgeTx } from '$libs/storage/recordBridgeTx';
  import { TokenType } from '$libs/token';
  import { ApprovalStatus, getTokenApprovalStatus } from '$libs/token/getTokenApprovalStatus';
  import { isToken } from '$libs/token/isToken';
  import { tokensAreSame } from '$libs/token/tokenIdentity';
  import type { NFT, Token } from '$libs/token/types';
  import { waitForApprovalStatus } from '$libs/token/waitForApprovalStatus';
  import { refreshUserBalance } from '$libs/util/balance';
  import { isBridgePaused } from '$libs/util/checkForPausedContracts';
  import { escapeHtml } from '$libs/util/escapeHtml';
  import { getConnectedWallet } from '$libs/util/getConnectedWallet';
  import { account } from '$stores/account';
  import { connectedSourceChain } from '$stores/network';
  import { pendingTransactions } from '$stores/pendingTransactions';
  import { theme } from '$stores/theme';

  export let bridgingStatus: BridgingStatus = BridgingStatus.PENDING;

  let bridgeTxHash: Hash;
  let approveTxHash: Hash;

  let bridging: boolean;
  let approving: boolean;
  let checking: boolean;
  let resetting: boolean;

  let icon: IconType;

  $: statusTitle = '';
  $: statusDescription = '';

  /**
   * What the wallet was asked to sign, captured before anything is awaited.
   *
   * The prompt can sit open for minutes, and a wallet that switches account or network
   * meanwhile moves the stores with it. Everything the transaction, the local record, the
   * receipt wait and the confirmation copy need is read from here rather than from the
   * stores, so the entry lands in the sender's history and describes the transaction that
   * was signed. The sender is the account the wallet client signs with: the screen showed
   * the store's account, but if the wallet moved on during its own lookup, the signer is
   * the one the transaction, its record and its default recipient must name.
   */
  type SentBridge = {
    from: Address;
    srcChainId: number;
    destChainId: number;
    destChainName: string;
    token: Token | NFT;
    amount: bigint;
    fee: bigint;
  };

  /** Whether the step has been left. Its status is bound to the wizard, which a late write would move. */
  let destroyed = false;

  /** The local history entry for a sent bridge, dated when it was sent unless given a time */
  const bridgeRecord = (txHash: Hash, sent: SentBridge, timestamp = Date.now()) =>
    ({
      srcTxHash: txHash,
      from: sent.from,
      amount: sent.amount,
      symbol: sent.token.symbol,
      decimals: isToken(sent.token) ? sent.token.decimals : undefined,
      srcChainId: BigInt(sent.srcChainId),
      destChainId: BigInt(sent.destChainId),
      tokenType: sent.token.type,
      msgStatus: MessageStatus.NEW,
      // Needed later to decide whether the manual "try claim" entry applies
      processingFee: sent.fee,
      timestamp,
    }) as BridgeTransaction;

  const bridgedToast = (sent: SentBridge) =>
    // The funds are claimed on the destination, which is only Taiko in one direction. The
    // name is interpolated into a string rendered with {@html}, so it is escaped like every
    // other interpolated value
    successToast({
      title: $t('bridge.actions.bridge.success.title'),
      message: $t('bridge.actions.bridge.success.message', { values: { chain: escapeHtml(sent.destChainName) } }),
    });

  /**
   * @param txHash The bridge transaction
   * @param sent What the wallet was asked to sign
   * @param sentAt When it was sent, if not now
   * @param transfer The vault's TokenSent log an ERC20 transfer leaves, which confirms it
   *        where the receipt carries no status
   */
  const handleBridgeTxHash = async (
    txHash: Hash,
    sent: SentBridge,
    { sentAt, transfer }: { sentAt?: number; transfer?: ERC20Transfer } = {},
  ) => {
    try {
      const explorer = chainConfig[sent.srcChainId]?.blockExplorers?.default.url;

      const bridgeTx = bridgeRecord(txHash, sent, sentAt);

      // The wallet may have repriced the transaction, in which case this is the hash that
      // mined and the one the local record must carry - the original never will
      let minedTxHash: Hash = txHash;
      try {
        // The only thing this try classifies is the wait: anything else in here would
        // reach the catch below as if the transaction itself had failed
        const receipt = await pendingTransactions.add(txHash, sent.srcChainId);
        minedTxHash = receipt.transactionHash;
      } catch (error) {
        const proven = transferWithoutStatus(error, transfer);
        if (proven) {
          minedTxHash = proven;
        } else {
          if (waitGaveUp(error)) {
            // Only the wait gave up - a timeout, or a receipt that could not be read. The
            // transaction may still confirm, so keep it in the local history
            recordBridgeTx(sent.from, bridgeTx);
            handleTimeout(txHash, sent.srcChainId);
          } else {
            // Reverted: recording it would leave a phantom pending transaction
            handleBridgeError(error as Error);
          }
          return;
        }
      }

      // Confirmed on-chain: record it in the local history
      recordBridgeTx(sent.from, { ...bridgeTx, srcTxHash: minedTxHash });

      bridgedToast(sent);
      // The step may have been left during the wait. Another transfer may be on screen by now
      if (destroyed) return;
      icon = successIcon;
      iconFill = '';
      bridgingStatus = BridgingStatus.DONE;
      statusTitle = $t('bridge.actions.bridge.success.title');
      // An L2 -> L1 transfer is claimable hours later, not in a few minutes. The review step
      // warned about that one screen earlier, and this screen has to agree with it
      statusDescription = $t(
        isSlowL1Bridging(sent.destChainId)
          ? 'bridge.step.confirm.bridge.success.message_slow_l1'
          : 'bridge.step.confirm.bridge.success.message',
        { values: { url: `${explorer}/tx/${minedTxHash}` } },
      );
    } finally {
      bridging = false;
    }
  };

  /**
   * @dev The mined hash of a receipt that carries no status but does carry the transfer's log.
   *      An EIP-8141 frame transaction has no status of its own, only per-frame ones, and a
   *      failed batch discards its logs, so the log confirms the transfer.
   * @param error What pendingTransactions.add rejected with
   * @param transfer The log an ERC20 transfer leaves, if this is one
   * @return txHash_ The mined hash, or undefined if the receipt does not prove the transfer
   */
  const transferWithoutStatus = (error: unknown, transfer?: ERC20Transfer): Hash | undefined => {
    if (!transfer || !(error instanceof ReceiptUnavailableError)) return undefined;
    const receipt = error.cause as { transactionHash?: unknown; logs?: unknown } | undefined;
    const minedTxHash = receipt?.transactionHash;
    return typeof minedTxHash === 'string' && isHash(minedTxHash) && hasTokenSentLog(receipt?.logs, transfer)
      ? minedTxHash
      : undefined;
  };

  /**
   * @dev Whether the receipt wait gave up rather than the transaction failing.
   *
   *      Only a receipt that came back reverted is a failure. A wait that timed out, or an
   *      RPC that could not be read, says nothing about a transaction still in the
   *      mempool - and dropping it from the local history on that basis loses it until the
   *      relayer indexes it.
   *
   * @param error What pendingTransactions.add rejected with
   * @return gaveUp_ Whether the transaction's fate is simply unknown
   */
  const waitGaveUp = (error: unknown) =>
    // Named rather than inferred from "not a failure". These two are the only rejections
    // that mean the wait gave up; anything else here is unexpected, and reporting it as
    // "your transaction may still confirm" would bury a real error behind a reassurance.
    error instanceof TransactionTimeoutError || error instanceof ReceiptUnavailableError;

  /**
   * @dev Reports a receipt wait that gave up: the transaction may still confirm, so the
   *      user is pointed at the explorer rather than told it failed.
   * @param txHash The transaction whose wait gave up
   * @param chainId The chain it was sent on - passed in, since the wallet may have moved on
   */
  const handleTimeout = (txHash: Hex, chainId: number) => {
    const explorer = chainConfig[chainId]?.blockExplorers?.default.url;

    warningToast({
      title: $t('bridge.actions.bridge.timeout.title'),
      message: $t('bridge.actions.bridge.timeout.message', {
        values: {
          // The timed-out transaction itself, not the (possibly absent) approval tx
          url: `${explorer}/tx/${txHash}`,
        },
      }),
    });
    // A wait can outlast the step. Another transfer may be on screen by now
    if (destroyed) return;
    icon = timeoutIcon;
    iconFill = 'fill-warning-sentiment';
    bridgingStatus = BridgingStatus.DONE;
    statusTitle = $t('bridge.actions.bridge.timeout.title');
    statusDescription = $t('bridge.step.confirm.bridge.timeout.message', {
      values: { url: `${explorer}/tx/${txHash}` },
    });
  };

  /**
   * @dev Reports a wallet batch whose outcome is not known. Terminal, like a timed-out
   *      transaction: Bridge is not offered again, since a second click would plan the same
   *      batch while the first may still land. A batch the wallet may still settle is followed
   *      in the background, and recorded like any other bridge once its transfer confirms.
   * @param error What the send rejected with
   * @param sent What the wallet was asked to sign
   */
  const handleUnconfirmedBatch = (error: BatchUnconfirmedError, sent: SentBridge) => {
    // The send can outlast the step: a batch is waited on for as long as a transaction. Once
    // the step is left, another transfer may be on screen, so only the batch is followed
    if (!destroyed) {
      icon = timeoutIcon;
      iconFill = 'fill-warning-sentiment';
      bridgingStatus = BridgingStatus.DONE;
      // A report without the transfer is final, unlike a batch that may still land
      const unmatched = error instanceof BatchUnmatchedError;
      statusTitle = $t(unmatched ? 'bridge.errors.batch_unmatched.title' : 'bridge.errors.batch_unconfirmed.title');
      statusDescription = $t(
        unmatched
          ? 'bridge.step.confirm.bridge.batch_unmatched.message'
          : 'bridge.step.confirm.bridge.batch_unconfirmed.message',
      );
    }

    const { batch } = error;
    if (!batch) return;
    trackAtomicBatch(batch).then(
      // Confirmed and recorded like any other bridge, also once the step has been left
      (txHash) => txHash && handleBridgeTxHash(txHash, sent, { sentAt: batch.submittedAt, transfer: batch }),
      (failure) => {
        console.error(failure);
        handleBridgeError(failure as Error);
        if (destroyed) return;
        statusTitle = $t('bridge.errors.send_erc20_error.title');
        statusDescription = $t('bridge.step.confirm.bridge.batch_failed.message');
      },
    );
  };

  /**
   * @param txHash The approval or reset transaction
   * @param pendingStatus The status that still means "not seen yet" for this transition -
   *        an approval waits off APPROVAL_REQUIRED, an allowance reset waits off
   *        RESET_REQUIRED
   */
  const handleApproveTxHash = async (
    txHash: Hash,
    pendingStatus: ApprovalStatus = ApprovalStatus.APPROVAL_REQUIRED,
  ) => {
    const currentChain = $connectedSourceChain?.id;

    const destinationChain = $destNetwork?.id;
    const userAccount = $account?.address;
    if (!currentChain || !destinationChain || !userAccount || !$selectedToken) return; //TODO error handling

    const explorer = chainConfig[currentChain]?.blockExplorers?.default.url;

    infoToast({
      title: $t('bridge.actions.approve.tx.title'),
      message: $t('bridge.actions.approve.tx.message', {
        values: {
          token: escapeHtml($selectedToken.symbol),
          url: `${explorer}/tx/${approveTxHash}`,
        },
      }),
    });

    refreshUserBalance();
    // A reverted approval has no pending change for the status re-read to wait for, so
    // retrying it only keeps the spinner up after the failure is already on screen
    let approvalFailed = false;
    try {
      await pendingTransactions.add(approveTxHash, currentChain);

      statusTitle = $t('bridge.actions.approve.success.title');
      statusDescription = $t('bridge.step.confirm.approve.success.message', {
        values: { url: `${explorer}/tx/${txHash}` },
      });

      successToast({
        title: $t('bridge.actions.approve.success.title'),
        message: $t('bridge.actions.approve.success.message', {
          values: {
            token: escapeHtml($selectedToken.symbol),
          },
        }),
      });
    } catch (error) {
      if (waitGaveUp(error)) {
        // A wait that gave up may still confirm, so the status is still worth polling
        handleTimeout(txHash, currentChain);
      } else {
        approvalFailed = true;
        handleBridgeError(error as Error);
      }
    } finally {
      // The buttons are driven off this read, so it has to happen whatever the wait above
      // did: a timed-out wait does not mean the approval failed, and leaving the status
      // stale is what forced a page reload before Bridge would enable.
      try {
        await waitForApprovalStatus($selectedToken, approvalFailed ? { attempts: 1 } : { pendingStatus });
      } catch (error) {
        console.error('Could not refresh the approval status', error);
      }
    }
  };

  /**
   * @dev Whom an ERC20 approval is for: the vault for the exact amount, or Permit2 once for
   *      everything, as the last status read planned it. The vault is the answer whenever no
   *      plan has been made, which is the flow every vault without permit support gets.
   */
  const plannedApproval = () => {
    const plan = $erc20SendPlan;
    if (plan?.method === 'approve') return { spenderAddress: plan.spender, amount: plan.amount };
    const vault = routingContractsMap[$connectedSourceChain!.id][$destNetwork!.id].erc20VaultAddress;
    return { spenderAddress: vault, amount: $enteredAmount };
  };

  async function resetApproval() {
    if (!$selectedToken || !$connectedSourceChain || !$destNetwork?.id) return;
    try {
      let tokenAddress = $selectedToken.addresses[$connectedSourceChain.id];
      const type: TokenType = $selectedToken.type;

      // The reset is of the allowance the plan is about to raise, whichever spender that is
      const { spenderAddress } = plannedApproval();
      const walletClient = await getConnectedWallet($connectedSourceChain.id);

      const args: ApproveArgs = { tokenAddress, spenderAddress, wallet: walletClient, amount: 0n };
      approveTxHash = await (bridges[type] as ERC20Bridge).approve(args, true);

      // A reset moves RESET_REQUIRED -> APPROVAL_REQUIRED, the opposite of an approval
      if (approveTxHash) await handleApproveTxHash(approveTxHash, ApprovalStatus.RESET_REQUIRED);
    } catch (err) {
      console.error(err);
      handleBridgeError(err as Error);
    }
  }

  async function approve() {
    try {
      if (!$selectedToken || !$connectedSourceChain || !$destNetwork?.id) return;
      // Scoped to the chain the approval is for. Unscoped, a pause on any other configured
      // chain refused an approval that has nothing to do with it
      if (await isBridgePaused($connectedSourceChain.id)) throw new BridgePausedError('Bridge is paused');
      const type: TokenType = $selectedToken.type;
      const walletClient = await getConnectedWallet($connectedSourceChain.id);

      let tokenAddress = $selectedToken.addresses[$connectedSourceChain.id];

      if (type === TokenType.ERC1155 || type === TokenType.ERC721) {
        const tokenIds = $selectedNFTs && $selectedNFTs.map((nft) => BigInt(nft.tokenId));

        const spenderAddress =
          type === TokenType.ERC1155
            ? routingContractsMap[$connectedSourceChain.id][$destNetwork?.id].erc1155VaultAddress
            : routingContractsMap[$connectedSourceChain.id][$destNetwork?.id].erc721VaultAddress;

        const args: NFTApproveArgs = { tokenIds: tokenIds!, tokenAddress, spenderAddress, wallet: walletClient };
        approveTxHash = await (bridges[type] as ERC721Bridge | ERC1155Bridge).approve(args);
      } else {
        const { spenderAddress, amount } = plannedApproval();

        const args: ApproveArgs = { tokenAddress, spenderAddress, wallet: walletClient, amount };
        approveTxHash = await (bridges[type] as ERC20Bridge).approve(args);
      }

      if (approveTxHash) await handleApproveTxHash(approveTxHash);
    } catch (err) {
      console.error(err);
      handleBridgeError(err as Error);
    }
  }

  /**
   * @dev Re-reads the destination quota right before sending: it may have changed since the amount
   *      step. Refuses a transfer above the maximum, which no claim could ever let through. A read
   *      that fails lets the transfer go, as the amount step does.
   * @param token The token being sent
   * @param srcChainId The chain it is sent from
   * @param destChainId The chain it is claimed on
   * @param amount The amount being sent
   * @param fee The processing fee
   * @param zeroGasLimit Whether the message has a zero gas limit, and so no fee
   * @return status_ Where the transfer stands against the quota just read
   */
  async function checkQuotaBeforeSend(
    token: Token | NFT,
    srcChainId: number,
    destChainId: number,
    amount: bigint,
    fee: bigint,
    zeroGasLimit: boolean,
  ): Promise<QuotaStatus> {
    if (!isToken(token)) return QuotaStatus.OK;
    let limits: QuotaLimits | null;
    try {
      limits = await getQuotaLimits({ token, srcChainId, destChainId });
    } catch (error) {
      console.error('Could not read the withdrawal quota', error);
      return QuotaStatus.OK;
    }
    // Published only if the selection is still the one read for, so this step and the ones behind
    // it show the result. A rebuilt copy of the same token is the same selection
    const selection = $selectedToken;
    if (
      isToken(selection) &&
      tokensAreSame(selection, token) &&
      $connectedSourceChain?.id === srcChainId &&
      $destNetwork?.id === destChainId
    ) {
      $quotaLimits = limits;
    }
    const status = getQuotaStatus({ tokenType: token.type, amount, fee, gasLimitZero: zeroGasLimit, limits });
    if (status === QuotaStatus.EXCEEDS_MAX) {
      // Thrown before the wallet is reached, so nothing is signed: bridge()'s catch clears
      // `bridging` and shows the quota toast (handleBridgeError). The transfer stays available
      throw new QuotaExceededError('The amount is above the destination withdrawal quota');
    }
    return status;
  }

  async function bridge() {
    if (!$bridgeService || !$selectedToken || !$connectedSourceChain || !$destNetwork?.id || !$account?.address) return;
    bridging = true;
    // What the user had on screen when they clicked, before the quota is read again
    const quotaStatusShown = $quotaStatus;
    let sent: SentBridge | undefined;
    try {
      // Read once, before the first await, and used for the transaction, the wallet lookup
      // and the record alike: see SentBridge. The bridge service is derived from the token,
      // so it is read in the same breath; building the arguments goes over the network, and
      // a token switch during that wait would otherwise move the dispatch to another token's
      // bridge while the arguments still described this one
      const submitted = {
        srcChainId: $connectedSourceChain.id,
        destChainId: $destNetwork.id,
        destChainName: $destNetwork.name,
        token: $selectedToken,
        amount: $enteredAmount,
        fee: $processingFee,
      };
      const recipient = $recipientAddress;
      const destOwner = $destOwnerAddress;
      const zeroGasLimit = $gasLimitZero;
      const nfts = $selectedNFTs ?? undefined;
      const service = $bridgeService;
      // Only the ERC20 send chooses between a wallet batch and a separate approval
      const atomicReviewed = submitted.token.type === TokenType.ERC20 && $erc20SendPlan?.method === 'atomic';

      const quotaStatusNow = await checkQuotaBeforeSend(
        submitted.token,
        submitted.srcChainId,
        submitted.destChainId,
        submitted.amount,
        submitted.fee,
        zeroGasLimit,
      );
      // A warning this read is the first to find, or one more severe than the screen showed, is
      // put on screen before anything is signed: other withdrawals use the quota too, and its
      // maximum can change. The read published it, so the screen now shows it, and the next click
      // with that same warning goes ahead. The transfer stays available
      if (isQuotaWarningWorse(quotaStatusNow, quotaStatusShown)) {
        bridging = false;
        return;
      }

      const walletClient = await getConnectedWallet(submitted.srcChainId);
      sent = { ...submitted, from: walletClient.account.address };
      const to = recipient || sent.from;
      const commonArgs = {
        to,
        wallet: walletClient,
        srcChainId: sent.srcChainId,
        destChainId: sent.destChainId,
        fee: sent.fee,
        tokenObject: sent.token,
        destOwner: destOwner || to,
        gasLimitZero: zeroGasLimit,
      };

      const args = await getBridgeArgs(sent.token, sent.amount, commonArgs, nfts);
      const erc20 = sent.token.type === TokenType.ERC20;
      const bridgeArgs: BridgeArgs = erc20 ? ({ ...args, atomicReviewed } as ERC20BridgeArgs) : args;
      // The vault's log for this transfer, which confirms it where a receipt carries no status
      const transfer = erc20 ? { vault: (args as ERC20BridgeArgs).tokenVaultAddress, from: sent.from, to } : undefined;
      bridgeTxHash = await service.bridge(bridgeArgs);

      if (bridgeTxHash) {
        await handleBridgeTxHash(bridgeTxHash, sent, { transfer });
      }
    } catch (err) {
      bridging = false;
      console.error(err);
      handleBridgeError(err as Error);
      if (err instanceof BatchUnconfirmedError && sent) {
        handleUnconfirmedBatch(err, sent);
        return;
      }
      // The buttons no longer describe the token: the signed flow or the wallet batch has been
      // ruled out, or an allowance that was there when the status was read is gone. Re-read, so
      // the Approve button comes back instead of a Bridge button that fails the same way again
      if (
        (err instanceof SendPlanChangedError ||
          err instanceof BatchUnsupportedError ||
          err instanceof PermitBridgeError ||
          err instanceof InsufficientAllowanceError) &&
        $selectedToken
      ) {
        // Lowered for the length of the re-read, as Actions does before its own: Bridge is
        // gated on it, and a second click meanwhile would re-run the same doomed send
        $allApproved = false;
        checking = true;
        getTokenApprovalStatus($selectedToken)
          .catch((error) => console.error('Could not refresh the approval status', error))
          .finally(() => (checking = false));
      }
    }
  }
  $: iconFill = '';
  $: signatureFlow =
    $selectedToken?.type === TokenType.ERC20 &&
    ($erc20SendPlan?.method === 'permit' || $erc20SendPlan?.method === 'permit2');
  $: atomicReset = $erc20SendPlan?.method === 'atomic' && $erc20SendPlan.reset;
  $: approveIcon = `approve-${$theme}` as IconType;
  $: bridgeIcon = `bridge-${$theme}` as IconType;
  $: successIcon = `success-${$theme}` as IconType;
  $: timeoutIcon = `exclamation-circle` as IconType;

  onMount(() => (bridgingStatus = BridgingStatus.PENDING));
  onDestroy(() => (destroyed = true));
</script>

<div class="mt-[30px]">
  <section id="txStatus">
    <div class="flex flex-col justify-content-center items-center">
      {#if bridgingStatus === BridgingStatus.DONE}
        <Icon type={icon} size={160} fillClass={iconFill} />
        <div id="text" class="f-col my-[30px] text-center">
          <!-- eslint-disable-next-line svelte/no-at-html-tags -->
          <h1>{@html statusTitle}</h1>
          <!-- eslint-disable-next-line svelte/no-at-html-tags -->
          <span class="">{@html statusDescription}</span>
        </div>
      {:else if !$allApproved && !approving && !checking}
        <Icon type={approveIcon} size={160} />
        <div id="text" class="f-col my-[30px] text-center">
          <h1 class="mb-[16px]">{$t('bridge.step.confirm.approve.title')}</h1>
          <span>{$t('bridge.step.confirm.approve.description')}</span>
        </div>
      {:else if checking}
        <Spinner class="!w-[160px] !h-[160px] text-primary-brand" />
        <div id="text" class="f-col my-[30px] text-center">
          <h1 class="mb-[16px]">{$t('bridge.step.confirm.analyzing')}</h1>
          <span>{$t('bridge.step.confirm.checking_status')}</span>
        </div>
      {:else if approving || bridging}
        <Spinner class="!w-[160px] !h-[160px] text-primary-brand" />
        <div id="text" class="f-col my-[30px] text-center">
          <h1 class="mb-[16px]">{$t('bridge.step.confirm.processing')}</h1>
          <span>{$t('bridge.step.confirm.approve.pending')}</span>
        </div>
      {:else if $allApproved && !approving && !bridging}
        <Icon type={bridgeIcon} size={160} />
        <div id="text" class="f-col my-[30px] text-center">
          <h1 class="mb-[16px]">{$t('bridge.step.confirm.approved.title')}</h1>
          {#if $selectedToken?.type === TokenType.ETH}
            <span>{$t('bridge.step.confirm.approved.description_eth')}</span>
          {:else if $selectedToken?.type === TokenType.ERC20 && $erc20SendPlan?.method === 'atomic'}
            <span
              >{$t(
                atomicReset
                  ? 'bridge.step.confirm.approved.description_atomic_reset'
                  : 'bridge.step.confirm.approved.description_atomic',
              )}</span>
          {:else if signatureFlow}
            <span>{$t('bridge.step.confirm.approved.description_permit')}</span>
          {:else}
            <span>{$t('bridge.step.confirm.approved.description_token')}</span>
          {/if}
        </div>
      {/if}
    </div>
  </section>
  {#if bridgingStatus === BridgingStatus.PENDING}
    <section id="actions" class="f-col w-full">
      <div class="h-sep mb-[30px]"></div>
      {#if $quotaStatus !== QuotaStatus.OK}
        <div class="mb-[20px]"><QuotaAlert /></div>
      {/if}
      <Actions {approve} {bridge} bind:bridging bind:approving bind:checking bind:resetting {resetApproval} />
    </section>
  {/if}
</div>
