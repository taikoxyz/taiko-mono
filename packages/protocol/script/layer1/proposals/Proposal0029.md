# Proposal0029 — TaikoToken and bridged ERC20 implementations

Proposal0029 brings [#22449](https://github.com/taikoxyz/taiko-mono/pull/22449) to Ethereum
mainnet and Taiko mainnet. The change landed on `main` at `326d51f0b`. It applies the
non-voting account rule through `TaikoToken._delegate` for both `delegate` and `delegateBySig`,
and makes `getVotes` return zero for non-voting accounts. `BridgedERC20V2.init` now requires
a fresh proxy and still initializes it to version 2. The PR preserves both storage layouts.

The L1 deployment from `main` also includes permanent voting-power renunciation from
[#21672](https://github.com/taikoxyz/taiko-mono/pull/21672) and the transient reentrancy
guard from [#22058](https://github.com/taikoxyz/taiko-mono/pull/22058). Compared with the
current TaikoToken release source (`a144a1107`), the existing storage fields retain their
slots, offsets, and types. The renunciation mapping is appended at slot 554.

## Governance actions

| Chain          | Executor           | Target               | Action                                                              | Current implementation                       |
| -------------- | ------------------ | -------------------- | ------------------------------------------------------------------- | -------------------------------------------- |
| Ethereum (1)   | DAO Controller     | `L1.TAIKO_TOKEN`     | `upgradeTo(TAIKO_TOKEN_NEW_IMPL_L1)`                                | `0x5C96Ff5B7F61b9E3436Ef04DA1377C8388dfC106` |
| Ethereum (1)   | DAO Controller     | `L1.SHARED_RESOLVER` | `registerAddress(1, bridged_erc20, BRIDGED_ERC20_NEW_IMPL_L1)`      | `0x9ccB9eBa4335096c5B64f050C3c734632D497c3b` |
| Taiko (167000) | DelegateController | `L2.SHARED_RESOLVER` | `registerAddress(167000, bridged_erc20, BRIDGED_ERC20_NEW_IMPL_L2)` | `0xD6601cdea5857338EbdEE4CF38298aff43f01431` |

The owner and implementation reads above were checked at Ethereum block `26534765` and
Taiko block `14738942`. At that Ethereum block the token proxy was initialized to version 2.
The upgrade preserves its state and needs no initializer. The DAO Controller executes the
two Ethereum actions and sends the Taiko action through the L1 Bridge. The message uses the unordered execution ID
`0` and the `5_000_000` gas limit from recent proposals. The Taiko DelegateController applies
the registration when the message is relayed.

Both resolver entries are used when `ERC20Vault` constructs a new `ERC1967Proxy` for a
canonical token without a bridged representation. Existing proxies keep their own ERC-1967
implementation slots. An in-place migration would require a separate action by each proxy's
owner after confirming its implementation, storage layout, and initializer version. A
supported V1 `BridgedERC20` migration calls `upgradeToAndCall` with the new implementation
and encoded `BridgedERC20V2.init2()` in one transaction. The L2 TAIKO proxy uses the separate
`BridgedTaikoToken` contract.

## Prepare the calldata

1. Pin a release commit on `main` that includes #22449. From `packages/protocol`, use
   `script/layer1/mainnet/DeployTaikoTokenUpgradeL1.s.sol` and
   `script/layer1/mainnet/DeployBridgedERC20V2L1.s.sol` under `FOUNDRY_PROFILE=layer1` on Ethereum,
   and `script/layer2/mainnet/DeployBridgedERC20V2L2.s.sol` under `FOUNDRY_PROFILE=layer2` on Taiko.
   Each script deploys an implementation. The two bridged ERC20 scripts print the addresses
   under the historical `LibL1Addrs.BRIDGED_ERC20` and `LibL2Addrs.BRIDGED_ERC20` labels. Use those
   outputs for the corresponding Proposal0029 constants. Verify each implementation against the
   pinned source and check that each bridged ERC20 implementation's `erc20Vault()` points to the
   vault proxy on its chain.
2. Fill the three implementation constants in `Proposal0029.s.sol`. Address zero is the draft
   placeholder and causes action generation for the affected leg to revert.
3. Recheck the live owners and implementation addresses in the table. Rehearse execution against
   the final release addresses on both mainnet forks. Verify the upgraded TaikoToken proxy retains
   its owner, balances and supply, and each resolver returns the new template. Relay the L2
   message through the normal governance delivery path and measure its gas use.
4. Run `P=0029 pnpm proposal` from `packages/protocol` to generate `Proposal0029.action.md`.
   Review the generated calldata before submitting the proposal. Record the executed upgrade and
   registrations in the mainnet deployment logs after execution.
