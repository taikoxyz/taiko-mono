# Etna verifier deployment scripts

`DeployEtnaDevnetVerifier.s.sol` prepares a dedicated SGX-first **internal devnet**
stack: `SecureSgxVerifier` plus `DevnetAnyVerifier`, with only SGX_RETH enabled.
It deploys these contracts and logs their addresses. It does not configure
image trust, register an instance or change an Inbox.

## Required configuration

| Environment variable          | Meaning                                                     |
| ----------------------------- | ----------------------------------------------------------- |
| `PRIVATE_KEY`                 | Normal Foundry deployer configuration; no default           |
| `CONTRACT_OWNER`              | Nonzero owner of the dedicated SGX verifier                 |
| `L1_CHAIN_ID`                 | Must equal the connected chain ID                           |
| `L2_CHAIN_ID`                 | Explicit uint64 greater than 1 and different from L1        |
| `DCAP_ATTESTATION`            | DCAP entrypoint with code on the selected L1                |
| `SGX_REGISTRAR`               | Nonzero trusted registrar for this devnet registration flow |
| `SGX_INSTANCE_VALIDITY_DELAY` | Registration delay in seconds, from 1 to 7,776,000          |

All configuration checks run before broadcasting. Nonzero DCAP code alone does
not establish genuine attestation support or valid collateral; verify those
against the target deployment before registration. The configured trusted
registrar skips only the quote's recent-L1-block freshness gate, while the
existing DCAP, TCB and enclave-policy checks still apply.

From `packages/protocol`, with the required deployment environment supplied,
first simulate the script using the normal Foundry workflow:

```sh
FOUNDRY_PROFILE=layer1 forge script \
  script/layer1/etna/DeployEtnaDevnetVerifier.s.sol:DeployEtnaDevnetVerifier \
  --rpc-url "$L1_RPC"
```

This command does not include `--broadcast`. Deployment is a separate operator
action after the simulation and configuration have been reviewed.

## Proof policy and integration order

`DevnetAnyVerifier` exposes all six `ComposeVerifier` constructor slots. A zero
address disables a type. It accepts any nonempty, strictly ordered set of
configured subproofs **only after every supplied proof verifies**. Empty arrays,
unconfigured types, duplicates, invalid ordering and rejected child proofs fail.
The SGX-first helper sets only the SGX_RETH slot; the other five slots are zero.

1. Deploy the dedicated stack and read back the addresses and SGX constructor
   settings. `SGX_VERIFIER_ADDRESS` is the subverifier; `ETNA_PROOF_VERIFIER` is
   the outer composition.
2. Configure the SGX verifier's MRENCLAVE/MRSIGNER allowlists and its
   per-MRENCLAVE ATTRIBUTES policy from the selected image. Register the
   enclave-generated instance through the configured registrar and actual DCAP
   entrypoint. Read back its allocated ID, validity time and expiry.
3. Configure the prover with that instance ID and use `SGX_VERIFIER_ADDRESS`
   in its signature domain. Creating the image and bootstrap quote can precede
   deployment, but chain registration and proofs bound to the deployed address
   need the actual SGX verifier. Changing the configured ID does not require
   bootstrapping a new key.
4. Wrap the raw SGX proof in a one-element `ComposeVerifier.SubProof[]` with
   `VerifierType.SGX_RETH` (numeric ID 4), then use `abi.encode(subProofs)` as the
   composed proof. The Inbox recomputes the bare landing digest, while the SGX
   child adds its own chain/verifier/instance signature domain.
5. Supply the outer composition to the devnet Inbox's verifier configuration
   through the appropriate authorized deployment/implementation update. The
   Inbox's verifier is immutable; no in-place verifier setter exists. Verify
   the complete landing separately against the actual retained origin and Q.

The deployed SGX verifier initially has empty image policies and an empty
instance registry. A proof signed for a different verifier address must be
regenerated for this deployment. Signature-only local tests that owner-add a
fixture instance do not establish DCAP registration.

`DeployEtnaVerifiers.s.sol` and `DeployEtnaSwitch.s.sol` keep their ZK-required
policy. This new devnet helper does not change or bypass that switch path.
