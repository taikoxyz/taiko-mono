import type { GetBalanceReturnType } from '@wagmi/core';
import { derived, writable } from 'svelte/store';
import type { Address, Chain } from 'viem';

import { bridges } from '$libs/bridge';
import { getQuotaStatus, type QuotaLimits, QuotaStatus } from '$libs/bridge/checkQuota';
import type { ERC20SendPlan } from '$libs/bridge/permit';
import { chains } from '$libs/chain';
import { ProcessingFeeMethod } from '$libs/fee';
import type { NFT, Token } from '$libs/token';
import { isSameNFT, tokensAreSame } from '$libs/token/tokenIdentity';
import { connectedSourceChain } from '$stores/network';

import { type BridgeType, BridgeTypes } from './types';

// Note: we could combine this with Context API, but since we'll only
// have one Bridge component, it would be an overkill. If we wanted to
// instantiate multiple Bridge components, then we'd need to use
// Context API to avoid having multiple instances of the same store.
// One could argue that we only want this store to be used by the Bridge
// and its descendants, in which case Context API would be the one to use,
// but once again, we don't need such level of security that we have to
// prevent other components outside the Bridge from accessing this store.

export const activeBridge = writable<BridgeType>(BridgeTypes.FUNGIBLE);
export const selectedToken = writable<Maybe<Token | NFT>>(null);
export const selectedNFTs = writable<Maybe<NFT[]>>(null);
export const tokenBalance = writable<Maybe<GetBalanceReturnType>>(null);
export const enteredAmount = writable<bigint>(BigInt(0));
export const destNetwork = writable<Maybe<Chain>>(null);
export const destOptions = writable<Chain[]>(chains);
export const processingFee = writable<bigint>(BigInt(0));
export const gasLimitZero = writable<boolean>(false);
export const processingFeeMethod = writable<ProcessingFeeMethod>(ProcessingFeeMethod.RECOMMENDED);
export const recipientAddress = writable<Maybe<Address>>(null);
export const destOwnerAddress = writable<Maybe<Address>>(null);

// Loading state
export const bridging = writable<boolean>(false);
export const approving = writable<boolean>(false);
export const computingBalance = writable<boolean>(false);
export const validatingAmount = writable<boolean>(false);
export const calculatingProcessingFee = writable<boolean>(false);

// Errors state
export const errorComputingBalance = writable<boolean>(false);

// There are two possible errors that can happen when the user
// enters an amount:
// 1. Insufficient balance
// 2. Insufficient allowance
// The first one is an error and the user cannot proceed. The second one
// is a warning but the user must approve allowance before bridging
export const insufficientBalance = writable<boolean>(false);
export const insufficientAllowance = writable<boolean>(false);

export const allApproved = writable(<boolean>false);
export const needsApprovalReset = writable<boolean>(false);
// How the selected ERC20 will leave the wallet, as last read for it: what the Approve button
// approves (the vault for the amount, or Permit2 once) and whether Bridge will ask for a
// signature first. Null for anything but an ERC20, and until the read has answered
export const erc20SendPlan = writable<Maybe<ERC20SendPlan>>(null);

// The destination chain's withdrawal quota for the selected token on the selected route, as
// last read. Null when the route has no quota manager, the token is not rate-limited, or no
// read has answered yet. Cleared with the selection, like the send plan below, and with the route
export const quotaLimits = writable<Maybe<QuotaLimits>>(null);
export const checkingQuota = writable<boolean>(false);

// A plan is read for one token and does not outlive the selection: the moment it moves to
// another deployment, or to nothing, the plan is cleared - synchronously, before anything can
// act on it - and the status read that follows publishes the new token's own. A refresh that
// rebuilds the same token keeps it, since token lists are rebuilt often
const sameSelection = (a: Token | NFT, b: Token | NFT) =>
  'tokenId' in a && 'tokenId' in b ? isSameNFT(a, b) : tokensAreSame(a, b);
let plannedFor: Maybe<Token | NFT> = null;
selectedToken.subscribe((token) => {
  if (!(plannedFor && token && sameSelection(plannedFor, token))) {
    erc20SendPlan.set(null);
    quotaLimits.set(null);
  }
  plannedFor = token;
});

// A quota is read for one route too. A route change normally sends the wizard back to the amount
// form, which reads it afresh, but no step may go on showing the previous route's quota meanwhile.
// The route is a string, so a chain object rebuilt with the same id changes nothing. Like the
// subscription above, it lives as long as the module's stores and is never unsubscribed: in a
// component it would have to be
derived([connectedSourceChain, destNetwork], ([src, dest]) => `${src?.id}:${dest?.id}`).subscribe(() =>
  quotaLimits.set(null),
);

// Derived state
export const bridgeService = derived(selectedToken, (token) => (token ? bridges[token.type] : null));

// Where the entered amount stands against the quota (see QuotaStatus). Follows the fee too: an
// Ether claim consumes amount plus fee
export const quotaStatus = derived(
  [selectedToken, enteredAmount, processingFee, gasLimitZero, quotaLimits],
  ([token, amount, fee, zeroGasLimit, limits]) =>
    token ? getQuotaStatus({ tokenType: token.type, amount, fee, gasLimitZero: zeroGasLimit, limits }) : QuotaStatus.OK,
);

export const importDone = writable<boolean>(false);
