# Proposal0031: Require One SGX Proof and One ZK Proof

## Summary

Proposal0031 upgrades the mainnet inbox to a `MainnetInbox` implementation whose proof verifier is
`SgxAndZkVerifier` ([#22484](https://github.com/taikoxyz/taiko-mono/pull/22484)) instead of
`ZkRequiredVerifier`. It executes **1 L1 action** and has no L2 action.

| Sub-proofs                                      | `ZkRequiredVerifier` (today) | `SgxAndZkVerifier` (after) |
| ----------------------------------------------- | ---------------------------- | -------------------------- |
| `SGX_GETH` or `SGX_RETH`, plus `RISC0` or `SP1` | Accepted                     | Accepted                   |
| `RISC0` plus `SP1`                              | Accepted                     | Rejected                   |

After execution, every proof needs one SGX proof and one ZK proof. Two ZK proofs no longer finalize
a proposal on their own.

## Why

On 2026-12-06 the Ethereum Foundation warned that
[BN254 "should now be treated as insecure, including against classical, non-quantum attackers"](https://blog.ethereum.org/2026/12/06/bn254-security-warning),
and asked rollups that use BN254 proofs to re-examine their defence in depth. Both mainnet ZK
verifiers end in a BN254 SNARK: RISC0 in Groth16 and SP1 in PLONK. A `[RISC0, SP1]` pair therefore
rests on one curve, and a BN254 break would forge both proofs. With an SGX proof required, a BN254
break alone cannot finalize a proposal.

## Action

| #   | Target                                                   | Call                                                    |
| --- | -------------------------------------------------------- | ------------------------------------------------------- |
| 0   | Inbox proxy `0x6f21C543a4aF5189eBdb0723827577e1EF57ef1f` | `upgradeTo(0x568cd772d8d8e0893105C45F4946a032C0A34406)` |

The new implementation replaces `0xA18431d42C8dF9778905fBEa912aCF1881b49D2e` (Proposal0026). The
storage layout is unchanged and no initializer runs.

`SgxAndZkVerifier` calls the same four sub-verifiers as `ZkRequiredVerifier` (`SGXGETH_VERIFIER`,
`SGXRETH_VERIFIER`, `RISC0_RETH_VERIFIER` and `SP1_RETH_VERIFIER` in `LibL1Addrs`), so their trusted
image IDs, vkeys and SGX instances carry over.

## Relation to Proposal0028

Proposal0031 does not upgrade raiko2. It does not touch the sub-verifiers or any trusted proof
identity (RISC0 image IDs, SP1 vkeys, SGX enclave measurements or instances). Proposal0028
(DAO #44) changes only those, and Proposal0031 changes only the inbox implementation, so neither
proposal's actions depend on the other having executed.

Proposal0028's checks carry over. `SgxAndZkVerifier` calls the same sub-verifiers, and each
sub-verifier binds its own address, not the caller's, into the proof's public input. An
`[SGX_GETH, SP1]` proof that `ZkRequiredVerifier` accepts is therefore also accepted after this
upgrade. Proposal0028's acceptance evidence (a real v0.10.0 SGX-geth + SP1 proof through
`Inbox.prove`) and its recovery route (restoring a v0.9.0 SGX-geth + SP1 pair) hold unchanged and
are not repeated here.

Execute Proposal0031 only after Proposal0028's cutover is confirmed: v0.10.0 SGX-geth + SP1 proofs
must be landing on mainnet. Until then, a `[RISC0, SP1]` pair is the only path that needs no
working SGX proof, and this proposal removes it.

## Before Execution

- **Prover mode.** No mainnet prover may run with `--prover.zkOnlyProofs`. After execution, its
  `[RISC0, SP1]` submissions revert with `CV_VERIFIERS_INSUFFICIENT`. The default mode submits
  `SGX_GETH` (or `SGX_RETH` with `--prover.sgxRethCompanionProof`) plus `RISC0` or `SP1`, which
  both verifiers accept.
- **SGX liveness.** SGX becomes mandatory. If no SGX proof can be produced, finalization stops.
  Today a `[RISC0, SP1]` pair can still finalize without SGX.

## Deployment

Deployed on 2026-12-08 in block 26,582,150 by `0xc6e44270c52fe1da926c605a77afa45dbd2522e7`. Do
not re-run the script.

```bash
cd packages/protocol
export ETHERSCAN_API_KEY=<key>
FOUNDRY_PROFILE=layer1 forge script \
  script/layer1/mainnet/DeployProposal0031L1.s.sol:DeployProposal0031L1 \
  --account mainnet-deployer --sender $(cast wallet address --account mainnet-deployer) \
  --rpc-url <L1_RPC> --broadcast --verify
```

| Constant                 | Contract                      | Address                                      | Creation transaction                                                 |
| ------------------------ | ----------------------------- | -------------------------------------------- | -------------------------------------------------------------------- |
| `SGX_AND_ZK_VERIFIER`    | `SgxAndZkVerifier`            | `0x07F6EaF2006728d4166542Df6FD0BB88D73F5B35` | `0xc7858a30875c4ba14b8d43a6e1bb20d313d9a7924ae91a3a349cb483ffa41792` |
| `MAINNET_INBOX_NEW_IMPL` | `MainnetInbox` implementation | `0x568cd772d8d8e0893105C45F4946a032C0A34406` | `0x579356660df6bbc2bb818eddb00a655841018f786f15faff3037de7d1454e4dd` |

- Both contracts are verified on Etherscan (solc 0.8.30, 200 runs, `osaka`).
- A Foundry v1.4.2 build of `4d1c6c3e5` (`FOUNDRY_PROFILE=layer1`) reproduces both creation
  transactions byte for byte, metadata included. `MainnetInbox` links the same
  `LibForcedInclusion` and `LibInboxSetup` as the Proposal0026 implementation.
- The new implementation's runtime code differs from the Proposal0026 implementation's only in the
  `proofVerifier` immutable, the UUPS self-address immutable and the metadata hash. Its
  `getConfig()` equals the live proxy's in every field but `proofVerifier`.
- `SgxAndZkVerifier` returns the four `LibL1Addrs` sub-verifiers, and zero for TDX and OP.

Codediff:
https://codediff.taiko.xyz/?addr=0xA18431d42C8dF9778905fBEa912aCF1881b49D2e&newimpl=0x568cd772d8d8e0893105C45F4946a032C0A34406&chainid=1

`Proposal0031.action.md` is generated by `P=0031 pnpm proposal`.

## Verification

```bash
cd packages/protocol

# Fork rehearsal at block 26,582,200 (after the deployment, before the upgrade); needs an archive
# RPC. It executes the action as the DAO controller, then checks that only proofVerifier changed
# and that the inbox's verifier rejects RISC0 + SP1 but accepts SGX + SP1.
L1_FORK_URL=<L1_RPC> FOUNDRY_PROFILE=layer1 forge test --match-contract Proposal0031Test -vv

# Read-only dry run of the committed calldata through the DAO controller. It must revert with
# DryrunSucceeded() (0xac84770e).
cast call 0x75Ba76403b13b26AD1beC70D6eE937314eeaCD0a "dryrun(bytes)" \
  $(grep -oE '0x[0-9a-f]{64,}' script/layer1/proposals/Proposal0031.action.md) \
  --rpc-url <L1_RPC>
```
