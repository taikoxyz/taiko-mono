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

A fourth, **Proposal0030D**, upgrades both bridges to implementations built from the current
`Bridge.sol`, which hardens `processMessage` for relayed deliveries to the token vaults
([#22482](https://github.com/taikoxyz/taiko-mono/pull/22482)): a relayed delivery that fails while
its recipient vault is inside one of its own non-reentrant functions now reverts with
`B_RECIPIENT_LOCKED` and stays `NEW`, instead of being recorded `RETRIABLE` with the relayer paid.
The new implementations also re-enable recalls, so that a stuck L2 → L1 TAIKO withdrawal above the
TAIKO quota can be cancelled. Part D touches only the two bridge proxies, is independent of parts
A–C, and must execute after Proposal0027. See [Part D: Upgrade the Bridges](#part-d-upgrade-the-bridges).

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

## Part D: Upgrade the Bridges

Proposal0030D moves both bridge proxies to implementations built from the current `Bridge.sol`,
which carries the vault-lock check of [#22482](https://github.com/taikoxyz/taiko-mono/pull/22482).
That check is the reason for the upgrade. The other constructor arguments are the live ones, except
`recallEnabled`, which is `true` (see [Recalls](#recalls)).

| Chain    | Bridge proxy                                 | Implementation (Proposal0027 → Part D)                   | Deployed by             |
| -------- | -------------------------------------------- | -------------------------------------------------------- | ----------------------- |
| Ethereum | `0xd60247c6848B7Ca29eDdF63AA924E53dB6Ddd8EC` | `0x56438dC221456De95fBFAe0161AADF0384690882` → (pending) | `DeployProposal0030DL1` |
| Taiko    | `0x1670000000000000000000000000000000000001` | `0xdb627bfD79e81fE42138Eb875287F94FAd5BBc64` → (pending) | `DeployProposal0030DL2` |

Part D executes **2 L1 actions** (the L1 upgrade and the `sendMessage` `BuildProposal` appends)
and **1 L2 action**, the same shape as Proposal0027: a 1,312-byte Aragon payload, and a 388-byte
L2 message with a 5,000,000 gas limit, which gives a relayer an invocation budget of 4,186,688
gas. The L2 upgrade runs inside the bridge's own `processMessage` frame, which Proposal0024, 0025
and 0027 already do (see `Proposal0030D.s.sol`).

### Why upgrade the bridges

#22482 hardens `Bridge.processMessage` for relayed deliveries to the token vaults. When the
invocation fails and the caller is not the message's `destOwner`:

1. The bridge checks whether the recipient is the address its resolver holds for `erc20_vault`,
   `erc721_vault` or `erc1155_vault` on this chain.
2. Only if it is, the bridge asks the recipient whether it is inside one of its own non-reentrant
   functions: a staticcall to `inNonReentrant()`, which every `EssentialContract` exposes, with at
   most 30,000 gas, reading at most one word of the answer.
3. If the vault answers `true`, `processMessage` reverts with the new error `B_RECIPIENT_LOCKED`.

A failure in that state comes from the vault already running earlier in the same transaction, not
from the message, so nothing is recorded, nobody is paid, and the message stays `NEW` for a later
relay. The live implementations record it `RETRIABLE` and pay the relayer fee, and the message's
owner then has to complete it by hand. No funds were at risk; the effect was on delivery.

Everything else is unchanged. A failed relayed delivery to any other recipient, or to a vault that
is not locked or does not answer within the allowance, ends `RETRIABLE` with the relayer paid, and
anyone can retry it. The owner's own call and successful deliveries never run the check.

The check covers the mainnet vaults once Part D executes. At Ethereum block 26,575,965 and Taiko
block 14,986,863 both shared resolvers named the live vaults under the three names, and each vault
answered `inNonReentrant()`. `test_l1_upgradeRejectsRelayedDeliveryToALockedVault` and
`test_l2_upgradeRejectsRelayedDeliveryToALockedVault` relay, on each fork, a message that each
vault rejects. While the vault reports its lock held (mocked), the relay ends `RETRIABLE` with the
relayer paid before the upgrade, and reverts with `B_RECIPIENT_LOCKED` after it. With the vault
answering for itself, it ends `RETRIABLE` as before.

A failed relayed delivery costs its owner more gas, because the check is part of what the relayer
is paid for: about 11,300 gas when the recipient is not a vault (three resolver lookups), and 9,400
to 16,700 when it is a proxied vault that is not locked, as measured in #22482. Successful
deliveries and the owner's own call cost the same as before.

### Recalls

The implementations are built with `recallEnabled = true`, which turns `failMessage`,
`recallMessage` and the `FAILED` branch of `retryMessage` back on. Recalls are re-enabled to rescue
a stuck L2 → L1 TAIKO withdrawal larger than the `QuotaManager`'s TAIKO quota (10,000,000 per 24
hours). Its delivery on Ethereum always fails with `QM_OUT_OF_QUOTA`, so it parks `RETRIABLE`. With
recalls on, its owner fails it on Ethereum and recalls it on Taiko, which returns the tokens. A
recall needs both bridges enabled, which also restores recalls of L1 → L2 deposits, and makes the
messages stranded since Proposal0025 (#22156: 2 `FAILED`, 10 `RETRIABLE`) recallable.

Neither failing nor recalling debits the quota. The risk this accepts: the L1 quota does not bound
recalls of L1 → L2 deposits, so whoever could forge a Taiko failure proof could recall deposits that
were already delivered, up to L1 custody rather than one day's quota. `recallMessage` is
`whenNotPaused`, so the pauser (`admin.taiko.eth`) or the owner can stop it, and a `RECALLED` status
on Ethereum whose message is not `FAILED` on Taiko is worth an alert. The remaining fork tests
rehearse failing on Ethereum, recalling on Taiko, and the quota around both.

### Ordering with Proposal0027

At Ethereum block 26,575,965 and Taiko block 14,986,863 both proxies still ran the Proposal0025
implementations (`0xe6BF63dCc936063caD2300f32DaA67d9eE5c57b6`,
`0xF372Db3F06AcaB3347697866d2047a54D1BA8eB3`): Proposal0027 had not executed. **Part D must
execute after Proposal0027.** Proposal0027's implementations predate the vault-lock check and carry
`recallEnabled = false`, so if it executes after Part D it undoes both
(`test_l1_proposal0027AfterPartD_turnsRecallsOffAgain`).

Part D's `Bridge.sol` differs from Proposal0027's build (`bd48a19f`) by #22482 alone: since then,
the rest of the bridge's dependency tree has changed only in comments (`ISignalService.sol`,
`ICheckpointStore.sol`, `LibNames.sol`). If Proposal0027 is withdrawn instead, Part D ships its
changes and inherits its Before Execution steps (relayers on `v0.14.0`, empty-proof consumers).

### Users and relayers

- `B_RECIPIENT_LOCKED` is new in the bridge's ABI. It can only occur in a transaction that entered
  a vault before calling `processMessage`: the vault's lock is transient storage, empty at the
  start of every transaction and of every gas estimation.
- The relayer in this repository (`packages/relayer/processor/process_message.go`) and the bridge
  UI (`packages/bridge-ui/src/libs/bridge/Bridge.ts`) call `processMessage` directly from an
  account, so they cannot meet the new revert and need no change. A relayer that calls the bridge
  through a contract of its own must not enter a vault before it relays. The relayer's bindings and
  the UI's checked-in ABI do not list the new error yet.
- A relayer that sets a tight gas limit for a delivery that fails needs the extra gas above.
- The bridge UI reads `recallEnabled()` from the bridges
  (`packages/bridge-ui/src/libs/bridge/recall.ts`) and offers Release and "retry one final time"
  once they report `true`, provided the deployment leaves `PUBLIC_BRIDGE_RECALL_ENABLED` unset or
  `"true"`. Relayers do not call `failMessage` or `recallMessage`.

### Before Submitting Part D

1. **Deploy** the two implementations from a commit that includes #22482 (`fa17eaf0` or later).
   Each script first checks that the live proxy carries the four address immutables with recalls
   off, and afterwards that the new implementation carries them with `recallEnabled = true`:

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
   The diff must show the vault-lock check of #22482 (`_LOCK_PROBE_GAS_LIMIT`, the
   `B_RECIPIENT_LOCKED` branch in `processMessage`, `_isVaultLocked` and the error), comments, and
   the `recallEnabled` constructor argument, and nothing else.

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
