# PROPOSAL-0030: Make Every Bridged Token Follow Its Vault

## Executive Summary

Proposal0030 points every bridged-token proxy the Taiko vaults deployed before Proposal0029, 22 on
Ethereum and 113 on Taiko, at a `BridgedTokenForwarder`: a small contract that runs the token on
whatever bridged-token implementation the token's vault names. From then on these tokens follow
their vault exactly as the beacon proxies the vaults deploy since Proposal0029 do. **One
`upgradeTo` on a vault proxy switches every bridged token of that vault, deployed before or
after**, and no later proposal has to touch the proxies one by one. Right after execution each
token runs the implementation Proposal0029 deployed for its chain and standard (`BridgedERC20V2`,
`BridgedERC721`, `BridgedERC1155`). Native USDC and bridged TAIKO on Taiko are excluded.

It is submitted as **three DAO proposals**, Proposal0030A, Proposal0030B and Proposal0030C. All
135 upgrades in one Aragon proposal would need about 20,000,000 gas in a single transaction,
over EIP-7825's 16,777,216 per-transaction cap (see [Gas](#gas)). The three parts upgrade
disjoint sets of proxies, carry unordered L2 messages (execution id 0), and can be created,
executed and relayed in any order. **Each of them must execute after Proposal0029**, which makes
the vaults beacons; a part that runs earlier reverts as a whole and can be executed again later
(see [Ordering with Proposal0029](#ordering-with-proposal0029)).

A fourth, **Proposal0030D**, upgrades both bridges to implementations built from the current
`Bridge.sol`, which hardens `processMessage` for relayed deliveries to the token vaults
([#22482](https://github.com/taikoxyz/taiko-mono/pull/22482)): a relayed delivery that fails while
its recipient vault is inside one of its own non-reentrant functions now reverts with
`B_RECIPIENT_LOCKED` and stays `NEW`, instead of being recorded `RETRIABLE` with the relayer paid.
The new implementations also re-enable recalls, so that a stuck L2 → L1 TAIKO withdrawal above the
TAIKO quota can be cancelled. Part D touches only the two bridge proxies and must execute after
Proposal0027. It upgrades none of the proxies of parts A–C, but their L2 messages should be `DONE`
before its L2 leg executes (see [Ordering with Part D](#ordering-with-part-d)). See
[Part D: Upgrade the Bridges](#part-d-upgrade-the-bridges).

| Part | Ethereum                                               | Taiko                                  | Aragon payload |
| ---- | ------------------------------------------------------ | -------------------------------------- | -------------: |
| A    | 13 BridgedERC20 (4 through `init2()`), 9 BridgedERC721 | 19 BridgedERC1155                      |       11,172 B |
| B    | —                                                      | 33 BridgedERC20 (15 through `init2()`) |        9,988 B |
| C    | —                                                      | 61 BridgedERC721                       |       14,820 B |

The six forwarders, one per vault, are not deployed yet (see [Before Submission](#before-submission)):

| Chain    | Forwarder for    | Address   | `beacon()`: the vault proxy                  |
| -------- | ---------------- | --------- | -------------------------------------------- |
| Ethereum | `BridgedERC20`   | (pending) | `0x996282cA11E5DEb6B5D122CC3B9A1FcAAD4415Ab` |
| Ethereum | `BridgedERC721`  | (pending) | `0x0b470dd3A0e1C41228856Fb319649E7c08f419Aa` |
| Ethereum | `BridgedERC1155` | (pending) | `0xaf145913EA4a56BE22E120ED9C24589659881702` |
| Taiko    | `BridgedERC20`   | (pending) | `0x1670000000000000000000000000000000000002` |
| Taiko    | `BridgedERC721`  | (pending) | `0x1670000000000000000000000000000000000003` |
| Taiko    | `BridgedERC1155` | (pending) | `0x1670000000000000000000000000000000000004` |

The implementations the tokens run once Proposal0029 and this proposal have executed are the ones
Proposal0029 deployed and its vaults name (Ethereum block 26,540,199, Taiko block 14,771,640):

| Chain    | Contract         | Address                                      | Named by vault                               |
| -------- | ---------------- | -------------------------------------------- | -------------------------------------------- |
| Ethereum | `BridgedERC20V2` | `0xA51B040b4E6eBB1c484131eF42589b26deCe74B9` | `0x996282cA11E5DEb6B5D122CC3B9A1FcAAD4415Ab` |
| Ethereum | `BridgedERC721`  | `0x94563F84f8B5Bb5d54695a4b875e64856b5e592A` | `0x0b470dd3A0e1C41228856Fb319649E7c08f419Aa` |
| Ethereum | `BridgedERC1155` | `0x10050d29cD19a7B18D0A34106965FAf318694ABF` | `0xaf145913EA4a56BE22E120ED9C24589659881702` |
| Taiko    | `BridgedERC20V2` | `0x9A871574295b07d00afDbC3c4cFe26D230fa7810` | `0x1670000000000000000000000000000000000002` |
| Taiko    | `BridgedERC721`  | `0xDC9c78a20B1ddBb206Aa7B4ce0aec77470f20CbB` | `0x1670000000000000000000000000000000000003` |
| Taiko    | `BridgedERC1155` | `0xA51B040b4E6eBB1c484131eF42589b26deCe74B9` | `0x1670000000000000000000000000000000000004` |

One deployer served both chains, so the same address can hold different contracts on Ethereum and
Taiko; always pair an address with its chain. `Proposal0030A/B/C.action.md` will carry the
calldata; they are generated once the forwarders are deployed.

## Scope

`Proposal0030Tokens.sol` lists the proxies. They were enumerated from every `BridgedTokenDeployed`
event the six vaults have emitted, cross-checked against every contract the vaults have created
(internal `create` transactions; the only extra entry, an L1 ERC20Vault create in tx
`0x2ff33689…cdcaa`, reverted), at Ethereum block 26,539,570 and Taiko block 14,767,909, and
rescanned through the blocks in which Proposal0029 took effect, Ethereum 26,677,009 and Taiko
15,595,306 (see [Before Submission](#before-submission)). Every one is owned by the DAO controller
(Ethereum) or the DelegateController (Taiko), with no pending ownership transfer.
`Proposal0030Fork.t.sol` repeats the cross-check at the latest block: it walks each vault's creation
nonces and fails if a vault has created a legacy proxy that is not listed.

| Chain    | Standard | Proxies | Running today                                                                                                  |
| -------- | -------- | ------: | -------------------------------------------------------------------------------------------------------------- |
| Ethereum | ERC20    |       4 | `BridgedERC20` May 2024 `0x79BC0Aada00fcF6E7AB514Bfeb093b5Fae3653e3`, initializer version 1                    |
| Ethereum | ERC20    |       9 | `BridgedERC20V2` `0x65666141…A2e1` (7) and `0x9ccB9eBa…7c3b` (2), version 2                                    |
| Ethereum | ERC721   |       9 | `BridgedERC721` `0xC3310905…1Bf7` (8) and `0xD9c9dB75…bc4D` (1)                                                |
| Taiko    | ERC20    |      15 | `BridgedERC20` genesis predeploy `0x0167000000000000000000000000000000010096`, version 1                       |
| Taiko    | ERC20    |      18 | `BridgedERC20V2` `0x98161D67…47A8` (15) and `0xD6601cde…1431` (3), version 2                                   |
| Taiko    | ERC721   |      61 | `BridgedERC721` genesis predeploy `0x0167000000000000000000000000000000010097`                                 |
| Taiko    | ERC1155  |      19 | `BridgedERC1155` genesis predeploy `0x0167000000000000000000000000000000010098` (18) and `0x7dF8bfBf…830F` (1) |

Out of scope:

- **Taiko native USDC** `0x07d83526730c7438048D55A4fc0b850e2aaB6f0b`, a Circle `FiatTokenProxy`.
- **Taiko bridged TAIKO** `0xA9d23408b9bA935c230493c40C73824Df71A0975`, a `BridgedTaikoToken`
  proxy. Its storage layout (votes and checkpoints) is not `BridgedERC20V2`'s, so running it on
  the ERC20Vault's implementation would corrupt it.
- **Bridged ERC1155 on Ethereum**: none exist. `BRIDGED_ERC1155_FORWARDER_L1` is declared only so
  the six forwarders are deployed and reviewed together.
- **Tokens the vaults deploy after Proposal0029.** They are beacon proxies of their vault and
  already follow it.

## How the Forwarder Works

A bridged token deployed before Proposal0029 is an ERC-1967 proxy: its code cannot change, and it
delegates every call to the address in its own implementation slot. That is why these tokens had
to be upgraded one at a time. Since Proposal0029 a vault is a beacon: `vault.implementation()`
returns the bridged-token implementation, a constant of the vault's own implementation, and the
tokens the vault deploys are beacon proxies that ask it on every call.

`BridgedTokenForwarder` (`contracts/shared/vault/BridgedTokenForwarder.sol`) gives the old proxies
the same behaviour. It is installed as a proxy's implementation. For every call it asks its
beacon, the vault, for the implementation and delegates the call on. The call still runs in the
token's storage, with the original caller and value, so to holders, the vault and integrators the
token behaves like any other proxy of that implementation.

The diagrams use the Taiko ERC20 tokens as the example; the picture is the same for each of the
six vaults. `══▶` is a delegatecall (the code on the right runs in the storage of the token on
the left), `··▶` a read-only call asking which implementation to use, and `[…]` what a proxy
stores.

Before Proposal0030 (Proposal0029 changes nothing for the old tokens):

```text
old token A  ERC1967Proxy [impl = 0x0167…0096] ══▶ BridgedERC20    (2024 build)
old token B  ERC1967Proxy [impl = 0x9816…47A8] ══▶ BridgedERC20V2  (older build)
old token C  ERC1967Proxy [impl = 0xD660…1431] ══▶ BridgedERC20V2  (older build)
             └ each proxy stores its own implementation: one upgrade per token, 135 today

new token N  BeaconProxy  [beacon = vault] ··▶ vault.implementation() ─┐
             (deployed by the vault after Proposal0029)                └══▶ BridgedERC20V2
```

After Proposal0030:

```text
old token A ─┐
old token B ─┼ ERC1967Proxy [impl = forwarder] ══▶ BridgedTokenForwarder ─┐
old token C ─┘                                     (one per vault,        │
                                                    beacon = vault)       ├··▶ vault.implementation()
                                                                          │         │
new token N ── BeaconProxy  [beacon = vault] ─────────────────────────────┘         ▼
                                                                          ══▶ BridgedERC20V2
                                                                              (whatever the vault names)

vault        ERC1967Proxy [impl = vault implementation] ══▶ ERC20Vault implementation
                                                             immutable implementation = BridgedERC20V2
```

- **One forwarder per vault.** It holds no state, has no owner and cannot be upgraded. Its only
  parameter, the vault, is fixed at deployment.
- **Upgrading all tokens of a vault** is upgrading the vault proxy to a vault implementation that
  names the new token implementation: one action per vault, the shape of Proposal0029.
- **Taking one token off the vault's implementation.** The forwarder answers `upgradeTo` and
  `upgradeToAndCall` itself, for the token's owner only. The owner can point a single token at
  another implementation, or at another forwarder, and back. The forwarder reads the owner from
  the token's storage and does not ask the vault, so this works even if the vault stops answering.
- **Refusing to run on nothing.** If the vault names an address without code, every forwarded
  call reverts instead of succeeding without effect. The forwarder itself cannot be used as a
  token: called directly, it reverts.

## What Changes

- **Implementation slots.** Each proxy's EIP-1967 implementation slot moves to the forwarder of
  its vault. Nothing else is written, except by `init2()` below.
- **Implementations.** Through the forwarder, each token runs the implementation its vault names:
  the six in the table above. This is the same code the earlier draft of this proposal upgraded
  the proxies to directly.
- **`init2()` for the 19 version-1 ERC20 proxies.** These run the 2024 `BridgedERC20`, which has
  no EIP-2612 `permit`. They upgrade through `upgradeToAndCall(forwarder, init2())`; the forwarder
  passes `init2()` on to `BridgedERC20V2`, which moves them to initializer version 2 and sets the
  EIP-712 domain to the token's name and version `"1"`, as `BridgedERC20V2.init` does for tokens
  deployed behind it. Without it, `permit` would sign against an empty name. These 19 tokens gain
  `permit`; this is a user-visible feature change. `init2()` reverts on a version-2 proxy, so a
  version-2 proxy filed among the version-1 ones fails the batch. The opposite mistake is not
  caught on chain: a version-1 proxy filed among the version-2 ones would move without `init2()`
  and sign `permit` against an empty name until someone calls `init2()` on it, which anyone can.
  The fork test checks the initializer version and the EIP-712 domain of every ERC20 after the
  batches. A vault upgrade runs no per-token initializer, so this is the step that brings every
  ERC20 to the storage later implementations can assume.
- **Authorisation.** The legacy implementations resolve their vault through the legacy
  AddressManagers; the new ones authorise `mint` and `burn` through a vault immutable set to the
  vault proxy. After this proposal no bridged token reads an AddressManager.
- **Everything else** in the new implementations (pause handling, recipient checks, metadata) is
  what the reviewers approve in the codediffs below.

What integrators and operators will notice:

- **Gas.** Every call to one of these tokens makes one more delegatecall and one call to the
  vault. `Proposal0030Fork.t.sol` measures a transfer of a live Taiko ERC20 at block 15,595,807:
  33,879 gas behind the forwarder against 22,588 for the same implementation without it when
  every account is cold, and 5,779 against 3,988 when they are warm, so 11,291 and 1,791 gas
  more. A token the vault deploys as a beacon proxy pays most of that as well, 30,670 and 5,070
  gas for the same transfer, because it asks the vault too.
- **Explorers.** A block explorer reads the EIP-1967 slot and will show the forwarder as each
  token's implementation, with the forwarder's five functions under "Read/Write as Proxy". The
  token's ABI is the one of `vault.implementation()`. `impl()` on a token returns the forwarder.
- **Per-token upgrades.** `upgradeTo` and `upgradeToAndCall` on a token are now the forwarder's.
  They are still owner-only and still require a UUPS implementation.

Three rules for every later vault and bridged-token implementation, which the forwarder relies on:

1. `OwnableUpgradeable._owner` stays at storage slot 51, where every bridged token has had it
   since genesis (see the `*_Layout.sol` files). The forwarder authorizes a per-token upgrade by
   reading that slot, so an implementation that kept anything else there would give the upgrade,
   and with it the token, to whichever address that value names. Check this on the layout file
   of every new implementation before a vault names it.
2. No function shares a selector with the forwarder's `beacon()`, `checkBeacon(address)`,
   `proxiableUUID()`, `upgradeTo(address)` or `upgradeToAndCall(address,bytes)`; such a function
   would be unreachable through a forwarded token.
3. No vault names a forwarder as its token implementation. A forwarder refuses to run itself,
   but it cannot tell another forwarder from a token implementation, and the vault's
   constructor accepts one because it answers `proxiableUUID()`. Tokens of such a vault would
   run whatever the other forwarder's vault names, with that vault as the one allowed to mint,
   or fail on every call if two forwarders end up naming each other. The unit tests pin these
   cases as known limitations; reviewers of a vault upgrade check the token implementation it
   names.

## Upgrade Safety

- **Ownership.** Each proxy is owned by the controller that executes its upgrade, so the calls
  are plain owner upgrades through the running implementation's `upgradeTo` /
  `upgradeToAndCall` (OpenZeppelin 4.9 UUPS), which checks the forwarder's `proxiableUUID`.
- **Storage.** The forwarder declares no storage. The implementations reserve slots 151–200 as
  `__gapFromOldAddressResolver`, where the legacy implementations kept their AddressManager, so
  the token state stays at the slots the legacy implementations use. Rather than relying on the
  layout files, this was checked on live state:
  - `Proposal0030Fork.t.sol` executes all three parts on forks of both chains and, for each of
    the 135 proxies, compares owner, pause flag, canonical token, name, symbol, and for ERC20
    decimals, total supply and migration state, before and after. It records every storage write
    of each batch and fails on any write to a proxy other than its implementation slot and, for
    the version-1 ERC20s, what `init2()` sets. It checks the EIP-712 domain of every ERC20, that
    the vault and, for ERC20s, the owner can mint and burn, and that an unauthorized holder cannot.
  - The same test then upgrades each vault once, to an implementation naming a marked token
    implementation, and checks that every legacy token of that vault and a token the vault deploys
    afterwards all answer as the marked implementation.
  - `test/shared/vault/BridgedTokenForwarder*.t.sol` covers the forwarder itself for all three
    standards against the real vaults and tokens.
- **Atomicity.** Each part's L1 actions run in one DAO execution, and each L2 batch in one
  DelegateController invocation. If an L2 action reverts, or the invocation runs out of gas, the
  message stays `RETRIABLE` and no proxy in that batch moves. Anyone can retry it with
  `retryMessage`; the destination owner, reachable by anyone through `PERMISSIONLESS_EXECUTOR`, can
  retry with all remaining gas. This is how the Taiko bridge behaves today, with recalls
  disabled. See [Ordering with Part D](#ordering-with-part-d) for what changes once they are on.
- **Trust.** No new party is trusted. The controller that owns a token also owns its vault; it
  could already replace each token's implementation, and now does so through the vault. A token
  whose ownership is later transferred still follows the vault until its new owner calls
  `upgradeTo`. What is new is the forwarder's code: every token runs through it, and anyone can
  deploy one, so the six recorded addresses must hold exactly the code in this repository. The
  fork test compares each recorded forwarder's code, byte for byte, with this repository's
  `BridgedTokenForwarder` built for the same vault (see [Before Submission](#before-submission)).
- **If the vault's implementation is ever broken**, the tokens behind forwarders stop working
  together with the vault's beacon proxies, and recover together with the next vault upgrade.
  The owner can also move a token off the forwarder at any time (see
  [After Execution](#after-execution)).

### Ordering with Proposal0029

A forwarder can run a token only once its vault answers `implementation()`, which the vaults do
from Proposal0029 on. A proxy pointed at a forwarder before that would revert on every call until
the vault upgrade lands. Each batch therefore begins with one call for every forwarder it
installs: `checkBeacon(vault)` on the forwarder, with the vault whose tokens the batch moves
there.

| Batch            | First actions                                                                                        |
| ---------------- | ---------------------------------------------------------------------------------------------------- |
| Part A, Ethereum | `checkBeacon(ERC20Vault)` on the ERC20 forwarder, `checkBeacon(ERC721Vault)` on the ERC721 forwarder |
| Part A, Taiko    | `checkBeacon(ERC1155Vault)` on the ERC1155 forwarder                                                 |
| Part B, Taiko    | `checkBeacon(ERC20Vault)` on the ERC20 forwarder                                                     |
| Part C, Taiko    | `checkBeacon(ERC721Vault)` on the ERC721 forwarder                                                   |

The call changes nothing. It reverts, and with it the whole batch, in three cases:

- **The forwarder follows another vault.** If two forwarder addresses were swapped in
  `Proposal0030Base.sol`, part C would otherwise move all 61 ERC721 proxies onto ERC1155 logic.
- **The vault is not a beacon yet**, because Proposal0029 has not executed on that chain.
- **The vault names an address without code.**

What a reverted batch leaves behind depends on why it reverted. No proxy has moved in either
case.

**The vault was not ready**: Proposal0029 had not executed on that chain, or the vault named an
address without code. Nothing has to change in the proposal:

- On Ethereum, part A's DAO execution reverts, and the proposal stays executable.
- On Taiko, the message ends `RETRIABLE`. Retry it once Proposal0029's L2 message is `DONE`.

**A forwarder address is recorded under the wrong vault** (`BTF_BEACON_MISMATCH`). Waiting and
retrying cannot repair this: a forwarder's vault is immutable, and the address is part of the
calldata the proposal carries.

- On Ethereum, part A's DAO execution reverts every time. Correct `Proposal0030Base.sol` and
  submit part A as a new proposal.
- On Taiko, the message stays `RETRIABLE` and can never succeed: `retryMessage` accepts only the
  original message, whose hash covers its calldata. Correct `Proposal0030Base.sol` and send the
  batch again in a new proposal. If part A's Ethereum actions have executed by then, the new
  proposal carries only part A's L2 message: its Ethereum actions would revert at the first
  `init2()`, which cannot run twice. Record the hash of the superseded message next to that of
  its replacement: the superseded one stays `RETRIABLE` after the corrected batch has succeeded.

The check does not prove which implementation the vault names. That each vault names the
bridged-token implementation of its own standard, built for that vault, is what Proposal0029's
review establishes. `Proposal0030Fork.t.sol` asserts it again for the six vaults before it
rehearses the parts. For the ERC20 batches the 19 `init2()` calls are a second check: they revert
the batch if the ERC20Vault names an implementation without `init2()`.

`Proposal0030Fork.t.sol` rehearses these outcomes: the batches fail before Proposal0029, fail
with two forwarders swapped, and succeed after Proposal0029 with the forwarders in place.
At the blocks of the last rehearsal, Ethereum 26,677,107 and Taiko 15,595,807, Proposal0029 had
executed on both chains, so the rehearsal ran the parts against the live vaults, and the two tests
of the batches before Proposal0029 skipped. They last ran at Ethereum 26,612,227 and Taiko
15,205,460, where the rehearsal first executes Proposal0029's own batch on the fork, through the
real controllers.

### Ordering with Part D

Part D turns recalls on for both bridges. With recalls on, a message that is `RETRIABLE` on Taiko
can be marked `FAILED` by its destination owner, and `FAILED` is final: the batch could then only
be sent again with a new proposal. The governance messages name `PERMISSIONLESS_EXECUTOR` as
destination owner, which acts for any caller. **Relay the L2 messages of parts A, B and C until
they are `DONE` before Part D is executed on Ethereum.** That execution sends Part D's L2
message, which anyone can relay from then on, so the order can only be controlled before it.
[Executing Part D](#executing-part-d) lists the check. A part executed after Part D relies on
its message being delivered at the first attempt.

## Gas

Both chains run Osaka, so every transaction is capped at 16,777,216 gas (EIP-7825).

### Ethereum: the Aragon flow

The Standard Multisig stores a proposal's actions in `createProposal`. `Multisig.execute` reads
them back and creates the Optimistic Token Voting proposal, which stores them again, in one
transaction; after the veto period, the plugin's `execute` reads them and has the DAO call the DAO
controller.

Each part was replayed with its current payload on an anvil fork of Ethereum at block 26,677,358
(`--hardfork osaka`), through the real Standard Multisig and plugin. The agent of the Taiko Labs
seat created each proposal and approved it, two other seats approved it, and the plugin executed
it after the veto period. `DeployProposal0030ForwardersL1` deployed the Ethereum forwarders on the
fork. Every transaction was sent with a gas limit of 16,777,216, and all succeeded:

| Part |  Payload | `createProposal` | `Multisig.execute` | Last approval, `_tryExecution` | Plugin `execute` | Largest / cap |
| ---- | -------: | ---------------: | -----------------: | -----------------------------: | ---------------: | ------------: |
| A    | 11,172 B |        6,749,003 |          7,475,082 |                      7,525,060 |        2,049,398 |           45% |
| B    |  9,988 B |        5,609,910 |          6,264,279 |                      6,314,256 |        1,354,302 |           38% |
| C    | 14,820 B |        8,219,578 |          9,171,737 |                      9,221,716 |        1,901,831 |           55% |

An approval that does not execute costs 85,238 gas. A council member whose approval reaches the
threshold with `_tryExecution = true` pays for `Multisig.execute` in the same transaction, which
makes it the largest of each part. After the plugin's `execute`, part A's Ethereum proxies pointed
at the forwarders, and every part had sent its L2 message.

What the DAO controller itself uses for part A, the only part with Ethereum actions, is measured
with the forwarders by `Proposal0030Fork.t.sol`: 916,219 gas at Ethereum block 26,677,107 for
its two forwarder checks, 22 upgrades and the `sendMessage`.

`Multisig.execute` costs about 620 gas per byte of part C's payload, the largest. A single
proposal carrying all 135 upgrades would be about 33 KB, roughly 20,000,000 gas, which is why
Proposal0030 is split.

`Proposal0030.t.sol` pins each part's payload size and caps it at 15,000 bytes (about 9,300,000
gas at the measured rate). A change to the token lists that moves a payload fails that test, and
the Aragon flow must be measured again.

#### After Glamsterdam

Under [EIP-8037](https://eips.ethereum.org/EIPS/eip-8037), which Glamsterdam brings to Ethereum,
every fresh storage slot also costs 97,920 state gas. The same flow was replayed with
`--hardfork amsterdam` (anvil 1.11.0) at Ethereum block 26,683,600. An Osaka replay at that block
gives the same `Multisig.execute` and plugin `execute` figures as the table above, and
`createProposal` figures about 1% lower.

| Part | `createProposal` | `Multisig.execute` | Plugin `execute` |
| ---- | ---------------: | -----------------: | ---------------: |
| A    |       31,569,420 |         32,360,442 |        3,139,498 |
| B    |       25,856,987 |         26,576,299 |        1,536,642 |
| C    |       38,133,755 |         39,150,857 |        2,084,171 |

- **Plugin `execute`** still succeeds with a gas limit of 16,777,216. Proposals that are created
  and handed to the plugin before the fork can be executed after it.
- **`createProposal` and `Multisig.execute`** run out of gas with a limit of 16,777,216 and
  succeed with 59,000,000. EIP-7825's cap then covers execution gas only, so a transaction may set
  a higher limit, up to the block gas limit (60,000,000 at that block). The approval that reaches
  the threshold with `_tryExecution = true` pays for `Multisig.execute` and needs the higher limit
  too.
- **Deploying** an Ethereum forwarder costs 4,898,419 gas instead of 711,519, and Part D's
  Ethereum Bridge implementation 24,648,275 instead of 3,480,473.

### Taiko: the L2 messages

Each message's invocation receives its gas limit minus `Bridge.getMessageMinGasLimit(data
length)`. `Proposal0030Fork.t.sol` measures each batch as the DelegateController executes it,
forwarder check included, with every proxy cold at Taiko block 15,595,807:

| Part | L2 actions | Message data |      Used | Budget (limit)         | Headroom |
| ---- | ---------: | -----------: | --------: | ---------------------- | -------: |
| A    |         20 |      4,644 B |   413,060 | 5,118,592 (6,000,000)  |    12.4× |
| B    |         34 |      9,220 B | 1,642,007 | 9,045,376 (10,000,000) |     5.5× |
| C    |         62 |     14,052 B | 1,244,287 | 4,968,064 (6,000,000)  |     4.0× |

`Proposal0030.t.sol` fails if a budget stops covering twice the measured gas of its batch.

Part B's limit is higher because its 15 `init2()` calls write 30 fresh slots, the one cost here
that rises sharply (to about 110,000 gas a slot) if Taiko adopts EIP-8037 before the message is
relayed. A relayer must provide the budget plus 1/63 and the proof verification, about
6,500,000 gas for parts A and C and 10,500,000 for part B, under the cap.

## Before Submission

1. **Wait for Proposal0029** to execute on Ethereum and for its L2 message to be `DONE`. The
   forwarders can be deployed earlier, but the fork rehearsal and the dryruns below run against
   vaults that are beacons.
2. **Deploy** the six forwarders. The scripts check that the chain's resolver names the three
   vaults, deploy one forwarder for each, and check each forwarder's `beacon()` and
   `proxiableUUID()`. A forwarder has no owner and no state, so any account can deploy it:

   ```bash
   cd packages/protocol
   export ETHERSCAN_API_KEY=<key>
   FOUNDRY_PROFILE=layer1 forge script \
     script/layer1/mainnet/DeployProposal0030ForwardersL1.s.sol:DeployProposal0030ForwardersL1 \
     --rpc-url <L1_RPC> --private-key <deployer> --broadcast --verify
   FOUNDRY_PROFILE=layer2 forge script \
     script/layer2/mainnet/DeployProposal0030ForwardersL2.s.sol:DeployProposal0030ForwardersL2 \
     --rpc-url https://rpc.mainnet.taiko.xyz --private-key <deployer> --broadcast --verify
   ```

   Record the six addresses in `Proposal0030Base.sol` (`BRIDGED_*_FORWARDER_L1/L2`) and in the
   table above, each with a link to its verified source. For every forwarder, confirm
   `beacon()` returns the vault of its chain and standard: a forwarder recorded under the wrong
   standard would run tokens on another standard's implementation. Each batch checks this on
   chain before it moves a proxy. Once the constants are set, the fork tests also compare the
   code at each recorded address with this repository's `BridgedTokenForwarder` built for that
   vault. The compared code ends in the compiler's hash of the source text, so the comparison
   holds only for a forwarder built from exactly this source: deploy from the commit under
   review, and do not edit `BridgedTokenForwarder.sol` afterwards, not even a comment.

3. **Review** what the tokens will run: for each implementation in [Scope](#scope),
   `https://codediff.taiko.xyz/?addr=<running>&newimpl=<the vault's implementation>&chainid=<1|167000>`,
   where the new implementation is `cast call <vault> "implementation()(address)"`.
4. **Re-enumerate.** A bridged token deployed after the snapshot and before Proposal0029 is a
   legacy proxy that the snapshot inventory does not cover. The L1 endpoint must serve logs back
   to the snapshot block.

   - [x] Rescanned the vaults on each chain through the block in which Proposal0029 took effect
         there, inclusive: Ethereum 26,677,009 and Taiko 15,595,306. One proxy was missing and
         is now listed: TBCD `0x573DE408BF57511dF1c15A53e29C81d6e9232BE5`, which the Taiko
         ERC20Vault deployed at block 15,543,246 on `BridgedERC20V2` `0xD6601cde…1431` at
         initializer version 2, so part B moves it with `upgradeTo`. Tokens deployed after those
         blocks are beacon proxies and need nothing.

   ```bash
   L1_RPC="<l1 rpc>"
   L1_ACTIVATION_BLOCK=26677009 # Proposal0029's execution
   L2_ACTIVATION_BLOCK=15595306 # Proposal0029's L2 message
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
   version, `cast storage <proxy> 0`), then run the tests again. The fork test's inventory check
   needs no log access and fails on the same omission.

5. **Generate** the three action files and run the checks:

   ```bash
   P=0030A pnpm proposal && P=0030B pnpm proposal && P=0030C pnpm proposal
   FOUNDRY_PROFILE=layer1 forge test --match-path "test/layer1/proposals/Proposal0030*.t.sol"
   L1_FORK_URL=<l1 rpc> L2_FORK_URL=https://rpc.mainnet.taiko.xyz \
     FOUNDRY_PROFILE=layer1 forge test --match-contract Proposal0030ForkTest -vv
   P=0030A pnpm proposal:dryrun:l1   # and l2; B and C have an L2 leg only
   ```

   `test_actionFiles_MatchTheBuiltCalldata` stops skipping once the constants are set, and fails
   if an action file is stale.

   The fork tests read about 2,300 storage slots from Taiko, and the public endpoint limits
   `eth_getStorageAt`. If tests fail with HTTP 429, add `L2_FORK_BLOCK=<recent block>` (and
   `L1_FORK_BLOCK` for Ethereum) to the command: forge then keeps what it has fetched on disk
   and the next run continues from there. The endpoint must serve state at that block, which a
   node that is not an archive node does for about the last 128 blocks only.

## Execution

1. Create the three proposals on the Standard Multisig. Each has a single action: target the DAO
   controller `0x75Ba76403b13b26AD1beC70D6eE937314eeaCD0a`, value 0, function `execute(bytes)`.
   The `Calldata` line of the part's action file is the `bytes` argument of `execute`, not the
   calldata of the whole call.
2. After approval and the veto period, execute each through the Optimistic Token Voting plugin.
   Part A moves the Ethereum proxies in that transaction.
3. Relay each L2 message, or process it through `PERMISSIONLESS_EXECUTOR`, and confirm it is
   `DONE`: a reverted or out-of-gas invocation leaves it `RETRIABLE` without reverting
   `processMessage`.

## Verification

```bash
# Every listed proxy names the forwarder of its standard.
SLOT=0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc
cast storage <proxy> $SLOT --rpc-url <rpc>

# The forwarder follows the vault, and the vault names the implementation the tokens run.
# checkBeacon returns nothing; it reverts unless both hold.
cast call <forwarder> "checkBeacon(address)" <vault> --rpc-url <rpc>
cast call <forwarder> "beacon()(address)" --rpc-url <rpc>
cast call <vault> "implementation()(address)" --rpc-url <rpc>

# Every ERC20 is at initializer version 2 with an EIP-712 domain named after the token.
cast storage <erc20 proxy> 0 --rpc-url <rpc>
cast call <erc20 proxy> "eip712Domain()(bytes1,string,string,uint256,address,bytes32,uint256[])" --rpc-url <rpc>
```

## After Execution

- **To move every bridged token of a vault to a new implementation**, deploy the token
  implementation (constructed with the vault proxy), deploy a vault implementation that names it,
  and upgrade the vault proxy: one `upgradeTo` per vault and chain, as in Proposal0029. Legacy
  proxies and beacon proxies switch in that transaction. No per-token initializer runs, so the
  new implementation must work on the tokens' existing storage.
- **To run one legacy token on a different implementation**, have its owner call
  `upgradeTo(<implementation>)` on the token; in a proposal that is
  `buildUpgradeAction(token, implementation)`. The token leaves the forwarder and stops following
  the vault. `upgradeTo(<forwarder>)` brings it back. For a beacon-proxy token the equivalent is
  `upgradeBeaconTo`.
- **Use `upgradeTo` when the upgrade needs no call.** `upgradeToAndCall` always makes the call,
  also with empty data, and the tokens reject a call with empty calldata. This is OpenZeppelin 4.9
  behaviour, the same for a token behind a forwarder as for one that is not.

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

   `test_codediffLinks_NameTheNewImplementations` and `test_actionFile_MatchesTheBuiltCalldata`
   stop skipping once the constants are set. The fork rehearsal runs at the latest blocks; where
   Proposal0027 has not executed, it executes Proposal0027 first.

### Executing Part D

Before executing Part D on Ethereum, confirm both:

1. Proposal0027 has executed on Ethereum and its L2 message is `DONE` on Taiko.
2. The L2 message of every one of parts A, B and C that has executed on Ethereum is `DONE` on
   Taiko. Part D's Ethereum execution sends its L2 message, which anyone can relay; once that
   has turned recalls on, an A–C message still `RETRIABLE` can be marked `FAILED` for good (see
   [Ordering with Part D](#ordering-with-part-d)).

   One exception: a message that was sent again after a confirmed `BTF_BEACON_MISMATCH` (see
   [Ordering with Proposal0029](#ordering-with-proposal0029)) never becomes `DONE`. Check `DONE`
   on its recorded replacement instead. This applies to a confirmed mismatch only: a message
   that is `RETRIABLE` for any other reason can still execute, and has to be `DONE` itself.

Then execute Part D, relay its L2 message, or process it through `PERMISSIONLESS_EXECUTOR`, and
confirm it is `DONE`.

```bash
# Both bridges report recalls on and name the new implementations.
cast call 0xd60247c6848B7Ca29eDdF63AA924E53dB6Ddd8EC "recallEnabled()(bool)" --rpc-url <l1 rpc>
cast call 0x1670000000000000000000000000000000000001 "recallEnabled()(bool)" --rpc-url https://rpc.mainnet.taiko.xyz
cast implementation 0xd60247c6848B7Ca29eDdF63AA924E53dB6Ddd8EC --rpc-url <l1 rpc>
cast implementation 0x1670000000000000000000000000000000000001 --rpc-url https://rpc.mainnet.taiko.xyz
```
