# Native CometBFT contract checks implementation plan

> **For agentic workers:** Use superpowers:subagent-driven-development for the coherent native test/runner task, followed by independent review and verification.

**Goal:** Execute two selected CometBFT v0.40.1 contracts without claiming Etna implementation conformance.

**Architecture:** A standalone external Go test module calls real upstream operations through a tiny forwarding bridge in a checksum-verified disposable source copy. An offline Python gate accepts exact native outcomes and retains source faults/restorations; CI prepares dependencies separately.

**Tech Stack:** Existing Go 1.25+, managed Python 3.11+, standard libraries, official CometBFT v0.40.1.

**Spec:** [Native contract design](../specs/2026-12-10-etna-native-comet-design.md).

## Global constraints

- Use source commit `22a34944f1b94d090d8a485433716cea8029a596` and module ZIP SHA-256 `07ce788725a4cf39f4a0721c1bf12fb3c7a897b12c78cfb023e20796a2c3ec39`.
- English documentation; portable paths; no production/SPEC/Notion edits or live actions.
- No TLA/CFG/finite-runner changes, historical evidence relabeling or monitor resume.
- Only public inputs; no key generation, signing or upstream test-package execution.
- Download separately; execution offline with pinned module dependencies and explicit writable output/cache locations.

## Review focus

- Source/bridge changes must not replace the operation being tested.
- Expected observations must not come from the native output being checked.
- Missing/skipped tests, wrong failures, timeouts and compile errors must fail the gate.
- Median validation must reach the real time branch and reject the third time for that reason; nil/absent votes and a validated-block cache must not hide it.
- Evidence must bind all actual inputs and each same-copy restoration; an analogous Etna implementation remains unavailable.

## Task 1: Native tests and offline gate

**Owner/files:** implementer owns `packages/formal/etna/native_comet/**` only.

**Interface:** runner accepts `--go PATH --module-zip PATH --module-cache PATH --output-dir PATH`; output contains copied inputs, raw Go JSON logs and `receipt.json`. Separate download instructions consume the committed `go.mod`/`go.sum` without executing code.

- [x] Write four native tests: `TestValidatorUpdateDelay`, `TestStrictMedianProposal`, `TestCompatibleMedianValidation`, `TestMedianExcludesNonCommitVotes`. Use literal public-set/time expectations, initial heights 1/11, replacement and adjacent updates, and set only `withSkipLastCommit` in the validation bridge; this excludes the full signature/quorum/count/expected commit height and BlockID verification, not only cryptography.
- [x] Write Python gate regressions, observe their missing/incorrect implementation fail, then implement the minimal archive/snapshot/execution/outcome gate. Require the exact four tests in each run; record the specific expected assertion failure for each source control.
- [x] Prepare dependencies separately in a disposable copy, then run normal, three source controls and their same-copy restorations offline. Check raw logs and source hashes; report precise limits and any environment errors.

## Task 2: Documentation, independent gates and publication

**Owner/files:** root owns this plan/design, `packages/formal/etna/{README,COVERAGE,CONFORMANCE}.md` and `.github/workflows/formal-etna-native--test.yml`.

- [x] Add English reproduction and claim/evidence boundaries. Keep all Etna implementation rows open.
- [x] Add path-scoped native CI using the repository's pinned setup actions, separate dependency preparation and raw artifact retention.
- [x] Independently inspect the complete effective diff and execute the native gate, including negative parser/source controls. Fix and recheck confirmed findings.
- [x] Inspect the effective scope and input identity and prepare the existing draft branch for publication. Published head/body/CI artifact readback is recorded in the PR description and execution ledger; do not restart another increment.
