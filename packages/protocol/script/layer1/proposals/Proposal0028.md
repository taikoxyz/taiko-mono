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

The [independent review](https://github.com/taikoxyz/taiko-mono/pull/22454#pullrequestreview-6127146979)
observed all 45 Mainnet `Proved` events in blocks `26526679..26533879` using
SGX-geth instance `3` plus the v0.9.0 SP1 aggregation key. This batch retires that
reported production path at execution. Plan for its proving pause, and for
finalization/new-checkpoint-dependent L2-to-L1 withdrawals to wait unless another
accepted prover pair continues progress. [ZkRequiredVerifier](../../../contracts/layer1/verifiers/compose/ZkRequiredVerifier.sol)
also accepts RISC0 + SP1; already-finalized withdrawal claims remain usable.

For the planned SGX-geth + SP1 cutover, the pause ends only after new registration,
the provider instance-ID switch and the first accepted real v0.10.0 proof restore
progress. Registration or provider health alone is insufficient. Budget for
registration, any chosen confirmation wait, provider readiness and SP1
proving/submission latency; no maximum pause has been established here.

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
point. This is offline generation, without a wallet or transaction submission.
Compare the decoded **Calldata bytes**, not a whole-file Markdown diff: Prettier
adds a blank line after the heading which the printer does not emit. Preserve a
copy of the committed Calldata field before regenerating and compare that field
byte for byte afterward; whitespace outside it is not part of the DAO payload:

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

The recorded local rehearsal of the original three-case fork suite passed at block `26533727`,
hash `0x826e44e23cf197bf97e369d28453826af5c99988508736effca3f6745b43528d`,
using `L1_FORK_BLOCK=26533727`. The suite asserts the selected block but does not
print its hash; record the environment override and an independent
`cast block "$L1_FORK_BLOCK" --rpc-url "$L1_RPC"` readback with every run. Do not
describe an overridden run as a rehearsal at the historical default, or count a
run without `L1_FORK_URL` as a fork rehearsal. The [independent review](https://github.com/taikoxyz/taiko-mono/pull/22454#pullrequestreview-6127146979)
also reports passing those original three cases at the committed default and
latest blocks; that report predates the added replay case and is not evidence
for it.

The current focused run passed **six unit tests** and **four fork tests**, with
zero failures/skips. The four-case fork run, including absent-instance/full-batch
replay rejection, used finalized block `26538915`, hash
`0xaea884fc128de9bb003c37b8ceadb16c86a80524d7ca4ac795427b399580ea79`,
with `L1_FORK_BLOCK=26538915`. These checks exercise allowlist rotation and
retirement; they do not meet the real-proof acceptance gate below.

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

## Cutover readiness

**NOT YET SATISFIED.** This PR contains a reviewed payload and configuration
simulations, not evidence that the new production proof path works. The release
has no fresh Mainnet workload/live-chain regression establishing this gate, and
no accepted v0.10.0 SGX-geth + SP1 proof is attached here. PR review or merge does
not authorize governance submission or execution. Do not submit the single-batch
proposal with the acceptance or recovery gates open; all time-sensitive Safe,
quote and staffing preparation must be complete before its earliest executable
window. This documentation update performs none of those operational steps.

### Required acceptance evidence before retirement

Use one of these routes, with actual v0.10.0 proofs and the published identities:

1. On a recorded Mainnet fork, execute the exact twenty committed actions through
   the DAO Controller, then execute the exact registrar Safe registration batch
   using real quotes and the deployed registration ABI. Register SGX-geth and the
   selected non-EDMM SGX-reth variant. Call the live inbox's `prove(bytes,bytes)`
   for that fork's next unproven range with a real v0.10.0 SGX-geth + SP1 proof.
   Record successful verification and the resulting `Proved`/inbox state, with
   the actual registered instance ID and new SP1 aggregation key. Mock proofs,
   isolated verifier calls, allowlist writes, or the existing retirement fork
   tests do not establish acceptance by the full inbox path.
2. Alternatively, attach finalized accepted testnet transactions demonstrating
   both v0.10.0 SGX-geth and SP1, with the same release identities and equivalent
   verifier/registration policies, and explain any Mainnet differences. A
   testnet SGX-geth + SGX-reth proof without SP1 is insufficient.

The operator must attach this evidence and revalidate it against the intended
cutover state; this PR does not claim either route has run:

| Gate                             | Current status        | Evidence required to close it                                                                                                                                                                                                                                                                              |
| -------------------------------- | --------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Real proof acceptance            | **NOT YET SATISFIED** | Chain ID, block number/hash, next-unproven proposal/block range, inbox and verifier addresses, exact release/image identities, proof/input hashes, registration and `prove` calldata, successful trace/receipts and resulting inbox state; or both accepted testnet transactions and equivalence analysis. |
| Safe registration handoff        | **NOT YET SATISFIED** | Reserved nonce, Safe transaction hash and exact batch, threshold signatures, quote/key-address hashes, attestation/certificate validity window, successful caller-accurate simulation and execution operators.                                                                                             |
| Provider and execution readiness | **NOT YET SATISFIED** | Earliest executable timestamp, staffed coverage and fallback RPC/gas plan, digest-pinned providers/SP1 worker ready, actual-ID update procedure, measured proof delivery plan, confirmation/reorg policy, pause budget and recovery trigger.                                                               |
| Recovery package                 | **NOT YET SATISFIED** | Selected authorized route, actors and permission/approval evidence, exact restore calldata, usable fresh SGX-geth key/registration path and successful recovery rehearsal.                                                                                                                                 |

### Prepare before the earliest executable window

- Start the **registration hold at governance submission**, on **both** SGX
  registries, and keep it through retirement and the coordinated replacement
  registration. The submitted payload is frozen. Any registration/inventory or
  relevant trust/authority change requires reassessment, refreshed simulation,
  and regeneration before submission or a fresh proposal when needed afterward.
  In particular an instance allocated ID `4` before retirement survives this
  batch's `deleteInstances([3])`. A last-minute hold is insufficient.
- Prepare the exact v0.10.0 provider images, quote/bootstrap material and unused
  key addresses before execution. The intended SGX-reth registration is
  **non-EDMM**, MRENCLAVE `0x523012e6db12da04c57f16b0541473097ba0cfd326b9df57b8a6889b5a8cada1`;
  the EDMM value becomes trusted but is not to be registered in this cutover.
  SGX-geth plus SP1 is the path whose acceptance closes the primary proving pause.
- Prepare fresh quotes near the executable window, not seventeen-day-old quotes
  merely because submission occurred earlier. Revalidate the complete parsed
  quote, identity/TCB policy, certificate chain, revocation state and certificate
  `notBefore`/`notAfter` at the intended execution time. The deployed verifier's
  `INSTANCE_EXPIRY` bounds registered-instance lifetime; it is not a quote TTL.
  Refresh quotes and re-sign the Safe transaction if its attestation material,
  collateral, key address, nonce or intended validity window changes.
- Before execution, reserve a registrar Safe nonce with its operators and obtain
  threshold signatures for the exact `registerInstance` batch for SGX-geth and
  non-EDMM SGX-reth, using each **deployed** ABI and verifier address. Rehearse it
  as a call from the registrar after the twenty actions, with actual quotes.
  Both registrars read as Safe `0x9CBeE534B5D8a6280e01a14844Ee8aF350399C7F`;
  finalized block `26538884` (`0x9ceac618f473573f9bed4367c14c8249e8de64c809b65d80f800a97d7fd06faf`)
  observed nonce `153`, threshold `4`, Safe version `1.4.1`. This is an observation,
  **not a nonce reservation or a signed transaction**. Protect the reserved nonce
  from unrelated Safe traffic and recheck it and signatures before execution.
- Staff the earliest time governance becomes executable and arrange for Taiko's
  operator to execute promptly then, followed immediately by the prepared Safe
  transaction. Governance execution is permissionless once its timelock and
  execution conditions are met; staffing does not grant exclusive timing
  control. Do not assume the team can postpone execution after eligibility. All
  readiness gates must therefore cover the earliest executable window, not a
  privately chosen later slot. If readiness deteriorates after submission, use
  a verified governance cancellation/recovery route before eligibility rather
  than assuming execution can be held.
- Pre-stage the recovery package below and the provider switch before execution.
  Current `nextInstanceId = 4` is not an ID reservation. Derive IDs from the actual
  registration returns/`InstanceAdded` events, verify address and validity, and
  use them in both providers and their proof encoders. Never set `4` merely
  because a prediction or a pre-signed registration expected it.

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
old-release registration must not be left active by this batch. The registration
hold must already have covered both registries since governance submission;
repeat the fork simulation against the fresh pre-execution state. Any intervening
registration or inventory drift blocks execution pending the reassessment or
replacement proposal described above.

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
afterward. Confirm all readiness evidence, pre-signed Safe registration and
recovery preparation above are complete; this proposal does not deploy services
or register keys.

## Pre-staged recovery route

Before submission/execution, prepare and rehearse a separate approved restore
package for failure of v0.10.0 Mainnet proving. It must restore both the v0.9.0
SP1 keys (both proposal/aggregation representations from this table) and a usable
v0.9.0 SGX-geth instance. Merely selecting an old image or old instance `3` cannot
restore the retired path.

The source-established owner route is a new DAO-authorized call to
[`MainnetDAOController.execute(bytes)`](../../../contracts/layer1/mainnet/MainnetDAOController.sol),
which is `onlyOwner`, followed by the owner-only verifier/attester actions.
The finalized authority readback above names the Controller owner as Taiko DAO
`0x9CDf589C941ee81D75F34d3755671d614f7cf261`. Record its currently authorized
proposal/execution route and approval/timelock requirements; an ordinary DAO
cycle may leave a prolonged outage. The registrar Safe is not the verifier owner
and cannot directly re-trust keys or call owner-only `addInstances`.

An emergency alternative must be established before relying on a short recovery.
The [governance plugin source](https://github.com/taikoxyz/dao-contracts/tree/76aae6e38f168f094800644778411244a424653c)
uses EmergencyMultisig approvals and matching metadata/actions hashes to create
a proposal on a destination OptimisticTokenVoting plugin; that plugin must have
the required live permissions/settings to reach DAO execution and the Controller.
It is not an unconditional direct multisig call to the verifier. Record the
actual plugin/destination addresses, approvals, proposal expiry, reveal payload,
permissions/conditions and successful full-calldata simulation. Empty-data
permission probes do not establish or disprove that conditional route. **This
emergency authority and pre-staged package are NOT YET VERIFIED here**; do not
advertise an immediately available emergency rollback until this gate is closed.

For the SGX-geth part, select and prove one authorized path on the deployed code:

- Re-trust the old MRENCLAVE on the legacy attester and use the registrar to
  register a fresh quote from a v0.9.0 enclave with a **fresh, never-registered
  key/address**, rechecking all current attestation policies and quote validity.
  The legacy attester's setter permits re-trust; verify the actual deployed
  version rather than assuming newer permanent-revocation semantics apply.
- Or have the DAO-authorized Controller call owner-only `addInstances` for a
  separately approved, trusted fresh address. This bypasses quote registration
  and therefore needs explicit trust justification; the registrar alone cannot
  authorize it. Rehearse the deployed path's address, validity and expiry checks.

In the [deployment-era verifier](https://github.com/taikoxyz/taiko-mono/blob/b73608696/packages/protocol/contracts/layer1/verifiers/SgxVerifier.sol),
`deleteInstances` does not clear `addressRegistered`, and both registration paths
reject a previously registered address. The deleted instance-3 key cannot simply
be re-added or re-registered. Retain the old sealed-key directory separately for
trusted recovery analysis, but possession of it neither restores authority nor
makes its address registerable. Record the new recovery instance ID, update the
old-release provider to it, and prove that the restored SGX-geth + SP1 pair is
accepted. Include all identities, actors, exact calldata and rehearsal evidence
in the recovery package before retiring the working production path.

## After execution and prover cutover

1. Observe successful **canonical inclusion** of the DAO execution, recording
   the receipt/block hash and twenty `ActionExecuted` events. Compare every target,
   value and Calldata byte with the committed batch; all old flags must be `false`,
   new flags `true`, and both instance `3` addresses zero. Without intervening
   registration the counters remain `4`. Measure the reported SGX-geth + SP1
   workload's pause from this execution; withdrawals requiring a new finalized
   checkpoint can wait while that workload is unavailable.
2. Follow the confirmation/reorg policy agreed before eligibility and promptly
   submit the **already prepared and threshold-signed** registrar Safe batch on
   the canonical post-governance state, after nonce/quote/attestation revalidation.
   The rapid handoff observes canonical inclusion rather than waiting for finality
   merely to collect audit evidence; record finality afterward. If operators elect
   to require confirmations or finality first, include that wait in the pause
   budget and publish the choice before execution. On a reorg or failed/missing
   governance receipt, stop the handoff/provider submission and reconcile the
   canonical governance state, Safe nonce and registrations before continuing.
   Do not begin bootstrap, quote collection or signer coordination for the first
   time now.
   Verify successful registrations, actual IDs, key addresses and `validSince`;
   only the planned non-EDMM SGX-reth variant is registered.
3. Switch SGX-geth and SGX-reth providers to the actual newly registered IDs and
   verify the IDs embedded in their proofs; start the digest-pinned v0.10.0 SP1
   path. Drain and stop the previous Raiko2 process before replacing it within a
   namespace. Use a fresh namespace or the documented one-shot
   [proof-state cleanup procedure](https://github.com/taikoxyz/raiko2/blob/c2db759f4613ad488de339ab11677784daa39d69/docs/API.md#terminal-proof-cleanup)
   to avoid reusing retired proof identities, and remove
   `runtime.startup_cleanup = ["proof"]` after success. This can discard provider
   checkpoints and incur duplicate proving cost; preserve old sealed material
   separately and follow the reviewed recovery plan.
4. Confirm real Mainnet acceptance of the first v0.10.0 SGX-geth + SP1 proof for
   the required next range and resumed finalization/withdrawal progress. This is
   post-execution confirmation of the hard pre-execution acceptance gate, not a
   substitute for it. Health checks or registration receipts alone do not count.
   Record finalized governance, registration and proof receipts for the audit trail.
   Check unchanged owners, implementations, MRSIGNER/attribute policies, router
   and historical disabled flags, and monitor latency/error rates. If acceptance
   fails, activate the pre-staged authorized recovery plan and communicate the
   ongoing pause; do not improvise ownership or key-reuse assumptions.
