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

| #   | Target                                                   | Call                                |
| --- | -------------------------------------------------------- | ----------------------------------- |
| 0   | Inbox proxy `0x6f21C543a4aF5189eBdb0723827577e1EF57ef1f` | `upgradeTo(MAINNET_INBOX_NEW_IMPL)` |

The new implementation replaces `0xA18431d42C8dF9778905fBEa912aCF1881b49D2e` (Proposal0026) and
differs from it only in the `proofVerifier` immutable. Since that build (`9deb5b590`), the
`MainnetInbox` sources have changed only in comments. The storage layout is unchanged and no
initializer runs.

`SgxAndZkVerifier` calls the same four sub-verifiers as `ZkRequiredVerifier` (`SGXGETH_VERIFIER`,
`SGXRETH_VERIFIER`, `RISC0_RETH_VERIFIER` and `SP1_RETH_VERIFIER` in `LibL1Addrs`), so their trusted
image IDs, vkeys and SGX instances carry over.

## Before Execution

- **Prover mode.** No mainnet prover may run with `--prover.zkOnlyProofs`. After execution, its
  `[RISC0, SP1]` submissions revert with `CV_VERIFIERS_INSUFFICIENT`. The default mode submits
  `SGX_GETH` (or `SGX_RETH` with `--prover.sgxRethCompanionProof`) plus `RISC0` or `SP1`, which
  both verifiers accept.
- **SGX liveness.** SGX becomes mandatory. If no SGX proof can be produced, finalization stops.
  Today a `[RISC0, SP1]` pair can still finalize without SGX.

## Deployment

Both addresses are placeholders until the deployment runs.

```bash
cd packages/protocol
export ETHERSCAN_API_KEY=<key>
FOUNDRY_PROFILE=layer1 forge script \
  script/layer1/mainnet/DeployProposal0031L1.s.sol:DeployProposal0031L1 \
  --account mainnet-deployer --sender $(cast wallet address --account mainnet-deployer) \
  --rpc-url <L1_RPC> --broadcast --verify
```

Before broadcasting, the script checks `LibL1Addrs` against the live inbox and
`ZkRequiredVerifier`. Afterwards, it checks the new verifier's four sub-verifiers and requires the
new implementation's `getConfig()` to equal the live one in every field but `proofVerifier`.

| Constant                 | Contract                      | Address |
| ------------------------ | ----------------------------- | ------- |
| `SGX_AND_ZK_VERIFIER`    | `SgxAndZkVerifier`            | TBD     |
| `MAINNET_INBOX_NEW_IMPL` | `MainnetInbox` implementation | TBD     |

Codediff:
`https://codediff.taiko.xyz/?addr=0xA18431d42C8dF9778905fBEa912aCF1881b49D2e&newimpl=<MAINNET_INBOX_NEW_IMPL>&chainid=1`

Then fill in both constants in `Proposal0031.s.sol` and the `DEPLOYED_*` literals in
`Proposal0031.t.sol`, and generate `Proposal0031.action.md` with `P=0031 pnpm proposal`.

## Verification

```bash
cd packages/protocol

# Fork rehearsal. It executes the action as the DAO controller, then checks that only
# proofVerifier changed and that the inbox's verifier rejects RISC0 + SP1 but accepts SGX + SP1.
L1_FORK_URL=<L1_RPC> FOUNDRY_PROFILE=layer1 forge test --match-contract Proposal0031Test -vv

# Dry run through the DAO controller. It must revert with DryrunSucceeded().
P=0031 pnpm proposal:dryrun:l1
```
