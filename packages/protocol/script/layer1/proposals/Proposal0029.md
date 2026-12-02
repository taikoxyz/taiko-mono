# Proposal0029 — TaikoToken and vault beacon upgrades

Proposal0029 brings [#22449](https://github.com/taikoxyz/taiko-mono/pull/22449) to Ethereum
mainnet and installs the vault beacons from [#22460](https://github.com/taikoxyz/taiko-mono/pull/22460)
on both Ethereum and Taiko. The token change landed on `main` at `326d51f0b`. It applies the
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

This proposal assumes both legs of every applicable proposal through Proposal0028 have executed.
The DAO Controller executes seven local actions on Ethereum and sends one governance message.
The Taiko DelegateController executes its six actions with unordered execution ID `0`.

| Order                 | Ethereum                                                                                             | Taiko                                                            |
| --------------------- | ---------------------------------------------------------------------------------------------------- | ---------------------------------------------------------------- |
| First (Ethereum only) | Upgrade `L1.TAIKO_TOKEN` with `upgradeTo`. The proxy is already initialized to version 2.            | —                                                                |
| Next three            | Upgrade the ERC20, ERC721 and ERC1155 vault proxies, in that order.                                  | Upgrade the corresponding local vault proxies in the same order. |
| Last three            | Clear `bridged_erc20`, `bridged_erc721` and `bridged_erc1155` on the shared resolver for chain ID 1. | Clear the same names on the shared resolver for chain ID 167000. |

Each vault creates new tokens as beacon proxies. The token reads its implementation from the
local vault proxy's `implementation()`. Future vault upgrades can change the logic of all tokens
following that vault in one transaction, so the replacement logic must support their existing
storage without a per-token initializer. A beacon token's owner can select a different beacon
using `upgradeBeaconTo`. Previously created ERC-1967 token proxies, including L2 TAIKO, keep
their individual implementations and existing vault mappings.

## Deployment record

The Ethereum TaikoToken implementation is already deployed. Reuse
`0x9A871574295b07d00afDbC3c4cFe26D230fa7810` for the upgrade from
`0x5C96Ff5B7F61b9E3436Ef04DA1377C8388dfC106`.
[Code diff](https://codediff.taiko.xyz/?addr=0x5C96Ff5B7F61b9E3436Ef04DA1377C8388dfC106&newimpl=0x9A871574295b07d00afDbC3c4cFe26D230fa7810&chainid=1).
Deployer `0xc6e44270c52fe1da926c605a77afa45dbd2522e7`, block 26,535,206.
[Creation transaction](https://etherscan.io/tx/0x0dc54d447b9cdbe32fa4deabba9825d1e1d49ee5c491eb2e06fcbe0c363d3550).
Its release source was [`1bda695e4`](https://github.com/taikoxyz/taiko-mono/commit/1bda695e4834815c2e470cf4204085a2c2a877b6),
with the same contracts tree as `e598875fe`. The fork test pins its runtime hash.

The earlier BridgedERC20V2 deployments on Ethereum (`0xDC9c78a20B1ddBb206Aa7B4ce0aec77470f20CbB`)
and Taiko (`0xd39600c0055AE6F6acbFcc6a70230837273031C0`) predate #22460 and lack
`upgradeBeaconTo`. Both are superseded. All twelve vault and bridged-token release addresses
are pending deployment from source that includes #22460 (`d4396bbf8`).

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
command below checks the creation bytecode independently. Run it at the TaikoToken deployment
commit with `ETHERSCAN_API_KEY` and `L1_RPC` set.

```bash
FOUNDRY_PROFILE=layer1 forge verify-bytecode 0x9A871574295b07d00afDbC3c4cFe26D230fa7810 \
  contracts/layer1/mainnet/TaikoToken.sol:TaikoToken --rpc-url "$L1_RPC" --ignore runtime
```

## Deploy the vaults and their token implementations

Run a full `pnpm install` at the repository root, then run the following from
`packages/protocol` with the release signer. Omit `--broadcast` for a simulation.

```bash
FOUNDRY_PROFILE=layer1 forge script script/layer1/mainnet/DeployProposal0029L1.s.sol \
  --rpc-url "$L1_RPC" --account "$SIGNER" --broadcast --verify
FOUNDRY_PROFILE=layer2 forge script script/layer2/mainnet/DeployProposal0029L2.s.sol \
  --rpc-url "$L2_RPC" --account "$SIGNER" --broadcast --verify
```

Each script deploys BridgedERC20V2, BridgedERC721 and BridgedERC1155 with the matching local
vault proxy, then passes those token implementations as the last argument to the three vault
constructors. The ERC20 vault keeps the L1 quota manager on Ethereum and uses zero on Taiko.
The scripts check the resolver, quota manager and both directions of each vault/token binding.

Record the source commit, creation transactions, blocks and verified addresses, then fill
`configuredVaultsL1()` and `configuredVaultsL2()` in `Proposal0029.s.sol`. Verify each
implementation against its chain's release build and add the twelve code diff links before
generating the vote payload. A missing address makes the proposal builder revert.

## Generate and rehearse the proposal

```bash
P=0029 pnpm proposal

MODE=l1dryrun FOUNDRY_PROFILE=layer1 forge script \
  script/layer1/proposals/Proposal0029.s.sol:Proposal0029 --rpc-url "$L1_RPC"
MODE=l2dryrun FOUNDRY_PROFILE=layer1 forge script \
  script/layer1/proposals/Proposal0029.s.sol:Proposal0029 --rpc-url "$L2_RPC"

L1_FORK_URL="$L1_RPC" L2_FORK_URL="$L2_RPC" \
  L1_FORK_BLOCK="$ETHEREUM_REHEARSAL_BLOCK" L2_FORK_BLOCK="$TAIKO_REHEARSAL_BLOCK" \
  FOUNDRY_PROFILE=layer1 forge test --match-contract '^Proposal0029(Fork)?Test$' -vv
```

Commit the regenerated `Proposal0029.action.md` with the filled addresses. Decode the seven L1
actions and the six L2 actions nested in the final Bridge message. Both controller dry runs
signal success with `DryrunSucceeded()`. For release rehearsal, pin archive forks after the
prerequisites and all twelve deployments and before Proposal0029 executes. The fork tests
deploy the six implementations locally on any chain whose addresses are all placeholders.
They create a token of each type with the outgoing vaults, then exercise inbound minting and
outbound transfers for those tokens and for three first-time tokens after the upgrade. Inbound
delivery simulates the Bridge context. Outbound transfers call the fork's Bridge and SignalService.
On historical forks still running the Proposal0025 bridge, the tests apply the Proposal0027
bridge upgrade locally before exercising transfers.

## Relay and reconcile

- After L1 execution, record the message and hash from the L1 Bridge's `MessageSent` event.
  Wait until the source signal is provable on Taiko, then simulate the actual proof and message.
- The message pays zero processing fee. Arrange manual delivery and fund the full invocation
  budget plus Bridge overhead. The message gas limit is 5,000,000. Estimate with the actual
  message, proof, and sender. The `L2.PERMISSIONLESS_EXECUTOR` named as the message owner
  can use the owner path. [Proposal0027 relay notes](Proposal0027.md#upgrade-safety).
- Verify the L2 Bridge reports `DONE` and the DelegateController executed all six actions.
  Check the TaikoToken proxy implementation. On both chains, read each vault's `impl()`,
  its `implementation()` and the corresponding token implementation's vault getter. Verify
  that all three local names resolve to zero with `allowZeroAddress = true`. Record the
  upgrades and resolver changes in the deployment logs.
