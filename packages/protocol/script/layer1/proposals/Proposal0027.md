# PROPOSAL-0027: Upgrade the Bridges for Amsterdam Gas Accounting

## Executive Summary

Proposal0027 upgrades both Bridge proxies. The release uses the Bridge sources at
[`bd48a19f2910c7ea1ba78feab857ed1c6abdcd61`](https://github.com/taikoxyz/taiko-mono/commit/bd48a19f2910c7ea1ba78feab857ed1c6abdcd61),
the build used on Hoodi, with the immutables for each mainnet chain. It includes
[#22431](https://github.com/taikoxyz/taiko-mono/pull/22431) for Osaka and Amsterdam gas accounting
([EIP-8037](https://eips.ethereum.org/EIPS/eip-8037), [EIP-8038](https://eips.ethereum.org/EIPS/eip-8038)),
[#22436](https://github.com/taikoxyz/taiko-mono/pull/22436) for read-only signal verification, and
[#22439](https://github.com/taikoxyz/taiko-mono/pull/22439) for the zero-app verification control.

- **Relayer fee.** `processMessage` measured the relayer's gas before it wrote the message status,
  so the relayer was never paid for that write. It creates a fresh storage slot, about 20,000 gas
  on Osaka and about 108,000 on Amsterdam. The status is now written before the measurement. A
  failed payout still reverts the whole transaction, status included.
- **Forwarded gas.** The bridge checked after the call that the recipient could have been given
  its invocation gas, by looking at the gas left over. A relayer could settle a message while
  handing the recipient far less than its sender paid for, as long as the recipient returned some
  gas, and Amsterdam's refund of state gas on revert widens that gap. The check now runs before
  the call and reverts with `B_INSUFFICIENT_INVOCATION_GAS` unless the whole invocation gas can be
  forwarded.
- **Recipients without code above `0xffff` are exempt.** Nothing executes at such an address, so
  the gas forwarded to it cannot matter, and a call that cannot pay for the transfer or the
  account creation reverts the whole transaction. Addresses up to `0xffff`, where precompiles
  live, stay subject to the check even when they have no code. Ordinary Ether claims also benefit
  from the removed signal-cache write.

The proposal executes **2 top-level L1 actions** and **1 L2 action**.

## Scope

| Chain | Contract                                                  | Change                                                        |
| ----- | --------------------------------------------------------- | ------------------------------------------------------------- |
| L1    | Bridge proxy `0xd60247c6848B7Ca29eDdF63AA924E53dB6Ddd8EC` | implementation → `0x56438dC221456De95fBFAe0161AADF0384690882` |
| L2    | Bridge proxy `0x1670000000000000000000000000000000000001` | implementation → `0xdb627bfD79e81fE42138Eb875287F94FAd5BBc64` |

Not touched: the vaults; the `QuotaManager` `0xBaCb003f0B13CeAF09Eb9Baf5915A640BD4Bc6cC` and its
quotas; the signal services; every resolver entry; ownership (no `transferOwnership`,
`acceptOwnership` or initializer call on any live contract); Hoodi and every other network.

## Prerequisites

### Proposal0025 has executed

The implementations this proposal replaces are the ones Proposal0025 installed. Read on
2026-11-30, the L1 proxy runs `0xe6BF63dCc936063caD2300f32DaA67d9eE5c57b6` and the L2 proxy
`0xF372Db3F06AcaB3347697866d2047a54D1BA8eB3`, both built from `3ef2366f6`.

### Relayers run #22432 first

[PR #22432](https://github.com/taikoxyz/taiko-mono/pull/22432) makes the relayer estimate
`processMessage` on the destination chain and raise its gas limit to the estimate plus 10% when
its padded limit is too low. It merged on 2026-11-28 and ships in relayer `v0.14.0`. It works
against both the live and the new bridge, so the mainnet relayers must run `v0.14.0` or later
before this proposal executes.

It matters because a relayer must now supply a message's whole invocation gas up front when the
recipient has code (token vaults, the DelegateController, smart wallets, EIP-7702 accounts).
The table records November 2026 mainnet claims replayed at their original transaction gas limits
with a build containing #22431 alone:

| Claims replayed              | Live bridge | #22431 build | What fails                              |
| ---------------------------- | ----------- | ------------ | --------------------------------------- |
| L1, 9 relayed (Osaka rules)  | 9 succeed   | 8 succeed    | 1 vault claim sent with too little gas  |
| L2, 12 relayed (Osaka rules) | 12 succeed  | 8 succeed    | 4 vault claims sent with too little gas |

The failing vault claims were sent with a fixed 1,000,000 gas, or with a node estimate plus 10%,
for messages whose gas limit was at least 1,515,360. Replay the same vault claims and Ether claims
to existing and new accounts against the release build on Osaka and Amsterdam. Record the
destination estimate and receipt gas separately. Confirm the relayer limits and notify external
relayer operators before execution.

### Confirm empty-proof consumers

The Bridge no longer populates the SignalService cache when processing or recalling messages.
An empty proof still works for a signal explicitly cached in SignalService. Before rollout,
confirm that external integrations, including on-chain consumers of `isMessageReceived`,
`isMessageFailed` or `verifySignalReceived`, can use a real proof or populate the cache
explicitly if they relied on the Bridge to do so. Record which integrations were checked and
any changes they need before scheduling execution.

## What Changes

- **`processMessage` writes the status before the payouts.** `MessageStatusChanged` is now emitted
  before the relayer and owner payouts instead of after them, still ahead of `MessageProcessed`.
  A payout recipient that reads `messageStatus` during its callback sees `DONE` or `RETRIABLE`
  where it saw `NEW`. Every entry point is `nonReentrant`, as before.
- **Relayer fee accounting.** The status write moves into the measured interval. Removing the
  signal-cache write offsets most of that increase. The old SignalService returned zero cache
  operations for fee purposes, so the old calculation already counted the cache write and gave
  no cache refund. Including the zero-app control, the estimated net change in
  `gasUsedInFeeCalc` for a typical first claim is about +1,700 on Osaka and +1,900 on Amsterdam
  when the writes are charged to execution gas. `GAS_OVERHEAD` stays at 120,000. Measure the
  final delta on representative claims before using it as an acceptance threshold.
- **Signal verification is read-only.** The Bridge verifies each proof through
  `verifySignalReceived`. It requires its second call, with a zero app, to revert before
  accepting the first result. The SignalService proxies stay in place. From this upgrade on, every
  SignalService implementation must keep rejecting the zero app: one that accepts it makes every
  `processMessage` revert with `B_SIGNAL_NOT_RECEIVED`.
- **`_checkInvocationGas` replaces `_checkForwardedGas`** on the relayer path. For a recipient
  with code, and for any address up to `0xffff`, it requires the gas on hand to cover the invocation gas `g`, the `(g - 1) / 63` that
  EIP-150 withholds, and a reserve for the call itself: 4,100 gas without value, 15,400 with
  value, plus 183,600 for an unfunded precompile. The destination owner's own
  `processMessage` and every `retryMessage` are not checked, as before.
- **A message whose invocation gas cannot fit in one transaction can only be processed by its
  owner.** The check reads `gasleft()`, which is execution gas. EIP-7825 caps a transaction's
  execution gas at 16,777,216. On Amsterdam, EIP-8037 lets `tx.gas` exceed that cap, but the
  surplus only funds a reservoir for state gas and adds no execution gas. Either way a relayer can
  forward an invocation gas of about 16,200,000 to 16,450,000 at most, depending on the proof.
  With the minimum gas limit of at least 806,656 that the bridge subtracts first, that is a message
  gas limit of roughly 17,000,000 for a recipient the check covers. The live bridge let a relayer
  process such a message when the recipient happened to need less.
- **ABI.** One new error, `B_INSUFFICIENT_INVOCATION_GAS`. No function, event or constructor
  change.

## Upgrade Safety

### Storage layout

`Bridge_Layout.sol` is untouched by #22431, #22436 and #22439: none of them adds, removes or moves
a storage variable or an immutable. #22436 deletes one private constant, which takes no storage. No
initializer runs in this proposal and none is needed. The fork rehearsal parks a message in
`RETRIABLE` before the upgrade and retries it to `DONE` afterwards, which reads and writes
`messageStatus` through both implementations.

### The L2 bridge upgrades itself mid-call

As in Proposal0024 and Proposal0025, the L2 bridge proxy is owned by the DelegateController,
reachable only through a bridged message the L2 bridge itself processes, so `upgradeTo` on it
executes inside the bridge's own `processMessage` frame:

1. `_authorizeUpgrade` is `onlyOwner` with no `nonReentrant`.
2. `DelegateController.onMessageInvocation` reads `IBridge(msg.sender).context()` before
   `_executeActions`, from the transient `_CTX_SLOT` the outgoing implementation populated.
3. Both implementations keep the call context in `_CTX_SLOT` and the reentrancy lock in the same
   transient slot: none of #22431, #22436 and #22439 touches either constant.
4. The outgoing implementation finishes the frame. Its remaining writes after the swap, the
   context reset, `messageStatus`, the `MessageProcessed` event and the `nonReentrant` epilogue,
   land on slots the new implementation agrees with, and the frame makes no call back into the
   proxy. The message carries `value: 0` and `fee: 0`, so there is no payout.

Because the outgoing implementation finishes the frame, the upgrade message itself is processed
under the old rules: its relayer does not need to pass the new forwarding check. The upgrade is
the only L2 action, so the batch makes no call after the bridge's code has changed under its
frame. `test/layer1/proposals/Proposal0027Fork.t.sol` rehearses both legs against live state; see
[Verification](#verification).

### Relaying subsequent L2 governance messages

Once the L2 leg has executed, a non-owner relay to the DelegateController has to fund the full
invocation budget. Estimate the transaction on the destination chain with the actual proof and
sender, then add headroom. A 5,000,000-gas governance message can need about 5,000,000 transaction
gas on this route, depending on the batch and proof. The lower gas limits used for earlier
proposals may fail with `B_INSUFFICIENT_INVOCATION_GAS`.

For a message whose `destOwner` is `PERMISSIONLESS_EXECUTOR`, operators can also submit through
that executor to use the Bridge's owner path. Simulate the chosen route with the real proof and
verify `DONE` and the DelegateController's `ActionExecuted` events after delivery.

### EVM version

`evm_version = "osaka"` on both chains, as in Proposal0025. The new implementation reserves
Amsterdam's access and value-transfer costs, which are at least Osaka's, so the forwarding
guarantee holds on both rule sets.

## Action Order

### L1 — 2 top-level actions

1. `upgradeTo(0xd60247c6848B7Ca29eDdF63AA924E53dB6Ddd8EC, BRIDGE_NEW_IMPL_L1)` — the mainnet
   bridge.
2. `sendMessage(...)` on `0xd60247c6848B7Ca29eDdF63AA924E53dB6Ddd8EC` — carries the L2 batch to
   the DelegateController. Not written in `Proposal0027.s.sol`: `BuildProposal._buildAllActions()`
   appends it whenever `buildL2Actions()` is non-empty, with `value: 0`, zero fee,
   `gasLimit = 5_000_000`, `srcOwner` = the DAO controller, `to` = the DelegateController
   `0xfA06E15B8b4c5BF3FC5d9cfD083d45c53Cbe8C7C` and `destOwner` = `PERMISSIONLESS_EXECUTOR`
   `0x4EBeC8a624ac6f01Bb6C7F13947E6Af3727319CA`, so anyone can relay it.

The message is sent through the just-upgraded bridge, so the new implementation's `sendMessage`
runs in the same transaction it goes live. The L1 dry run and the fork rehearsal both prove that.

### L2 — 1 action, `l2ExecutionId = 0`, `l2GasLimit = 5_000_000`

1. `upgradeTo(0x1670000000000000000000000000000000000001, BRIDGE_NEW_IMPL_L2)` — the bridge's
   mid-call self-upgrade.

Parameter choices: `l2ExecutionId = 0` is the unordered mode Proposal0024 and Proposal0025 used;
nothing else is pending for the DelegateController to order against. `l2GasLimit = 5_000_000`
matches both; after the bridge deducts `GAS_RESERVE` (800,000) and the calldata charge (13,312 for
this 388-byte message), a relayer-driven invocation gets 4,186,688 gas. In the fork rehearsal the
whole invocation uses 27,480 gas, of which the `upgradeTo` is 8,784. `Proposal0027.t.sol` pins the 388 and the
fork test's relayer case pins the 4,186,688; re-derive both together if the action list changes.

The two legs are independent: the L1 upgrade takes effect when the DAO transaction executes, the
L2 upgrade when someone relays the message. Until then L2 keeps running the live implementation,
which is safe; the two chains do not need the same bridge version.

## Deployment

Run on 2026-11-30 with `--verify`, by deployer `0x56706f118e42ae069f20c5636141b844d1324ae1`. Both
scripts deploy an implementation only, with no proxy upgrade and no initializer call. They pass
the same five constructor arguments the live implementations were created with: checked on
2026-11-29 against the calldata of the two creation transactions (L1
`0x8eb9d98094d3da7d02ae808d6989d3263fa2ca4d093c9022353a57714396f64a`, L2
`0x3d2a982ffd70bf3f57651f9ca1df11cf93db9beba0c7ed8789d3bcee28842656`), the encoded arguments are
byte for byte the same. Each reads the live bridge proxy before broadcasting and aborts unless it
answers the resolver, signal service, quota manager, pauser and `recallEnabled = false` the script
is about to bake in; after broadcasting, each aborts unless the new implementation carries the
same five immutables. Neither is to be re-run: a second run deploys a contract the constants do
not point at.

```bash
cd packages/protocol
export ETHERSCAN_API_KEY=<key>
PRIVATE_KEY=<deployer> FOUNDRY_PROFILE=layer1 forge script \
  script/layer1/mainnet/DeployProposal0027L1.s.sol:DeployProposal0027L1 \
  --rpc-url <L1_RPC> --broadcast --verify
```

```bash
PRIVATE_KEY=<deployer> FOUNDRY_PROFILE=layer2 forge script \
  script/layer2/mainnet/DeployProposal0027L2.s.sol:DeployProposal0027L2 \
  --rpc-url https://rpc.mainnet.taiko.xyz --broadcast --verify
```

The logged addresses are wired into the two constants of `Proposal0027.s.sol` and their codediff
links, and into the `DEPLOYED_*` literals of `Proposal0027.t.sol`. `Proposal0027.action.md` is
generated by `P=0027 pnpm proposal`, and `test_actionFileMatchesTheBuiltCalldata` compares it
against the builders; a second reviewer should re-run the command and diff the file. On
2026-11-30, against the live chains, both dry runs reverted with `DryrunSucceeded()` (the L1 batch
used 104,040 gas, the L2 batch 25,531), and `Proposal0027ForkTest` passed all three cases against
the deployed implementations at its pinned blocks.

## Deployed Addresses

| What                       | Address                                      |               |
| -------------------------- | -------------------------------------------- | ------------- |
| L1 `Bridge` implementation | `0x56438dC221456De95fBFAe0161AADF0384690882` | proxy upgrade |
| L2 `Bridge` implementation | `0xdb627bfD79e81fE42138Eb875287F94FAd5BBc64` | proxy upgrade |

Creation transactions, both from deployer `0x56706f118e42ae069f20c5636141b844d1324ae1` on
2026-11-30, each at the deployer's CREATE address for the nonce (L1 722, L2 356):

| Contract                   | Chain  | Block      | Transaction                                                          |
| -------------------------- | ------ | ---------- | -------------------------------------------------------------------- |
| L1 `Bridge` implementation | 1      | 26,525,913 | `0xb4217e503853d6d7ff68d231367ca135f28c7e57b376c148674821cb0baedb74` |
| L2 `Bridge` implementation | 167000 | 14,685,733 | `0xf37271f852c7653ab47904d24d8feeb14d9eebdf42a3bd8792f5afb69d4245f0` |

Both are verified with an exact match on Etherscan and Taikoscan, as `Bridge` under
`solc v0.8.30`, optimizer at 200 runs, `evm_version` `osaka`.

Both match the pinned build. `packages/protocol/contracts` is identical at
`bd48a19f2910c7ea1ba78feab857ed1c6abdcd61` and at this proposal's commit; `foundry.toml` differs
only by a comment (#22445) and `ignored_warnings_from` (#22444), neither of which reaches the
compiler. Built with Foundry v1.4.2 (`FOUNDRY_PROFILE=shared`), `Bridge`'s creation code equals
the creation code in both transactions byte for byte, metadata included, followed by the five
constructor arguments listed under [Verification](#verification). With the immutables masked,
both runtime codes also equal the Hoodi implementations the release was tested on,
`0x73494eb5231873a52c864f59a3fdd3bb7fce26df` on Hoodi and
`0x342d0d96dcd01e275e9f07e601f97c87e5cdf018` on Taiko Hoodi. Those were built with
`recallEnabled = true`, so Hoodi also ran the recall paths that stay disabled on mainnet.

> **Read the L2 address on L2 only.** On Ethereum, `0xdb627bfD79e81fE42138Eb875287F94FAd5BBc64` is
> an unrelated contract the same deployer created at the same nonce. The L1 address has no code on
> L2.

Codediff compares against the Proposal0025 implementations. Check for the earlier status write,
the pre-call forwarding check and its new error (#22431), read-only proof verification and
removal of cache accounting (#22436), and the zero-app control (#22439).

| Contract  | codediff                                                                                                                                      |
| --------- | --------------------------------------------------------------------------------------------------------------------------------------------- |
| L1 Bridge | https://codediff.taiko.xyz/?addr=0xe6BF63dCc936063caD2300f32DaA67d9eE5c57b6&newimpl=0x56438dC221456De95fBFAe0161AADF0384690882&chainid=1      |
| L2 Bridge | https://codediff.taiko.xyz/?addr=0xF372Db3F06AcaB3347697866d2047a54D1BA8eB3&newimpl=0xdb627bfD79e81fE42138Eb875287F94FAd5BBc64&chainid=167000 |

## Verification

Every commented value is the expected result.

```bash
export L1_RPC=<l1 rpc>
export L2_RPC=https://rpc.mainnet.taiko.xyz
export IMPL_SLOT=0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc
export NEW_L1=0x56438dC221456De95fBFAe0161AADF0384690882
export NEW_L2=0xdb627bfD79e81fE42138Eb875287F94FAd5BBc64

# Proposal0025 has executed: the proxies run the implementations this proposal replaces.
cast storage 0xd60247c6848B7Ca29eDdF63AA924E53dB6Ddd8EC $IMPL_SLOT --rpc-url $L1_RPC  # 0x000000000000000000000000e6bf63dcc936063cad2300f32daa67d9ee5c57b6
cast storage 0x1670000000000000000000000000000000000001 $IMPL_SLOT --rpc-url $L2_RPC  # 0x000000000000000000000000f372db3f06acab3347697866d2047a54d1ba8eb3

# New implementations' immutables; they must equal the live proxies'.
cast call $NEW_L1 "resolver()(address)"      --rpc-url $L1_RPC  # 0x8Efa01564425692d0a0838DC10E300BD310Cb43e
cast call $NEW_L1 "signalService()(address)" --rpc-url $L1_RPC  # 0x9e0a24964e5397B566c1ed39258e21aB5E35C77C
cast call $NEW_L1 "quotaManager()(address)"  --rpc-url $L1_RPC  # 0xBaCb003f0B13CeAF09Eb9Baf5915A640BD4Bc6cC
cast call $NEW_L1 "pauser()(address)"        --rpc-url $L1_RPC  # 0x9CBeE534B5D8a6280e01a14844Ee8aF350399C7F
cast call $NEW_L1 "recallEnabled()(bool)"    --rpc-url $L1_RPC  # false
cast call $NEW_L2 "resolver()(address)"      --rpc-url $L2_RPC  # 0x2ea05A9CD06984Cf533a1829d8b0BE6289a43984
cast call $NEW_L2 "signalService()(address)" --rpc-url $L2_RPC  # 0x1670000000000000000000000000000000000005
cast call $NEW_L2 "quotaManager()(address)"  --rpc-url $L2_RPC  # 0x0000000000000000000000000000000000000000
cast call $NEW_L2 "pauser()(address)"        --rpc-url $L2_RPC  # 0x0000000000000000000000000000000000000000
cast call $NEW_L2 "recallEnabled()(bool)"    --rpc-url $L2_RPC  # false

# Each live SignalService proxy must revert with ZERO_ADDRESS() (0x538ba4f9).
VERIFY_SIGNAL='verifySignalReceived(uint64,address,bytes32,bytes)'
ZERO_APP=0x0000000000000000000000000000000000000000
SIGNAL=0x0000000000000000000000000000000000000000000000000000000000000001
cast call 0x9e0a24964e5397B566c1ed39258e21aB5E35C77C "$VERIFY_SIGNAL" 167000 "$ZERO_APP" "$SIGNAL" 0x --rpc-url "$L1_RPC"
cast call 0x1670000000000000000000000000000000000005 "$VERIFY_SIGNAL" 1 "$ZERO_APP" "$SIGNAL" 0x --rpc-url "$L2_RPC"

# For the positive control, repeat on each chain with its peer Bridge, a real message hash,
# and its valid proof against an available checkpoint. Expect a successful empty return.

# Authenticate the code, not just the getters. Pass signal: "Creation code matched with status full".
# --ignore runtime: the runtime phase replays the creation tx on a fork and stalls on public RPCs.
cd packages/protocol
export ETHERSCAN_API_KEY=<key>
FOUNDRY_PROFILE=layer1 forge verify-bytecode $NEW_L1 \
  contracts/shared/bridge/Bridge.sol:Bridge --rpc-url $L1_RPC --ignore runtime \
  --encoded-constructor-args $(cast abi-encode "c(address,address,address,address,bool)" \
    0x8Efa01564425692d0a0838DC10E300BD310Cb43e 0x9e0a24964e5397B566c1ed39258e21aB5E35C77C \
    0xBaCb003f0B13CeAF09Eb9Baf5915A640BD4Bc6cC 0x9CBeE534B5D8a6280e01a14844Ee8aF350399C7F false)
FOUNDRY_PROFILE=layer2 forge verify-bytecode $NEW_L2 \
  contracts/shared/bridge/Bridge.sol:Bridge --rpc-url $L2_RPC --ignore runtime \
  --encoded-constructor-args $(cast abi-encode "c(address,address,address,address,bool)" \
    0x2ea05A9CD06984Cf533a1829d8b0BE6289a43984 0x1670000000000000000000000000000000000005 \
    0x0000000000000000000000000000000000000000 0x0000000000000000000000000000000000000000 false)

# Simulate both legs against the live chains; both revert with DryrunSucceeded().
MODE=l1dryrun FOUNDRY_PROFILE=layer1 forge script script/layer1/proposals/Proposal0027.s.sol:Proposal0027 --rpc-url $L1_RPC
MODE=l2dryrun FOUNDRY_PROFILE=layer1 forge script script/layer1/proposals/Proposal0027.s.sol:Proposal0027 --rpc-url $L2_RPC

# Rehearse the committed batch and the deployed implementations against mainnet state; all three
# tests must pass. The rehearsal forks L1 block 26,526,000 and L2 block 14,687,000, where the new
# implementations exist and the proxies still run the Proposal0025 ones, so it can be re-run after
# execution. The RPCs must serve state at those blocks: for L1 that takes an archive node, such as
# the Tenderly gateway below. On each chain it first pins the outgoing behaviour (a relay with 600,000 gas settles a message whose recipient was promised
# 1,000,000, and a relayer being paid still reads the status as NEW) and parks one message in
# RETRIABLE. It then upgrades: on L1 by executing both actions as the DAO controller, on L2 by
# delivering the batch through processMessage, as the destination owner and as a relayer.
# Afterwards the same starved relay reverts with B_INSUFFICIENT_INVOCATION_GAS, a sufficient one
# hands over the whole budget, the relayer reads DONE while it is paid, Ether reaches a never-used
# account from a relay with less gas than the invocation budget, the parked message is retried to
# DONE, and the bridge keeps sending. On L2, rehearse a second governance message with the same
# 5,000,000 message gas limit on both the relayer and destOwner branches.
L1_FORK_URL=https://mainnet.gateway.tenderly.co L2_FORK_URL=$L2_RPC FOUNDRY_PROFILE=layer1 \
  forge test --match-contract Proposal0027ForkTest -vv
```

The L2 dry run calls `DelegateController.dryrun` directly and so does not exercise the mid-call
self-upgrade; only the fork test does.

## After Execution

1. **L1, once the DAO transaction executes.** Re-read the L1 implementation slot (first block of
   [Verification](#verification)) against `$NEW_L1`, confirm the five immutables through the L1
   proxy, and note the `MessageSent` that carries the L2 batch.
2. **L2, once that message is relayed.** The L2 proxy keeps the Proposal0025 implementation until
   the message executes. Deliver it manually or through the permissionless executor: its zero fee
   makes profitability-filtering relayers skip it. Confirm `DONE`, the DelegateController's
   `ActionExecuted` event, the L2 implementation slot against `$NEW_L2`, and the five immutables
   through the L2 proxy.
3. **Record both upgrades** in `deployments/mainnet-contract-logs-L1.md` and
   `deployments/mainnet-contract-logs-L2.md`.

Then:

- Watch `MessageProcessed` on both chains for a day. Compare `gasUsedInFeeCalc` for freshly
  processed, fee-paying relayed claims against the release rehearsal for similar recipients and
  proofs. Confirm that Ether claims to ordinary accounts without code continue to succeed.
- Review `GAS_OVERHEAD`, the fee quote and the default claim gas limit before Amsterdam
  activates. Removing the cache write should save roughly 20,000 transaction gas for plain Ether
  claims on Osaka. The older Amsterdam samples for existing and new accounts were about 870,000
  and 1,080,000 gas with #22431 alone. Adjusting those samples for the removed write and the
  control gives roughly 762,000 and 972,000 gas, respectively. Use fresh estimates on the release
  build to confirm how each case compares with the padded relayer baseline of 846,990.
