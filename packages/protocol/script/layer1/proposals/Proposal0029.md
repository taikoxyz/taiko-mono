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
- The current implementation already rejects direct `delegate(address(0))`. With the upgrade,
  signed delegations to the zero address also revert with `TT_NON_VOTING_ACCOUNT`.
- Renunciation is voluntary and irreversible. The flag has no checkpoint, so once an account
  renounces, subsequent `getPastVotes` reads for that account return zero even for snapshots of
  proposals already in progress. This also suppresses voting power delegated to that account.
  The plugin reads that value when assessing or recording new vetoes. Previously recorded vetoes
  remain in the tally, and the eligible supply calculation stays the same. At activation the new
  mapping is empty.

## Governance actions

This proposal assumes both legs of every applicable proposal through Proposal0028 have executed.

**Ethereum: 8 actions, executed by the DAO Controller.**

1. `upgradeTo` on the TaikoToken proxy `0x10dea67478c5F8C5E2D90e5E9B26dBe60c54d800`. The proxy is
   already initialized to version 2.
2. `upgradeTo` on the ERC20 vault proxy `0x996282cA11E5DEb6B5D122CC3B9A1FcAAD4415Ab`.
3. `upgradeTo` on the ERC721 vault proxy `0x0b470dd3A0e1C41228856Fb319649E7c08f419Aa`.
4. `upgradeTo` on the ERC1155 vault proxy `0xaf145913EA4a56BE22E120ED9C24589659881702`.
5. `registerAddress` on the shared resolver `0x8Efa01564425692d0a0838DC10E300BD310Cb43e`, setting
   `bridged_erc20` for chain ID 1 to `address(0)`.
6. The same for `bridged_erc721`.
7. The same for `bridged_erc1155`.
8. `sendMessage` on the L1 Bridge `0xd60247c6848B7Ca29eDdF63AA924E53dB6Ddd8EC`, appended by
   `BuildProposal`: the Taiko batch below to the DelegateController
   `0xfA06E15B8b4c5BF3FC5d9cfD083d45c53Cbe8C7C`, with `gasLimit = 5_000_000`, no value or fee, and
   `destOwner` = `PERMISSIONLESS_EXECUTOR` `0x4EBeC8a624ac6f01Bb6C7F13947E6Af3727319CA`.

**Taiko: 6 actions, executed by the DelegateController with unordered execution ID `0`.**

1. `upgradeTo` on the ERC20 vault proxy `0x1670000000000000000000000000000000000002`.
2. `upgradeTo` on the ERC721 vault proxy `0x1670000000000000000000000000000000000003`.
3. `upgradeTo` on the ERC1155 vault proxy `0x1670000000000000000000000000000000000004`.
4. `registerAddress` on the shared resolver `0x2ea05A9CD06984Cf533a1829d8b0BE6289a43984`, setting
   `bridged_erc20` for chain ID 167000 to `address(0)`.
5. The same for `bridged_erc721`.
6. The same for `bridged_erc1155`.

Each upgrade's outgoing and new implementation, and each cleared resolver template:

| Chain    | Contract      | Outgoing logic                               | New logic                                                                                                                                                                                                                                                                                        | Resolver template to clear                   | New token logic                                                                                                                                                                                                                                                                                  |
| -------- | ------------- | -------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ | -------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| Ethereum | TaikoToken    | `0x5C96Ff5B7F61b9E3436Ef04DA1377C8388dfC106` | [`0x9A871574295b07d00afDbC3c4cFe26D230fa7810`](https://codediff.taiko.xyz/?addr=0x5C96Ff5B7F61b9E3436Ef04DA1377C8388dfC106&newimpl=0x9A871574295b07d00afDbC3c4cFe26D230fa7810&chainid=1) ([tx](https://etherscan.io/tx/0x0dc54d447b9cdbe32fa4deabba9825d1e1d49ee5c491eb2e06fcbe0c363d3550))      | —                                            | —                                                                                                                                                                                                                                                                                                |
| Ethereum | ERC20 vault   | `0xd429A698d19b5789ce6Eb72d8B3ae9fad3b28A92` | [`0x035D3Ae28fE53e064775F1BBb46be716b8D09C8D`](https://codediff.taiko.xyz/?addr=0xd429A698d19b5789ce6Eb72d8B3ae9fad3b28A92&newimpl=0x035D3Ae28fE53e064775F1BBb46be716b8D09C8D&chainid=1) ([tx](https://etherscan.io/tx/0xdfc33119d98ea990bb2ba37cf6084da3d4b9dfdcf954e48db4310e3dd97dc355))      | `0x9ccB9eBa4335096c5B64f050C3c734632D497c3b` | [`0xA51B040b4E6eBB1c484131eF42589b26deCe74B9`](https://codediff.taiko.xyz/?addr=0x9ccB9eBa4335096c5B64f050C3c734632D497c3b&newimpl=0xA51B040b4E6eBB1c484131eF42589b26deCe74B9&chainid=1) ([tx](https://etherscan.io/tx/0xea336213c9dfdd6282084499f53822c4b4acd0a6887383da4a983adc47bef3ee))      |
| Ethereum | ERC721 vault  | `0x611f3Dc278A14b6ED14410Cd9d56E1721cf33802` | [`0xF166BEEc87503e997c88b090605F25f31F65A628`](https://codediff.taiko.xyz/?addr=0x611f3Dc278A14b6ED14410Cd9d56E1721cf33802&newimpl=0xF166BEEc87503e997c88b090605F25f31F65A628&chainid=1) ([tx](https://etherscan.io/tx/0x5badd201bd0ea821b2beddbea6b280d9e6b5438b8f18a60ca0b0d382d2a06c0c))      | `0xD9c9dB7519011437C54BCD32495c0347A410bc4D` | [`0x94563F84f8B5Bb5d54695a4b875e64856b5e592A`](https://codediff.taiko.xyz/?addr=0xD9c9dB7519011437C54BCD32495c0347A410bc4D&newimpl=0x94563F84f8B5Bb5d54695a4b875e64856b5e592A&chainid=1) ([tx](https://etherscan.io/tx/0x08976f258d1e8b61473cbf8abe02f68fc2cbd3226bf76563eb2cf35beb61f597))      |
| Ethereum | ERC1155 vault | `0xca775D0Bb8CEFe388E344f75De91Aebd0E73c58E` | [`0xd1164BF04da699FAc42188D8a5d0561611850Ee8`](https://codediff.taiko.xyz/?addr=0xca775D0Bb8CEFe388E344f75De91Aebd0E73c58E&newimpl=0xd1164BF04da699FAc42188D8a5d0561611850Ee8&chainid=1) ([tx](https://etherscan.io/tx/0xbb107e40440fd6ef570f63a4f2156430c4fee412a893d91c362600cad033a7c4))      | `0x35001aB6f53CF9fE583653Ca3F56cae75E8C385e` | [`0x10050d29cD19a7B18D0A34106965FAf318694ABF`](https://codediff.taiko.xyz/?addr=0x35001aB6f53CF9fE583653Ca3F56cae75E8C385e&newimpl=0x10050d29cD19a7B18D0A34106965FAf318694ABF&chainid=1) ([tx](https://etherscan.io/tx/0x4248e4f55cd0f70b500460782b1e7619eeb273d7b132a41beadfd6cdfd330aa7))      |
| Taiko    | ERC20 vault   | `0x25D8465fD0C8D89bfdE910E47c41f4E465672B5c` | [`0x94563F84f8B5Bb5d54695a4b875e64856b5e592A`](https://codediff.taiko.xyz/?addr=0x25D8465fD0C8D89bfdE910E47c41f4E465672B5c&newimpl=0x94563F84f8B5Bb5d54695a4b875e64856b5e592A&chainid=167000) ([tx](https://taikoscan.io/tx/0xc4331876beb59ffafe0b32c8bbf2db28a6f500738807633df8e693a7f6338bf7)) | `0xD6601cdea5857338EbdEE4CF38298aff43f01431` | [`0x9A871574295b07d00afDbC3c4cFe26D230fa7810`](https://codediff.taiko.xyz/?addr=0xD6601cdea5857338EbdEE4CF38298aff43f01431&newimpl=0x9A871574295b07d00afDbC3c4cFe26D230fa7810&chainid=167000) ([tx](https://taikoscan.io/tx/0x90e4d0f162c5addbec0fd037038821dc231857ce11b3fe00aea7c899bb4e97e6)) |
| Taiko    | ERC721 vault  | `0x4cAb75DBE321084fD15c7AA9f7398e073A7EaBd0` | [`0x10050d29cD19a7B18D0A34106965FAf318694ABF`](https://codediff.taiko.xyz/?addr=0x4cAb75DBE321084fD15c7AA9f7398e073A7EaBd0&newimpl=0x10050d29cD19a7B18D0A34106965FAf318694ABF&chainid=167000) ([tx](https://taikoscan.io/tx/0x3320085139d3fa561371da000731f1bdeb6cf3f5cfeaac6b5f02d6d7d591e143)) | `0x71c2f41AEDe913AAEf2c62596E03702E348D6Cd0` | [`0xDC9c78a20B1ddBb206Aa7B4ce0aec77470f20CbB`](https://codediff.taiko.xyz/?addr=0x71c2f41AEDe913AAEf2c62596E03702E348D6Cd0&newimpl=0xDC9c78a20B1ddBb206Aa7B4ce0aec77470f20CbB&chainid=167000) ([tx](https://taikoscan.io/tx/0x58087f1dd607c64b575f19dca330b57f9d5390b7cb9273322056935aa12fb15d)) |
| Taiko    | ERC1155 vault | `0xe148CceFFcd5494301c20e047634995C60611e57` | [`0x035D3Ae28fE53e064775F1BBb46be716b8D09C8D`](https://codediff.taiko.xyz/?addr=0xe148CceFFcd5494301c20e047634995C60611e57&newimpl=0x035D3Ae28fE53e064775F1BBb46be716b8D09C8D&chainid=167000) ([tx](https://taikoscan.io/tx/0x6214c3d297296e7fd8c5169bc6ae8912d83c9f1e020ba4290b3ce4157d60bc1d)) | `0x7dF8bfBf0f09e94200b6a158b421e2CCaCc4830F` | [`0xA51B040b4E6eBB1c484131eF42589b26deCe74B9`](https://codediff.taiko.xyz/?addr=0x7dF8bfBf0f09e94200b6a158b421e2CCaCc4830F&newimpl=0xA51B040b4E6eBB1c484131eF42589b26deCe74B9&chainid=167000) ([tx](https://taikoscan.io/tx/0x339fa282c2c0907778030b807b382152546339d3a855f195abb611361237d248)) |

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

**Gas.** In the Foundry fixture, a warm ERC20 transfer through the vault beacon costs about
1,100 more gas than through an ERC-1967 proxy. Delivering a first-time ERC20 costs about 27,000
more gas in the fixture because the beacon proxy's runtime is 135 bytes larger.

## Deployment record

**All twelve vault and bridged-token implementations are deployed. Do not rerun either deployment
script.** Deployer `0xc6e44270c52fe1da926c605a77afa45dbd2522e7` created them at Ethereum block
**26,540,199** and Taiko block **14,771,640**. The governance table above links each creation
transaction. Because one deployer served both chains, several addresses hold different contracts
on each chain, so always pair an address with its chain ID. The deployer's earlier BridgedERC20V2 deployments
(`0xDC9c78a20B1ddBb206Aa7B4ce0aec77470f20CbB` on Ethereum, `0xd39600c0055AE6F6acbFcc6a70230837273031C0`
on Taiko) predate #22460 and are superseded.

All twelve creation transactions match the compiled creation bytecode plus ABI-encoded constructor
arguments at [`14e962fa2`](https://github.com/taikoxyz/taiko-mono/commit/14e962fa2e0e75064ee000afad6d83a67b853dd4)
byte for byte, and the fork tests pin all twelve runtime code hashes. The metadata hash matches only
after a full `pnpm install`, because the remappings Foundry auto-detects from `node_modules` are
part of the metadata.

The L1 TaikoToken creation transaction matches its release build at
[`1bda695e4`](https://github.com/taikoxyz/taiko-mono/commit/1bda695e4834815c2e470cf4204085a2c2a877b6)
byte for byte. In TaikoToken's compiler inputs, #22460 changed only a comment and whitespace
in `LibNames.sol`. Building at post-#22460 `main` (`d4396bbf8`) produces identical executable
code and a different Solidity metadata hash. The proposal uses the original release.

On 2026-12-02 the Etherscan V2 API returned verified source directly for all twelve vault and
bridged-token implementations. For L1 TaikoToken it reported a Similar Match to the earlier
`0xcc9AEbb03B8fE319cF92bA572407272E1F443F5a` deployment. The runtimes differ only in the UUPS
self-address immutable. Resubmitting the original release input returned `Already Verified` and
the proposal address still showed a Similar Match. Before voting, the deployer should verify
ownership with Etherscan, request permission to reverify, and confirm Exact Match on the proposal
address. Also check that all thirteen CodeDiff links in the governance table render their diffs.
[Etherscan's Similar Match verification procedure](https://info.etherscan.com/update-on-similar-match-contract-verification/).

If CodeDiff reports `Invalid API Key (#err2)`, compare the explorer sources locally. From an
empty directory, use the chain ID and the old and new addresses from one table link. Cast reads
`ETHERSCAN_API_KEY` from the environment.

```bash
cast source --chain "$CHAIN_ID" -d old "$OLD_IMPL"
cast source --chain "$CHAIN_ID" -d new "$NEW_IMPL"
git diff --no-index -- old new
```

To reproduce the TaikoToken creation bytecode, run at `1bda695e4` with `ETHERSCAN_API_KEY` and
`L1_RPC` set.

```bash
FOUNDRY_PROFILE=layer1 forge verify-bytecode 0x9A871574295b07d00afDbC3c4cFe26D230fa7810 \
  contracts/layer1/mainnet/TaikoToken.sol:TaikoToken --rpc-url "$L1_RPC" --ignore runtime
```

## Verify the twelve deployments

After a full `pnpm install` at the release commit, run from `packages/protocol` with
`ETHERSCAN_API_KEY`, `L1_RPC` and `L2_RPC` set. The token constructors bind each token to
its local vault proxy. Each vault constructor ends with the new token logic address.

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

Once Proposal0029 executes, the local `bridged_*` resolver entries are zero and each vault
supplies token logic through `implementation()`. This proposal leaves `LibL1Addrs` and
`LibL2Addrs` unchanged, so their `BRIDGED_*` constants keep the outgoing template addresses.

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

The committed [Proposal0029.action.md](Proposal0029.action.md) holds eight L1 actions. The DAO
executes seven local actions, then calls `Bridge.sendMessage` with the six L2 actions. Both dry
runs revert with `DryrunSucceeded()`. The fork tests execute the committed batch on L1 and deliver
the governance message through the L2 Bridge and DelegateController with a mocked signal proof.
They also exercise existing and first-time tokens through all six vaults. Inbound token tests supply
the Bridge context, and outbound token tests use the deployed Bridge and SignalService. On forks
still running the Proposal0025 bridge, the tests apply the Proposal0027 upgrade first.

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
