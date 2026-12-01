# Proposal0027 Audit Report (Claude)

- **Auditor:** Claude Fable 5.2 (Anthropic), an AI model, as lead auditor. Claude Opus 5.5 ran
  three independent review passes; the lead auditor re-ran their tests and spot-checked their
  on-chain results before using them.
- **Date:** 2026-11-30
- **Subject:** [Proposal0027](../script/layer1/proposals/Proposal0027.md), which upgrades the
  Bridge proxies on Ethereum and Taiko.
  [PR #22434](https://github.com/taikoxyz/taiko-mono/pull/22434), merged as
  `4dfde292d4ce65da924a4a5b50983dfbea6d9cfe`.
- **Result:** no Critical, High or Medium findings. 2 Low, 4 Informational. Nothing found blocks
  execution.

This is an AI audit. It does not replace a review by human auditors, and it reflects chain state
on the audit date (Ethereum block 26,526,702 and Taiko block 14,690,451, unless a block is given).

## Summary

Four questions decide whether the proposal is safe to execute. Each was answered by running
something, not by reading alone.

1. **Does the DAO execute what the runbook describes?** Yes. The committed calldata decodes to
   `upgradeTo` on the L1 Bridge and one `sendMessage` that carries `upgradeTo` on the L2 Bridge.
   There are no other actions and no trailing bytes.
2. **Are the deployed implementations the reviewed source?** Yes. A fresh build of
   `bd48a19f2910c7ea1ba78feab857ed1c6abdcd61` reproduces both creation transactions byte for
   byte. The implementations live today are the build of
   `3ef2366f6780431fe389a5875fc643575737e1b9`, so the on-chain change is exactly the source diff
   between those two commits: `Bridge.sol`, plus comments in `IBridge.sol`.
3. **Is that change safe?** No exploitable issue was found. A relayed message either reverts or
   hands its recipient the whole invocation budget; this held for every gas value tested on the
   deployed bytecode. The read-only signal check accepts real proofs and rejects altered ones
   against both live SignalService contracts, and no gas value makes it accept a signal service
   that verifies nothing. Replayed on the new implementations, the 418 claim transactions of
   November 2026 end with the same status and transfers as today, or are rejected for lack of gas
   and succeed with more; the one exception is a relayer contract that skips a claim (L-01).
4. **Does the upgrade work on live state?** Yes. Both dry runs succeed, the execution simulated
   from the DAO address succeeds, and the fork rehearsal passes on both chains, including the L2
   Bridge upgrading itself from inside its own `processMessage` call. The same build has run on
   Hoodi since 2026-11-29.

The two Low findings are operational. Third-party relayers send most vault claims with less gas
than the new Bridge requires, and a message whose budget is too large for one transaction becomes
owner-only. The runbook's figures for both need correcting. See [Findings](#findings) and
[Before execution](#before-execution).

## Scope and method

In scope:

- The nine files of PR #22434: the proposal script, the generated action file, the runbook, the
  two deploy scripts, and the tests.
- The two deployed implementations, `0x56438dC221456De95fBFAe0161AADF0384690882` on Ethereum and
  `0xdb627bfD79e81fE42138Eb875287F94FAd5BBc64` on Taiko.
- The source change they ship relative to the implementations they replace:
  [#22431](https://github.com/taikoxyz/taiko-mono/pull/22431),
  [#22436](https://github.com/taikoxyz/taiko-mono/pull/22436) and
  [#22439](https://github.com/taikoxyz/taiko-mono/pull/22439).
- Live state the proposal depends on: both Bridge proxies, the DAO controller, the
  DelegateController, the permissionless executor, both SignalService contracts, and the code in
  this repository that calls the Bridge.

Out of scope: Bridge code the three PRs do not touch (except where the change alters how it is
reached), the vaults, the Merkle proof library inside the SignalService, how relayers are
deployed, and the submission of the proposal in the DAO UI.

The lead auditor rebuilt and compared the bytecode, decoded the calldata, read live state, and ran
the tests, dry runs and simulations. The three review passes worked from the code, without the
lead auditor's conclusions: an adversarial review of the Bridge change, a replay of real claims
with a scan of pending messages, and a review of the live SignalService contracts, the callers in
this repository and the L2 self-upgrade. Tools: Foundry v1.4.2, the version CI pins, and Foundry
v1.10.1 for the Amsterdam runtime, against public RPC endpoints.

## Findings

| ID   | Severity      | Finding                                                                                                   |
| ---- | ------------- | --------------------------------------------------------------------------------------------------------- |
| L-01 | Low           | Third-party relayers send most vault claims with less gas than the new Bridge requires                    |
| L-02 | Low           | A message whose invocation budget does not fit in one transaction can only be processed by its owner      |
| I-01 | Informational | The Bridge's dependency on the SignalService rejecting the zero address is not stated in `ISignalService` |
| I-02 | Informational | Amsterdam behaviour is covered by tests on the deployed code, but the fork's rules are not final          |
| I-03 | Informational | The forwarding guarantee does not cover the owner path, which governance messages leave open to anyone    |
| I-04 | Informational | The action file's `Calldata` is the argument of `execute(bytes)`, not the transaction calldata            |

### L-01: third-party relayers send most vault claims with too little gas

After the upgrade, a relayed claim whose recipient has code reverts with
`B_INSUFFICIENT_INVOCATION_GAS` unless the transaction can forward the whole invocation budget.
Every claim transaction of November 2026 was replayed against both implementations
([Replay of real claims](#replay-of-real-claims)):

|                                                     | Ethereum | Taiko |
| --------------------------------------------------- | -------- | ----- |
| Vault-claim transactions                            | 35       | 10    |
| Revert on the new implementation at their gas limit | 19       | 7     |

One call to a contract on Taiko reverts as well. All 27 reverting transactions were sent by third
parties, and all succeed with more gas. A vault claim with a message gas limit of 1,315,360 needs
1.11 to 1.17 million transaction gas, and one with 1,515,360 needs 1.34 to 1.42 million. Today
both need 0.74 to 0.88 million.

| Sender                                               | Route                                                 | Chain    | Reverting / vault claims |
| ---------------------------------------------------- | ----------------------------------------------------- | -------- | ------------------------ |
| `0x8d9a76eac915ce8c4d3105ab683e220ee3b41252`         | direct, always 1,000,000 gas                          | Taiko    | 7 / 7                    |
| `0x8d9a76eac915ce8c4d3105ab683e220ee3b41252`         | contract `0xea0ee3fa101322d2b298828f9315e3878a7619d6` | Ethereum | 6 / 12                   |
| `0x03efacbf82eef2e92843118f84ad4a96b06fca99`         | contract `0x274ebb1d9a56d19570f1e8e92ced4dec6c427e4a` | Ethereum | 5 / 6                    |
| `0xa9f6ab2dd0a8beddd01dd3628cf9f5720f0d8a04`         | direct                                                | Ethereum | 5 / 5                    |
| `0xd944470090d3ad83c1186a61412895d9f6415181`         | direct                                                | Ethereum | 3 / 3                    |
| `0x2606094dafd0ff89135a387ac726fdec482329de`         | direct                                                | Ethereum | 0 / 7                    |
| `0x0000001539d3a970c979ac67a8836a359ce4a1fc` (Taiko) | direct, message gas limit × 1.10                      | Ethereum | 0 / 2                    |
| `0x00006ca990540f6e30e3ef05f085a033ae67f214` (Taiko) | direct, message gas limit × 1.10                      | Taiko    | 0 / 3                    |

- **The runbook understates this.** It reports that "1 of 9 L1 and 4 of 12 L2 vault claims
  failed", at "gas limits of at least 1,515,360". Seven of the reverting L1 claims have a gas
  limit of 1,315,360. Eleven of the 19 go through relayer contracts, which a scan of direct calls
  to the Bridge does not see.
- **A revert can be swallowed.** The relayer contract `0xea0ee3fa…` catches the failure of one
  claim in a batch. Replayed on the new implementation, transaction
  `0xa8db13169ef2262e75bce2dcb5b31e1747ea6ba454eac39e26fa8801a163af5c` still succeeds: its Ether
  claim completes and its vault claim is left `NEW` without an error.
- **Impact.** No funds are at risk. A rejected relay reverts before the recipient is called and
  the message stays `NEW`, so its owner, or any relayer with enough gas, can claim it. Relayers
  that size gas from an estimate adapt once the estimate runs against the new Bridge, unless a
  contract in between swallows the revert; the ones with a fixed limit do not. None of the 390
  Ether claims tripped the check. The relayer in this
  repository passes under either of its rules: its padded limit, the message gas limit × 1.10 for
  a recipient with code, is above the minimum measured for every reverting claim, and
  `relayer-v0.14.0` adds a destination-chain estimate.

**Recommendation.** Replace the replay sentence in the runbook with the figures above. Send the
four operators the rule: the transaction must leave `budget × 64/63 + 4,100` gas at the check, on
top of the 0.6 to 0.75 million spent before it with a real proof, where the budget is the message
gas limit less `getMessageMinGasLimit(data.length)`. After execution, watch for vault claims that
stay `NEW` after a relayer transaction touched them, not only for reverted transactions.

### L-02: a message whose invocation budget does not fit in one transaction is owner-only

`_checkInvocationGas` (`Bridge.sol:760-789`) makes a relayer supply the whole invocation budget
before the call. Ethereum and Taiko both cap a transaction at 16,777,216 gas (EIP-7825), so a
budget beyond the cap's reach can never be relayed; only `destOwner` can process such a message.
The implementation live today lets a relayer settle it while forwarding what fits: on a fork, a
message with a 16,500,000 budget was settled with the recipient handed 16,204,790 gas.

- **Measured ceiling.** The largest budget a relayer can satisfy is about 15.6 to 15.7 million gas
  with a real proof: 15,650,491 and 15,684,867 for two Ethereum vault claims and 15,614,016 for
  one on Taiko, derived from the minimum gas measured for each. If verification cost nothing it
  would be 16,192,330, measured at the cap through the real proxy with a mocked proof. The
  runbook's "16,200,000 to 16,450,000" leaves out the 1/64 that the proxy's own `delegatecall`
  keeps and the cost of verifying a real proof. The message gas limit that still relays is about
  16.4 to 16.5 million for a vault claim, not "roughly 17,000,000".
- **Exposure today: none.** All 51,567 messages the two Bridges have ever sent were enumerated;
  the ids are contiguous, so the set is complete. Of the 4,286 that are still `NEW` or
  `RETRIABLE`, none loses its relayer path, and the largest pending budget to a recipient with
  code is 2,400,512. Only two messages ever had a budget above 10 million, both 25,000,000-gas
  governance messages, and both are `DONE`.
- **Impact.** The sender chooses the gas limit, so no third party can cause this. Funds are stuck
  only if the budget is above the ceiling and `destOwner` is a contract that cannot call
  `processMessage`; recall is disabled on both chains.

**Recommendation.** Correct the two figures in the runbook. Keep governance messages well below
15 million gas. In a later release, consider rejecting unrelayable budgets in `sendMessage`.

### I-01: the dependency on the SignalService rejecting the zero address is undocumented

`_isSignalReceived` (`Bridge.sol:683-705`) treats a signal as received only if
`verifySignalReceived(chainId, address(0), signal, "")` reverts. Both live SignalService builds
revert on it before reading anything else. The requirement appears in a Bridge comment and in the
runbook, but not in `ISignalService`, which is what the author of a future SignalService reads.

The control call detects one failure: a signal service whose code does not run, for example a
proxy or fork router pointed at an address without code. It does not detect an implementation
that runs, skips verification and still rejects the zero address; a test shows such an
implementation is accepted. That is the same trust the Bridge placed in `proveSignalReceived`
before, so it is not a regression.

**Recommendation.** State in the `ISignalService` NatSpec that `verifySignalReceived` must revert
for the zero address, and keep the zero-address call in the checklist for every future
SignalService upgrade.

### I-02: Amsterdam is covered on the deployed code, under rules that are not final

The CI job that tests the Bridge under Amsterdam compiles with solc 0.8.39 for the `amsterdam`
target, so it does not execute the bytecode that was deployed (solc 0.8.30, `osaka`). This audit
closed that gap with Foundry v1.10.1 and `--hardfork amsterdam`:

- A solc 0.8.30 / `osaka` build whose executable code is identical to the deployed
  implementations (only the 32-byte metadata hash differs) passes all 14 Bridge gas tests.
- The three fork rehearsals, which use the deployed contracts themselves, pass.
- Ten older Bridge tests fail under that runtime, all because their fixtures are sized for Osaka
  gas. In three, the test recipient needs more than the 194,000 gas its message budgets once
  state creation is repriced, runs out of gas, and the message becomes `RETRIABLE`. In seven, a
  wallet that writes six new storage slots on receive exceeds the 135,000 gas the Bridge gives a
  payout, as the fixture's own comment predicts. The Bridge behaved as designed in all ten.

Two limits remain. EIP-8037 and EIP-8038 can still change, and the result holds for Foundry
v1.10.1's reading of them. And the upgrade fixes the Bridge's own accounting, not what recipients
need: a message sent with a gas limit sized for Osaka and processed after Amsterdam can run out
of gas in the recipient and land in `RETRIABLE`, where anyone can retry it.

**Recommendation.** As the runbook already says, re-measure claims and the default message gas
limits before Amsterdam. Hoodi runs this bytecode and is the place to do it once Hoodi activates
the fork.

### I-03: the forwarding guarantee does not cover the owner path

The check applies to relayers only. `destOwner` and `retryMessage` forward whatever gas is left,
as before. Governance messages name the permissionless executor
`0x4EBeC8a624ac6f01Bb6C7F13947E6Af3727319CA` as `destOwner`, and that contract forwards any
caller's call, so anyone can take the owner path for them.

Because a call keeps only 1/64 of its gas, this matters only for a heavy batch: a test with a
batch needing 3,000,000 gas was pushed into `RETRIABLE` with 2,500,000. Anyone can then retry it,
and with recall disabled it can never become `FAILED`. Proposal0027's own batch uses 27,480 gas
and cannot be starved: a sweep of every 2,000 gas from 30,000 to 400,000 through the executor,
and every 50,000 from 100,000 to 6,000,000 as a relayer, either reverted or completed the upgrade.

This behaviour predates the proposal. The executor also cannot receive Ether, so a governance
message must keep `fee` and `value` at zero, as this one does.

**Recommendation.** None for this proposal. Deliver future heavy batches promptly with ample gas.

### I-04: the action file's `Calldata` is not the transaction calldata

`Proposal0027.action.md` holds the argument of `MainnetDAOController.execute(bytes)`, as for
earlier proposals. Pasted into a raw-calldata field as is, it would call the controller without a
selector and revert at execution. The DAO action must be:

| Field | Value                                                                                    |
| ----- | ---------------------------------------------------------------------------------------- |
| To    | `0x75Ba76403b13b26AD1beC70D6eE937314eeaCD0a`                                             |
| Value | `0`                                                                                      |
| Data  | `execute(bytes)` applied to the committed calldata: 1,380 bytes, selector `0x09c5eabe`   |
| Hash  | `keccak256(data)` = `0x5e5cda731bfd39ea1b67049213dbebb4351f7ac78e6ff0be55cf8302c264e9f9` |

**Recommendation.** After the proposal is created, compare the hash of its action data with the
value above before approving.

## Evidence

### Payload

The calldata in `Proposal0027.action.md` (1,312 bytes) was decoded by hand, without the
repository's tooling:

| #   | Target                                                 | Call                                                    |
| --- | ------------------------------------------------------ | ------------------------------------------------------- |
| 1   | L1 Bridge `0xd60247c6848B7Ca29eDdF63AA924E53dB6Ddd8EC` | `upgradeTo(0x56438dC221456De95fBFAe0161AADF0384690882)` |
| 2   | L1 Bridge                                              | `sendMessage(message)`                                  |

The message: `destChainId` 167000, `to` the DelegateController
`0xfA06E15B8b4c5BF3FC5d9cfD083d45c53Cbe8C7C`, `destOwner` the permissionless executor, `srcOwner`
the DAO controller, `gasLimit` 5,000,000, `fee` 0, `value` 0. Its 388 bytes of data are
`onMessageInvocation` with execution id 0 and one action:
`upgradeTo(0xdb627bfD79e81fE42138Eb875287F94FAd5BBc64)` on the L2 Bridge
`0x1670000000000000000000000000000000000001`.

- An `eth_call` of `execute(bytes)` from the DAO `0x9CDf589C941ee81D75F34d3755671d614f7cf261`
  on live state succeeds; from any other address it reverts with "Ownable: caller is not the
  owner".
- Six mutations each fail at least one unit test: an address digit and the gas limit in the action
  file, and the L2 implementation, the gas limit, the execution id and the L1 target in the
  proposal. A change to the action file alone is caught by exactly one test,
  `test_actionFileMatchesTheBuiltCalldata`.

### Implementations

Built with Foundry v1.4.2, `FOUNDRY_PROFILE=shared` (solc 0.8.30, 200 optimizer runs, `osaka`).

| Check                                                 | Ethereum                     | Taiko                        |
| ----------------------------------------------------- | ---------------------------- | ---------------------------- |
| Creation transaction input = build + constructor args | identical, 16,149 bytes      | identical, 16,149 bytes      |
| Runtime code outside the six immutables               | identical, 15,293 bytes      | identical, 15,293 bytes      |
| Immutables equal the live proxy's                     | yes (5 of 5)                 | yes (5 of 5)                 |
| `proxiableUUID()`                                     | ERC-1967 implementation slot | ERC-1967 implementation slot |
| Initializers locked (`_initialized` = 255), no owner  | yes                          | yes                          |
| Outgoing implementation = build of `3ef2366f6…`       | identical outside immutables | identical outside immutables |

- The build of `main` at the merge commit gives the same bytecode as `bd48a19f2…`.
- The two builds share one compiler, one set of settings and the same 26 source files, of which
  only `Bridge.sol` and `IBridge.sol` differ.
- Storage layout as reported by the compiler is identical (18 entries). The ABI gains one error,
  `B_INSUFFICIENT_INVOCATION_GAS()`; all 39 function selectors and all events are unchanged.
- Code hashes: Ethereum
  `0x83bb2797a3706d7b497cb513181fef0238c51c2c4678e06c7a77f5ff484e9947`, Taiko
  `0x90671c7dacbe652e264ed3da936f3e658a665972cd4cba3ca309e18c2fad255e`.
- The Hoodi implementations named in the runbook match the same build outside the immutables,
  with `recallEnabled = true`.

### Code change

| Change                            | What was tried                                                                                                                                                           | Result                                                                                                                       |
| --------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------ | ---------------------------------------------------------------------------------------------------------------------------- |
| Forwarding check before the call  | Opcode traces on the deployed L1 runtime for 10 recipient kinds: contracts, EIP-7702 accounts with a cold delegate, funded and empty precompiles, with and without value | At the smallest passing gas every recipient received exactly its budget; one gas less reverts                                |
|                                   | Gas between the check's reading and the `CALL`                                                                                                                           | 94 instructions, 315 gas, against a reserve of 1,000; the same bytes in the L2 runtime. Tightest margin on Osaka: 1,085 gas  |
|                                   | 400 consecutive gas values around each boundary, coarse values to 6,000,000, and 1,500 fuzz runs                                                                         | No transaction succeeded while giving the recipient less than its budget                                                     |
| Status written before the payouts | A relayer and an owner that read state and call back while being paid                                                                                                    | They read the final status; every state-changing entry point is locked; a reverting payee rolls back status, value and quota |
| Relayer fee                       | 3,000 fuzz runs against a checked 256-bit model                                                                                                                          | Exact match. The removed cache refund was already zero: both live SignalService builds return 0 from `proveSignalReceived`   |
| Read-only signal check            | Real `eth_getProof` proofs, no mocks, with the new implementations installed on forks of both live proxies                                                               | Real proofs pass and the messages reach `DONE`; a proof with one byte changed reverts with `B_SIGNAL_NOT_RECEIVED`           |
| Zero-address control              | A SignalService implementation without code, and a fork router pointed at addresses without code, at every gas value in a sweep                                          | Never accepted; with a starved control call the transaction cannot finish                                                    |
|                                   | A paused SignalService; a SignalService address without code                                                                                                             | Both fail closed                                                                                                             |

`recallMessage` and `failMessage` stay disabled on both chains (`recallEnabled` is false), so the
change to `recallMessage` is unreachable on mainnet.

### Upgrade

| Check                                                        | Result                                                                                         |
| ------------------------------------------------------------ | ---------------------------------------------------------------------------------------------- |
| `MODE=l1dryrun` on live Ethereum state                       | `DryrunSucceeded()`, 104,040 gas; the message leaves through the new implementation            |
| `MODE=l2dryrun` on live Taiko state                          | `DryrunSucceeded()`, 25,531 gas                                                                |
| `Proposal0027.t.sol`                                         | 7 of 7 pass                                                                                    |
| `Proposal0027ForkTest` at L1 block 26,526,000, L2 14,687,000 | 3 of 3 pass, also without the local RPC cache                                                  |
| The L2 invocation in the rehearsal                           | 27,480 gas of the 4,186,688 available (5,000,000 less the 813,312 minimum for 388 bytes)       |
| State the outgoing L2 code touches after the swap            | Call context, reentrancy lock and message status sit in the same slots in both implementations |
| A probe placed inside the upgrade frame                      | Sees the new implementation, the same context, the lock held and the status still `NEW`        |
| A forced failure of the first attempt                        | The message is `RETRIABLE`, anyone can retry it to `DONE`, and it cannot become `FAILED`       |
| `test/shared` on the merged tree                             | 279 pass, 3 skipped, 0 fail                                                                    |

Live state: both proxies run the Proposal0025 implementations and are unpaused. The L1 Bridge is
owned by the DAO controller, the L2 Bridge by the DelegateController, which owns itself and
accepts only L2 Bridge messages from the DAO controller on chain 1. No ownership transfer is
pending on any of them.

### SignalService

The proposal does not change either SignalService, but the new Bridge calls a different function
on them.

|                        | Ethereum `0x9e0a24964e5397B566c1ed39258e21aB5E35C77C` | Taiko `0x1670000000000000000000000000000000000005` |
| ---------------------- | ----------------------------------------------------- | -------------------------------------------------- |
| Implementation         | `0x1A06832992785766a105838C95c1E13a0045AC85`          | `0x18B27428cce679DFf84D09D6b07DF1E9EBb6fE28`       |
| Executable code equals | build of `b7360869631942ad8b681f644e602d5812c58933`   | build of tag `taiko-alethia-protocol-v3.0.0`       |
| Owner                  | DAO controller                                        | DelegateController                                 |
| Received-signal cache  | namespaced by `VERSION` (1)                           | one flat mapping; this build has no `VERSION`      |

In both sources `verifySignalReceived` is `proveSignalReceived` without the cache write, and the
zero-address check is the first statement after the pause check.

- On 26 real claims (12 on Ethereum, 14 on Taiko), the two functions gave the same result in each
  of 18 cases: the original proof, corrupted proofs, a wrong app, chain id or signal, and an empty
  proof before and after the claim.
- The zero-address call reverted in all 480 calls made across chain ids, signals, proofs and
  pause states.
- Neither proxy is a fork router or has a fallback, and no transaction has ever called
  `proveSignalReceived` on either one directly.

### Replay of real claims

Every transaction that emitted `MessageProcessed` in November 2026 was replayed on a local fork at
its parent block, with the original sender, calldata, gas and fees: once against the
implementation live at the time, once against the new one. The set is complete: the messages that
left `NEW` during the month are exactly the ones collected.

|                                                          | Ethereum          | Taiko             |
| -------------------------------------------------------- | ----------------- | ----------------- |
| Transactions / messages                                  | 376 / 396         | 42 / 42           |
| Messages relayed / processed by their owner              | 332 / 64          | 42 / 0            |
| Old implementation: replay reproduces the receipt's logs | 370               | 42                |
| New implementation at the same gas: succeeds             | 357               | 34                |
| New implementation at the same gas: reverts              | 19                | 8                 |
| SignalService slots written, old / new                   | 1 per message / 0 | 1 per message / 0 |

- The six Ethereum replays that differ from their receipts differ in one QuotaManager word,
  because an earlier claim in the same block had used quota first. Gas used matches as well,
  except for a few gas in five of those six and for one EIP-7702 batch.
- Each of the 391 successes ends with the old implementation's final status and the same Ether and
  token transfers. The one exception is the batch described in L-01.
- All 27 reverts are `B_INSUFFICIENT_INVOCATION_GAS`, and each succeeds with more gas and ends in
  the old implementation's status.
- All 64 claims processed by their owner are unaffected.
- `numCacheOps` is 0 in every event, old and new, and the relayer's payout moves by exactly what
  the fee formula gives. `gasUsedInFeeCalc` rises by 1,224 to 1,231 for an Ether claim to an
  account without code on Ethereum, 1,441 to 1,447 on Taiko, and 1,592 to 1,811 for a recipient
  with code. Total gas used falls by about 20,900 per claim.
- Four older ERC721 and ERC1155 vault claims were replayed the same way: two pass and two need
  more gas.

Messages not yet processed, out of all 40,655 sent from Ethereum and 10,912 sent from Taiko:

| Still `NEW` or `RETRIABLE`                                            | L1 → L2 | L2 → L1 |
| --------------------------------------------------------------------- | ------- | ------- |
| `RETRIABLE`; `retryMessage` is unchanged                              | 4       | 5       |
| `NEW`, gas limit 0: owner-only before and after                       | 337     | 109     |
| `NEW`, recipient without code, or no call is made: unchanged          | 3,298   | 495     |
| `NEW`, recipient with code: the relayer must forward the whole budget | 1       | 37      |
| `NEW`, budget above the ceiling: relayer path lost                    | 0       | 0       |

The 38 messages in the fourth row need at most about 3 million transaction gas, and the padded
limit of the repository's relayer covers each of them.

### Hoodi

Both Hoodi Bridge proxies have run this build since 2026-11-29 (Hoodi L1 block 4,111,946, Taiko
Hoodi block 25,856,738). By the audit date it had processed four messages, and a fifth is the
governance message that installed it on Taiko Hoodi. All five were relayed and ended `DONE`:

| Chain       | Transaction                                                          | Message                                                |
| ----------- | -------------------------------------------------------------------- | ------------------------------------------------------ |
| Hoodi L1    | `0xc5bd01a28da7a61d32d1dbc9f5cf1cd358770bc5e24f7fa6078ddc7e56e91e57` | ERC20 vault claim, gas limit 1,515,360                 |
| Hoodi L1    | `0xca61e318ffef5924cac266da7129a6a292174c0e64b975b1edbe6adf41732de6` | 48,004 bytes to the identity precompile, budget 20,000 |
| Taiko Hoodi | `0x9fd9ae269e171bb6bbe46df6254902125c7b0acd1304ad47867421a5628a6547` | the governance message that upgraded the Bridge itself |
| Taiko Hoodi | `0xeed3edcec7d743c1fbff581c786d9e1e5ff5eb159e2a386d6d814f429f2ef0ba` | ERC20 vault claim, gas limit 1,515,360                 |
| Taiko Hoodi | `0x5cb23f5d2e104ff5bd1e251c97e3a310d212a8c719fc09abd2c1f7c02fc08698` | 48,004 bytes to the identity precompile, budget 20,000 |

Re-executing the four claims locally reproduces the gas used in each receipt and shows the same
sequence: the real proof verifies, the zero-address control reverts, the recipient is called, the
status is written, the relayer and then the owner are paid. An empty proof for the two precompile
messages is rejected today, which confirms that no cache entry was written.

Hoodi has not yet exercised an Ether claim to an account without code, a claim by the owner, a
relay rejected for insufficient gas, or a retry. Its Bridges also run with recall enabled.

## Runbook claims

| Claim in `Proposal0027.md`                                                        | Result                                                                                                               |
| --------------------------------------------------------------------------------- | -------------------------------------------------------------------------------------------------------------------- |
| Built from `bd48a19f2…`; a Foundry v1.4.2 build reproduces both creation codes    | Confirmed                                                                                                            |
| Equal to the Hoodi implementations with the immutables masked                     | Confirmed                                                                                                            |
| 2 top-level L1 actions and 1 L2 action; nothing else changes                      | Confirmed                                                                                                            |
| The expected values in the Verification block                                     | Confirmed, with `forge verify-bytecode` replaced by a direct comparison                                              |
| Storage unchanged; one new error in the ABI                                       | Confirmed                                                                                                            |
| 813,312 minimum, 4,186,688 available, 27,480 used                                 | Confirmed                                                                                                            |
| Call reserve of 4,100, 15,400 and 183,600 more for an unfunded precompile         | Confirmed in code; the measured need is 315 gas plus the `CALL` charge                                               |
| A later 5,000,000-gas governance message needs about 5,000,000 transaction gas    | Confirmed: about 5.0 million with a real proof                                                                       |
| `relayer-v0.14.0` contains #22432                                                 | Confirmed; whether mainnet relayers run it was not checked                                                           |
| 1 of 9 L1 and 4 of 12 L2 vault claims failed, at gas limits of at least 1,515,360 | Not reproduced: 19 of 35 and 7 of 10, from a gas limit of 1,315,360 (L-01)                                           |
| `gasUsedInFeeCalc` changes by about +1,700 on Osaka                               | +1,230 (Ethereum) or +1,445 (Taiko) for Ether to an account without code; +1,590 to +1,810 for a recipient with code |
| `gasUsedInFeeCalc` changes by about +1,900 on Amsterdam                           | Not measured                                                                                                         |
| A relayer can forward 16,200,000 to 16,450,000 gas                                | Overstated: about 15.6 to 15.7 million with a real proof (L-02)                                                      |
| Verified with an exact match on Etherscan and Taikoscan                           | Not relied on; the bytecode was rebuilt instead                                                                      |

## Before execution

The proposal executes at least 17 days after it is created. Re-check then:

1. The DAO action matches the table in I-04.
2. Both proxies still run the Proposal0025 implementations, are unpaused, and have the same owners.
3. The implementations' code hashes are the two values above.
4. Both SignalService proxies still point at the implementations above, or their replacements
   revert on the zero-address call.
5. `Proposal0027ForkTest` and both dry runs still pass.
6. The relayer operators in L-01 have the new gas rule.

After the L1 transaction, the L2 message has no fee, so someone must deliver it by hand, as for
Proposal0025. The equivalent delivery on Taiko Hoodi used 667,854 gas.

## Limits

- An AI model did this work. It can miss what a human auditor or formal verification would find.
- The Amsterdam results depend on Foundry v1.10.1 and on draft EIPs (I-02). The replay ran on
  Osaka only.
- The fork rehearsal in the repository mocks the peer Bridge's proof. Real proofs were covered by
  separate tests and by the replay, not by the rehearsal itself.
- Each replay runs alone at the top of a block, so it does not see earlier transactions of the
  same block. The three relayer contracts involved have no published source; their behaviour is
  inferred from the replays.
- The live L1 SignalService build reproduces in its executable code but not in its metadata hash.
- Calls to `proveSignalReceived` made from inside other contracts could not be enumerated.
- Explorer verification, relayer deployment and the DAO UI submission were not checked.

## Reproduce

```bash
cd packages/protocol   # Foundry v1.4.2, at bd48a19f2910c7ea1ba78feab857ed1c6abdcd61 or main

# Deployed bytecode equals the build.
CODE=$(FOUNDRY_PROFILE=shared forge inspect contracts/shared/bridge/Bridge.sol:Bridge bytecode)
ARGS=$(cast abi-encode "c(address,address,address,address,bool)" \
  0x8Efa01564425692d0a0838DC10E300BD310Cb43e 0x9e0a24964e5397B566c1ed39258e21aB5E35C77C \
  0xBaCb003f0B13CeAF09Eb9Baf5915A640BD4Bc6cC 0x9CBeE534B5D8a6280e01a14844Ee8aF350399C7F false)
[ "$(cast tx 0xb4217e503853d6d7ff68d231367ca135f28c7e57b376c148674821cb0baedb74 input \
  --rpc-url $L1_RPC)" = "${CODE}${ARGS#0x}" ] && echo "L1 matches"
ARGS=$(cast abi-encode "c(address,address,address,address,bool)" \
  0x2ea05A9CD06984Cf533a1829d8b0BE6289a43984 0x1670000000000000000000000000000000000005 \
  0x0000000000000000000000000000000000000000 0x0000000000000000000000000000000000000000 false)
[ "$(cast tx 0xf37271f852c7653ab47904d24d8feeb14d9eebdf42a3bd8792f5afb69d4245f0 input \
  --rpc-url $L2_RPC)" = "${CODE}${ARGS#0x}" ] && echo "L2 matches"

# Code hashes and the DAO action hash.
cast codehash 0x56438dC221456De95fBFAe0161AADF0384690882 --rpc-url $L1_RPC
cast codehash 0xdb627bfD79e81fE42138Eb875287F94FAd5BBc64 --rpc-url $L2_RPC
CALLDATA=$(grep -o '0x[0-9a-f]\{2000,\}' script/layer1/proposals/Proposal0027.action.md)
cast keccak $(cast calldata "execute(bytes)" $CALLDATA)

# The execution, simulated from the DAO.
cast call 0x75Ba76403b13b26AD1beC70D6eE937314eeaCD0a "execute(bytes)" $CALLDATA \
  --from 0x9CDf589C941ee81D75F34d3755671d614f7cf261 --rpc-url $L1_RPC

# Bridge gas tests on the deployed code under the Amsterdam runtime (Foundry v1.10.1).
FOUNDRY_PROFILE=shared FOUNDRY_GAS_LIMIT=300000000 FOUNDRY_BLOCK_GAS_LIMIT=300000000 \
  forge test --hardfork amsterdam \
  --match-path 'test/shared/bridge/Bridge2_{invocationGas,processMessagePayouts}.t.sol'
```

The unit tests, fork rehearsal and dry runs are run as the runbook's Verification section shows.
