# Proposal0029 — TaikoToken and vault beacon upgrades

Proposal0029 deploys the BridgedERC20V2 initialization guard from [#22449](https://github.com/taikoxyz/taiko-mono/pull/22449)
and the vault beacons from [#22460](https://github.com/taikoxyz/taiko-mono/pull/22460) on both
Ethereum and Taiko. A fresh ERC20 proxy initializes to version 2. On Ethereum, the TaikoToken
upgrade also applies the non-voting account rule to both `delegate` and `delegateBySig` through
`_delegate`, and `getVotes` returns zero for those accounts.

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

| Chain    | Vault   | Current vault implementation                 | Current bridged-token resolver entry → zero  | New vault / token implementations |
| -------- | ------- | -------------------------------------------- | -------------------------------------------- | --------------------------------- |
| Ethereum | ERC20   | `0xd429A698d19b5789ce6Eb72d8B3ae9fad3b28A92` | `0x9ccB9eBa4335096c5B64f050C3c734632D497c3b` | Pending / pending                 |
| Ethereum | ERC721  | `0x611f3Dc278A14b6ED14410Cd9d56E1721cf33802` | `0xD9c9dB7519011437C54BCD32495c0347A410bc4D` | Pending / pending                 |
| Ethereum | ERC1155 | `0xca775D0Bb8CEFe388E344f75De91Aebd0E73c58E` | `0x35001aB6f53CF9fE583653Ca3F56cae75E8C385e` | Pending / pending                 |
| Taiko    | ERC20   | `0x25D8465fD0C8D89bfdE910E47c41f4E465672B5c` | `0xD6601cdea5857338EbdEE4CF38298aff43f01431` | Pending / pending                 |
| Taiko    | ERC721  | `0x4cAb75DBE321084fD15c7AA9f7398e073A7EaBd0` | `0x71c2f41AEDe913AAEf2c62596E03702E348D6Cd0` | Pending / pending                 |
| Taiko    | ERC1155 | `0xe148CceFFcd5494301c20e047634995C60611e57` | `0x7dF8bfBf0f09e94200b6a158b421e2CCaCc4830F` | Pending / pending                 |

After the upgrade, `impl()` on each vault proxy identifies the vault logic, and
`implementation()` returns the bridged-token logic. A new token proxy reads that logic from
the vault on every call. A subsequent vault upgrade can switch all tokens following it in one
transaction, so the new logic must support existing token storage without a per-token initializer.

The vault sets each new token's owner to its own owner at creation: the DAO Controller on
Ethereum and the DelegateController on Taiko. That controller can call `upgradeBeaconTo`
on the token to select another beacon or return to the vault. Transferring vault ownership
later leaves each token's owner in place. On a beacon token `impl()` returns zero and UUPS
`upgradeTo` reverts. Previously deployed ERC-1967 tokens, including L2 TAIKO, keep their
individual implementations and vault mappings.

**ERC20 gas measurements.** With Foundry 1.4.2, solc 0.8.30 and the shared Osaka profile,
the warm transfer benchmark used 4,929 gas through the vault beacon and 3,847 through the
ERC-1967 proxy (+1,082). For a first-time inbound ERC20V2, the vault's
`onMessageInvocation` used 508,796 gas at `d4396bbf8` versus 481,804 on its parent (+26,992).
The proxy creation frame alone increased by 29,391 gas, including 27,000 to deposit 135
additional runtime bytes (305 versus 170). These are fixture measurements. To reproduce
the first receipt, trace `test_20Vault_receive_erc20_non_canonical_to_dest_chain_deploys_new_bridged_token_and_mints`
at both commits with `-vvvv`, configuring the parent fixture's resolver registrations to use
`BridgedERC20V2` so both tokens initialize to version 2.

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
Before broadcast, each script reads all three outgoing vaults' resolvers, the ERC20 vault's
quota manager, the shared resolver's owner and its three local vault registrations. A mismatch
with the intended deployment arguments aborts the script. On deployment it checks the new
vault immutables and verifies both directions of each vault/token binding.

Record the source commit, creation transactions, blocks and verified addresses, then fill
`configuredVaultsL1()` and `configuredVaultsL2()` in `Proposal0029.s.sol`. Verify each
implementation against its chain's release build. For each of the twelve deployments, record the
`forge verify-bytecode` command with its actual constructor arguments, pin its runtime code hash
in the fork test, and add its code diff to the script, this runbook and the link-sync test. Mark
each completed deployment **do not rerun**. A missing address makes the proposal builder revert.

When updating `LibL1Addrs.BRIDGED_*` and `LibL2Addrs.BRIDGED_*` to the new token logic
addresses, first pin the old addresses above in the historical Proposal0024/0025 builders and
fixtures that read those constants. Verify their committed payloads still match. From
Proposal0029 onward the live token logic is read from the vault beacon, and the three
resolver entries are zero.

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
They pin the outgoing vault implementations and resolver entries before execution. They also
exercise a previously deployed ERC20 on each chain and check a signed permit on a fresh ERC20V2.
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
