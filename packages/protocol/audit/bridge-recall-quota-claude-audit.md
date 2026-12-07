# Bridge Recall + Quota Audit Report (Claude)

- **Auditor:** Claude (Anthropic), an AI model.
- **Date:** 2026-12-07
- **Commit:** `712d029378fa9183379fdd45fcbf20d225da2f6c`
- **Subject:** the `Bridge` with `recallEnabled = true` and a `QuotaManager`. The current mainnet
  deploy scripts build both bridges with `recallEnabled = false`, so this is a configuration under
  consideration, not the one deployed.
- **Result:** no Critical or High findings. 2 Medium, 1 Low, 3 observations. The change that
  carries this report fixes the main path of M-02; M-01, L-01 and one path of M-02 are open.

This is an AI audit. It does not replace a review by human auditors. Nothing here was checked
against live chain state: every claim was verified on the source at the commit above. M-01 and
L-01 are backed by Foundry tests added with this report. M-02 was confirmed in a throwaway test
during the audit, which is not included ([Limitations](#limitations)).

## Summary

The question behind this audit is whether a quota manager makes recall safe to switch on. The
[bridge README](../contracts/shared/bridge/README.md) gives the reason recall is off: a recall is
released by a failure proof from the destination chain, and a forged proof could satisfy it for a
message that was already delivered.

1. **Does the quota manager bound that risk? No (M-01).** `recallMessage` and the vaults'
   `onMessageRecalled` consume no quota. A message stays recallable on its source chain forever,
   so everything the L1 bridge has ever sent to L2 is releasable by a failure proof, and the amount
   one party can recall is not limited to funds it still has at stake: the same capital can be sent,
   withdrawn and sent again. In the test for this finding, ten round trips of 250 Ether leave ten
   recallable messages, and 2,500 Ether leaves the L1 bridge in one block with the 250 Ether per
   day quota already exhausted. The quota keeps limiting `processMessage`, as before. It does
   nothing for recall.
2. **Is the recall state machine itself sound? Yes.** With authentic proofs, a message is either
   delivered or recalled, never both. `FAILED` is terminal on the destination, `RECALLED` is
   terminal on the source, the failure signal is written in the same call that sets `FAILED`, and
   a recall returns exactly what the message locked. No way was found to recall a message one did
   not send, to recall twice, or to redirect a refund.
3. **Can a third party interfere with delivery? Yes (M-02).** Anyone can force a relayable message
   to a vault into `RETRIABLE` and collect its relayer fee, by calling `processMessage` while
   holding that vault's reentrancy lock. Funds are not lost, but the owner must retry by hand. This
   does not depend on recall or on the quota, so it applies to the bridge as configured today. The
   change that carries this report makes `processMessage` revert in that situation for the three
   token vaults.
4. **Does the quota create stuck funds? In two cases (L-01).** An Ether message larger than the
   quota, or one that arrives while the quota is exhausted, cannot be processed. Because it never
   leaves `NEW`, it cannot be failed, so recall is not available as a way out.

## Scope and method

Assumed configuration, as agreed for this audit:

| Chain | `recallEnabled` | `quotaManager`                                        |
| ----- | --------------- | ----------------------------------------------------- |
| L1    | `true`          | set, with the bridge and the ERC20 vault as consumers |
| L2    | `true`          | none                                                  |

In scope:

- `contracts/shared/bridge/Bridge.sol`, `IBridge.sol`, `QuotaManager.sol`, `IQuotaManager.sol`
- The recall and quota paths of `contracts/shared/vault/ERC20Vault.sol`, `ERC721Vault.sol`,
  `ERC1155Vault.sol`, `BaseVault.sol`, `BaseNFTVault.sol`, and the mint and burn functions of the
  bridged tokens that those paths call
- `contracts/shared/libs/LibAddress.sol`, `contracts/shared/common/EssentialContract.sol` and
  `EssentialResolverContract.sol`, as used by the above

Read for context, not audited: `SignalService` and its proof library, the resolver, the token
logic of the bridged tokens beyond mint and burn, the relayer, and governance contracts.

Trust model: the bridge owner, the pauser, the `QuotaManager` owner, the resolver and the
`SignalService` are assumed honest and correctly configured. Attackers are message senders,
recipients, relayers and arbitrary contracts. M-01 is the one finding that steps outside this
model, on purpose: the quota exists to limit the damage when the proof system or the signal path
fails, so whether it does so for recall can only be judged by assuming that failure.

Method: a manual review of every state-changing entry point and of each path on which Ether or
tokens leave the bridge or a vault, followed by an attempt to break each invariant in
[Invariants checked](#invariants-checked). Candidate issues were kept only if a concrete sequence
of calls reached an impact. The sequences for M-01 and L-01 were then run as Foundry tests
([Reproducing](#reproducing)), and the one for M-02 in a test that is not included. No static
analyser was available in the audit environment.

## Findings

| ID   | Severity | Finding                                                                                                |
| ---- | -------- | ------------------------------------------------------------------------------------------------------ |
| M-01 | Medium   | Recall is not rate-limited, so the quota does not bound the loss from a wrongly accepted failure proof |
| M-02 | Medium   | Anyone can force a relayable vault message into `RETRIABLE` and take its relayer fee                   |
| L-01 | Low      | A message blocked by the Ether quota can be neither delivered nor recalled                             |

The change that carries this report fixes M-02 for the three token vaults. Its token-quota path,
M-01 and L-01 are open.

Severity is impact × likelihood. M-01 is high impact and low likelihood, because it needs a
failure of the proof system or of the L2 bridge. If that failure is the threat the quota is sized
for, treat M-01 as a blocker for enabling recall, not as a Medium.

### M-01: recall is not rate-limited, so the quota does not bound the loss from a wrongly accepted failure proof

**Where.** `Bridge.recallMessage` (`Bridge.sol:259-299`), `ERC20Vault.onMessageRecalled`
(`ERC20Vault.sol:474-500`), and the same function in `ERC721Vault` and `ERC1155Vault`.

**What.** `recallMessage` requires three things: the message was sent by this bridge, its status
on this chain is `NEW`, and the signal service accepts a proof of the failure signal from the
destination bridge. It then releases `_message.value`, or calls `onMessageRecalled` on the sender,
which releases the tokens. Neither path calls the quota manager. The comment gives the reasoning:
"A recall only returns what the message locked in `sendMessage`, so it consumes no Ether quota."

That reasoning holds per message, as long as the failure proof is authentic. It does not make the
recall path safe when the proof is not, for two reasons.

- **Every message ever sent is recallable.** `sendMessage` writes no status on the source chain,
  so the status of every sent message is `NEW` there until it is recalled. Nothing ages out. The
  set of recallable messages is the whole history of the bridge, not the messages in flight.
- **Recallable volume is not capital at stake.** The Ether a message locked is normally paid out
  on the other chain within minutes. The sender can withdraw it and send it again, and each round
  adds another recallable message. A party with capital _C_ that has made _n_ round trips holds
  _C_ and _n_ messages that a failure proof would refund, _n × C_ in total. Returning through the
  native bridge consumes quota at the normal rate; returning through a third-party bridge or an
  exchange consumes none. A large historical depositor is in the same position without any
  preparation.

So, if a failure signal is ever accepted for delivered messages, the party that sent them receives
all of them back in one transaction, with no rate limit. The causes that would produce such a
signal are the ones the quota was introduced for: a forged or wrong L2 state root, a compromised
prover or checkpoint path, or a bug in the L2 bridge that sets `FAILED` or writes the failure
signal when it should not. For `processMessage` the same failure is limited to the quota per
period. The mainnet deploy script sets 250 Ether, 250 WETH, 150,000 USDC, 150,000 USDT and
10,000,000 TKO per 24 hours
([DeployHackRecoveryContracts.s.sol](../script/layer1/mainnet/DeployHackRecoveryContracts.s.sol)).
For recall there is no limit for Ether, for any ERC20, or for NFTs.

Recall can only return assets to the original sender, so an attacker profits from their own
messages. Other senders' messages can be refunded to them as well, which costs the bridge the same
amount without paying the attacker.

**Proof of concept.** `test_recallMessage_ReleasesTenTimesTheDailyQuotaInOneBlock` in
[Bridge2_recallQuotaAudit.t.sol](../test/shared/bridge/Bridge2_recallQuotaAudit.t.sol). Bob sends
250 Ether to L2 and withdraws it again ten times, one round per day, each withdrawal consuming the
whole daily quota like any other. He ends with his 250 Ether and ten sent messages, and the
bridge's balance is where it started. The quota is then exhausted, and a 1 Ether withdrawal is
rejected with `QM_OUT_OF_QUOTA`. In the same block the ten recalls go through: the bridge pays Bob
2,500 Ether and the available quota stays at zero. The test's signal service accepts any proof,
which stands in for the wrongly accepted failure proof; the bridge and the quota manager are the
real contracts.

The existing tests assert the two properties this builds on, as intended design: in
[Bridge2_quotaRecall.t.sol](../test/shared/bridge/Bridge2_quotaRecall.t.sol),
`test_quota_recall_above_the_quota_succeeds` recalls 500 Ether against a 250 Ether quota and
`test_quota_recall_cycle_leaves_quota_untouched` recalls with the quota at zero. For the token
path, `test_quota_recall_through_bridge_leaves_quota_untouched` in
[ERC20Vault_quotaRecall.t.sol](../test/shared/vault/ERC20Vault_quotaRecall.t.sol) asserts that a
recall through the vault leaves the token quota untouched; it was read, not re-run.

**Why it was built this way.** Recall was exempted to close a griefing vector, which
[Bridge2_quotaRecall.t.sol](../test/shared/bridge/Bridge2_quotaRecall.t.sol) documents: when
recalls drew on the shared quota, a send-fail-recall cycle cost its author nothing and starved
withdrawals. The exemption fixes that. It also removes the only limit on the path whose risk is
the reason recall is disabled.

**Recommendation.** Both properties can be had, but not with one shared bucket. In order of
preference:

1. **Delay recalls.** Split recall into a step that proves the failure and records the time, and a
   step that releases after a delay sized like the quota period. The quota buys time for the
   pauser to react; a delay buys the same time for recalls, has no bucket to grief, and costs
   latency only on a path that is rare by design. Off-chain monitoring gets a simple invariant to
   watch: a failure proved on the source chain must match a `FAILED` status on the destination.
2. **Or meter recalls in a bucket of their own.** Give recalled Ether and each recalled token a
   quota key separate from the delivery key, sized for the recall volume expected in normal
   operation. A send-fail-recall cycle can then exhaust only the recall bucket, never the
   withdrawal quota, and a wrongly accepted failure proof is limited to that bucket per period.
   The residual cost is that recalls, and only recalls, can be delayed by someone cycling
   capital through genuine failures.
3. **In either case, shrink the recallable set when recall is switched on.** Refuse to recall
   messages with an id below a cutoff fixed at activation. No message sent while recall was
   disabled on the destination could have failed there before that point. This removes the
   history of the bridge from the exposure; decide the cutoff with the messages that are
   `RETRIABLE` at activation in mind, since their owners may want to fail and recall them.

NFT vaults have no quota on any path. If recall is enabled for them, option 1 is the only one of
these that covers them.

### M-02: anyone can force a relayable vault message into `RETRIABLE` and take its relayer fee

**Where.** `Bridge.processMessage` (`Bridge.sol:308-409`) and `_invokeMessageCall`
(`Bridge.sol:571-599`), together with the `nonReentrant` modifier on the vaults'
`onMessageInvocation` and on their `sendToken` functions.

**What.** When a relayer processes a message and the invocation fails, the bridge sets the message
to `RETRIABLE` and still pays the relayer. `_checkInvocationGas` stops a relayer from causing the
failure by withholding gas. It does not stop a relayer from causing it through the recipient's own
state. For the vaults that state is the reentrancy lock:

1. The attacker calls `ERC20Vault.sendToken` with a token contract of their own. The vault takes
   its lock and calls the token's `transferFrom`.
2. Inside `transferFrom`, the token calls `Bridge.processMessage` for a pending message addressed
   to that vault. The bridge is not locked at this point, because the vault has not called
   `sendMessage` yet.
3. The bridge invokes `ERC20Vault.onMessageInvocation`. It is `nonReentrant`, the lock is held,
   and it reverts with `REENTRANT_CALL`. The gas check has passed, since the gas was supplied.
4. The bridge records `RETRIABLE`, pays the fee share to `msg.sender`, the attacker's token, and
   refunds the rest of the fee to the destination owner. The attacker's `sendToken` then completes
   as a dust transfer of a worthless token.

By the same mechanism, and from reading the code only, this also applies to
`sendTokenWithPermit` (the `permit` call) and to `ERC721Vault` and `ERC1155Vault` with an attacker
NFT contract, on both chains, and to any number of pending messages in one transaction.

**Impact.** No funds are lost: anyone can call `retryMessage` afterwards, and it succeeds. What
the owner loses is the delivery they paid for. They paid a relayer fee and now have to submit a
transaction on the destination chain themselves, which a first-time depositor without gas there
cannot do. The fee paid to the attacker follows the normal formula, so it covers most of the
attacker's gas: in the run described below, with a 0.01 Ether fee, a 1,000,000 gas limit and a
10 gwei base fee, the attacker's contract received 0.00185 Ether for a call that used about
256,000 gas, or 0.00256 Ether at that base fee. A fee priced above the base fee narrows the gap.
Done to every vault message, this turns relayed bridging of tokens into manual claiming. With
recall enabled the owner gains the option to fail and recall a message that was forced into
`RETRIABLE`; nobody else can fail it, so the attack does not escalate.

Two other paths lead to the same result. Both are from reading the code and were not run:

- **Token quota.** While a token's quota on L1 is exhausted, a relayed delivery of that token
  reverts inside the vault, and the relayer is paid for a `RETRIABLE` result. Whoever exhausts the
  quota can do this to every pending withdrawal of that token.
- **`DelegateController`.** `acceptOwnershipOf` is permissionless, `nonReentrant`, and calls an
  address chosen by the caller. A governance message can be forced into `RETRIABLE` from inside
  that call. Anyone can retry it, so the effect is a delay. This contract is outside the scope of
  this audit and is listed because the cause is the same.

**Verification.** The four steps above were run once during the audit in a throwaway Foundry
test, on the same harness as the other tests: a real `Bridge` and `ERC20Vault` behind proxies, and
a token contract whose `transferFrom` calls `processMessage` for a pending Taiko to Ethereum
delivery of 500 tokens to its owner. Result: the message ended `RETRIABLE`, no tokens were
delivered, the token contract held 0.00185068 Ether of the 0.01 Ether fee and the owner was
refunded the other 0.00814932 Ether. That test is not included in this change. The tests for the
fix are described below.

**Recommendation.** Have the bridge refuse a relayed delivery that fails while the recipient is
one of its token vaults and that vault reports that its reentrancy lock is held. Every
`EssentialContract` exposes the lock as `inNonReentrant()`. The lock lives in transient storage,
so it can be held only while the vault is executing one of its non-reentrant functions further up
the call stack. A failure in that state says nothing about the message, and the message should
stay `NEW` for a later relay.

Ask only the vaults. An answer from an arbitrary recipient is not evidence of a lock: nothing in
`IMessageInvocable` defines one, and a recipient that claimed to be locked could keep an ordinary
failed delivery out of `RETRIABLE`, where anyone can retry it. The vaults are registered in the
resolver and their lock semantics are known.

A broader rule was considered and is not recommended: revert whenever a non-owner's invocation
fails. It would also close the token-quota path, but it has two costs. A relayer whose simulation
passed and whose transaction then failed would no longer be compensated. And a relayer could no
longer move a message whose gas limit is too low into `RETRIABLE`, where anyone can retry it with
more gas. Such a message would depend on its destination owner, which may be a contract that
cannot act on the destination chain.

**Fix.** Implemented in `Bridge.processMessage` in the change that carries this report. When the
invocation fails and the caller is not the destination owner, the bridge checks whether the
recipient is the address the resolver holds for `erc20_vault`, `erc721_vault` or `erc1155_vault`
on this chain. Only then does it call `inNonReentrant()` on the recipient, with at most 30,000
gas, reading at most one word of the answer. If the answer is `true`, the call reverts with
`B_RECIPIENT_LOCKED` and nothing is recorded or paid. In every other case the message becomes
`RETRIABLE` as before: a recipient that is not a vault, which is never asked, and a vault that
answers anything else or does not answer within the allowance. The owner's own call is not
affected.

Properties of the fix worth stating:

- **Recipients other than the vaults behave exactly as before.** The bridge does not call them
  for their lock, so they can neither block a relay nor spend its gas through the check. A failed
  relayed delivery to them still ends `RETRIABLE` and anyone can retry it. The other side of this
  is that a recipient with a reentrancy lock of its own is not protected. That includes
  `DelegateController`, where the effect is a delay.
- **The relayer and the bridge UI cannot meet the new revert.** The vault's lock is transient
  storage, which is empty at the start of every transaction and of every gas estimation. When
  the bridge asks, the lock can be held only if the caller entered the vault earlier in the same
  transaction. The relayer in this repository estimates and sends `processMessage` as a direct
  call from its own account (`packages/relayer/processor/process_message.go`), and the bridge UI
  does the same from the user's wallet (`packages/bridge-ui/src/libs/bridge/Bridge.ts`). This
  matters because the relayer does not retry a message whose gas estimate reverts: an error that
  is not one of its transient ones takes the message off its queue.
- **The caller cannot starve the check.** The vault is forwarded the lesser of 30,000 gas and
  63/64 of the gas left. A locked vault has already run in the transaction and answers in under
  1,000 gas, and the status write and the event that follow need many times that.
- **The check fails open.** If a vault's `inNonReentrant()` ever needed more than 30,000 gas, the
  vault would count as not locked and the finding would return without any signal. The three
  vaults answer with at most 752 gas once they have run in the transaction, and at most 5,252
  when they have not. Re-check this when gas costs are repriced.
- **A failed relayed delivery costs its owner more gas.** The resolver lookups and the vault's
  answer are part of what the relayer is paid for. Measured in the tests' harness: about 11,300
  gas for a recipient that is not a vault, and between 9,400 and 16,700 gas for a proxied vault
  that is not locked, depending on which of the three names it is registered under. A relayer
  that sets its gas limit tightly for a delivery that fails needs that much more.
- **The token-quota path stays open.** While a token's quota on L1 is exhausted, a relayed
  delivery of that token still ends `RETRIABLE` with the relayer paid. Closing it needs the
  broader rule above or a rule specific to the quota.

**Tests.** Sixteen tests in
[Bridge2_processMessageRecipientLocked.t.sol](../test/shared/bridge/Bridge2_processMessageRecipientLocked.t.sol),
all passing:

- **End to end, registered vault.** A proxied recipient built on `EssentialContract` is
  registered as `erc20_vault`. A contract calls `processMessage` from inside one of the
  recipient's non-reentrant functions. The call reverts with `B_RECIPIENT_LOCKED`, the message
  stays `NEW`, nobody is paid, and an ordinary relay then delivers the message.
- **End to end, any other recipient.** The same recipient, not registered. The message becomes
  `RETRIABLE`, the caller is paid, the bridge never asks for the lock, and a third party then
  completes the delivery with `retryMessage`.
- **Stand-in recipients.** A recipient that rejects the invocation and claims to be locked is
  refused under each of the three vault names, and is recorded as `RETRIABLE` without being asked
  when it is not registered. A registered recipient that is not locked, has no
  `inNonReentrant()`, answers with a word that is not a bool, never answers, or reverts with
  `true` ends `RETRIABLE`. The owner's call and a successful delivery never ask.
- **Assumptions.** An `EssentialContract` answers true only while one of its non-reentrant
  functions runs, and a proxied one answers within 10,000 gas when nothing in the transaction has
  touched it yet.

Against copies of the bridge with one part of the check removed, the matching tests fail:
without the vault condition, the two tests for other recipients; without the lock check, ten
tests including the first end-to-end one; without one of the three names, the tests for that
name.

Nine more tests in
[Vaults_bridgeLockCheck.t.sol](../test/shared/vault/Vaults_bridgeLockCheck.t.sol), all passing,
check what the fix assumes about the real vaults. They use the real bridge, resolver and vaults
behind proxies, deployed by the helpers the other vault tests use:

- **Names.** The bridge's resolver returns the real vaults for the three names, and each vault
  identifies itself by the name it is registered under.
- **The lock is visible through the proxy.** For each vault, an asset that asks its caller for
  `inNonReentrant()` at the moment the vault pulls it during `sendToken` is answered `true`.
  Before and after the send the vault answers `false`. With `nonReentrant` removed from a
  vault's `sendToken`, that vault's test fails.
- **The answer is cheap.** Each vault answers within 10,000 gas when nothing in the transaction
  has touched it yet, a third of what the bridge forwards. Measured at the caller, which includes
  the caller's own cold access to the proxy: 8,182, 8,159 and 8,137 gas.
- **A direct relay.** A relay that an account sends directly to the bridge, for a message the
  real ERC20 vault rejects for an ordinary reason, ends `RETRIABLE` with the relayer paid. The
  bridge asks the vault for its lock once.
- **The token-quota path, pinned as open.** With a real `QuotaManager` and a token's quota used
  up, a relayed delivery of that token ends `RETRIABLE` with the relayer paid. The test marks
  this as the open path of this finding, not as wanted behaviour.

These tests cover the two halves separately. None of them calls `processMessage` from a token
callback during a real vault's `sendToken`.

### L-01: a message blocked by the Ether quota can be neither delivered nor recalled

**Where.** `Bridge.processMessage` (`Bridge.sol:362-365`), `Bridge._consumeEtherQuota`
(`Bridge.sol:651-655`), `QuotaManager.consumeQuota` (`QuotaManager.sol:86-99`).

**What.** If the quota manager cannot cover the amount, `processMessage` reverts and the message
stays `NEW`. `failMessage` requires `RETRIABLE`, and only `processMessage` can produce that, so a
message blocked this way can also not be failed, and a recall needs it to be failed. Two
situations lead here.

- **A message larger than the quota.** `availableQuota` never exceeds the configured quota, so an
  L2 to L1 message with `value + fee` above it can never be delivered. If its recipient is an
  account without code, the invocation cannot fail either, so the owner has no way to park the
  message as `RETRIABLE`. A plain withdrawal of more than 250 Ether in one message, at the mainnet
  setting, stays locked until the `QuotaManager` owner raises the quota.
- **An exhausted quota.** The Ether quota is one global bucket. Whoever holds about a day's quota
  on L2 can keep it empty by withdrawing and depositing again, at the cost of gas: at 250 Ether
  per day the bucket refills by about 0.035 Ether per L1 block and by 10 Ether in about 58
  minutes, so one withdrawal an hour keeps every withdrawal of 10 Ether or more from being
  processed. This cycle is an analysis of the quota arithmetic and was not run. A fee counts
  against the same bucket, so in any block where the bucket holds less than a message's fee, that
  message reverts for the relayer and for the owner alike, whatever it carries, a token withdrawal
  included.

The ERC20 path behaves differently: a token-quota shortage fails inside the vault, the message
becomes `RETRIABLE`, and its owner can fail and recall it.

**Impact.** Funds are locked on L2's side of the bridge until the quota allows delivery. In the
first case that requires a governance action. In the second it lasts as long as the attacker keeps
cycling. With recall enabled, users would reasonably expect it to be the way out of both.

**Proof of concept.** In
[Bridge2_recallQuotaAudit.t.sol](../test/shared/bridge/Bridge2_recallQuotaAudit.t.sol):

- `test_processMessage_RevertWhen_ValueExceedsQuotaAndMessageCannotBeFailed`: a 300 Ether
  withdrawal to an account without code reverts with `QM_OUT_OF_QUOTA` for its owner, does so
  again a year later with the quota full, and `failMessage` reverts with `B_INVALID_STATUS`.
- `test_processMessage_RevertWhen_QuotaExhaustedAndMessageCannotBeFailed`: with the quota used
  up, a message carrying only a 0.001 Ether fee reverts for a relayer and for its owner, and
  cannot be failed.

**Recommendation.** Let the destination owner, and only the owner, park a quota-blocked message:
when the owner calls `processMessage` and the quota cannot cover the release, record `RETRIABLE`
with the existing, currently unused `StatusReason.OUT_OF_ETH_QUOTA`, without invoking the
recipient and without paying the fee. The owner can then retry once the quota allows, or fail and
recall. The fee needs a decision in that design, because a recall returns the value and not the
fee. Separately, have the UI and the relayer refuse or warn about a single message above the
quota, since nothing on the source chain rejects it.

## Observations

These are not findings. They carry no exploit path under the trust model, and are recorded because
they affect how the configuration should be operated.

- **A quota of zero means unlimited, and unconfigured tokens are unlimited.**
  `QuotaManager.availableQuota` returns `UNLIMITED_QUOTA` when `quota == 0`. Calling
  `updateQuota(token, 0)` to stop a token therefore removes its limit; pausing is the way to stop
  it. Every token without a configured quota, and every NFT, is unmetered on delivery as well as
  on recall. `updateQuota` also refills the bucket to the new quota at once.
- **`retryMessage` skips the owner check on one branch.** When `_unableToInvokeMessageCall` is
  true, `retryMessage` does not require the caller to be the destination owner, even with
  `_isLastAttempt` set (`Bridge.sol:426-435`). If the refund to the owner fails, any caller can
  then set the message to `FAILED`. The current `processMessage` never leaves such a message
  `RETRIABLE`, so this is reachable only for messages an earlier implementation parked that way.
  With recall enabled it decides who may send a message down the recall path; applying the same
  check on both branches removes the question.
- **The ERC-165 probe in `recallMessage` is safe for the vaults by a margin worth knowing.** If
  the `supportsInterface` call to `_message.from` runs out of gas, the bridge treats the sender as
  not recallable, marks the message `RECALLED` and, when `value` is zero, pays nothing, which would
  strand the sender's tokens. A caller can arrange that only if the gas left after the failed call
  still completes the transaction. Measured on this code with a sender whose probe burns a set
  amount of gas, the bridge could be made to skip `onMessageRecalled` at 40,000 gas and not at
  30,000. A vault behind its proxy answers the probe in an estimated 5,500 gas, and no value in a
  scan of transaction gas from 30,000 to 110,000, in steps of 11 and with the vault's accounts
  cold, made the bridge skip a vault's `onMessageRecalled`. A recallable sender outside this
  repository with an expensive probe, such as one behind several proxy layers, would be exposed.
  ERC-165 caps the probe at 30,000 gas, which is just under the measured threshold.

## Invariants checked

Each was tested against the code paths listed, with authentic proofs assumed unless stated.

| Invariant                                                               | Result | Basis                                                                                                                                          |
| ----------------------------------------------------------------------- | ------ | ---------------------------------------------------------------------------------------------------------------------------------------------- |
| A message is delivered or recalled, never both                          | Holds  | `FAILED` is reached only from `RETRIABLE`, is terminal, and its signal is sent in the same call; `DONE` is terminal; no path leaves `FAILED`   |
| A message is recalled at most once                                      | Holds  | `RECALLED` is written before any external call in `recallMessage`; `_updateMessageStatus` reverts on a repeat                                  |
| Only a message this bridge sent can be recalled                         | Holds  | `isSignalSent(address(this), msgHash)`; the hash covers every field, including `from`, `srcOwner` and `value`                                  |
| A recall pays only the original sender                                  | Holds  | Value goes to `from.onMessageRecalled` or `srcOwner`; the vaults pay `srcOwner` from data they encoded themselves                              |
| A failure signal cannot be confused with a message signal               | Holds  | `msgHash ^ 3` would have to equal the hash of a crafted message                                                                                |
| The fee is paid once, on the destination, and never refunded by recall  | Holds  | `processMessage` pays or refunds the whole fee on every path that leaves `NEW`; recall returns `value` only                                    |
| Ether leaving the L1 bridge through delivery is debited from the quota  | Holds  | `processMessage` debits `value + fee` on `DONE` and `fee` on `RETRIABLE`; `retryMessage` debits `value` on success                             |
| Ether leaving the L1 bridge through recall is debited from the quota    | No     | M-01                                                                                                                                           |
| Quota is consumed only when assets leave                                | Holds  | A quota revert rolls back the invocation, the status and the payouts; a failed retry consumes nothing                                          |
| Only the bridge and the ERC20 vault consume quota, under their own keys | Holds  | `consumeQuota` checks the caller; the vault cannot be made to consume the Ether key, because a zero token address fails in `SafeERC20`         |
| A third party cannot move a message to `FAILED`                         | Holds  | `failMessage` and the last-attempt branch of `retryMessage` require the destination owner, with the legacy exception noted in Observations     |
| A third party cannot move a message to `RETRIABLE`                      | No     | M-02                                                                                                                                           |
| Reentrancy cannot repeat a release                                      | Holds  | Every state-changing bridge and vault entry point is `nonReentrant`; statuses are final before payouts; a failed payout reverts the whole call |
| The call context cannot be read as an authentic sender during a recall  | Holds  | During `onMessageRecalled` the context names the bridge itself as sender, which no vault or controller accepts                                 |

## Trust assumptions

Under the stated model these are by design. They are listed because the configuration depends on
them.

- **The `QuotaManager` owner sets every limit.** It can raise a quota, set it to unlimited, or
  refill a bucket instantly through `updateQuota`. The contract is not upgradeable, and its bridge
  and vault addresses are immutable.
- **The pauser is the response to everything the quota slows down.** The quota limits the rate of
  loss; only a pause stops it. For recall there is currently no rate limit to buy that time
  (M-01).
- **The bridge owner can rewrite message status.** `init3` marks any message hash `DONE`, and an
  upgrade can change any rule above.
- **The resolver decides which bridge and vault are peers.** Changing the bridge registered for
  the other chain makes failure signals from the previous one unprovable, which blocks recalls of
  messages that failed there.
- **Recall trusts the destination bridge as much as the proof.** A bug in the destination's
  status machine has the same effect on the source as a forged proof.

## Reproducing

The tests for M-01 and L-01, and those for the M-02 fix, run with the `shared` profile:

```bash
cd packages/protocol
```

```bash
FOUNDRY_PROFILE=shared forge test --match-path "test/shared/bridge/Bridge2_recallQuotaAudit.t.sol" -vv
```

```bash
FOUNDRY_PROFILE=shared forge test --match-path "test/shared/bridge/Bridge2_processMessageRecipientLocked.t.sol" -vv
```

```bash
FOUNDRY_PROFILE=shared forge test --match-path "test/shared/vault/Vaults_bridgeLockCheck.t.sol" -vv
```

All twenty-eight pass. They use `SignalService_WithoutProofVerification`, as the existing bridge tests
do, so no proof is authenticated in them. For L-01 and M-02 that stands in for genuine proofs. For
M-01 it stands in for the wrongly accepted failure proof the finding assumes.

## Limitations

- No test was run against deployed bytecode or live state. Of the relayer in this repository,
  only the gas estimate and the handling of its failure were read, for the M-02 fix. How it
  reacts to an exhausted quota or to `RETRIABLE` messages was not checked.
- The `SignalService` and its Merkle proof verification were treated as correct.
- M-02 and the measurements in the ERC-165 observation come from throwaway tests that are not
  part of this change, so they cannot be re-run from the repository as it stands. The M-02 steps
  are given in full in the finding.
- No test runs the whole sequence of M-02 against the real vaults. The end-to-end test for the
  fix re-enters through a recipient built on `EssentialContract` and registered under a vault's
  name. Separate tests show that each real vault reports its lock, through its proxy, at the
  point where it calls the asset during `sendToken`. The sequence in the finding, a token
  callback that calls `processMessage` during `ERC20Vault.sendToken`, was not re-run against the
  fixed bridge.
- The fix adds a custom error to the bridge's ABI and needs an upgrade of the bridge
  implementation on each chain. Neither the relayer nor any generated binding was updated.
- After the fix, the bridge and vault test directories were run locally under the `shared`
  profile: 164 bridge tests passed, and 223 vault tests passed with 3 skipping themselves. The
  `layer1` and `layer2` profiles were not run locally.
- The measurements in the ERC-165 observation were taken under the Osaka gas schedule with the
  repository's compiler settings. A repricing of state access changes them.
- Only the recommendation for M-02 was implemented. The others describe a direction and were not
  implemented or tested.
