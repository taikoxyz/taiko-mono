# Proposal0029 — TaikoToken and bridged ERC20 implementations

Proposal0029 brings [#22449](https://github.com/taikoxyz/taiko-mono/pull/22449) to Ethereum
mainnet and Taiko mainnet. The change landed on `main` at `326d51f0b`. It applies the
non-voting account rule through `TaikoToken._delegate` for both `delegate` and `delegateBySig`,
and makes `getVotes` return zero for those accounts. `BridgedERC20V2.init` now requires a fresh
proxy and still initializes it to version 2.

The deployed L1 implementation also includes permanent voting-power renunciation from
[#21672](https://github.com/taikoxyz/taiko-mono/pull/21672) and the transient reentrancy
guard from [#22058](https://github.com/taikoxyz/taiko-mono/pull/22058). Compared with the
current TaikoToken release source (`a144a1107`), the existing storage fields retain their
slots, offsets, and types. The renunciation mapping is appended at slot 554.

## What voters will see

- On activation, `getVotes` will return zero for the Foundation Treasury and L1 ERC20 vault.
  At review time their mainnet `getVotes` values were about 276.9M and 137.9M TAIKO respectively.
  Tally and indexers that display `getVotes` can show a drop. The accounts keep their token
  balances, and their `getPastVotes` was already zero. The Optimistic Token Voting plugin uses
  `getPastVotes` at the proposal snapshot for veto weight, and both accounts still qualify under
  `isMember` because they hold tokens. The membership check accepts a positive token balance or
  positive current votes. [Plugin source](https://github.com/taikoxyz/dao-contracts/blob/76aae6e38f168f094800644778411244a424653c/src/OptimisticTokenVotingPlugin.sol).
- The legacy DAO controller (`0xfC3C4ca95a8C4e5a587373f1718CD91301d6b2D3`) is also on
  the hardcoded non-voting list. Its `getVotes` will return zero.
- Renunciation is voluntary and irreversible. The flag has no checkpoint, so once an account
  renounces, subsequent `getPastVotes` reads for that account return zero even for snapshots of
  proposals already in progress. This also suppresses voting power delegated to that account.
  The plugin reads that value when assessing or recording new vetoes. Previously recorded vetoes
  remain in the tally, and the eligible supply calculation stays the same. At activation the new
  mapping is empty.

## Governance actions

| Chain          | Executor           | Target               | Action                                                              | Current proxy implementation or resolver template |
| -------------- | ------------------ | -------------------- | ------------------------------------------------------------------- | ------------------------------------------------- |
| Ethereum (1)   | DAO Controller     | `L1.TAIKO_TOKEN`     | `upgradeTo(TAIKO_TOKEN_NEW_IMPL_L1)`                                | `0x5C96Ff5B7F61b9E3436Ef04DA1377C8388dfC106`      |
| Ethereum (1)   | DAO Controller     | `L1.SHARED_RESOLVER` | `registerAddress(1, bridged_erc20, BRIDGED_ERC20_NEW_IMPL_L1)`      | `0x9ccB9eBa4335096c5B64f050C3c734632D497c3b`      |
| Taiko (167000) | DelegateController | `L2.SHARED_RESOLVER` | `registerAddress(167000, bridged_erc20, BRIDGED_ERC20_NEW_IMPL_L2)` | `0xD6601cdea5857338EbdEE4CF38298aff43f01431`      |

Owners, the token implementation, and the two resolver entries were verified at Ethereum block
`26534765` and Taiko block `14738942`. The Ethereum token proxy was already initialized to
version 2. The upgrade uses `upgradeTo` without initializer calldata. The DAO Controller runs
the two Ethereum actions and sends the Taiko batch through the L1 Bridge. When relayed, the
DelegateController runs the local registration with unordered execution ID `0`.

Both registrations affect the template used for newly created ERC-1967 proxies. A fresh token
still initializes to V2 and uses the same local vault, metadata, and permit interface. The new
template adds the `init` guard from #22449. The compiled runtime differs from the registered
templates even after discarding the compiler metadata. For a supported V1-to-V2 migration the
proxy owner would call `upgradeToAndCall` with the new implementation and encoded
`BridgedERC20V2.init2()` in the same transaction. Existing proxies retain their own
implementation slots, including the L2 TAIKO proxy that uses `BridgedTaikoToken`.

## Deployment record

**Already deployed. Do not rerun the deployment scripts.** Rerunning them creates new implementation
addresses. The recorded deployer is `0xc6e44270c52fe1da926c605a77afa45dbd2522e7`. The source was
PR branch commit [`1bda695e4`](https://github.com/taikoxyz/taiko-mono/commit/1bda695e4834815c2e470cf4204085a2c2a877b6).
Its `packages/protocol/contracts` tree matches its main base, `e598875fe`.

| Chain    | Implementation | Deployed address                             | Block      | Creation transaction                                                                                        | Code diff                                                                                                                                                |
| -------- | -------------- | -------------------------------------------- | ---------- | ----------------------------------------------------------------------------------------------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Ethereum | TaikoToken     | `0x9A871574295b07d00afDbC3c4cFe26D230fa7810` | 26,535,206 | [`0x0dc54d44…`](https://etherscan.io/tx/0x0dc54d447b9cdbe32fa4deabba9825d1e1d49ee5c491eb2e06fcbe0c363d3550) | [Compare](https://codediff.taiko.xyz/?addr=0x5C96Ff5B7F61b9E3436Ef04DA1377C8388dfC106&newimpl=0x9A871574295b07d00afDbC3c4cFe26D230fa7810&chainid=1)      |
| Ethereum | BridgedERC20V2 | `0xDC9c78a20B1ddBb206Aa7B4ce0aec77470f20CbB` | 26,535,206 | [`0x16a8aa83…`](https://etherscan.io/tx/0x16a8aa83a0434274b1f13722dd0db13b3c461934164859be6a1e19f37bd3d707) | [Compare](https://codediff.taiko.xyz/?addr=0x9ccB9eBa4335096c5B64f050C3c734632D497c3b&newimpl=0xDC9c78a20B1ddBb206Aa7B4ce0aec77470f20CbB&chainid=1)      |
| Taiko    | BridgedERC20V2 | `0xd39600c0055AE6F6acbFcc6a70230837273031C0` | 14,741,590 | [`0x64d1896b…`](https://taikoscan.io/tx/0x64d1896ba4c44d2b123c3f40f447136ea9beb77f802efb4f5642ba07c7b69401) | [Compare](https://codediff.taiko.xyz/?addr=0xD6601cdea5857338EbdEE4CF38298aff43f01431&newimpl=0xd39600c0055AE6F6acbFcc6a70230837273031C0&chainid=167000) |

The on-chain runtimes matched the local builds, including compiler metadata, after masking the
compiler's immutable offsets. The TaikoToken implementation returned the ERC-1967 implementation
slot from `proxiableUUID()`, and both templates reported their chain's vault from `erc20Vault()`.
The fork tests pin the full deployed runtime hash of all three implementations.

The metadata hash matches only after a full `pnpm install`. Foundry then auto-detects the
`optimism/`, `p256-verifier/`, `risc0-ethereum/`, `sp1-contracts/`, and `urc/` remappings
from `node_modules`, and remappings are part of the metadata. With a partial install the
executable code still matches, but the metadata hash does not.

Etherscan shows the TaikoToken implementation only as a Similar Match to
`0xcc9AEbb03b8fe319cf92ba572407272e1f443f5a`. That contract is an identical build deployed
earlier, at Ethereum block 26,535,094, by `0x1d2d1bb9d180541e88a6a682acf3f61c1605b190`. The
same sender also deployed an L1 template at `0x76f5c29d114835de94155d4b6ff5a269bc24ba81`.
Neither contract is used by this proposal. The two TaikoToken runtimes differ only in the
contract's own address, which UUPS embeds as an immutable. The source Etherscan shows is
therefore the deployed source, but the page names the other contract, and the TaikoToken
codediff link loads that contract's verified source. Etherscan re-verifies a Similar Match as
an exact match only after it whitelists the deployer. Until then, the `forge verify-bytecode`
commands below check the creation bytecode independently. Both templates show an exact match
on Etherscan and Taikoscan.

To verify the creation bytecode, run these commands from `packages/protocol` at the deployed
source commit with `ETHERSCAN_API_KEY`, `L1_RPC`, and `L2_RPC` set.

```bash
FOUNDRY_PROFILE=layer1 forge verify-bytecode 0x9A871574295b07d00afDbC3c4cFe26D230fa7810 \
  contracts/layer1/mainnet/TaikoToken.sol:TaikoToken --rpc-url "$L1_RPC" --ignore runtime
FOUNDRY_PROFILE=layer1 forge verify-bytecode 0xDC9c78a20B1ddBb206Aa7B4ce0aec77470f20CbB \
  contracts/shared/vault/BridgedERC20V2.sol:BridgedERC20V2 --rpc-url "$L1_RPC" --ignore runtime \
  --constructor-args 0x996282cA11E5DEb6B5D122CC3B9A1FcAAD4415Ab
FOUNDRY_PROFILE=layer2 forge verify-bytecode 0xd39600c0055AE6F6acbFcc6a70230837273031C0 \
  contracts/shared/vault/BridgedERC20V2.sol:BridgedERC20V2 --rpc-url "$L2_RPC" --ignore runtime \
  --constructor-args 0x1670000000000000000000000000000000000002
```

## Generate and rehearse the proposal

```bash
P=0029 pnpm proposal

MODE=l1dryrun FOUNDRY_PROFILE=layer1 forge script \
  script/layer1/proposals/Proposal0029.s.sol:Proposal0029 --rpc-url "$L1_RPC"
MODE=l2dryrun FOUNDRY_PROFILE=layer1 forge script \
  script/layer1/proposals/Proposal0029.s.sol:Proposal0029 --rpc-url "$L2_RPC"

L1_FORK_URL="$L1_RPC" L2_FORK_URL="$L2_RPC" L1_FORK_BLOCK=26535206 L2_FORK_BLOCK=14741590 \
  FOUNDRY_PROFILE=layer1 \
  forge test --match-contract '^Proposal0029(Fork)?Test$' -vv
```

Both dry runs are simulations and report success through `DryrunSucceeded()`. Review the
generated `Proposal0029.action.md`. The unit test always compares it to the production batch
and checks the nested L2 action. For pinned forks, use archive RPCs and choose blocks with all
release implementations deployed and before governance execution. The commands above use the
deployment blocks. The fork tests simulate the Bridge context for delivery.

## Relay and reconcile

- After L1 execution, record the message and hash from the L1 Bridge's `MessageSent` event.
  Wait until the source signal is provable on Taiko, then obtain and simulate the real proof
  against the emitted message before submitting the L2 relay.
- The message pays zero processing fee. Relayers running in profitable-only mode skip it, so
  arrange manual delivery. The message carries a 5,000,000 gas limit. If Proposal0027's L2 upgrade
  executes first, fund the relayer path's full invocation budget plus Bridge overhead. Estimate
  with the actual message, proof, and sender. The `L2.PERMISSIONLESS_EXECUTOR` named as the
  message owner can use the owner path. See [Proposal0027 relay notes](Proposal0027.md#upgrade-safety).
- Verify the L2 Bridge reports `DONE` for this message hash and the L2 DelegateController
  emitted `ActionExecuted` for the expected resolver registration in the same receipt.
  Check the L1 token implementation and both resolver entries against the proposal addresses.
  Record the upgrade and both registrations in the deployment logs.
- In the post-execution update, first pin Proposal0024's historical template addresses in its
  builder and in the L1 and L2 deployment fixtures in `Proposal0024Fork.t.sol`. Verify its
  committed action file and fork tests. Then update
  `LibL1Addrs.BRIDGED_ERC20` and `LibL2Addrs.BRIDGED_ERC20` to the newly registered addresses.
  Proposal0024 currently reads those constants directly, so changing them first would change
  the historical calldata.
