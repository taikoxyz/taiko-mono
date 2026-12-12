import { readContract, simulateContract, writeContract } from '@wagmi/core';
import { type Address, type Hash, UserRejectedRequestError, type WalletClient } from 'viem';

import { erc20Abi, erc20VaultAbi } from '$abi';
import {
  ApproveError,
  BatchUnconfirmedError,
  BatchUnsupportedError,
  InsufficientAllowanceError,
  NoAllowanceRequiredError,
  PermitBridgeError,
  SendERC20Error,
  SendPlanChangedError,
} from '$libs/error';
import type { BridgeProver } from '$libs/proof';
import { tokenNeedsAllowanceReset } from '$libs/token/approvalReset';
import { getConnectedWallet } from '$libs/util/getConnectedWallet';
import { getLogger } from '$libs/util/logger';
import { config } from '$libs/wagmi';

import { sendAtomicBatch } from './atomicSend';
import { Bridge } from './Bridge';
import { assertNoViolations, checkERC20Message } from './messageInvariants';
import {
  type ERC20SendPlan,
  isUserRejection,
  markPermitUnusable,
  permit2SignatureErrorsAbi,
  permitFlowsRuledOutBy,
  planErc20Send,
  signPermit,
  signPermit2Transfer,
} from './permit';
import type { ApproveArgs, ERC20BridgeArgs, ERC20BridgeTransferOp, RequireAllowanceArgs } from './types';

const log = getLogger('ERC20Bridge');

/**
 * The vault ABI with Permit2's signature errors alongside. A `sendTokenWithPermit2` revert
 * carries Permit2's error data unchanged through the vault, and decoding it by name is how a
 * signature Permit2 refused is told apart from a revert a retry would fix.
 */
const erc20VaultSendAbi = [...erc20VaultAbi, ...permit2SignatureErrorsAbi] as const;

export class ERC20Bridge extends Bridge {
  private async _prepareTransaction(args: ERC20BridgeArgs) {
    const { amount, destChainId, token, tokenVaultAddress, isTokenAlreadyDeployed } = args;

    const {
      contract: tokenVaultContract,
      to,
      destOwner,
      gasLimit,
      fee,
      commonFields,
    } = await this.prepareSend({
      args,
      abi: erc20VaultAbi,
      address: tokenVaultAddress,
      gasEstimate: { isTokenAlreadyDeployed },
    });

    const sendERC20Args = {
      destChainId: BigInt(destChainId),
      destOwner,
      to,
      token,
      amount,
      gasLimit,
      fee,
    } satisfies ERC20BridgeTransferOp;

    log('Preparing transaction with args', sendERC20Args);

    // Refuse a message the bridge is guaranteed to reject, while the reason is still
    // something we can name
    assertNoViolations(checkERC20Message({ ...commonFields, amount, tokenAddress: token }), 'This token transfer');

    return { tokenVaultContract, sendERC20Args };
  }

  constructor(prover: BridgeProver) {
    super(prover);
  }

  async estimateGas(args: ERC20BridgeArgs) {
    const { tokenVaultContract, sendERC20Args } = await this._prepareTransaction(args as ERC20BridgeArgs);
    const { fee } = sendERC20Args;

    const value = fee;

    log('Estimating gas for sendERC20 call with value', value);

    const estimatedGas = await tokenVaultContract.estimateGas.sendToken([sendERC20Args], { value });

    log('Gas estimated', estimatedGas);

    return estimatedGas;
  }

  async getAllowance({ amount, tokenAddress, ownerAddress, spenderAddress }: RequireAllowanceArgs) {
    // No pause check: reading an allowance is unaffected by a paused bridge, and the read
    // ran the check against every configured chain on every call. The send path guards
    // itself in _prepareTransaction, which is where a pause actually matters.
    log('Checking allowance for the amount', amount);
    const allowance = await readContract(config, {
      abi: erc20Abi,
      address: tokenAddress,
      functionName: 'allowance',
      args: [ownerAddress, spenderAddress],
      chainId: (await getConnectedWallet()).chain.id,
    });

    return allowance;
  }
  async requireAllowance({ amount, tokenAddress, ownerAddress, spenderAddress }: RequireAllowanceArgs, reset = false) {
    const allowance = await this.getAllowance({ amount, tokenAddress, ownerAddress, spenderAddress });

    if (reset) {
      return true;
    }
    const requiresAllowance = allowance < amount;

    log('Allowance is', allowance, 'requires allowance?', requiresAllowance);

    return requiresAllowance;
  }

  async approve(args: ApproveArgs, reset = false) {
    const { amount, tokenAddress, spenderAddress, wallet } = args;
    if (!wallet || !wallet.account) throw new Error('No wallet found');
    const requireAllowance = await this.requireAllowance(
      {
        amount,
        tokenAddress,
        ownerAddress: wallet.account.address,
        spenderAddress,
      },
      reset,
    );

    if (!requireAllowance) {
      throw new NoAllowanceRequiredError(`no allowance required for the amount ${amount}`);
    }

    try {
      log(`Calling approve for spender "${spenderAddress}" for token "${tokenAddress}" with amount`, amount);
      // USDT does not play nice with the default ERC20 ABI, this works for both
      const approvalABI = [
        {
          constant: false,
          inputs: [
            {
              name: '_spender',
              type: 'address',
            },
            {
              name: '_value',
              type: 'uint256',
            },
          ],
          name: 'approve',
          outputs: [],
          payable: false,
          stateMutability: 'nonpayable',
          type: 'function',
        },
      ];

      const { request } = await simulateContract(config, {
        address: tokenAddress,
        abi: approvalABI,
        functionName: 'approve',
        args: [spenderAddress, amount],
      });
      log('Simulate contract', request);

      if (!wallet || !wallet.account || !wallet.chain) throw new Error('Wallet is not connected');

      const txHash = await writeContract(config, request);

      log('Transaction hash for approve call', txHash);

      return txHash;
    } catch (err) {
      console.error(err);

      if (`${err}`.includes('denied transaction signature')) {
        throw new UserRejectedRequestError(err as Error);
      }

      throw new ApproveError('failed to approve ERC20 token', { cause: err });
    }
  }

  /**
   * @dev For atomic sends the wallet executes the approval and vault call together. Simulating
   *      sendToken alone would fail because the approval has not executed yet. Other paths
   *      simulate and send the vault call directly.
   *
   *      Three entrypoints, one message: `sendToken` against a standing allowance,
   *      `sendTokenWithPermit` with an EIP-2612 signature the vault consumes, and
   *      `sendTokenWithPermit2` with a Permit2 transfer signature. The operation, the wallet,
   *      the chain and the value are the same for all three; each call is spelled out
   *      because viem types the arguments off the literal function name.
   *
   * @param plan The flow planErc20Send picked for this send
   * @param call The prepared operation and what it is sent with
   * @return txHash_ The hash of the transaction the wallet sent
   */
  private async _sendWithPlan(
    plan: Exclude<ERC20SendPlan, { method: 'approve' }>,
    call: { wallet: WalletClient; chainId: number; vault: Address; op: ERC20BridgeTransferOp; fee: bigint },
  ): Promise<Hash> {
    const { wallet, chainId, vault: address, op, fee: value } = call;
    // The wallet this was prepared for, on the chain it was prepared for: wagmi would
    // otherwise sign with whatever account and chain the connector holds by now
    const account = wallet.account;
    const abi = erc20VaultSendAbi;
    // The signed requests are not logged whole: their calldata carries the signature, which has
    // no business in a console even before it becomes public calldata on broadcast

    switch (plan.method) {
      case 'atomic':
        return sendAtomicBatch(wallet, chainId, address, op, plan.reset);
      case 'permit': {
        const { deadline, v, r, s } = await signPermit({
          wallet,
          domain: plan.domain,
          token: op.token,
          spender: address,
          amount: op.amount,
        });
        const { request } = await simulateContract(config, {
          address,
          abi,
          functionName: 'sendTokenWithPermit',
          args: [op, deadline, v, r, s],
          account,
          chainId,
          value,
        });
        log('Simulated sendTokenWithPermit', { address, chainId });
        return writeContract(config, request);
      }
      case 'permit2': {
        const { nonce, deadline, signature } = await signPermit2Transfer({
          wallet,
          chainId,
          permit2: plan.permit2,
          token: op.token,
          spender: address,
          amount: op.amount,
        });
        const { request } = await simulateContract(config, {
          address,
          abi,
          functionName: 'sendTokenWithPermit2',
          args: [op, nonce, deadline, signature],
          account,
          chainId,
          value,
        });
        log('Simulated sendTokenWithPermit2', { address, chainId });
        return writeContract(config, request);
      }
      default: {
        const { request } = await simulateContract(config, {
          address,
          abi,
          functionName: 'sendToken',
          args: [op],
          account,
          chainId,
          value,
        });
        log('Simulate contract for sendToken', request);
        return writeContract(config, request);
      }
    }
  }

  async bridge(args: ERC20BridgeArgs) {
    const { amount, token, wallet, tokenVaultAddress, srcChainId, tokenObject } = args;

    if (!wallet || !wallet.account || !wallet.chain) throw new Error('Wallet is not connected');
    const owner = wallet.account.address;

    // Decided here, from the arguments, rather than carried over from the confirm step: an
    // allowance can change while that step is open, and the plan is cheap to make again
    const plan = await planErc20Send({
      chainId: srcChainId,
      token,
      owner,
      wallet,
      vault: tokenVaultAddress,
      amount,
      resetsAllowance: tokenNeedsAllowanceReset(tokenObject, srcChainId),
    });
    log('Send plan', plan);

    // The capability can change between the review and the send. Ask for a fresh
    // confirmation before switching between a batch and a separate signature.
    if (
      args.atomicReviewed !== undefined &&
      plan.method !== 'sendToken' &&
      args.atomicReviewed !== (plan.method === 'atomic')
    ) {
      throw new SendPlanChangedError();
    }

    if (plan.method === 'approve') {
      throw new InsufficientAllowanceError(`Insufficient allowance for the amount ${amount}`);
    }

    const { tokenVaultContract, sendERC20Args } = await this._prepareTransaction(args);
    const { fee } = sendERC20Args;

    try {
      const txHash = await this._sendWithPlan(plan, {
        wallet,
        chainId: srcChainId,
        vault: tokenVaultContract.address,
        op: sendERC20Args,
        fee,
      });

      log('Transaction hash for sendERC20 call', txHash);

      return txHash;
    } catch (err) {
      console.error(err);

      if (err instanceof BatchUnconfirmedError) throw err;
      if (isUserRejection(err)) {
        throw new UserRejectedRequestError(err as Error);
      }

      if (plan.method === 'atomic') {
        // sendAtomicBatch has already told a refusal, where nothing was sent, from a lost answer
        if (err instanceof SendERC20Error || err instanceof BatchUnsupportedError) throw err;
        // Anything else may have occurred after submission. Never prompt for a second send.
        throw new BatchUnconfirmedError('Wallet batch outcome unknown', { cause: err });
      }

      if (plan.method !== 'sendToken') {
        // Only a verdict on the signed flow itself rules it out for the token: the vault
        // finding no allowance behind the permit, Permit2 refusing the signature, a wallet
        // that cannot sign typed data. The plain approval works in every such case, so the
        // Approve button comes back on the next status read. A transport failure, a revert
        // unrelated to the permit or missing gas money fails a plain send the same way and a
        // retry may fix it, so those leave the flow open and are reported as the plain failure
        const ruledOut = permitFlowsRuledOutBy(err, plan.method);
        if (ruledOut.length > 0) {
          ruledOut.forEach((method) => markPermitUnusable(srcChainId, token, owner, method));
          throw new PermitBridgeError(`failed to bridge ERC20 token via ${plan.method}`, { cause: err });
        }
      }

      throw new SendERC20Error('failed to bridge ERC20 token', { cause: err });
    }
  }
}
