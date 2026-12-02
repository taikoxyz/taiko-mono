# Etna devnet any-verifier implementation plan

Goal: prepare a deployable SGX-first devnet verifier composition while retaining verification by every configured sub-verifier. User requested DevnetAnyVerifier; production ZK-required policy remains unchanged.

Base: protocol PR #22286, 447f9cb87bd915e6121c198dfa90b06e37a1a75c.

## Scope

- DevnetAnyVerifier inherits ComposeVerifier and accepts a nonempty canonical ordered set of successfully verified subproofs from its configured verifier types. Zero addresses disable types; no unconfigured or empty acceptance.
- A separate Etna devnet deployment script creates a dedicated SecureSgxVerifier and composition configured only with SGX_RETH initially. Require explicit L1/L2 IDs, owner, nonzero trusted registrar, real DCAP contract code and positive bounded validity delay. Do not change production deployment/switch policy or Inbox state.
- Quote registration and actual L1 writes remain a subsequent operational step. Existing quote format supports trusted registrar, not permissionless freshness.

## Tasks

- [x] D01: Implement contract, focused positive/negative tests and standalone SGX-first deployment helper. Check exact config, disabled types, empty proof, ordering, sub-verifier failures and actual signature acceptance.
- [x] D02: Independent adversarial review and independent behavioral verification of complete diff; fix/recheck material findings. Reuse existing matching node dependencies and isolated Foundry output; no Rust/guest/image builds.
- [x] D03: Publish a reviewable PR against the exact protocol development branch, record commands and remaining registration/DCAP/Inbox limits, and report actual GitHub head/action readback. Do not merge or deploy.

## Validation checkpoint

- The implementation's focused and existing Compose/SecureSGX/InsecureSGX regression
  lane passes 202/202 tests in an isolated exact-source Foundry tree using cached
  solc 0.8.30 and the layer1 profile. The four source/test files match that tree.
- A separate isolated `run()` smoke with synthetic configuration passes, including
  the maximum 90-day delay. No live RPC, wallet access or broadcast occurred.
- Independent adversarial source review found no material issues. Independent
  offline verification passes 40/40, including the prior actual hardware-SGX
  proof, the new composition, all 63 nonempty canonical type subsets, rejected
  children, signature-domain errors and constructor boundaries.
- Focused `forge fmt --check`, Solhint for the new composition and `git diff --check`
  pass. Full monorepo CI is not claimed. No production verifier source changed.

Commands and public fixture hashes are retained in the local implementation and
independent reports; the PR description records the command shapes and test scope.
Real DCAP/collateral validation, registration, deployment and Inbox landing remain
separate integration steps. The script does not implement those steps implicitly.

## Publication

[PR #22463](https://github.com/taikoxyz/taiko-mono/pull/22463) targets
`codex/protocol-etna-contracts`; the reviewed implementation commit is
`6cc7251af6ce4f40e56197ddd076093ed3c10227`. The PR is open for review and David
has been requested. CI was still running at publication; no merge or deployment
was performed.

The default pre-commit wrapper could not run with installed pnpm 9 against the
base branch's pnpm 12.21.0 declaration and obsolete protocol lint selector.
Markdown Prettier, focused Forge formatting and composition Solhint were run
directly. Only the wrapper was skipped for the commit; dependency and package
manager configuration files were not changed.
