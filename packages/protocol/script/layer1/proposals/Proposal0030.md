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

**The six [CREATE2 forwarders](Proposal0030Forwarders.sol) still need deployment and verification.**
Ethereum has no legacy ERC1155 proxy, so no batch uses that forwarder.

| Chain    | Standard | Vault proxy                                  | Forwarder                                    | Token implementation under Proposal0029      |
| -------- | -------- | -------------------------------------------- | -------------------------------------------- | -------------------------------------------- |
| Ethereum | ERC20    | `0x996282cA11E5DEb6B5D122CC3B9A1FcAAD4415Ab` | `0xC298AbBD8B866d5E1Bf438eF4881443F0F58eC3c` | `0xA51B040b4E6eBB1c484131eF42589b26deCe74B9` |
| Ethereum | ERC721   | `0x0b470dd3A0e1C41228856Fb319649E7c08f419Aa` | `0x2AaB17BdB8a13aC014dA73170dbc309DB1546aff` | `0x94563F84f8B5Bb5d54695a4b875e64856b5e592A` |
| Ethereum | ERC1155  | `0xaf145913EA4a56BE22E120ED9C24589659881702` | `0x11Bfe3dAad918A2e93a62D892f21a76345dea77E` | `0x10050d29cD19a7B18D0A34106965FAf318694ABF` |
| Taiko    | ERC20    | `0x1670000000000000000000000000000000000002` | `0xf656EEBbb5bef280d7cEe7073e9ea1c94c2ce197` | `0x9A871574295b07d00afDbC3c4cFe26D230fa7810` |
| Taiko    | ERC721   | `0x1670000000000000000000000000000000000003` | `0xb9a8F8ef5dB30289bF83138A382dfeAa34eD4f0E` | `0xDC9c78a20B1ddBb206Aa7B4ce0aec77470f20CbB` |
| Taiko    | ERC1155  | `0x1670000000000000000000000000000000000004` | `0xc380e1422027D872D1C19DB65430307e04A5669B` | `0xA51B040b4E6eBB1c484131eF42589b26deCe74B9` |

## What changes for holders and integrators

- The forwarder delegates calls in the proxy's storage with the original caller and value.
  Mint and burn checks use the immutable vault address. The ERC20 owner retains its mint
  and burn permissions. Failed authorization now returns `ACCESS_DENIED`.
- The EIP-1967 implementation slot and `impl()` show the forwarder. Use the ABI of the
  contract returned by `vault.implementation()`. The new logic exposes `resolver()` and
  removes `addressManager()`, `resolve()` and `lastUnpausedAt()`.
- On Taiko, 109 proxies switch to a transient reentrancy lock and stop reading slot 201.
  The other four and all Ethereum proxies already use transient storage.
- A forwarded call adds a vault lookup and a delegatecall. In the Taiko fork test at
  block 15,595,807, an ERC20 transfer cost 11,291 extra gas with cold accounts and 1,791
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

The Ethereum rehearsal at block 26,677,358 used the Standard Multisig and voting plugin
with the same payload sizes but earlier forwarder addresses. The largest transaction was
the last approval with `_tryExecution = true`. The Taiko measurements at block 15,595,807
include the forwarder checks with cold proxies. The invocation budget excludes Bridge overhead.

| Part | Largest Ethereum transaction | Taiko gas used | Taiko invocation budget |
| ---- | ---------------------------: | -------------: | ----------------------: |
| A    |                    7,525,060 |        413,060 |               5,118,592 |
| B    |                    6,314,256 |      1,642,007 |               9,045,376 |
| C    |                    9,221,716 |      1,244,287 |               4,968,064 |

B has a higher limit because 15 `init2()` calls write 30 new slots. Recheck gas with the
final actions under the rules in effect at submission. In the Amsterdam simulation at
Ethereum block 26,683,600, both `createProposal` and `Multisig.execute` exceeded 16,777,216
gas. Include the execution cost when the last approval also executes the multisig proposal.

## Before submission

Run `pnpm install` at the repository root, then work in `packages/protocol` with Forge 1.4.2.
Set `L1_RPC` and `L2_RPC` to Ethereum and Taiko mainnet endpoints.

### Deploy and verify

Even a comment in `BridgedTokenForwarder.sol` can change compiler metadata and all six
CREATE2 addresses. The scripts reject address mismatches and skip existing deployments.
If the addresses change, update the recorded addresses and this table, regenerate all three
action files with `P=0030A pnpm proposal`, `P=0030B pnpm proposal` and `P=0030C pnpm proposal`,
then repeat the checks.

To deploy with a Foundry keystore, set `DEPLOYER` to the account name and export
`ETHERSCAN_API_KEY`. The scripts deploy only the forwarders and require no governance permissions.

```bash
FOUNDRY_PROFILE=layer1 forge script \
  script/layer1/mainnet/DeployProposal0030ForwardersL1.s.sol:DeployProposal0030ForwardersL1 \
  --rpc-url "$L1_RPC" --account "$DEPLOYER" --broadcast --verify
FOUNDRY_PROFILE=layer2 forge script \
  script/layer2/mainnet/DeployProposal0030ForwardersL2.s.sol:DeployProposal0030ForwardersL2 \
  --rpc-url "$L2_RPC" --account "$DEPLOYER" --broadcast --verify
```

Link each verified source in the table. Confirm that each forwarder's code matches the build,
`beacon()` returns the expected vault and `proxiableUUID()` returns the EIP-1967 implementation
slot. Check each vault's token implementation and its immutable vault address against the table.
`checkBeacon` checks the vault and presence of code, but cannot validate the token logic.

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
The tests deploy missing forwarders locally and mock signal verification on Taiko.
Set `L1_FORK_BLOCK` and `L2_FORK_BLOCK` to reuse cached state across runs.

After deployment, simulate all three proposals through both live controllers. Each dry run
should revert with `DryrunSucceeded()`.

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

- If a forwarder was missing, deploy and verify it. Retry a reverted Ethereum execution
  or call `retryMessage` for a `RETRIABLE` Taiko message. The destination owner,
  `PERMISSIONLESS_EXECUTOR`, can retry with all remaining gas.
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
