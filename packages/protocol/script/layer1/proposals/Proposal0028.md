# Proposal0028: Raiko2 v0.10.0 proof identities

## Purpose

Rotate Mainnet proof identities directly from live Raiko2 v0.9.0 to the published
[v0.10.0 release](https://github.com/taikoxyz/raiko2/releases/tag/v0.10.0). The batch
contains exactly twenty zero-value Ethereum L1 actions: four RISC0 trust updates,
eight SP1 trust updates, six SGX measurement updates, and deletion of instance `3`
from each SGX verifier. There is no L2 batch, implementation upgrade, initializer,
inbox/bridge change, deployment, or transfer.

The proposal follows the identity-rotation subset of Proposal0026. Historical
constants remain available for historical proposals. MRSIGNER, attestation
attribute policies, the official RISC0 router, and all contract implementations
and owners remain unchanged.

## Release provenance

The release tag resolves to Raiko2 commit
`c2db759f4613ad488de339ab11677784daa39d69`. The host and guest RISC0 SDK is the public
3.1.0 release; Groth16 seals use selector `0xe71e6620`. The two image IDs below come
from rebuilt v0.10.0 guests. Both SP1 key representations for each stage must
rotate from v0.9.0, even though SP1 artifacts are unchanged relative to
v0.10.0-rc1. SGX-geth MRENCLAVE also changes relative to v0.9.0.

The final SGX-reth measurements differ from v0.10.0-rc1 because the image build
resolved `ca-certificates=20261130ubuntu0.22.04.1`. The SGX application sources
and prover executable bytes are unchanged relative to that candidate; the
executable SHA-256 remains
`15e7abe7be8030de038666237513757a684eb28f7bea4e89155b5734d59fa93e`.
The tagged source revision still changes from candidate
`80ed73d69db1d6f05a4d93824002367b70ba0a65` to the stable commit above, including
the updated root manifests. Use the final release's attestation manifest below,
rather than candidate measurements. The common
MRSIGNER remains
`0x48fa5bbad91d274735d238715913c8712a7505bb6d0dd832764bedb46d587013`.

These are the published assets used for this payload; hashes cover the complete
asset bytes:

| Asset                                                                                                                                       | SHA-256                                                            |
| ------------------------------------------------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------ |
| [guest-digests-summary.json](https://github.com/taikoxyz/raiko2/releases/download/v0.10.0/guest-digests-summary.json)                       | `34e9ca5f6f94df2cf2af73ad9aeb6fc60819ed8576eae29b208238001a11f9a9` |
| [tee-attestation-manifest-v0.10.0.json](https://github.com/taikoxyz/raiko2/releases/download/v0.10.0/tee-attestation-manifest-v0.10.0.json) | `6dcd87c71e8697b5ea26aef7da131f8ddeb5c864410f9dcaabd79db41414043e` |
| [release-manifest-v0.10.0.json](https://github.com/taikoxyz/raiko2/releases/download/v0.10.0/release-manifest-v0.10.0.json)                 | `8c7f0f67e565702653d6af67d14a71e6ecd812609612421acd9e2cb47982ae58` |
| [risc0_shasta_proposal.elf](https://github.com/taikoxyz/raiko2/releases/download/v0.10.0/risc0_shasta_proposal.elf)                         | `be7ebaa20afa204f667645f8fd2d89eb9944c7fff3af1fd7fdd29ad63e3ee5b0` |
| [risc0_shasta_aggregation.elf](https://github.com/taikoxyz/raiko2/releases/download/v0.10.0/risc0_shasta_aggregation.elf)                   | `6babb1b9e5ab78a1ebace1a813c21a3794b91290028855197bde830deea62c5a` |
| [sp1_shasta_proposal.elf](https://github.com/taikoxyz/raiko2/releases/download/v0.10.0/sp1_shasta_proposal.elf)                             | `4fe4a475ce002082e0cc875eaf8624e2df478f6aa1e952a44723b47b06ff0afa` |
| [sp1_shasta_proposal.vk.bin](https://github.com/taikoxyz/raiko2/releases/download/v0.10.0/sp1_shasta_proposal.vk.bin)                       | `8914887cc2d57093ac47fab8a994ca6310adf5e603876b32c278b64ccfc288c0` |
| [sp1_shasta_aggregation.elf](https://github.com/taikoxyz/raiko2/releases/download/v0.10.0/sp1_shasta_aggregation.elf)                       | `9ee1104d3feb8bdcd73e43cdb6d8e0ee2ad34011b37347888a1d5f5da3aa656c` |
| [sp1_shasta_aggregation.vk.bin](https://github.com/taikoxyz/raiko2/releases/download/v0.10.0/sp1_shasta_aggregation.vk.bin)                 | `f12517d5b30bb7f59d04de93d3211ac3f1c902dc4636f7a82c41723cdb4f258b` |

The release manifest pins the host runtime image to
`us-docker.pkg.dev/evmchain/images/raiko2@sha256:89bed89048c0ad7e8d87926464f24fa8e5f5950abb14cdf1deb754d01f484eaf`.

| Provider          | Source commit                              | Published image digest                                                                                                     |
| ----------------- | ------------------------------------------ | -------------------------------------------------------------------------------------------------------------------------- |
| `raiko2-sgx`      | `c2db759f4613ad488de339ab11677784daa39d69` | `us-docker.pkg.dev/evmchain/images/raiko2-sgx@sha256:695d40dbcd9cc3290ba12c3cc127b5bb01ed66720c2a0e6585bd9bad7f85d142`     |
| `raiko2-sgx-edmm` | `c2db759f4613ad488de339ab11677784daa39d69` | `us-docker.pkg.dev/evmchain/images/raiko2-sgx@sha256:c1fa54fd3efe174de5860509b6350936b19adaee5f3b9f1d6efbb5428c959c3f`     |
| `gaiko2-sgxgeth`  | `42f7509980a5d0b1b0fe8971fe96dbb424e13911` | `us-docker.pkg.dev/evmchain/images/gaiko2-sgxgeth@sha256:a0a2a6093a1d307cb220c79983815104cdb4396c0e10ed0009c36ca68b316030` |

## Targets and action order

All targets are Ethereum Mainnet contracts (`chainId = 1`). Each action sends
`0` ETH. The DAO Controller is
`0x75Ba76403b13b26AD1beC70D6eE937314eeaCD0a`.

| Target label    | Address                                      |
| --------------- | -------------------------------------------- |
| `R0`            | `0x059dAF31F571da48Ab4e74Ae12F64f907681Cd8b` |
| `SP1`           | `0x73A0Db393ef87ce781ac7957bE10D6628432100F` |
| `GETH_ATTESTER` | `0x0ffa4A625ED9DB32B70F99180FD00759fc3e9261` |
| `RETH_ATTESTER` | `0x8d7C954960a36a7596d7eA4945dDf891967ca8A3` |
| `GETH_VERIFIER` | `0x41e79EB4F03aBB5DF8716B759528dc5d8f6a84Ee` |
| `RETH_VERIFIER` | `0x9D3C595BFf6Ff7D2b2CbdEcF94aD917eB2fCFFd8` |

The index is the zero-based index in the encoded `Controller.Action[]`.

| Index | Target          | Call                              | Identity                                                                                                           | Trust   |
| ----- | --------------- | --------------------------------- | ------------------------------------------------------------------------------------------------------------------ | ------- |
| 0     | `R0`            | `setImageIdTrusted(bytes32,bool)` | `0x88712dad7dc78126ee7bb592282d3102569c706f1b9db80580a582e5ffd1dfb0` (v0.9.0 proposal_image_id)                    | `false` |
| 1     | `R0`            | `setImageIdTrusted(bytes32,bool)` | `0x04480b22e244d60165f3d0898bc61ea084d9c76221464a8a3c3343c74889040a` (v0.9.0 aggregation_image_id)                 | `false` |
| 2     | `R0`            | `setImageIdTrusted(bytes32,bool)` | `0xbdef9b67c00d367ba001fc32a2f6a24bd6d500ff865307bd8be843d51e3b19b9` (v0.10.0 proposal_image_id)                   | `true`  |
| 3     | `R0`            | `setImageIdTrusted(bytes32,bool)` | `0x5fee817e954089c6123ff7356f448031fd5d28628463bfba09d3572951d48efa` (v0.10.0 aggregation_image_id)                | `true`  |
| 4     | `SP1`           | `setProgramTrusted(bytes32,bool)` | `0x0012b97234e59f2319d44202c7b093fed9c9a51b2068e38d26625c139d668c97` (v0.9.0 proposal_program_vkey_bn254)          | `false` |
| 5     | `SP1`           | `setProgramTrusted(bytes32,bool)` | `0x095cb91a3967c8c63a8840587b093fed4e4d28d901a38e344cc4b8271d668c97` (v0.9.0 proposal_program_vkey_hash_bytes)     | `false` |
| 6     | `SP1`           | `setProgramTrusted(bytes32,bool)` | `0x0017912dfd72308e2e2cd4211b05ed73a97eb7f576816adec2606a37507de51e` (v0.9.0 aggregation_program_vkey_bn254)       | `false` |
| 7     | `SP1`           | `setProgramTrusted(bytes32,bool)` | `0x0bc896fe5c8c238b459a8423305ed73a4bf5bfab5a05ab7b04c0d46e507de51e` (v0.9.0 aggregation_program_vkey_hash_bytes)  | `false` |
| 8     | `SP1`           | `setProgramTrusted(bytes32,bool)` | `0x00c97a2da9129fdef9b18fae12db4aea5fb02dd90fa5a8999bee3b945d6c9aca` (v0.10.0 proposal_program_vkey_bn254)         | `true`  |
| 9     | `SP1`           | `setProgramTrusted(bytes32,bool)` | `0x64bd16d444a7f7be3631f5c22db4aea57d816ec83e96a26637dc77285d6c9aca` (v0.10.0 proposal_program_vkey_hash_bytes)    | `true`  |
| 10    | `SP1`           | `setProgramTrusted(bytes32,bool)` | `0x0071ddf506df20dbdca08715774787e8736d01b20f40165be5097af5ce45300f` (v0.10.0 aggregation_program_vkey_bn254)      | `true`  |
| 11    | `SP1`           | `setProgramTrusted(bytes32,bool)` | `0x38eefa8337c836f71410e2ae74787e871b680d903d00596f4a12f5eb4e45300f` (v0.10.0 aggregation_program_vkey_hash_bytes) | `true`  |
| 12    | `GETH_ATTESTER` | `setMrEnclave(bytes32,bool)`      | `0x8c23c79045b9b6bb827eab208e0fe58d7446a57a55f3dfc825c90e904953105b` (v0.9.0 sgxgeth_mr_enclave)                   | `false` |
| 13    | `RETH_ATTESTER` | `setMrEnclave(bytes32,bool)`      | `0xfeabd725eb5bb621b5c6a5071d1702bcbe06a643b42a0db8f381d5bc07dd81bf` (v0.9.0 sgxreth_non_edmm_mr_enclave)          | `false` |
| 14    | `RETH_ATTESTER` | `setMrEnclave(bytes32,bool)`      | `0x6f3c8c55ec62fe48b83e57463e8717aa9f8594418203c9520f0f80e6f4fc4d87` (v0.9.0 sgxreth_edmm_mr_enclave)              | `false` |
| 15    | `GETH_ATTESTER` | `setMrEnclave(bytes32,bool)`      | `0x73d600c3adbc208e86c69b0cef95fd5083b958cc839edd5eb141042134d37a71` (v0.10.0 sgxgeth_mr_enclave)                  | `true`  |
| 16    | `RETH_ATTESTER` | `setMrEnclave(bytes32,bool)`      | `0x523012e6db12da04c57f16b0541473097ba0cfd326b9df57b8a6889b5a8cada1` (v0.10.0 sgxreth_non_edmm_mr_enclave)         | `true`  |
| 17    | `RETH_ATTESTER` | `setMrEnclave(bytes32,bool)`      | `0xc4b576e64ffb489bb402c8823171496557e0d766b8b445619473c6eaba882cbb` (v0.10.0 sgxreth_edmm_mr_enclave)             | `true`  |
| 18    | `GETH_VERIFIER` | `deleteInstances(uint256[])`      | `[3]`                                                                                                              | N/A     |
| 19    | `RETH_VERIFIER` | `deleteInstances(uint256[])`      | `[3]`                                                                                                              | N/A     |

Allowlist removal prevents fresh attestations but does not retire existing
instances on the deployed verifiers. Both explicit instance deletions are
required. The DAO executes the complete batch atomically; a failed call reverts
all twenty actions. Deleting an already absent instance reverts, so the batch is
not a replayable maintenance operation.

## Reproduce and simulate

From `packages/protocol`, generate the action file with the normal print entry
point. This is offline generation, without a wallet or transaction submission:

```bash
P=0028 pnpm proposal
```

`Proposal0028.action.md` contains `abi.encode(Controller.Action[])` in its
**Calldata** field. It is the `bytes` argument to `execute(bytes)`, not complete
transaction calldata. For an offline complete-transaction encoding, copy that
field exactly into `ACTION_DATA`, then run:

```bash
cast calldata 'execute(bytes)' "$ACTION_DATA"
```

The DAO target and transaction value remain the Controller and `0`; do not
append the `execute(bytes)` selector to the argument bytes or pass the argument
bytes alone as complete transaction calldata.

Download published metadata independently and compare its hashes with the table:

```bash
ASSET_DIR="$(mktemp -d)"
gh release download v0.10.0 -R taikoxyz/raiko2 --dir "$ASSET_DIR" \
  --pattern guest-digests-summary.json \
  --pattern tee-attestation-manifest-v0.10.0.json \
  --pattern release-manifest-v0.10.0.json
sha256sum "$ASSET_DIR/guest-digests-summary.json" \
  "$ASSET_DIR/tee-attestation-manifest-v0.10.0.json" \
  "$ASSET_DIR/release-manifest-v0.10.0.json"
```

The focused action tests check the twenty exact calls, targets, zero values,
identity order, empty L2 leg, and equality of the generated argument bytes. The
fork suite defaults to block `26533663`, the initial read-only snapshot; that
default is not the block used for the recorded rehearsal below. Reproducing the
historical default needs an archive RPC. If a public RPC cannot serve it,
`L1_FORK_BLOCK` may select a fresh, explicitly recorded block only after the same
preconditions are checked:

```bash
FOUNDRY_PROFILE=layer1 forge test --match-contract Proposal0028Test -vv
: "${L1_RPC:?Set L1_RPC to an Ethereum Mainnet RPC}"
L1_FORK_URL="$L1_RPC" FOUNDRY_PROFILE=layer1 \
  forge test --match-contract Proposal0028ForkTest -vv
```

The recorded local rehearsal passed all three fork checks at block `26533727`,
hash `0x826e44e23cf197bf97e369d28453826af5c99988508736effca3f6745b43528d`,
using `L1_FORK_BLOCK=26533727`. The suite asserts the selected block but does not
print its hash; record the environment override and an independent
`cast block "$L1_FORK_BLOCK" --rpc-url "$L1_RPC"` readback with every run. Do not
describe an overridden run as a rehearsal at the historical default, or count a
run without `L1_FORK_URL` as a fork rehearsal.

For a fresh L1 simulation, call the Controller through read-only `eth_call`:

```bash
cast call 0x75Ba76403b13b26AD1beC70D6eE937314eeaCD0a \
  'dryrun(bytes)' "$ACTION_DATA" --rpc-url "$L1_RPC"
```

The expected final revert is `DryrunSucceeded()`; any earlier revert is a failed
simulation. The package scripts named `proposal:dryrun:l1/l2` include transaction
broadcasting and are not validation commands for this proposal. There is no L2
leg to rehearse. Offline generation, fork simulation and read-only checks do not
execute DAO governance or register any enclave instance.

## Before execution

The reviewed baseline is finalized Ethereum block `26533663`, hash
`0x12e2327ada6137478c0abe9009c89b56a7d6821bacb121821745a32cf78d88e6`,
observed at `2026-12-01T07:23:38Z`. It had all nine old identities trusted, all
nine new identities untrusted, v0.6/v0.8 historical identities already disabled,
and all six targets owned by the DAO Controller. Both SGX registries had
`nextInstanceId = 4`, IDs `0..2` deleted, and only instance `3` present:

| Registry        | Instance 3 address                           |
| --------------- | -------------------------------------------- |
| `GETH_VERIFIER` | `0x4671851681a276f8beb88d998f10be21b8e5ac95` |
| `RETH_VERIFIER` | `0x538432c550cc507d429c84aa05c2d63b0ca5fe55` |

Immediately before execution, choose a fresh finalized `CHECK_BLOCK` and repeat
all checks at that same block. Check finality, chain ID, the exact submitted
argument bytes, and all six owners. Read every identity from the action table:

```bash
cast chain-id --rpc-url "$L1_RPC"  # 1
cast block finalized --rpc-url "$L1_RPC"
cast call "$TARGET" 'owner()(address)' --block "$CHECK_BLOCK" --rpc-url "$L1_RPC"
# R0: isImageTrusted(bytes32)(bool)
# SP1: isProgramTrusted(bytes32)(bool)
# Both attesters: trustedUserMrEnclave(bytes32)(bool)
cast call "$TARGET" "$TRUST_GETTER" "$IDENTITY" \
  --block "$CHECK_BLOCK" --rpc-url "$L1_RPC"
```

Each old identity in actions `0..1`, `4..7`, `12..14` must still read `true`;
each new identity in actions `2..3`, `8..11`, `15..17` must read `false`.
Use the deployed attester getter `trustedUserMrEnclave(bytes32)(bool)` rather than
assuming an ABI from newer source contracts. Verify both registry inventories:

```bash
for TARGET in 0x41e79EB4F03aBB5DF8716B759528dc5d8f6a84Ee \
              0x9D3C595BFf6Ff7D2b2CbdEcF94aD917eB2fCFFd8; do
  cast call "$TARGET" 'nextInstanceId()(uint256)' --block "$CHECK_BLOCK" --rpc-url "$L1_RPC"  # 4
  for ID in 0 1 2 3; do
    cast call "$TARGET" 'instances(uint256)(address,uint64)' "$ID" \
      --block "$CHECK_BLOCK" --rpc-url "$L1_RPC"
  done
done
```

IDs `0..2` must have zero addresses; ID `3` must remain the reviewed old instance
(GETH `0x4671851681a276f8beb88d998f10be21b8e5ac95`, RETH
`0x538432c550cc507d429c84aa05c2d63b0ca5fe55`). Stop and reassess the payload if
ownership, trust state, instance IDs, or the registered addresses changed. A new
old-release registration must not be left active by this batch. Coordinate
registrations so this inventory stays valid until execution; repeat the fork
simulation against the fresh pre-execution state. Hold new instance registrations
during the final precheck/execution window so the reviewed inventory does not
change underneath the retirement.

Confirm the RISC0 verifier still points to official router
`0x8eab2d97dfce405a1692a21b3ff3a172d593d319`, and that its released selector
resolves to a deployed verifier. The additional finalized readback at block
`26533695` returned `0x5144A37e65fd032F628663Cb21E16490378a8630` for this route,
`paused() = false`, and the official MRSIGNER trusted on both attesters, with all
baseline identity and inventory facts unchanged:

```bash
cast call 0x059dAF31F571da48Ab4e74Ae12F64f907681Cd8b \
  'riscoGroth16Verifier()(address)' --block "$CHECK_BLOCK" --rpc-url "$L1_RPC"
cast call 0x8eab2d97dfce405a1692a21b3ff3a172d593d319 \
  'verifiers(bytes4)(address)' 0xe71e6620 --block "$CHECK_BLOCK" --rpc-url "$L1_RPC"
cast code 0x5144A37e65fd032F628663Cb21E16490378a8630 \
  --block "$CHECK_BLOCK" --rpc-url "$L1_RPC"  # nonempty deployed code
cast call 0x5144A37e65fd032F628663Cb21E16490378a8630 'paused()(bool)' \
  --block "$CHECK_BLOCK" --rpc-url "$L1_RPC"  # false
for TARGET in 0x0ffa4A625ED9DB32B70F99180FD00759fc3e9261 \
              0x8d7C954960a36a7596d7eA4945dDf891967ca8A3; do
  cast call "$TARGET" 'trustedUserMrSigner(bytes32)(bool)' \
    0x48fa5bbad91d274735d238715913c8712a7505bb6d0dd832764bedb46d587013 \
    --block "$CHECK_BLOCK" --rpc-url "$L1_RPC"  # true
done
```

Require the router result to be the expected deployed 3.1 verifier, with code
present; an absent or stopped route blocks use of the new RISC0 proofs. Record
MRSIGNER, attestation policies and implementations before execution to compare
afterward. Prepare the digest-pinned release images and their registration
procedure separately; this proposal does not deploy services or register keys.

## After execution and prover cutover

1. Record the successful finalized DAO execution and its twenty `ActionExecuted`
   events; compare each target, value and calldata with the generated batch.
   All nine v0.9.0 identity flags must now be `false`, all nine v0.10.0 flags
   `true`. Both old instance `3` addresses must be zero. With no intervening
   registration, both `nextInstanceId` values remain `4`.
2. Check that all owners, implementations, MRSIGNER/attribute policies and the
   official RISC0 router still equal the pre-execution readback. Historical
   v0.6/v0.8 trust flags remain disabled. No L2 execution or bridge event belongs
   to this batch.
3. Perform fresh quote/bootstrap and instance registration separately using the
   exact final images and MRENCLAVE values in the release manifest. New instances
   normally receive ID `4` if nothing registered in between; use the returned IDs
   and verify their live addresses rather than assuming them. New allowlist
   entries alone do not establish a usable registered prover.
4. Drain and stop the previous Raiko2 process before starting a replacement in the
   same persistence namespace. Persisted completed proof identities do not
   include the SDK/image revision. Use a fresh runtime namespace or the documented
   one-shot [proof-state cleanup procedure](https://github.com/taikoxyz/raiko2/blob/c2db759f4613ad488de339ab11677784daa39d69/docs/API.md#terminal-proof-cleanup),
   and remove `runtime.startup_cleanup = ["proof"]` after a successful cutover.
   This reset can discard provider checkpoints and cause duplicate proving cost;
   follow the release's operator procedure. Reprove pending old-image work as
   needed, using the newly trusted identities.
5. Verify actual new-release proposal and aggregation proofs end to end on the
   intended lanes, including new SGX instance IDs and RISC0 selector routing.
   Monitor admission, proving and onchain acceptance before treating the service
   cutover as complete. This PR's offline/fork checks establish payload behavior,
   not live enclave registration or successful proof execution.
