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

| Chain    | Vault   | Outgoing vault logic                         | New vault logic                                                                                                                                                                                                                                                                                  | Resolver template to clear                   | New token logic                                                                                                                                                                                                                                                                                  |
| -------- | ------- | -------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ | -------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| Ethereum | ERC20   | `0xd429A698d19b5789ce6Eb72d8B3ae9fad3b28A92` | [`0x035D3Ae28fE53e064775F1BBb46be716b8D09C8D`](https://codediff.taiko.xyz/?addr=0xd429A698d19b5789ce6Eb72d8B3ae9fad3b28A92&newimpl=0x035D3Ae28fE53e064775F1BBb46be716b8D09C8D&chainid=1) ([tx](https://etherscan.io/tx/0xdfc33119d98ea990bb2ba37cf6084da3d4b9dfdcf954e48db4310e3dd97dc355))      | `0x9ccB9eBa4335096c5B64f050C3c734632D497c3b` | [`0xA51B040b4E6eBB1c484131eF42589b26deCe74B9`](https://codediff.taiko.xyz/?addr=0x9ccB9eBa4335096c5B64f050C3c734632D497c3b&newimpl=0xA51B040b4E6eBB1c484131eF42589b26deCe74B9&chainid=1) ([tx](https://etherscan.io/tx/0xea336213c9dfdd6282084499f53822c4b4acd0a6887383da4a983adc47bef3ee))      |
| Ethereum | ERC721  | `0x611f3Dc278A14b6ED14410Cd9d56E1721cf33802` | [`0xF166BEEc87503e997c88b090605F25f31F65A628`](https://codediff.taiko.xyz/?addr=0x611f3Dc278A14b6ED14410Cd9d56E1721cf33802&newimpl=0xF166BEEc87503e997c88b090605F25f31F65A628&chainid=1) ([tx](https://etherscan.io/tx/0x5badd201bd0ea821b2beddbea6b280d9e6b5438b8f18a60ca0b0d382d2a06c0c))      | `0xD9c9dB7519011437C54BCD32495c0347A410bc4D` | [`0x94563F84f8B5Bb5d54695a4b875e64856b5e592A`](https://codediff.taiko.xyz/?addr=0xD9c9dB7519011437C54BCD32495c0347A410bc4D&newimpl=0x94563F84f8B5Bb5d54695a4b875e64856b5e592A&chainid=1) ([tx](https://etherscan.io/tx/0x08976f258d1e8b61473cbf8abe02f68fc2cbd3226bf76563eb2cf35beb61f597))      |
| Ethereum | ERC1155 | `0xca775D0Bb8CEFe388E344f75De91Aebd0E73c58E` | [`0xd1164BF04da699FAc42188D8a5d0561611850Ee8`](https://codediff.taiko.xyz/?addr=0xca775D0Bb8CEFe388E344f75De91Aebd0E73c58E&newimpl=0xd1164BF04da699FAc42188D8a5d0561611850Ee8&chainid=1) ([tx](https://etherscan.io/tx/0xbb107e40440fd6ef570f63a4f2156430c4fee412a893d91c362600cad033a7c4))      | `0x35001aB6f53CF9fE583653Ca3F56cae75E8C385e` | [`0x10050d29cD19a7B18D0A34106965FAf318694ABF`](https://codediff.taiko.xyz/?addr=0x35001aB6f53CF9fE583653Ca3F56cae75E8C385e&newimpl=0x10050d29cD19a7B18D0A34106965FAf318694ABF&chainid=1) ([tx](https://etherscan.io/tx/0x4248e4f55cd0f70b500460782b1e7619eeb273d7b132a41beadfd6cdfd330aa7))      |
| Taiko    | ERC20   | `0x25D8465fD0C8D89bfdE910E47c41f4E465672B5c` | [`0x94563F84f8B5Bb5d54695a4b875e64856b5e592A`](https://codediff.taiko.xyz/?addr=0x25D8465fD0C8D89bfdE910E47c41f4E465672B5c&newimpl=0x94563F84f8B5Bb5d54695a4b875e64856b5e592A&chainid=167000) ([tx](https://taikoscan.io/tx/0xc4331876beb59ffafe0b32c8bbf2db28a6f500738807633df8e693a7f6338bf7)) | `0xD6601cdea5857338EbdEE4CF38298aff43f01431` | [`0x9A871574295b07d00afDbC3c4cFe26D230fa7810`](https://codediff.taiko.xyz/?addr=0xD6601cdea5857338EbdEE4CF38298aff43f01431&newimpl=0x9A871574295b07d00afDbC3c4cFe26D230fa7810&chainid=167000) ([tx](https://taikoscan.io/tx/0x90e4d0f162c5addbec0fd037038821dc231857ce11b3fe00aea7c899bb4e97e6)) |
| Taiko    | ERC721  | `0x4cAb75DBE321084fD15c7AA9f7398e073A7EaBd0` | [`0x10050d29cD19a7B18D0A34106965FAf318694ABF`](https://codediff.taiko.xyz/?addr=0x4cAb75DBE321084fD15c7AA9f7398e073A7EaBd0&newimpl=0x10050d29cD19a7B18D0A34106965FAf318694ABF&chainid=167000) ([tx](https://taikoscan.io/tx/0x3320085139d3fa561371da000731f1bdeb6cf3f5cfeaac6b5f02d6d7d591e143)) | `0x71c2f41AEDe913AAEf2c62596E03702E348D6Cd0` | [`0xDC9c78a20B1ddBb206Aa7B4ce0aec77470f20CbB`](https://codediff.taiko.xyz/?addr=0x71c2f41AEDe913AAEf2c62596E03702E348D6Cd0&newimpl=0xDC9c78a20B1ddBb206Aa7B4ce0aec77470f20CbB&chainid=167000) ([tx](https://taikoscan.io/tx/0x58087f1dd607c64b575f19dca330b57f9d5390b7cb9273322056935aa12fb15d)) |
| Taiko    | ERC1155 | `0xe148CceFFcd5494301c20e047634995C60611e57` | [`0x035D3Ae28fE53e064775F1BBb46be716b8D09C8D`](https://codediff.taiko.xyz/?addr=0xe148CceFFcd5494301c20e047634995C60611e57&newimpl=0x035D3Ae28fE53e064775F1BBb46be716b8D09C8D&chainid=167000) ([tx](https://taikoscan.io/tx/0x6214c3d297296e7fd8c5169bc6ae8912d83c9f1e020ba4290b3ce4157d60bc1d)) | `0x7dF8bfBf0f09e94200b6a158b421e2CCaCc4830F` | [`0xA51B040b4E6eBB1c484131eF42589b26deCe74B9`](https://codediff.taiko.xyz/?addr=0x7dF8bfBf0f09e94200b6a158b421e2CCaCc4830F&newimpl=0xA51B040b4E6eBB1c484131eF42589b26deCe74B9&chainid=167000) ([tx](https://taikoscan.io/tx/0x339fa282c2c0907778030b807b382152546339d3a855f195abb611361237d248)) |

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
`upgradeBeaconTo`. Both are superseded.

**All twelve vault and bridged-token implementations are deployed. Do not rerun either deployment
script.** The deployer was `0xc6e44270c52fe1da926c605a77afa45dbd2522e7` on both chains.
The creation receipts in the governance table above are at Ethereum block **26,540,199** and
Taiko block **14,771,640**. Several addresses recur across chains with different contract types.
Use the chain ID and address together.

All twelve creation transactions match the corresponding layer profile's compiled creation
bytecode and ABI-encoded constructor arguments byte for byte at [`14e962fa2`](https://github.com/taikoxyz/taiko-mono/commit/14e962fa2e0e75064ee000afad6d83a67b853dd4).
The deployed runtimes also match the local artifacts, including metadata, after masking the
compiler-reported immutable offsets. The fork tests pin all twelve full on-chain runtime hashes
and check the immutable bindings through the vault proxies and token implementations.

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

## Verify the twelve deployments

After a full `pnpm install` at the release commit, run from `packages/protocol` with
`ETHERSCAN_API_KEY`, `L1_RPC` and `L2_RPC` set. The token constructors bind each token to
its local vault proxy. Each vault constructor ends with the new token logic address.
Before broadcasting, the deployment scripts check all three outgoing vaults' resolvers,
the ERC20 quota manager, and the resolver's owner and local vault registrations.

```bash
verify() {
  local contract="$1" address="$2" signature="$3"
  shift 3
  FOUNDRY_PROFILE="$profile" forge verify-bytecode "$address" \
    "contracts/shared/vault/$contract.sol:$contract" --rpc-url "$rpc" \
    --encoded-constructor-args "$(cast abi-encode "$signature" "$@")"
}

profile=layer1
rpc="$L1_RPC"
verify BridgedERC20V2 0xA51B040b4E6eBB1c484131eF42589b26deCe74B9 'args(address)' 0x996282cA11E5DEb6B5D122CC3B9A1FcAAD4415Ab
verify BridgedERC721 0x94563F84f8B5Bb5d54695a4b875e64856b5e592A 'args(address)' 0x0b470dd3A0e1C41228856Fb319649E7c08f419Aa
verify BridgedERC1155 0x10050d29cD19a7B18D0A34106965FAf318694ABF 'args(address)' 0xaf145913EA4a56BE22E120ED9C24589659881702
verify ERC20Vault 0x035D3Ae28fE53e064775F1BBb46be716b8D09C8D 'args(address,address,address)' 0x8Efa01564425692d0a0838DC10E300BD310Cb43e 0xBaCb003f0B13CeAF09Eb9Baf5915A640BD4Bc6cC 0xA51B040b4E6eBB1c484131eF42589b26deCe74B9
verify ERC721Vault 0xF166BEEc87503e997c88b090605F25f31F65A628 'args(address,address)' 0x8Efa01564425692d0a0838DC10E300BD310Cb43e 0x94563F84f8B5Bb5d54695a4b875e64856b5e592A
verify ERC1155Vault 0xd1164BF04da699FAc42188D8a5d0561611850Ee8 'args(address,address)' 0x8Efa01564425692d0a0838DC10E300BD310Cb43e 0x10050d29cD19a7B18D0A34106965FAf318694ABF

profile=layer2
rpc="$L2_RPC"
verify BridgedERC20V2 0x9A871574295b07d00afDbC3c4cFe26D230fa7810 'args(address)' 0x1670000000000000000000000000000000000002
verify BridgedERC721 0xDC9c78a20B1ddBb206Aa7B4ce0aec77470f20CbB 'args(address)' 0x1670000000000000000000000000000000000003
verify BridgedERC1155 0xA51B040b4E6eBB1c484131eF42589b26deCe74B9 'args(address)' 0x1670000000000000000000000000000000000004
verify ERC20Vault 0x94563F84f8B5Bb5d54695a4b875e64856b5e592A 'args(address,address,address)' 0x2ea05A9CD06984Cf533a1829d8b0BE6289a43984 0x0000000000000000000000000000000000000000 0x9A871574295b07d00afDbC3c4cFe26D230fa7810
verify ERC721Vault 0x10050d29cD19a7B18D0A34106965FAf318694ABF 'args(address,address)' 0x2ea05A9CD06984Cf533a1829d8b0BE6289a43984 0xDC9c78a20B1ddBb206Aa7B4ce0aec77470f20CbB
verify ERC1155Vault 0x035D3Ae28fE53e064775F1BBb46be716b8D09C8D 'args(address,address)' 0x2ea05A9CD06984Cf533a1829d8b0BE6289a43984 0xA51B040b4E6eBB1c484131eF42589b26deCe74B9
```

The address libraries now name the new token logic. Proposal0024 and Proposal0025 retain
their original template addresses for historical payloads and rehearsals. Once Proposal0029
executes, the local `bridged_*` resolver entries are zero and each vault supplies token logic
through `implementation()`.

## Generate and rehearse the proposal

```bash
P=0029 pnpm proposal

MODE=l1dryrun FOUNDRY_PROFILE=layer1 forge script \
  script/layer1/proposals/Proposal0029.s.sol:Proposal0029 --rpc-url "$L1_RPC" --fork-block-number 26540199
MODE=l2dryrun FOUNDRY_PROFILE=layer1 forge script \
  script/layer1/proposals/Proposal0029.s.sol:Proposal0029 --rpc-url "$L2_RPC" --fork-block-number 14771640

L1_FORK_URL="$L1_RPC" L2_FORK_URL="$L2_RPC" \
  L1_FORK_BLOCK=26540199 L2_FORK_BLOCK=14771640 \
  FOUNDRY_PROFILE=layer1 forge test --match-contract '^Proposal0029(Fork)?Test$' -vv
```

The committed [Proposal0029.action.md](Proposal0029.action.md) contains the production batch. Verify the seven L1
actions and the six L2 actions nested in the final Bridge message. Both controller dry runs returned
`DryrunSucceeded()` at the deployment blocks above. The fork tests use the deployed implementations.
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
