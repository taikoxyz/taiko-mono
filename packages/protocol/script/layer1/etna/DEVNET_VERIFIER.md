# SGX-first Etna internal devnet

`DeployEtnaDevnetVerifier.s.sol` deploys a dedicated `SecureSgxVerifier` and
[`DevnetAnyVerifier`](../../../contracts/layer1/devnet/DevnetAnyVerifier.sol),
with only SGX_RETH enabled. This stack MUST NOT be used on mainnet or public
testnets. Production deployment and switch scripts keep `ZkRequiredVerifier`.
The helper does not configure image policies, register an instance or update an Inbox.

## Dependencies and required configuration

Prepare a working Automata DCAP entrypoint on the selected L1 first. It must use
an **on-chain PCCS router** populated with the required Intel certificate,
revocation, platform TCB and QE identity collateral. A local HTTP PCCS server
used by off-chain Intel QVL is not this router. Code at an address, or a successful
software QVL check, does not establish that the on-chain entrypoint can verify
the selected quote.

If that entrypoint is not already deployed, the existing
[`DeployAutomataDcapAttestation`](../verifiers/DeployAutomataDcapAttestation.s.sol)
script accepts `PCCS_ROUTER` and `CONTRACT_OWNER`. Its quote parser requires the
`layer1o` profile (`via_ir`), unlike this helper's `layer1` profile. Confirm that
the router and its collateral work before deploying the entrypoint. Keep its
verification fee at zero: `registerInstance` forwards zero value. Deploying this
helper does not deploy or populate the router.

| Environment variable          | Meaning                                                                            |
| ----------------------------- | ---------------------------------------------------------------------------------- |
| `PRIVATE_KEY`                 | Operator-supplied Foundry deployer configuration; no default                       |
| `CONTRACT_OWNER`              | Nonzero owner of the dedicated SGX verifier                                        |
| `L1_CHAIN_ID`                 | Must equal the connected chain ID                                                  |
| `L2_CHAIN_ID`                 | Explicit uint64 greater than 1 and different from L1                               |
| `DCAP_ATTESTATION`            | Working DCAP entrypoint with code on this L1                                       |
| `SGX_REGISTRAR`               | Nonzero authorized registrar; an EOA or contract is valid                          |
| `SGX_INSTANCE_VALIDITY_DELAY` | Positive seconds, at most the SGX verifier's `INSTANCE_EXPIRY` (currently 90 days) |

The registrar is an authorized caller, not a contract the verifier invokes. Only
that address may call `registerInstance` when configured nonzero; the owner does
not bypass this restriction unless it is also the registrar. It bypasses only
the quote's recent-L1-block freshness requirement. DCAP, TCB, measurement/signer
and ATTRIBUTES checks still apply.

All helper configuration checks run before broadcasting. From `packages/protocol`,
with the reviewed deployment environment supplied, first simulate:

```sh
FOUNDRY_PROFILE=layer1 forge script \
  script/layer1/etna/DeployEtnaDevnetVerifier.s.sol:DeployEtnaDevnetVerifier \
  --rpc-url "$L1_RPC"
```

There is no `--broadcast` in this command. Deployment is a separate authorized
operator action after simulation and configuration review.

## Proof policy

`DevnetAnyVerifier` exposes all six immutable `ComposeVerifier` slots; zero
disables a type. Every supplied proof must verify, with strictly increasing IDs
and a nonempty supplied set. Empty, disabled, duplicate, unordered and rejected
subproofs fail. The helper enables only SGX_RETH.

The existing `AnyVerifier` accepts exactly one SGX/RISC0/SP1 subproof.
`DevnetAnyVerifier` also accepts canonical multi-proof sets when those slots are
configured at construction. Configuring only SGX_RETH gives the same single-SGX
acceptance set. Changing enabled slots later requires a new composition and an
Inbox implementation configured with its address.

## Image policy, registration and proof domain

1. Read back the deployed constructor settings and addresses:
   `SGX_VERIFIER_ADDRESS` is the SGX child, while `ETNA_PROOF_VERIFIER` is the
   outer composition. Configure `setMrEnclave`, `setMrSigner` and
   `setEnclaveAttributePolicy` for the reviewed image on the SGX child.
2. Have the configured registrar call `registerInstance` with the actual enclave
   quote through the real DCAP entrypoint. Read back `InstanceAdded`, the allocated
   ID, address and `validSince`. A fresh registry starts at ID 0; do not assume the
   local test ID 1 is allocated.
3. A non-owner registrar's registration becomes usable only at
   `registration timestamp + SGX_INSTANCE_VALIDITY_DELAY`. Before that,
   `verifyProof` reverts with `SGX_INVALID_INSTANCE`. Expiry is
   `validSince + INSTANCE_EXPIRY`, not registration timestamp plus expiry. Read
   both bounds and wait until the instance is usable before testing landing.
4. Configure the prover with the allocated ID without re-bootstrapping its key.
   Generate a proof using **`SGX_VERIFIER_ADDRESS`**, not the outer composition,
   in its signature domain. A proof for the previous mock or another child
   address must be regenerated.
5. Encode the raw SGX proof in a one-element `ComposeVerifier.SubProof[]` with
   `VerifierType.SGX_RETH` (numeric ID 4), then use `abi.encode(subProofs)` as the
   composed proof. Test the child and outer verification calls separately.

The helper always deploys strict-TCB `SecureSgxVerifier`. It accepts `OK`,
`TCB_SW_HARDENING_NEEDED` and `TCB_CONFIGURATION_AND_SW_HARDENING_NEEDED`;
out-of-date, revoked and other rejected statuses fail registration with
`SGX_INVALID_ATTESTATION`. An Intel QVL result uses a different status namespace
from Automata and is not itself an on-chain registration result. Signature-only
tests using owner-added instances or mocked DCAP do not establish registration.

## Wire the Inbox

### New network, not yet initialized

After the bootstrap proxy and L2 genesis preparation, export the helper's outer
`ETNA_PROOF_VERIFIER` and run the existing
[`DeployEtnaDevnet.deployInbox()`](DeployEtnaDevnet.s.sol). Supply its other
required genesis/configuration inputs unchanged. For example, first simulate:

```sh
FOUNDRY_PROFILE=layer1 forge script \
  script/layer1/etna/DeployEtnaDevnet.s.sol:DeployEtnaDevnet \
  --sig 'deployInbox()' --rpc-url "$L1_RPC"
```

That path deploys the implementation and uses `upgradeToAndCall(init)` when the
deployer owns the proxy; otherwise it logs the owner call. It is the initial
bootstrap-to-Inbox operation, not an upgrade path for an initialized devnet.

### Existing initialized internal devnet

Do not re-run `deployInbox()` or call `init`: `init` is `reinitializer(2)` and the
combined upgrade/initialization reverts once initialization has already run.
Deploy a replacement `EtnaInbox` with the live configuration, changing **only**
`proofVerifier` to the new outer composition, then have the existing proxy owner
execute bare `upgradeTo(newImplementation)`.

There is no aggregate `getConfig()` getter. Reconstruct all constructor fields
from the live proxy's individual getters. The operator's deployment/owner-call
workflow should perform the equivalent of:

```solidity
EtnaInbox current = EtnaInbox(inboxProxy);
IEtnaInbox.Config memory config = IEtnaInbox.Config({
    proofVerifier: newProofVerifier,
    signalService: current.signalService(),
    etnaStaking: current.etnaStaking(),
    l2ChainId: current.l2ChainId(),
    maxBatchBlocks: current.maxBatchBlocks(),
    forcedInclusionFeeInGwei: current.forcedInclusionFeeInGwei(),
    forcedInclusionFeeDoubleThreshold: current.forcedInclusionFeeDoubleThreshold(),
    protocolFeeRecipient: current.protocolFeeRecipient(),
    unzenInbox: current.unzenInbox(),
    etnaForkTime: current.etnaForkTime(),
    originMultisig: current.originMultisig(),
    unsettledLimit: current.unsettledLimit()
});
EtnaInbox replacement = new EtnaInbox(config);
// This call must execute with the proxy owner's authorization.
current.upgradeTo(address(replacement));
```

The imports are `src/layer1/etna/impl/EtnaInbox.sol` and
`src/layer1/etna/iface/IEtnaInbox.sol`. Deployment and the owner-authorized upgrade
are separate reviewed operations. Preserve all other immutables, proxy owner,
checkpoint/landing records, recovery generation/nonce, origins and FI queue state.
Read back every configuration field and the implementation slot after upgrade.
There is no in-place verifier setter, and no reset or reinitialization is needed.

## Gate before client proving-API integration

Complete these checks with the actual deployment before handing addresses and
instance settings to the client:

- Exact reviewed verifier source, successful helper simulation and constructor
  readback; working on-chain DCAP/PCCS with a zero-fee entrypoint.
- Reviewed image policy and actual registrar registration, allocated instance ID
  and currently usable validity window.
- New SGX-child-domain proof accepted by both the child and the outer composition.
- Inbox wiring and all unrelated configuration/state preserved.
- Full landing simulation with the original ordered blobs, an eligible retained
  starting identity and a recent canonical **L1 reference block**. Here `Q` means
  `LandInput.l1ReferenceBlockNumber`, not forced-inclusion queue length. Proving a
  conditional unlanded parent does not make it eligible for landing automatically.

Software quote checks and offline tests do not complete these live gates.
`DeployEtnaVerifiers.s.sol` and `DeployEtnaSwitch.s.sol` retain their production
ZK-required policy; this internal-devnet guide does not bypass that switch path.
