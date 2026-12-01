# Proposal0029 — TaikoToken and bridged ERC20 implementations

Proposal0029 brings [#22449](https://github.com/taikoxyz/taiko-mono/pull/22449) to Ethereum
mainnet and Taiko mainnet. The change landed on `main` at `326d51f0b`. It applies the
non-voting account rule through `TaikoToken._delegate` for both `delegate` and `delegateBySig`,
and makes `getVotes` return zero for those accounts. `BridgedERC20V2.init` now requires a fresh
proxy and still initializes it to version 2.

The L1 implementation built from `main` also includes permanent voting-power renunciation from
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

## Deploy and verify

Run from `packages/protocol` with the implementation source pinned to a commit on `main`
that includes #22449, using the same commit and build profiles for verification. Set
`L1_RPC`, `L2_RPC`, `ETHERSCAN_API_KEY`, and `DEPLOYER` (the public address of the deployer).
Use an existing Foundry keystore named `mainnet-deployer`, or import one with
`cast wallet import mainnet-deployer --interactive`. Enter its password at the Forge prompt.
Simulate each command first by omitting `--account mainnet-deployer --broadcast --verify`.

```bash
FOUNDRY_PROFILE=layer1 forge script \
  script/layer1/mainnet/DeployProposal0029L1.s.sol:DeployProposal0029L1 \
  --rpc-url "$L1_RPC" --sender "$DEPLOYER" --account mainnet-deployer --broadcast --verify
FOUNDRY_PROFILE=layer2 forge script \
  script/layer2/mainnet/DeployProposal0029L2.s.sol:DeployProposal0029L2 \
  --rpc-url "$L2_RPC" --sender "$DEPLOYER" --account mainnet-deployer --broadcast --verify
```

The three deployed addresses are set in `Proposal0029.s.sol` and encoded in
`Proposal0029.action.md`.

| Chain    | Implementation   | Address                                      |
| -------- | ---------------- | -------------------------------------------- |
| Ethereum | `TaikoToken`     | `0x9A871574295b07d00afDbC3c4cFe26D230fa7810` |
| Ethereum | `BridgedERC20V2` | `0xDC9c78a20B1ddBb206Aa7B4ce0aec77470f20CbB` |
| Taiko    | `BridgedERC20V2` | `0xd39600c0055AE6F6acbFcc6a70230837273031C0` |

The on-chain runtime matched the local build, including compiler metadata, after masking the
compiler's immutable offsets. The TaikoToken implementation returned the ERC-1967 implementation
slot from `proxiableUUID()`, and both templates reported their chain's vault from `erc20Vault()`.

## Generate and rehearse the proposal

```bash
P=0029 pnpm proposal

MODE=l1dryrun FOUNDRY_PROFILE=layer1 forge script \
  script/layer1/proposals/Proposal0029.s.sol:Proposal0029 --rpc-url "$L1_RPC"
MODE=l2dryrun FOUNDRY_PROFILE=layer1 forge script \
  script/layer1/proposals/Proposal0029.s.sol:Proposal0029 --rpc-url "$L2_RPC"

L1_FORK_URL="$L1_RPC" L2_FORK_URL="$L2_RPC" FOUNDRY_PROFILE=layer1 \
  forge test --match-contract '^Proposal0029(Fork)?Test$' -vv
```

Both dry runs are simulations and report success through `DryrunSucceeded()`. Review the
generated `Proposal0029.action.md`. The unit test compares it to the production batch and
checks the nested L2 action after the addresses are set. The draft also exercises this message
wrapping with stand-in addresses. The fork tests check exact configured
implementations once deployed, and use locally deployed implementations while the proposal is
a draft. Set `L1_FORK_BLOCK` and `L2_FORK_BLOCK` to pre-execution blocks where the release
implementations existed to reproduce the final rehearsal. The fork tests simulate the Bridge
context for delivery. Rehearse the full relay with the final payload and proof before execution.

## Relay and reconcile

- The L2 message carries a 5,000,000 gas limit. If Proposal0027's L2 upgrade executes first,
  the relayer path must fund the full invocation budget plus Bridge overhead. Estimate using
  the actual message, proof, and sender. The `L2.PERMISSIONLESS_EXECUTOR` named as the message
  owner can use the owner path. See [Proposal0027 relay notes](Proposal0027.md#upgrade-safety).
- After execution and relay, check the L1 token implementation and both resolver entries
  against the proposal addresses. Record the upgrade and both registrations in the mainnet
  deployment logs.
- In the post-execution update, first pin Proposal0024's two historical template addresses
  in its builder and verify its committed action file. Then update
  `LibL1Addrs.BRIDGED_ERC20` and `LibL2Addrs.BRIDGED_ERC20` to the newly registered addresses.
  Proposal0024 currently reads those constants directly, so changing them first would change
  the historical calldata.
