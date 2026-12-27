# Proposal0030 upgrades 135 legacy bridged tokens to follow their vaults

[Proposal0029](Proposal0029.md#governance-actions) made each vault a beacon for new tokens and
cleared the local `bridged_*` resolver entries. It took effect at Ethereum block 26,677,009 and
Taiko block 15,595,306. The 22 older proxies on Ethereum and 113 on Taiko still use individual
implementations.

Proposal0030 points each legacy proxy at a [forwarder](../../../contracts/shared/vault/BridgedTokenForwarder.sol)
that reads `vault.implementation()` for each forwarded call. One vault upgrade can then switch
both generations of tokens. Holders keep their token addresses, balances and approvals.

## Governance actions

Submit three independent proposals. A single proposal would cost an estimated 20 million gas
in `Multisig.execute`, above the Osaka transaction limit of 16,777,216. Each proposal sends
one zero-fee message to Taiko with execution ID 0. The proposals and their messages can execute
in any order.

| Action file                  | Ethereum upgrades     | Taiko upgrades | Message gas limit | DAO call size |
| ---------------------------- | --------------------- | -------------- | ----------------: | ------------: |
| [A](Proposal0030A.action.md) | 13 ERC20 and 9 ERC721 | 19 ERC1155     |         6,000,000 |  11,172 bytes |
| [B](Proposal0030B.action.md) | None                  | 33 ERC20       |        10,000,000 |   9,988 bytes |
| [C](Proposal0030C.action.md) | None                  | 61 ERC721      |         6,000,000 |  14,820 bytes |

Each batch calls `checkBeacon(vault)` on each forwarder it uses before the first upgrade.
Part A upgrades the Ethereum tokens before sending its message. The only Ethereum action
in B and C is `sendMessage`.

- The 19 version-1 ERC20s (4 in A and 15 in B) use `upgradeToAndCall(forwarder, init2())`. This gives them
  `permit` and initializes the EIP-712 domain with the token name and version `"1"`.
  Calling `init2()` twice reverts. The other 116 proxies use `upgradeTo(forwarder)`.
- The [inventory](Proposal0030Tokens.sol) covers vault deployments through both activation
  blocks, including TBCD in B. The Taiko ERC20 vault registered native USDC and bridged TAIKO
  separately. Neither is in the batch. Tokens deployed since Proposal0029 already use beacons.

## Addresses

All six [CREATE2 forwarders](Proposal0030Forwarders.sol) are deployed. The forwarder addresses
link to verified source code and the block numbers link to deployment transactions. Ethereum
has no legacy ERC1155 proxy, so no batch uses that forwarder.

| Chain    | Standard | Vault proxy                                  | Forwarder                                                  | Block                       | Token implementation under Proposal0029      |
| -------- | -------- | -------------------------------------------- | ---------------------------------------------------------- | --------------------------- | -------------------------------------------- |
| Ethereum | ERC20    | `0x996282cA11E5DEb6B5D122CC3B9A1FcAAD4415Ab` | [`0xC298AbBD8B866d5E1Bf438eF4881443F0F58eC3c`][l1-erc20]   | [26,721,197][l1-erc20-tx]   | `0xA51B040b4E6eBB1c484131eF42589b26deCe74B9` |
| Ethereum | ERC721   | `0x0b470dd3A0e1C41228856Fb319649E7c08f419Aa` | [`0x2AaB17BdB8a13aC014dA73170dbc309DB1546aff`][l1-erc721]  | [26,721,198][l1-erc721-tx]  | `0x94563F84f8B5Bb5d54695a4b875e64856b5e592A` |
| Ethereum | ERC1155  | `0xaf145913EA4a56BE22E120ED9C24589659881702` | [`0x11Bfe3dAad918A2e93a62D892f21a76345dea77E`][l1-erc1155] | [26,721,199][l1-erc1155-tx] | `0x10050d29cD19a7B18D0A34106965FAf318694ABF` |
| Taiko    | ERC20    | `0x1670000000000000000000000000000000000002` | [`0xf656EEBbb5bef280d7cEe7073e9ea1c94c2ce197`][l2-erc20]   | [15,862,067][l2-erc20-tx]   | `0x9A871574295b07d00afDbC3c4cFe26D230fa7810` |
| Taiko    | ERC721   | `0x1670000000000000000000000000000000000003` | [`0xb9a8F8ef5dB30289bF83138A382dfeAa34eD4f0E`][l2-erc721]  | [15,862,069][l2-erc721-tx]  | `0xDC9c78a20B1ddBb206Aa7B4ce0aec77470f20CbB` |
| Taiko    | ERC1155  | `0x1670000000000000000000000000000000000004` | [`0xc380e1422027D872D1C19DB65430307e04A5669B`][l2-erc1155] | [15,862,070][l2-erc1155-tx] | `0xA51B040b4E6eBB1c484131eF42589b26deCe74B9` |

[l1-erc20]: https://etherscan.io/address/0xC298AbBD8B866d5E1Bf438eF4881443F0F58eC3c#code
[l1-erc20-tx]: https://etherscan.io/tx/0x0129efb7a5fcbe438c423e07e14dcb879d5e9711421f8e6bde237c262b955c47
[l1-erc721]: https://etherscan.io/address/0x2AaB17BdB8a13aC014dA73170dbc309DB1546aff#code
[l1-erc721-tx]: https://etherscan.io/tx/0x5e9344b89040a10ae6e6fd0324db0194c3363c6fb615c67fe36fd1e7caa73a7f
[l1-erc1155]: https://etherscan.io/address/0x11Bfe3dAad918A2e93a62D892f21a76345dea77E#code
[l1-erc1155-tx]: https://etherscan.io/tx/0x67e358cc279f1f4f7eeb1ff25193397d7fbe557c595b124812b43baf35ec3410
[l2-erc20]: https://taikoscan.io/address/0xf656EEBbb5bef280d7cEe7073e9ea1c94c2ce197#code
[l2-erc20-tx]: https://taikoscan.io/tx/0x8a2dd13b127579d26eaf451a5954aed411493e02c4dd8fa9deb3dc27747cbb83
[l2-erc721]: https://taikoscan.io/address/0xb9a8F8ef5dB30289bF83138A382dfeAa34eD4f0E#code
[l2-erc721-tx]: https://taikoscan.io/tx/0x926d0ab0a2e6f03c5916e5e7c1af195ced5a23fab88760bb31bc5cfa3878f2c5
[l2-erc1155]: https://taikoscan.io/address/0xc380e1422027D872D1C19DB65430307e04A5669B#code
[l2-erc1155-tx]: https://taikoscan.io/tx/0x7296c7ff194ebfc0d6a944cf9321f9cc8c1262df5607d431d6ecfdba86a4744c

### Code comparison

Both links in a row start from the implementation that the proxies run today.

- **Forwarder** shows the contract that takes its place in the proxy. A forwarder contains no
  token logic, so this comparison shows the token code removed.
- **Token code** shows how the token logic changes. It compares with the token implementation
  in the table above, which the forwarder gets from the vault.

| Chain    | Standard | Current implementation                                                                                                                        | Proxies | Forwarder                                                                                                                                                  | Token code                                                                                                                                                  |
| -------- | -------- | --------------------------------------------------------------------------------------------------------------------------------------------- | ------: | ---------------------------------------------------------------------------------------------------------------------------------------------------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Ethereum | ERC20    | `BridgedERC20` [`0x79BC0Aada00fcF6E7AB514Bfeb093b5Fae3653e3`](https://etherscan.io/address/0x79BC0Aada00fcF6E7AB514Bfeb093b5Fae3653e3#code)   |       4 | [forwarder](https://codediff.taiko.xyz/?addr=0x79BC0Aada00fcF6E7AB514Bfeb093b5Fae3653e3&newimpl=0xC298AbBD8B866d5E1Bf438eF4881443F0F58eC3c&chainid=1)      | [token code](https://codediff.taiko.xyz/?addr=0x79BC0Aada00fcF6E7AB514Bfeb093b5Fae3653e3&newimpl=0xA51B040b4E6eBB1c484131eF42589b26deCe74B9&chainid=1)      |
| Ethereum | ERC20    | `BridgedERC20V2` [`0x65666141a541423606365123Ed280AB16a09A2e1`](https://etherscan.io/address/0x65666141a541423606365123Ed280AB16a09A2e1#code) |       7 | [forwarder](https://codediff.taiko.xyz/?addr=0x65666141a541423606365123Ed280AB16a09A2e1&newimpl=0xC298AbBD8B866d5E1Bf438eF4881443F0F58eC3c&chainid=1)      | [token code](https://codediff.taiko.xyz/?addr=0x65666141a541423606365123Ed280AB16a09A2e1&newimpl=0xA51B040b4E6eBB1c484131eF42589b26deCe74B9&chainid=1)      |
| Ethereum | ERC20    | `BridgedERC20V2` [`0x9ccB9eBa4335096c5B64f050C3c734632D497c3b`](https://etherscan.io/address/0x9ccB9eBa4335096c5B64f050C3c734632D497c3b#code) |       2 | [forwarder](https://codediff.taiko.xyz/?addr=0x9ccB9eBa4335096c5B64f050C3c734632D497c3b&newimpl=0xC298AbBD8B866d5E1Bf438eF4881443F0F58eC3c&chainid=1)      | [token code](https://codediff.taiko.xyz/?addr=0x9ccB9eBa4335096c5B64f050C3c734632D497c3b&newimpl=0xA51B040b4E6eBB1c484131eF42589b26deCe74B9&chainid=1)      |
| Ethereum | ERC721   | `BridgedERC721` [`0xC3310905E2BC9Cfb198695B75EF3e5B69C6A1Bf7`](https://etherscan.io/address/0xC3310905E2BC9Cfb198695B75EF3e5B69C6A1Bf7#code)  |       8 | [forwarder](https://codediff.taiko.xyz/?addr=0xC3310905E2BC9Cfb198695B75EF3e5B69C6A1Bf7&newimpl=0x2AaB17BdB8a13aC014dA73170dbc309DB1546aff&chainid=1)      | [token code](https://codediff.taiko.xyz/?addr=0xC3310905E2BC9Cfb198695B75EF3e5B69C6A1Bf7&newimpl=0x94563F84f8B5Bb5d54695a4b875e64856b5e592A&chainid=1)      |
| Ethereum | ERC721   | `BridgedERC721` [`0xD9c9dB7519011437C54BCD32495c0347A410bc4D`](https://etherscan.io/address/0xD9c9dB7519011437C54BCD32495c0347A410bc4D#code)  |       1 | [forwarder](https://codediff.taiko.xyz/?addr=0xD9c9dB7519011437C54BCD32495c0347A410bc4D&newimpl=0x2AaB17BdB8a13aC014dA73170dbc309DB1546aff&chainid=1)      | [token code](https://codediff.taiko.xyz/?addr=0xD9c9dB7519011437C54BCD32495c0347A410bc4D&newimpl=0x94563F84f8B5Bb5d54695a4b875e64856b5e592A&chainid=1)      |
| Ethereum | ERC1155  | `BridgedERC1155` [`0x35001aB6f53CF9fE583653Ca3F56cae75E8C385e`](https://etherscan.io/address/0x35001aB6f53CF9fE583653Ca3F56cae75E8C385e#code) |    None | [forwarder](https://codediff.taiko.xyz/?addr=0x35001aB6f53CF9fE583653Ca3F56cae75E8C385e&newimpl=0x11Bfe3dAad918A2e93a62D892f21a76345dea77E&chainid=1)      | [token code](https://codediff.taiko.xyz/?addr=0x35001aB6f53CF9fE583653Ca3F56cae75E8C385e&newimpl=0x10050d29cD19a7B18D0A34106965FAf318694ABF&chainid=1)      |
| Taiko    | ERC20    | `BridgedERC20` [`0x0167000000000000000000000000000000010096`](https://taikoscan.io/address/0x0167000000000000000000000000000000010096#code)   |      15 | [forwarder](https://codediff.taiko.xyz/?addr=0x0167000000000000000000000000000000010096&newimpl=0xf656EEBbb5bef280d7cEe7073e9ea1c94c2ce197&chainid=167000) | [token code](https://codediff.taiko.xyz/?addr=0x0167000000000000000000000000000000010096&newimpl=0x9A871574295b07d00afDbC3c4cFe26D230fa7810&chainid=167000) |
| Taiko    | ERC20    | `BridgedERC20V2` [`0x98161D67f762A9E589E502348579FA38B1Ac47A8`](https://taikoscan.io/address/0x98161D67f762A9E589E502348579FA38B1Ac47A8#code) |      15 | [forwarder](https://codediff.taiko.xyz/?addr=0x98161D67f762A9E589E502348579FA38B1Ac47A8&newimpl=0xf656EEBbb5bef280d7cEe7073e9ea1c94c2ce197&chainid=167000) | [token code](https://codediff.taiko.xyz/?addr=0x98161D67f762A9E589E502348579FA38B1Ac47A8&newimpl=0x9A871574295b07d00afDbC3c4cFe26D230fa7810&chainid=167000) |
| Taiko    | ERC20    | `BridgedERC20V2` [`0xD6601cdea5857338EbdEE4CF38298aff43f01431`](https://taikoscan.io/address/0xD6601cdea5857338EbdEE4CF38298aff43f01431#code) |       3 | [forwarder](https://codediff.taiko.xyz/?addr=0xD6601cdea5857338EbdEE4CF38298aff43f01431&newimpl=0xf656EEBbb5bef280d7cEe7073e9ea1c94c2ce197&chainid=167000) | [token code](https://codediff.taiko.xyz/?addr=0xD6601cdea5857338EbdEE4CF38298aff43f01431&newimpl=0x9A871574295b07d00afDbC3c4cFe26D230fa7810&chainid=167000) |
| Taiko    | ERC721   | `BridgedERC721` [`0x0167000000000000000000000000000000010097`](https://taikoscan.io/address/0x0167000000000000000000000000000000010097#code)  |      61 | [forwarder](https://codediff.taiko.xyz/?addr=0x0167000000000000000000000000000000010097&newimpl=0xb9a8F8ef5dB30289bF83138A382dfeAa34eD4f0E&chainid=167000) | [token code](https://codediff.taiko.xyz/?addr=0x0167000000000000000000000000000000010097&newimpl=0xDC9c78a20B1ddBb206Aa7B4ce0aec77470f20CbB&chainid=167000) |
| Taiko    | ERC1155  | `BridgedERC1155` [`0x0167000000000000000000000000000000010098`](https://taikoscan.io/address/0x0167000000000000000000000000000000010098#code) |      18 | [forwarder](https://codediff.taiko.xyz/?addr=0x0167000000000000000000000000000000010098&newimpl=0xc380e1422027D872D1C19DB65430307e04A5669B&chainid=167000) | [token code](https://codediff.taiko.xyz/?addr=0x0167000000000000000000000000000000010098&newimpl=0xA51B040b4E6eBB1c484131eF42589b26deCe74B9&chainid=167000) |
| Taiko    | ERC1155  | `BridgedERC1155` [`0x7dF8bfBf0f09e94200b6a158b421e2CCaCc4830F`](https://taikoscan.io/address/0x7dF8bfBf0f09e94200b6a158b421e2CCaCc4830F#code) |       1 | [forwarder](https://codediff.taiko.xyz/?addr=0x7dF8bfBf0f09e94200b6a158b421e2CCaCc4830F&newimpl=0xc380e1422027D872D1C19DB65430307e04A5669B&chainid=167000) | [token code](https://codediff.taiko.xyz/?addr=0x7dF8bfBf0f09e94200b6a158b421e2CCaCc4830F&newimpl=0xA51B040b4E6eBB1c484131eF42589b26deCe74B9&chainid=167000) |

The Ethereum ERC1155 forwarder replaces nothing. Its row uses the token implementation from
before Proposal0029 for reference.

## What changes for holders and integrators

- The accounts that can mint and burn stay the same. Failed authorization now returns
  `ACCESS_DENIED`.
- The EIP-1967 implementation slot and `impl()` show the forwarder. Use the ABI of the
  contract returned by `vault.implementation()`. The new logic exposes `resolver()` and
  removes `addressManager()`, `resolve()` and `lastUnpausedAt()`.
- A forwarded call adds a vault lookup and a delegatecall. In the Taiko fork test at
  block 15,862,136, an ERC20 transfer cost 11,291 extra gas with cold accounts and 1,791
  extra gas with warm accounts compared with the same logic behind a direct proxy.

## Upgrade authority and compatibility

The Ethereum DAO Controller and the Taiko DelegateController own the proxies and vaults on
their respective chains. A forwarder has no owner or mutable state. Its vault is fixed.
If a vault stops serving valid token logic, all tokens that follow it are affected.

The proxy owner can call `upgradeTo` on one legacy proxy to leave its forwarder or return to
it, even if the vault stops answering. Transferring ownership alone leaves the proxy on the
same forwarder. Use `upgradeTo` when no initializer is needed. `upgradeToAndCall` still makes
a call with empty data, which these tokens reject. `upgradeBeaconTo` only works on beacon proxies.

Check these constraints on future upgrades.

- Preserve the owner at slot 51. The forwarder reads that slot to authorize upgrades.
- Keep the three UUPS selectors. Reserve `beacon()` and `checkBeacon(address)` for the
  forwarder. Include new implementations in the [selector test](../../../test/shared/vault/BridgedTokenForwarder.t.sol).
- Each vault must name compatible token logic built for that vault. Never set the token
  implementation to a forwarder. A vault upgrade runs no per-token initializer.

## Gas

The Ethereum rehearsal used the deployed forwarders on an Osaka fork at block 26,721,218.
We submitted each action file to the Standard Multisig with a 66-byte metadata URI.
The last approval used `_tryExecution = true` to create the voting proposal in the same
transaction. This was the largest transaction for each part. After the veto period, the
voting plugin executed the DAO action.

The Taiko measurements at block 15,862,136 include the forwarder checks with cold proxies.
The invocation budget excludes Bridge overhead.

| Part | Largest Ethereum transaction | Taiko gas used | Taiko invocation budget |
| ---- | ---------------------------: | -------------: | ----------------------: |
| A    |                    7,529,382 |        413,060 |               5,118,592 |
| B    |                    6,318,578 |      1,642,007 |               9,045,376 |
| C    |                    9,226,038 |      1,244,287 |               4,968,064 |

B has a higher limit because 15 `init2()` calls write 30 new slots. Recheck gas under the rules
in effect at submission. In an earlier Amsterdam simulation at Ethereum block 26,683,600,
both `createProposal` and `Multisig.execute` exceeded 16,777,216 gas. Include the execution
cost when the last approval also executes the multisig proposal.

## Before submission

Run `pnpm install` at the repository root, then work in `packages/protocol` with Forge 1.4.2.
Set `L1_RPC` and `L2_RPC` to Ethereum and Taiko mainnet endpoints.

### Verify the deployments

At Ethereum block 26,721,218 and Taiko block 15,862,136, the runtime bytecode of all six
forwarders matched the local builds byte for byte. Each `beacon()` returned the listed vault
and `proxiableUUID()` returned the EIP-1967 implementation slot. Each vault named the listed
token implementation, which in turn identified that vault.

The deployment scripts for [Ethereum](../mainnet/DeployProposal0030ForwardersL1.s.sol)
and [Taiko](../../layer2/mainnet/DeployProposal0030ForwardersL2.s.sol) check the recorded
CREATE2 addresses and skip existing deployments. Use the same source and build settings
to reproduce the addresses. Even a comment can change the compiler metadata.

### Rehearse the actions

```bash
L1_FORK_URL="$L1_RPC" L2_FORK_URL="$L2_RPC" FOUNDRY_PROFILE=layer1 \
  forge test --extra-output storage-layout --match-path 'test/layer1/proposals/Proposal0030*.t.sol' -vv
FOUNDRY_PROFILE=shared forge test --extra-output storage-layout \
  --match-path 'test/shared/vault/BridgedTokenForwarder*.t.sol'
```

The [fork tests](../../../test/layer1/proposals/Proposal0030Fork.t.sol) enumerate each vault's
creation nonces and exercise balances and approvals set before the upgrades. Net changes to
proxy storage must be limited to the implementation slot and the expected `init2()` state.
All 36 fork tests passed with the deployed forwarders at the blocks above. The Taiko tests
mock signal verification. To reproduce the run, set `L1_FORK_BLOCK=26721218` and
`L2_FORK_BLOCK=15862136`. Check for `using the deployed forwarders` in the logs because
the tests can deploy missing forwarders locally.

Both controllers reverted with `DryrunSucceeded()` for each part at those blocks.
Repeat the simulations before submission. Each should revert with that error.

```bash
for P in 0030A 0030B 0030C; do
  MODE=l1dryrun FOUNDRY_PROFILE=layer1 forge script \
    "script/layer1/proposals/Proposal$P.s.sol:Proposal$P" --rpc-url "$L1_RPC"
  MODE=l2dryrun FOUNDRY_PROFILE=layer1 forge script \
    "script/layer1/proposals/Proposal$P.s.sol:Proposal$P" --rpc-url "$L2_RPC"
done
```

## Submit and relay

1. Create one Standard Multisig proposal per part. Each has one action for the Ethereum
   DAO Controller `0x75Ba76403b13b26AD1beC70D6eE937314eeaCD0a` with zero value.
2. In the ABI form, select `execute(bytes)` and paste the action file's `Calldata` into
   the `bytes` field. For raw input, set `ACTION_DATA` to that hex string and use
   `cast calldata 'execute(bytes)' "$ACTION_DATA"`. The raw call starts with `0x09c5eabe`.
3. After approval and the veto period, execute each part through the Optimistic Token
   Voting plugin. Record each message and hash from the Ethereum Bridge's `MessageSent` event.
4. Arrange delivery of all three messages. Simulate each with the actual proof and fund the
   invocation plus Bridge overhead. Check that the Taiko Bridge reports `DONE` for each hash.
   A successful `processMessage` transaction alone does not establish delivery.

## Recovery and verification

Each batch is atomic on its own chain. A Taiko failure leaves any completed Ethereum
upgrades in place.

- After fixing the cause of a revert, retry the Ethereum execution or call `retryMessage`
  for a `RETRIABLE` Taiko message. The destination owner, `PERMISSIONLESS_EXECUTOR`, can
  retry with all remaining gas.
- If the calldata pairs a forwarder with the wrong vault, submit a corrected proposal.
  Retrying cannot change the message. If A already executed on Ethereum, replace only its
  Taiko message. Repeating the Ethereum upgrades would call `init2()` twice. Record both
  hashes. The superseded message can remain `RETRIABLE`.

For each proxy, check the implementation slot against the forwarder in the table. Verify
the vault and token implementation on the same chain. For each ERC20, confirm initializer
version 2 in the low byte of slot 0 and the token's EIP-712 name, version, chain ID and address.

```bash
SLOT=0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc
cast storage "$PROXY" "$SLOT" --rpc-url "$RPC"
cast call "$FORWARDER" 'beacon()(address)' --rpc-url "$RPC"
cast call "$VAULT" 'implementation()(address)' --rpc-url "$RPC"
cast storage "$ERC20_PROXY" 0 --rpc-url "$RPC"
cast call "$ERC20_PROXY" 'eip712Domain()(bytes1,string,string,uint256,address,bytes32,uint256[])' --rpc-url "$RPC"
```
