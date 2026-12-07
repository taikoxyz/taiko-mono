# PROPOSAL-0030: Upgrade Every Bridged Token to New Implementations

## Executive Summary

Proposal0030 moves every bridged-token proxy the Taiko vaults have deployed, 22 on Ethereum and
112 on Taiko, onto one new implementation per chain and token standard: `BridgedERC20V2`,
`BridgedERC721` and `BridgedERC1155`. Native USDC and bridged TAIKO on Taiko are excluded.

It is submitted as **three DAO proposals**, Proposal0030A, Proposal0030B and Proposal0030C. All
134 upgrades in one Aragon proposal would need about 20,000,000 gas in a single transaction,
over EIP-7825's 16,777,216 per-transaction cap (see [Gas](#gas)). The three parts upgrade
disjoint sets of proxies, carry unordered L2 messages (execution id 0), and can be created,
executed and relayed in any order.

A fourth, **Proposal0030D**, re-enables message recalls on both bridges, so that a user can
cancel an L2 → L1 withdrawal whose delivery failed. The bridge UI does not yet stop a user from
withdrawing more than a token's quota, and such a withdrawal stays locked mid-flight unless it can
be recalled. Recalls stay enabled until the UI's quota check is in production. Part D touches only
the two bridge proxies, is independent of parts A–C, and must execute after Proposal0027. See
[Part D: Re-enable Recalls](#part-d-re-enable-recalls), including
[why](#why-re-enable-recalls) and its [quota impact](#quota-impact).

| Part | Ethereum                                               | Taiko                                  | Aragon payload |
| ---- | ------------------------------------------------------ | -------------------------------------- | -------------: |
| A    | 13 BridgedERC20 (4 through `init2()`), 9 BridgedERC721 | 19 BridgedERC1155                      |       10,500 B |
| B    | —                                                      | 32 BridgedERC20 (15 through `init2()`) |        9,540 B |
| C    | —                                                      | 61 BridgedERC721                       |       14,596 B |

The six implementations are the ones Proposal0029 deployed and makes its vaults' beacons
(Ethereum block 26,540,199, Taiko block 14,771,640):

| Chain    | Contract         | Address                                      | Vault immutable                              |
| -------- | ---------------- | -------------------------------------------- | -------------------------------------------- |
| Ethereum | `BridgedERC20V2` | `0xA51B040b4E6eBB1c484131eF42589b26deCe74B9` | `0x996282cA11E5DEb6B5D122CC3B9A1FcAAD4415Ab` |
| Ethereum | `BridgedERC721`  | `0x94563F84f8B5Bb5d54695a4b875e64856b5e592A` | `0x0b470dd3A0e1C41228856Fb319649E7c08f419Aa` |
| Ethereum | `BridgedERC1155` | `0x10050d29cD19a7B18D0A34106965FAf318694ABF` | `0xaf145913EA4a56BE22E120ED9C24589659881702` |
| Taiko    | `BridgedERC20V2` | `0x9A871574295b07d00afDbC3c4cFe26D230fa7810` | `0x1670000000000000000000000000000000000002` |
| Taiko    | `BridgedERC721`  | `0xDC9c78a20B1ddBb206Aa7B4ce0aec77470f20CbB` | `0x1670000000000000000000000000000000000003` |
| Taiko    | `BridgedERC1155` | `0xA51B040b4E6eBB1c484131eF42589b26deCe74B9` | `0x1670000000000000000000000000000000000004` |

One deployer served both chains, so the same address can hold different contracts on Ethereum and
Taiko; always pair an address with its chain. `Proposal0030A/B/C.action.md` carry the calldata.

## Scope

`Proposal0030Tokens.sol` lists the proxies. They were enumerated from every `BridgedTokenDeployed`
event the six vaults have emitted, cross-checked against every contract the vaults have created
(internal `create` transactions; the only extra entry, an L1 ERC20Vault create in tx
`0x2ff33689…cdcaa`, reverted), at Ethereum block 26,539,570 and Taiko block 14,767,909. Every one
is owned by the DAO controller (Ethereum) or the DelegateController (Taiko), with no pending
ownership transfer.

| Chain    | Standard | Proxies | Running today                                                                                                  |
| -------- | -------- | ------: | -------------------------------------------------------------------------------------------------------------- |
| Ethereum | ERC20    |       4 | `BridgedERC20` May 2024 `0x79BC0Aada00fcF6E7AB514Bfeb093b5Fae3653e3`, initializer version 1                    |
| Ethereum | ERC20    |       9 | `BridgedERC20V2` `0x65666141…A2e1` (7) and `0x9ccB9eBa…7c3b` (2), version 2                                    |
| Ethereum | ERC721   |       9 | `BridgedERC721` `0xC3310905…1Bf7` (8) and `0xD9c9dB75…bc4D` (1)                                                |
| Taiko    | ERC20    |      15 | `BridgedERC20` genesis predeploy `0x0167000000000000000000000000000000010096`, version 1                       |
| Taiko    | ERC20    |      17 | `BridgedERC20V2` `0x98161D67…47A8` (15) and `0xD6601cde…1431` (2), version 2                                   |
| Taiko    | ERC721   |      61 | `BridgedERC721` genesis predeploy `0x0167000000000000000000000000000000010097`                                 |
| Taiko    | ERC1155  |      19 | `BridgedERC1155` genesis predeploy `0x0167000000000000000000000000000000010098` (18) and `0x7dF8bfBf…830F` (1) |

Out of scope:

- **Taiko native USDC** `0x07d83526730c7438048D55A4fc0b850e2aaB6f0b`, a Circle `FiatTokenProxy`.
- **Taiko bridged TAIKO** `0xA9d23408b9bA935c230493c40C73824Df71A0975`, a `BridgedTaikoToken`
  proxy. Its storage layout (votes and checkpoints) is not `BridgedERC20V2`'s, so pointing it at a
  `BridgedERC20V2` implementation would corrupt it.
- **Bridged ERC1155 on Ethereum**: none exist. `BRIDGED_ERC1155_NEW_IMPL_L1` is declared only so
  the six implementations are deployed and reviewed together.
- **Tokens deployed after the snapshot.** See [Before Submission](#before-submission).

## What Changes

- **Implementations.** Each proxy's EIP-1967 slot moves to the new implementation of its
  standard. Nothing else is written, except by `init2()` below.
- **`init2()` for the 19 version-1 ERC20 proxies.** These run the 2024 `BridgedERC20`, which has
  no EIP-2612 `permit`. They upgrade through `upgradeToAndCall(impl, init2())`, which moves them
  to initializer version 2 and sets the EIP-712 domain to the token's name and version `"1"`, as
  `BridgedERC20V2.init` does for tokens deployed behind it. Without it, `permit` would sign
  against an empty name. These 19 tokens gain `permit`; this is a user-visible feature change.
  `init2()` reverts on a version-2 proxy, so a misfiled proxy fails the batch rather than being
  skipped.
- **Authorisation.** The legacy implementations resolve their vault through the legacy
  AddressManagers; the new ones authorise `mint` and `burn` through a vault immutable set to the
  vault proxy. After this proposal no bridged token reads an AddressManager.
- **Everything else** in the new implementations (pause handling, recipient checks, metadata) is
  what the reviewers approve in the codediffs below.

## Upgrade Safety

- **Ownership.** Each proxy is owned by the controller that executes its upgrade, so the calls
  are plain owner upgrades through the running implementation's `upgradeTo` /
  `upgradeToAndCall` (OpenZeppelin 4.9 UUPS), which checks the new implementation's
  `proxiableUUID`. A new implementation without code reverts the batch.
- **Storage.** The current contracts reserve slots 151–200 as `__gapFromOldAddressResolver`,
  where the legacy implementations kept their AddressManager, so the token state stays at the
  slots the legacy implementations use. Rather than relying on the layout files, this was checked
  on live state:
  - `Proposal0030Fork.t.sol` upgrades all 134 proxies and compares owner, pause flag, canonical
    token, name, symbol, and for ERC20 decimals, total supply and migration state, before and
    after. It checks the EIP-712 domain of every ERC20. During normal operation, it verifies that
    the vault and, for ERC20s, the owner can mint and burn, and that an unauthorized holder
    cannot burn.
  - A separate replay on anvil forks of both chains (Ethereum block 26,540,042, Taiko block
    14,770,753) sampled holders from each token's transfer events and compared 314 mapping reads
    before and after: ERC20 balances, ERC721 `ownerOf` and balances, ERC1155 balances and `uri`.
    No differences.
- **Atomicity.** Each part's L1 actions run in one DAO execution, and each L2 batch in one
  DelegateController invocation. If an L2 action reverts, or the invocation runs out of gas, the
  message stays `RETRIABLE` and no proxy in that batch moves. Anyone can retry it with
  `retryMessage`; the destination owner, reachable by anyone through `PERMISSIONLESS_EXECUTOR`, can
  retry with all remaining gas.
- **Independence.** No part reads state another part writes. Proposal0029 (open), which
  registers new `bridged_erc20` templates, does not interact with this proposal. If it executes
  first, its `BridgedERC20V2` implementations could serve as this proposal's ERC20 ones.

## Gas

Both chains run Osaka, so every transaction is capped at 16,777,216 gas (EIP-7825).

### Ethereum: the Aragon flow

The Standard Multisig stores a proposal's actions in `createProposal`. `Multisig.execute` reads
them back and creates the Optimistic Token Voting proposal, which stores them again, in one
transaction; after the veto period, the plugin's `execute` reads them and has the DAO call the DAO
controller. Each part's three transactions were replayed on an anvil fork of Ethereum at block
26,539,982 (`--hardfork osaka`), with the Security Council's real accounts and the real plugins:

| Part |  Payload | `createProposal` | `Multisig.execute` | Plugin `execute` | Largest / cap |
| ---- | -------: | ---------------: | -----------------: | ---------------: | ------------: |
| A    | 10,500 B |        6,260,384 |          6,942,936 |        1,950,855 |           41% |
| B    |  9,540 B |        5,276,870 |          5,904,741 |        1,303,728 |           35% |
| C    | 14,596 B |        8,000,067 |          8,944,963 |        1,876,343 |           53% |

`Multisig.execute` is the largest at about 600 gas per byte of payload. A single proposal
carrying all 134 upgrades would be about 33 KB, roughly 20,000,000 gas, which is why Proposal0030
is split. A council member who approves with `_tryExecution = true` pays the `Multisig.execute`
cost in the approving transaction; it still fits.

`Proposal0030.t.sol` pins each part's payload size and caps it at 15,000 bytes (about 9,200,000
gas at the measured rate). A change to the token lists that moves a payload fails that test, and
the Aragon flow must be measured again.

If Ethereum activates EIP-8037 (draft) before these transactions, every fresh storage slot also
costs about 98,000 state gas. State gas does not count against the per-transaction cap, so the
parts still fit it, but part C's `createProposal` and `Multisig.execute`, which each write about
300 non-zero words, would then cost on the order of 35,000,000 gas in total and need a
correspondingly high transaction gas limit. Measure again if that fork is scheduled.

### Taiko: the L2 messages

Each message's invocation receives its gas limit minus `Bridge.getMessageMinGasLimit(data
length)`. `Proposal0030Fork.t.sol` measured each batch with every proxy cold at Taiko block
14,770,690:

| Part | L2 actions | Message data |      Used | Budget (limit)         | Headroom |
| ---- | ---------: | -----------: | --------: | ---------------------- | -------: |
| A    |         19 |      4,420 B |   399,828 | 5,122,176 (6,000,000)  |    12.8× |
| B    |         32 |      8,772 B | 1,587,519 | 9,052,544 (10,000,000) |     5.7× |
| C    |         61 |     13,828 B | 1,241,070 | 4,971,648 (6,000,000)  |     4.0× |

Part B's limit is higher because its 15 `init2()` calls write 30 fresh slots, the one cost here
that rises sharply (to about 110,000 gas a slot) if Taiko adopts EIP-8037 before the message is
relayed. A relayer must provide the budget plus 1/63 and the proof verification, about
6,500,000 gas for parts A and C and 10,500,000 for part B, under the cap.

## Before Submission

1. **Deploy** the implementations. Each must be constructed with its own chain's vault proxy as
   the vault immutable (`erc20Vault`, `erc721Vault`, `erc1155Vault`); the fork tests check this.
   Verify them and record the six addresses in `Proposal0030Base.sol` with a codediff link each.
   Review every pair:
   `https://codediff.taiko.xyz/?addr=<old>&newimpl=<new>&chainid=<1|167000>` for each running
   implementation in [Scope](#scope).
2. **Re-enumerate.** A bridged token deployed after the snapshot is not covered by the current
   inventory. The L1 endpoint must serve logs back to the snapshot block.

   - [ ] After Proposal0029 executes on Ethereum and its vault upgrades succeed on Taiko, rescan
         the vaults on each chain through its activation block, inclusive. Add any missing legacy
         ERC-1967 proxies to the inventory before generating and submitting Proposal0030.

   ```bash
   L1_RPC="<l1 rpc>"
   L1_ACTIVATION_BLOCK="<Ethereum activation block>"
   L2_ACTIVATION_BLOCK="<Taiko activation block>"
   ERC20_DEPLOYED=0xb6b427556e8cb0ebf9175da4bc48c64c4f56e44cfaf8c3ab5ebf8e2ea1309079
   NFT_DEPLOYED=0x44977f2d30fe1e3aee2c1476f2f95aaacaf34e44b9359c403da01fcc93fd751b
   cast logs --from-block 26539571 --to-block "$L1_ACTIVATION_BLOCK" --address 0x996282cA11E5DEb6B5D122CC3B9A1FcAAD4415Ab $ERC20_DEPLOYED --rpc-url "$L1_RPC"
   cast logs --from-block 26539571 --to-block "$L1_ACTIVATION_BLOCK" --address 0x0b470dd3A0e1C41228856Fb319649E7c08f419Aa $NFT_DEPLOYED --rpc-url "$L1_RPC"
   cast logs --from-block 26539571 --to-block "$L1_ACTIVATION_BLOCK" --address 0xaf145913EA4a56BE22E120ED9C24589659881702 $NFT_DEPLOYED --rpc-url "$L1_RPC"
   cast logs --from-block 14767910 --to-block "$L2_ACTIVATION_BLOCK" --address 0x1670000000000000000000000000000000000002 $ERC20_DEPLOYED --rpc-url https://rpc.mainnet.taiko.xyz
   cast logs --from-block 14767910 --to-block "$L2_ACTIVATION_BLOCK" --address 0x1670000000000000000000000000000000000003 $NFT_DEPLOYED --rpc-url https://rpc.mainnet.taiko.xyz
   cast logs --from-block 14767910 --to-block "$L2_ACTIVATION_BLOCK" --address 0x1670000000000000000000000000000000000004 $NFT_DEPLOYED --rpc-url https://rpc.mainnet.taiko.xyz
   ```

   Add any missing legacy proxy to `Proposal0030Tokens.sol` (an ERC20's list follows its initializer
   version, `cast storage <proxy> 0`), then run the tests again.

3. **Generate** the three action files and run the checks:

   ```bash
   P=0030A pnpm proposal && P=0030B pnpm proposal && P=0030C pnpm proposal
   FOUNDRY_PROFILE=layer1 forge test --match-path "test/layer1/proposals/Proposal0030*.t.sol"
   L1_FORK_URL=<l1 rpc> L2_FORK_URL=https://rpc.mainnet.taiko.xyz \
     FOUNDRY_PROFILE=layer1 forge test --match-contract Proposal0030ForkTest -vv
   P=0030A pnpm proposal:dryrun:l1   # and l2; B and C have an L2 leg only
   ```

   `test_actionFilesMatchTheBuiltCalldata` stops skipping once the constants are set, and fails
   if an action file is stale.

## Execution

1. Create the three proposals on the Standard Multisig, each with the single action in its action
   file (to the DAO controller, `execute`, value 0).
2. After approval and the veto period, execute each through the Optimistic Token Voting plugin.
   Part A upgrades the Ethereum proxies in that transaction.
3. Relay each L2 message, or process it through `PERMISSIONLESS_EXECUTOR`, and confirm it is
   `DONE`: a reverted or out-of-gas invocation leaves it `RETRIABLE` without reverting
   `processMessage`.

## Verification

```bash
# Every listed proxy names its new implementation.
SLOT=0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc
cast storage <proxy> $SLOT --rpc-url <rpc>

# Every ERC20 is at initializer version 2 with an EIP-712 domain named after the token.
cast storage <erc20 proxy> 0 --rpc-url <rpc>
cast call <erc20 proxy> "eip712Domain()(bytes1,string,string,uint256,address,bytes32,uint256[])" --rpc-url <rpc>
```

## Part D: Re-enable Recalls

Proposal0025 built both bridges with `recallEnabled = false`, so no message can be failed or
recalled: a withdrawal whose delivery fails stays `RETRIABLE` until a retry succeeds. Proposal0030D
moves both bridge proxies to implementations built with `recallEnabled = true`, which turns
`failMessage`, `recallMessage` and the `FAILED` branch of `retryMessage` back on. No contract
source changes; the other four constructor arguments are the live ones.

Cancelling an L2 → L1 withdrawal takes both bridges:

1. On Ethereum, the message's `destOwner` fails the `RETRIABLE` message with `failMessage`, or with
   a final `retryMessage(_, true)` that fails again. The L1 bridge marks it `FAILED` and sends the
   failure signal.
2. On Taiko, anyone calls `recallMessage` with a proof of that signal. The L2 bridge refunds the
   Ether to `srcOwner`, and for a vault message the L2 vault returns or re-mints the tokens.

The flag gates both halves on each bridge, so enabling Ethereum alone would let a withdrawal be
failed but never recalled. Part D enables both, which also restores the opposite direction:
an L1 → L2 deposit can be failed on Taiko and recalled on Ethereum.

| Chain    | Bridge proxy                                 | Implementation (Proposal0027 → Part D)                   | Deployed by             |
| -------- | -------------------------------------------- | -------------------------------------------------------- | ----------------------- |
| Ethereum | `0xd60247c6848B7Ca29eDdF63AA924E53dB6Ddd8EC` | `0x56438dC221456De95fBFAe0161AADF0384690882` → (pending) | `DeployProposal0030DL1` |
| Taiko    | `0x1670000000000000000000000000000000000001` | `0xdb627bfD79e81fE42138Eb875287F94FAd5BBc64` → (pending) | `DeployProposal0030DL2` |

Part D executes **2 L1 actions** (the L1 upgrade and the `sendMessage` `BuildProposal` appends)
and **1 L2 action**, the same shape as Proposal0027: a 1,312-byte Aragon payload, and a 388-byte
L2 message with a 5,000,000 gas limit, which gives a relayer an invocation budget of 4,186,688
gas. The L2 upgrade runs inside the bridge's own `processMessage` frame, which Proposal0024, 0025
and 0027 already do (see `Proposal0030D.s.sol`).

### Why re-enable recalls

The bridge UI does not stop a user from withdrawing more than a token's quota allows. It reads the
`QuotaManager` only when the withdrawal is claimed on Ethereum, after the tokens have left the
user's wallet on Taiko. A withdrawal above a token's full quota can never be delivered:
`consumeQuota` reverts when the available quota is below the amount, and the available quota never
exceeds the full quota. TAIKO's quota, for example, is 10,000,000 per 24 hours, yet the UI lets a
user send a 20,000,000 TAIKO withdrawal. On Ethereum every attempt to deliver it fails with
`QM_OUT_OF_QUOTA` and the message parks `RETRIABLE`. With recalls disabled, the funds stay locked
mid-flight until governance raises the quota. With recalls enabled, the owner fails the withdrawal
on Ethereum and recalls it on Taiko, which returns the tokens.

This rescues token withdrawals. An Ether withdrawal above the Ether quota (250 ETH) reverts on
delivery and stays `NEW`, which `failMessage` does not accept, so it still needs the quota raised
(see [Quota impact](#quota-impact)).

[#22478](https://github.com/taikoxyz/taiko-mono/pull/22478) makes the bridge UI check the
destination quota when the amount is entered: it refuses an amount above the token's full quota
and warns when the amount is above what is available now. **Recalls stay enabled until that check
is in production.** Only then may a later proposal turn them off again, and nothing that sets
`recallEnabled = false` may execute after Part D before then. Proposal0027 would, which is why
Part D executes after it. The UI check does not cover withdrawals sent to the contracts directly or
through other frontends, which would lock again once recalls are off.

### Ordering with Proposal0027

At Ethereum block 26,575,057 and Taiko block 14,981,402 both proxies still ran the Proposal0025
implementations (`0xe6BF63dCc936063caD2300f32DaA67d9eE5c57b6`,
`0xF372Db3F06AcaB3347697866d2047a54D1BA8eB3`): Proposal0027 had not executed. **Part D must
execute after Proposal0027.** Proposal0027's implementations carry `recallEnabled = false`, so if
it executes after Part D it switches recalls off again
(`test_l1_proposal0027AfterPartD_turnsRecallsOffAgain`).

Part D's implementations are built from the same `Bridge.sol` as Proposal0027's: since
`bd48a19f`, the bridge's dependency tree has changed only in comments
(`ISignalService.sol`, `ICheckpointStore.sol`, `LibNames.sol`). If Proposal0027 is withdrawn
instead, Part D ships its changes and inherits its Before Execution steps (relayers on
`v0.14.0`, empty-proof consumers).

### Quota impact

Only Ethereum has a quota. The L1 bridge and ERC20 vault debit the `QuotaManager`
(`0xBaCb003f0B13CeAF09Eb9Baf5915A640BD4Bc6cC`), whose quota restores over 24 hours: 250 ETH,
250 WETH, 250,000 USDC, 250,000 USDT and 10,000,000 TAIKO. Taiko's bridge and vault have no quota
manager. Part D changes neither the quota configuration nor any quota code. It only makes three
paths reachable again, and none of them calls the quota manager: `failMessage`, the `FAILED`
branch of `retryMessage`, and `recallMessage` (Proposal0025 removed its debit and the vault's).

| L1 path                                                                    | Quota debited                                         |
| -------------------------------------------------------------------------- | ----------------------------------------------------- |
| `Bridge.processMessage`                                                    | the fee always; the value only if the message is DONE |
| `Bridge.retryMessage`, succeeding                                          | the value                                             |
| `ERC20Vault.onMessageInvocation`                                           | the token amount, inside the invocation               |
| `Bridge.failMessage`, `retryMessage` failing its last attempt (re-enabled) | nothing                                               |
| `Bridge.recallMessage`, `ERC20Vault.onMessageRecalled` (re-enabled)        | nothing                                               |

- **Cancelling an L2 → L1 withdrawal consumes no quota.** The value never leaves L1 custody: on
  Ethereum the message only changes status and sends the failure signal, and the refund happens on
  Taiko. Only a relayer fee paid when delivery was first attempted was debited, because that Ether
  did leave. `test_l1_upgradeEnablesFailingAWithdrawal` checks that `failMessage` leaves the Ether
  quota and the bridge balance unchanged, and that a delivery still debits its value.
- **Token withdrawals over the remaining quota can now be cancelled.** The vault debits the quota
  inside the invocation, so a token withdrawal over the remaining quota fails its invocation and
  parks `RETRIABLE`. Today it can only wait for the quota to refill, or, if it exceeds a full
  day's quota, for governance to raise it. After Part D its owner can fail it and recall it on
  Taiko. `test_l1_overQuotaWithdrawalCanBeCancelled` replays a TAIKO withdrawal one unit over the
  remaining quota: `RETRIABLE` with `QM_OUT_OF_QUOTA`, then `FAILED` on the final retry, with the
  quota and the vault's custody unchanged.
- **Ether withdrawals over the remaining quota cannot.** The bridge debits Ether after the
  invocation, outside it, so an Ether delivery over the remaining quota reverts `processMessage`
  with `QM_OUT_OF_QUOTA` and the message stays `NEW`. `failMessage` acts only on `RETRIABLE`
  messages, so such a withdrawal still waits for the quota.
- **Recalls cannot be used to grief the quota.** Proposal0025's defect was the quota debit in
  `recallMessage` and `onMessageRecalled`: lock on Ethereum, fail on Taiko, recall on Ethereum,
  and the shared quota shrank at no cost. Both debits are gone, so the cycle leaves the quota
  untouched (`test_l1_recallRefundsADepositWithoutDebitingTheQuota`).
- **The quota does not bound recalls. This is the risk Part D accepts.** Enabling both bridges
  re-enables recalls of L1 → L2 deposits on Ethereum. A recall releases Ether from the L1 bridge
  and tokens from the L1 vault on the strength of a failure signal proven from Taiko, and debits
  no quota. For a genuine failure that is the right accounting: the depositor gets back what the
  deposit locked on the same chain. But the quota is also the L1 bridge's circuit breaker against
  forged proofs, and Ethereum never learns that a deposit was delivered. Whoever could forge a
  Taiko failure proof (the June 2026 exploit forged signal proofs) could recall deposits that were
  already delivered, at a rate the quota does not limit. Recalling their own deposits gives them
  profit; recalling anyone's pays the original depositors and drains custody. The exposure is
  bounded by past deposits, that is by L1 custody (at block 26,575,057: 824 ETH in the bridge;
  137.8M TAIKO, 202,230 USDC, 33,605 USDT and 20.7 WETH in the vault), rather than by one day's
  quota. Deliveries forged with the same capability stay capped by the quota. On Taiko nothing
  changes: it has no quota, so forged proofs there were already unbounded for deliveries.

Without code changes, the exposure can be watched and stopped. `recallMessage` is
`whenNotPaused`, so `admin.taiko.eth` (the pauser) or the owner can pause the L1 bridge. A
`MessageStatusChanged(msgHash, RECALLED)` on Ethereum whose message is not `FAILED` on Taiko can
only come from a forged proof and is worth an alert. Capping recalls in code would take a recall quota
separate from the withdrawal quota, so that a forged recall is bounded without reopening the
griefing.

### Messages stranded since Proposal0025

Proposal0025's census (#22156, 2026-09-22) found 2 messages stranded `FAILED` (neither carrying
Ether), which can be neither retried nor recalled, and 10 `RETRIABLE` ones (6 on Ethereum, 4 on
Taiko) that lost the fail-then-recall exit. After Part D the 2 can be recalled on their source
chains and the 10 can be failed and recalled. Re-run the census before submission.

### Users and relayers

The bridge UI reads `recallEnabled()` from the bridges (`packages/bridge-ui/src/libs/bridge/recall.ts`):
it offers Release once the source bridge reports `true`, and "retry one final time" once both
do. It follows the upgrade without a release, provided the deployment leaves
`PUBLIC_BRIDGE_RECALL_ENABLED` unset or `"true"`. Relayers do not call `failMessage` or
`recallMessage` and need no change.

### Before Submitting Part D

1. **Deploy** the two implementations. Each script first checks that the live proxy carries the
   four address immutables with recalls off, and afterwards that the new implementation carries
   them with `recallEnabled = true`:

   ```bash
   cd packages/protocol
   export ETHERSCAN_API_KEY=<key>
   PRIVATE_KEY=<deployer> FOUNDRY_PROFILE=layer1 forge script \
     script/layer1/mainnet/DeployProposal0030DL1.s.sol:DeployProposal0030DL1 \
     --rpc-url <L1_RPC> --broadcast --verify
   PRIVATE_KEY=<deployer> FOUNDRY_PROFILE=layer2 forge script \
     script/layer2/mainnet/DeployProposal0030DL2.s.sol:DeployProposal0030DL2 \
     --rpc-url https://rpc.mainnet.taiko.xyz --broadcast --verify
   ```

2. **Record** both addresses in `Proposal0030D.s.sol` (`BRIDGE_NEW_IMPL_L1`, `BRIDGE_NEW_IMPL_L2`)
   and as the `DEPLOYED_*` literals in `Proposal0030D.t.sol`. Add a codediff link to each constant
   and to the table above, against Proposal0027's implementations:
   `https://codediff.taiko.xyz/?addr=0x56438dC221456De95fBFAe0161AADF0384690882&newimpl=<new>&chainid=1`
   and
   `https://codediff.taiko.xyz/?addr=0xdb627bfD79e81fE42138Eb875287F94FAd5BBc64&newimpl=<new>&chainid=167000`.
   The diff must show only comments and the `recallEnabled` constructor argument.

3. **Generate** the action file and run the checks:

   ```bash
   P=0030D pnpm proposal
   FOUNDRY_PROFILE=layer1 forge test --match-path "test/layer1/proposals/Proposal0030D*.t.sol"
   L1_FORK_URL=<l1 rpc> L2_FORK_URL=https://rpc.mainnet.taiko.xyz \
     FOUNDRY_PROFILE=layer1 forge test --match-contract Proposal0030DForkTest -vv
   P=0030D pnpm proposal:dryrun:l1 && P=0030D pnpm proposal:dryrun:l2
   ```

   `test_codediffLinks_NameTheNewImplementations` and `test_actionFileMatchesTheBuiltCalldata`
   stop skipping once the constants are set. The fork rehearsal runs at the latest blocks; where
   Proposal0027 has not executed, it executes Proposal0027 first.

### Executing Part D

Submit and execute Part D only after Proposal0027 has executed on Ethereum and its L2 message is
`DONE` on Taiko. Then relay Part D's L2 message, or process it through `PERMISSIONLESS_EXECUTOR`,
and confirm it is `DONE`.

```bash
# Both bridges report recalls on and name the new implementations.
cast call 0xd60247c6848B7Ca29eDdF63AA924E53dB6Ddd8EC "recallEnabled()(bool)" --rpc-url <l1 rpc>
cast call 0x1670000000000000000000000000000000000001 "recallEnabled()(bool)" --rpc-url https://rpc.mainnet.taiko.xyz
cast implementation 0xd60247c6848B7Ca29eDdF63AA924E53dB6Ddd8EC --rpc-url <l1 rpc>
cast implementation 0x1670000000000000000000000000000000000001 --rpc-url https://rpc.mainnet.taiko.xyz
```
