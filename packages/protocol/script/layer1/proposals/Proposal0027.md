# PROPOSAL-0027: Upgrade the Bridges for Amsterdam Gas Accounting

## Executive Summary

Proposal0027 upgrades the Bridge proxies on Ethereum and Taiko to implementations built from
[`bd48a19f2910c7ea1ba78feab857ed1c6abdcd61`](https://github.com/taikoxyz/taiko-mono/commit/bd48a19f2910c7ea1ba78feab857ed1c6abdcd61),
the build tested on Hoodi. It ships three changes:

- [#22431](https://github.com/taikoxyz/taiko-mono/pull/22431): gas accounting for Osaka and
  Amsterdam ([EIP-8037](https://eips.ethereum.org/EIPS/eip-8037),
  [EIP-8038](https://eips.ethereum.org/EIPS/eip-8038)). The relayer fee now covers the status
  write, and the forwarding check runs before the call.
- [#22436](https://github.com/taikoxyz/taiko-mono/pull/22436): proofs are verified read-only; the
  Bridge no longer writes the SignalService cache.
- [#22439](https://github.com/taikoxyz/taiko-mono/pull/22439): a zero-app control call makes the
  read-only check fail closed.

It executes **2 top-level L1 actions** and **1 L2 action**.

## Scope

| Chain | Bridge proxy                                 | Implementation (Proposal0025 → new)                                                         |
| ----- | -------------------------------------------- | ------------------------------------------------------------------------------------------- |
| L1    | `0xd60247c6848B7Ca29eDdF63AA924E53dB6Ddd8EC` | `0xe6BF63dCc936063caD2300f32DaA67d9eE5c57b6` → `0x56438dC221456De95fBFAe0161AADF0384690882` |
| L2    | `0x1670000000000000000000000000000000000001` | `0xF372Db3F06AcaB3347697866d2047a54D1BA8eB3` → `0xdb627bfD79e81fE42138Eb875287F94FAd5BBc64` |

Nothing else changes: no vault, quota, signal service, resolver entry or owner, and no initializer
runs.

## Audit Reports

| Auditor                          | Result                                                       | Report                                                                                                                                    |
| -------------------------------- | ------------------------------------------------------------ | ----------------------------------------------------------------------------------------------------------------------------------------- |
| Claude Fable 5.2 (Anthropic), AI | No Critical, High or Medium findings; 2 Low, 4 Informational | https://github.com/taikoxyz/taiko-mono/blob/7a75ad15fa22d098bad285ffc4902e6b3e868d00/packages/protocol/audit/proposal0027-claude-audit.md |

The link is pinned to the reviewed version of the report. The report audited this runbook as
merged in #22434, and its two Low findings quote two relayer figures from that version that it
could not reproduce. Both figures below now follow the report, so use these:

- **Replay** ([Before Execution](#before-execution)). Was 1 of 9 L1 and 4 of 12 L2 vault claims
  failing, at gas limits of at least 1,515,360. The report replays every claim transaction of
  November 2026, including claims sent through relayer contracts (L-01).
- **Relayer ceiling** ([What Changes](#what-changes)). Was 16,200,000 to 16,450,000 invocation
  gas, a message gas limit of roughly 17,000,000. The report also counts the 1/64 that the
  proxy's `delegatecall` keeps and the cost of verifying a real proof (L-02).

## Before Execution

- **Relayers.** Mainnet relayers must run relayer `v0.14.0` or later
  ([#22432](https://github.com/taikoxyz/taiko-mono/pull/22432)), which estimates `processMessage`
  on the destination chain and raises its gas limit to the estimate plus 10%. The new bridge needs
  a relayer to supply the whole invocation gas up front when the recipient has code. Replaying
  every claim transaction of November 2026 on the new implementations, 19 of 35 vault-claim
  transactions on L1 and 7 of 10 on L2 revert with `B_INSUFFICIENT_INVOCATION_GAS`, at message gas
  limits from 1,315,360. All were sent by third-party relayers, 11 of the 19 on L1 through relayer
  contracts, and all succeed with more gas; Taiko's relayers pass. Replay vault claims and Ether
  claims to existing and new accounts on the release build under Osaka and Amsterdam, and send
  the external relayer operators listed in the audit's L-01 the gas rule it gives.
- **Empty-proof consumers.** The Bridge no longer populates the SignalService cache, so an empty
  proof only passes for a signal cached through `proveSignalReceived`. Confirm that integrations
  checking `isMessageReceived`, `isMessageFailed` or `verifySignalReceived` with empty proofs use
  a real proof or populate the cache themselves.

## What Changes

- **Status before payouts.** `processMessage` writes the status, and emits `MessageStatusChanged`,
  before the relayer and owner payouts. A payout recipient reading `messageStatus` sees `DONE` or
  `RETRIABLE` instead of `NEW`. A failed payout still reverts the whole transaction.
- **Relayer fee.** The status write, a fresh slot of about 20,000 gas on Osaka and 108,000 on
  Amsterdam, is now inside the measured interval; the removed cache write offsets most of it. The
  estimated net change in `gasUsedInFeeCalc` for a typical first claim is +1,700 on Osaka and
  +1,900 on Amsterdam. `GAS_OVERHEAD` stays at 120,000.
- **Forwarding check before the call.** The old check read the gas left after the call, so a
  relayer could settle a message while giving the recipient far less than its budget, as long as
  the recipient returned some gas. `_checkInvocationGas` now requires, before the call, the
  invocation gas `g`, the `(g - 1) / 63` that EIP-150 withholds, and a call reserve (4,100 gas
  without value, 15,400 with value, plus 183,600 for an unfunded precompile), and otherwise reverts
  with `B_INSUFFICIENT_INVOCATION_GAS`. Only relayers are checked, not the destination owner or
  `retryMessage`. Addresses without code above `0xffff` are exempt, since nothing executes there;
  addresses up to `0xffff`, where precompiles live, are checked even without code.
- **Relayer ceiling.** The check reads `gasleft()`, which EIP-7825 caps at 16,777,216 per
  transaction; on Amsterdam a larger `tx.gas` only funds state gas (EIP-8037). With a real proof,
  a relayer can forward at most about 15,600,000 to 15,700,000 invocation gas, which is a message
  gas limit of about 16,400,000 to 16,500,000 for a vault claim. Larger messages to checked
  recipients can only be processed by their owner.
- **Read-only verification.** The Bridge calls `verifySignalReceived` and requires a second call
  with the zero app to revert. Every SignalService implementation must keep rejecting the zero
  app, or every `processMessage` reverts with `B_SIGNAL_NOT_RECEIVED`.
- **ABI.** One new error, `B_INSUFFICIENT_INVOCATION_GAS`.

## Upgrade Safety

- **Storage.** None of the three PRs adds, removes or moves a storage variable or immutable.
  `Bridge_Layout.sol` is unchanged and no initializer is needed.
- **L2 self-upgrade.** As in Proposal0024 and Proposal0025, `upgradeTo` on L2 runs inside the
  bridge's own `processMessage` frame. It is safe for the same reasons: `_authorizeUpgrade` has no
  reentrancy guard, the DelegateController reads `context()` before executing, and neither
  implementation moves `_CTX_SLOT`, the reentrancy slot or `messageStatus`. The upgrade is the only
  L2 action and the message carries no value or fee, so the outgoing implementation finishes the
  frame and the upgrade message is processed under the old rules.
- **Later L2 governance messages.** Once the L2 leg has executed, a relayer delivering a
  5,000,000-gas governance message must fund the whole invocation budget, about 5,000,000
  transaction gas. Estimate with the real proof and sender, or submit through
  `PERMISSIONLESS_EXECUTOR` to use the owner path. The lower limits used for earlier proposals can
  fail with `B_INSUFFICIENT_INVOCATION_GAS`.
- **EVM version.** `osaka` on both chains. The check reserves Amsterdam's costs, which are at
  least Osaka's.

## Action Order

### L1 — 2 top-level actions

1. `upgradeTo(BRIDGE_NEW_IMPL_L1)` on the L1 bridge.
2. `sendMessage` on the L1 bridge, appended by `BuildProposal`: the L2 batch to the
   DelegateController `0xfA06E15B8b4c5BF3FC5d9cfD083d45c53Cbe8C7C`, with `gasLimit = 5_000_000`, no
   value or fee, and `destOwner` = `PERMISSIONLESS_EXECUTOR`
   `0x4EBeC8a624ac6f01Bb6C7F13947E6Af3727319CA`. It leaves through the just-upgraded
   implementation.

### L2 — 1 action, `l2ExecutionId = 0`, `l2GasLimit = 5_000_000`

1. `upgradeTo(BRIDGE_NEW_IMPL_L2)` on the L2 bridge.

Both parameters match Proposal0024 and Proposal0025. On the relayer path the invocation gets
4,186,688 gas, 5,000,000 less the 813,312 minimum for the 388-byte message, and uses 27,480 in the
fork rehearsal. The legs are independent: L2 keeps the old implementation until the message is
relayed, which is safe.

## Deployment

Deployed on 2026-11-30 by `0x56706f118e42ae069f20c5636141b844d1324ae1`. The deploy scripts pass the
live implementations' five constructor arguments, byte for byte those of the Proposal0025 creation
transactions, and check them against the live proxy before broadcasting and the new
implementation after. Do not re-run them.

```bash
cd packages/protocol
export ETHERSCAN_API_KEY=<key>
PRIVATE_KEY=<deployer> FOUNDRY_PROFILE=layer1 forge script \
  script/layer1/mainnet/DeployProposal0027L1.s.sol:DeployProposal0027L1 \
  --rpc-url <L1_RPC> --broadcast --verify
PRIVATE_KEY=<deployer> FOUNDRY_PROFILE=layer2 forge script \
  script/layer2/mainnet/DeployProposal0027L2.s.sol:DeployProposal0027L2 \
  --rpc-url https://rpc.mainnet.taiko.xyz --broadcast --verify
```

| Contract                   | Chain  | Address                                      | Block      | Creation transaction                                                 |
| -------------------------- | ------ | -------------------------------------------- | ---------- | -------------------------------------------------------------------- |
| L1 `Bridge` implementation | 1      | `0x56438dC221456De95fBFAe0161AADF0384690882` | 26,525,913 | `0xb4217e503853d6d7ff68d231367ca135f28c7e57b376c148674821cb0baedb74` |
| L2 `Bridge` implementation | 167000 | `0xdb627bfD79e81fE42138Eb875287F94FAd5BBc64` | 14,685,733 | `0xf37271f852c7653ab47904d24d8feeb14d9eebdf42a3bd8792f5afb69d4245f0` |

Both are verified with an exact match on Etherscan and Taikoscan (solc 0.8.30, 200 runs, `osaka`).
A Foundry v1.4.2 build of the pinned Bridge sources (`FOUNDRY_PROFILE=shared`)
reproduces both creation codes byte for byte, metadata included. With the immutables masked, both
equal the Hoodi implementations `0x73494eb5231873a52c864f59a3fdd3bb7fce26df` and
`0x342d0d96dcd01e275e9f07e601f97c87e5cdf018`, which use `recallEnabled = true`. Read the L2 address
on L2 only: on Ethereum it is an unrelated contract of the same deployer.

`Proposal0027.action.md` is generated by `P=0027 pnpm proposal`.
`test_actionFileMatchesTheBuiltCalldata` checks it against `BuildProposal`.

Codediff against the Proposal0025 implementations should show only the three PRs above:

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

# The proxies run the Proposal0025 implementations.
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

# Each live SignalService must revert on the zero app with ZERO_ADDRESS() (0x538ba4f9). For the
# positive control, call it with the peer Bridge, a real message hash and its valid proof, and
# expect an empty return.
VERIFY_SIGNAL='verifySignalReceived(uint64,address,bytes32,bytes)'
ZERO_APP=0x0000000000000000000000000000000000000000
SIGNAL=0x0000000000000000000000000000000000000000000000000000000000000001
cast call 0x9e0a24964e5397B566c1ed39258e21aB5E35C77C "$VERIFY_SIGNAL" 167000 "$ZERO_APP" "$SIGNAL" 0x --rpc-url "$L1_RPC"
cast call 0x1670000000000000000000000000000000000005 "$VERIFY_SIGNAL" 1 "$ZERO_APP" "$SIGNAL" 0x --rpc-url "$L2_RPC"

# Code, not just getters: expect "Creation code matched with status full". --ignore runtime: the
# runtime phase replays the creation tx on a fork and stalls on public RPCs.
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

# Both dry runs revert with DryrunSucceeded(). The L2 one calls DelegateController.dryrun
# directly, so only the fork rehearsal exercises the mid-call self-upgrade.
MODE=l1dryrun FOUNDRY_PROFILE=layer1 forge script script/layer1/proposals/Proposal0027.s.sol:Proposal0027 --rpc-url $L1_RPC
MODE=l2dryrun FOUNDRY_PROFILE=layer1 forge script script/layer1/proposals/Proposal0027.s.sol:Proposal0027 --rpc-url $L2_RPC

# Fork rehearsal of the committed batch at L1 block 26,526,000 and L2 block 14,687,000, where the
# new implementations exist and the proxies still run the Proposal0025 ones, so it can be re-run
# after execution. L1 needs an archive RPC. All three tests must pass.
L1_FORK_URL=https://mainnet.gateway.tenderly.co L2_FORK_URL=$L2_RPC FOUNDRY_PROFILE=layer1 \
  forge test --match-contract Proposal0027ForkTest -vv
```

## After Execution

1. **L1, once the DAO transaction executes.** Check the L1 implementation slot against `$NEW_L1`
   and the five immutables through the L1 proxy, and note the `MessageSent` carrying the L2 batch.
2. **L2, once that message is relayed.** The L2 proxy keeps the Proposal0025 implementation until
   then. Its zero fee makes profitability-filtering relayers skip it, so deliver it manually or
   through the permissionless executor. Check `DONE`, the DelegateController's `ActionExecuted`,
   the L2 implementation slot against `$NEW_L2` and the five immutables through the L2 proxy.
3. **Record both upgrades** in `deployments/mainnet-contract-logs-L1.md` and
   `deployments/mainnet-contract-logs-L2.md`.

Then watch `MessageProcessed` on both chains for a day, comparing `gasUsedInFeeCalc` of fee-paying
relayed claims against the rehearsal and confirming that Ether claims to ordinary accounts still
succeed. Before Amsterdam activates, re-measure Ether claims to existing and new accounts on the
release build against the relayer's padded baseline of 846,990, and review `GAS_OVERHEAD`, the fee
quote and the default claim gas limit.
