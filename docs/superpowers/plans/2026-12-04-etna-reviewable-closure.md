# Reviewable Etna Closure Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development or superpowers:executing-plans. Track completion below.

**Goal:** Deliver a small, independently reviewable final-SPEC verification package and a practical English review tutorial.

**Architecture:** Three self-contained finite TLA+ interface models and explicit CFGs, with no imports from the historical verification branch. An offline Python-standard-library gate checks the pinned source and exact TLC outcomes; receipts retain the model/config/tool identities and raw logs.

**Tech Stack:** TLA+/TLC 1.7.4, Java 17+, Python standard library; no production dependencies.

**Spec:** `docs/superpowers/specs/2026-12-04-etna-reviewable-closure-design.md` and its immutable Etna SPEC pin.

## Global Constraints

- Preserve PR #22387, its worktree, source pins, caches and all historical evidence.
- New work is on `codex/etna-final-review-core` at main `5d4f33e88b8843d208172077f93d24ff46d7f852`.
- No production/SPEC/Notion changes, live signing, deployments, merge or monitor restart.
- No user-specific filesystem paths in committed artifacts; caller supplies tool/output paths.
- Existing managed Python environment locally; CI uses an explicit Python toolchain.
- SPEC SHA-256 `9e9c6b0ac263b34ece41eb2bb04bde46b3f696cc814216eb72055ee60a1d8b91`.
- TLC jar SHA-256 `936a262061c914694dfd669a543be24573c45d5aa0ff20a8b96b23d01e050e88`.
- At most 21 selected CFGs; each normal case must exhaust within 45 seconds/512 MiB/one worker. The twenty-first is the review-discovered legitimate unused-domain second-session progress witness. A larger scope needs a documented boundary, not a passing label.

## Review Focus

- Block-start failure keeps a valid block and stale snapshot; it selects fallback, not silent stale membership.
- Missing signatures map through the parent's live seats; release has no exit and seat reuse resets misses.
- A proof captured before a competing landing remains full-range and matches current-c EL/Comet cuts.
- Recovery authorizations remain stale after intervening landing/nonce changes; accepted recovery preserves c.
- Restart and recovery never substitute shared omniscient L1 knowledge or erase durable signer fencing.

### Task 1: Source contract and model package

**Files:** `packages/formal/etna/{CommitteePipeline,LandingRecovery,SignerAdmission}.tla`, `configs/*.cfg`, `source.json`.

**Interfaces:** Each CFG is named `<Module>--<case>.cfg`, starts with `\\* EXPECT: PASS` or `\\* EXPECT: INVARIANT Name`, and declares `\\* KIND: safety|control|witness`. All modules define `Spec`. Normal CFGs check safety; controls violate the stated invariant; witnesses violate a named reachability-denial invariant.

- [x] Independently read the final SPEC and record rule IDs, scope, finite bounds and strongest abstraction traps.
- [x] Write the three models with observational assertions independent of fault switches and explicit legitimate-operation witnesses.
- [x] Independently inspect source correspondence before actual TLC execution.
- [x] Run exact normal/control/witness CFGs in a disposable, credential-free offline copy; correct real model gaps and retain every result category.

### Task 2: Reproduction and reviewer documentation

**Files:** `packages/formal/etna/check.py`, `tests/test_check.py`, `README.md`, `REVIEW_GUIDE.md`, `COVERAGE.md`, `.github/workflows/formal-etna--test.yml`.

**Interfaces:** `check.py --tlc-jar PATH --java PATH --output-dir PATH [--case STEM]` consumes the package and pinned SPEC. Full runs enforce the declared case inventory. A unique output directory contains source/config snapshots, raw logs and a JSON receipt with expectations, outcomes, hashes and completion counts.

- [x] Add regression tests for wrong-invariant/parser failures, incomplete normal runs, unknown/missing cases, source drift and tool errors; watch the tests reject the missing gate.
- [x] Implement only the selected offline runner and snapshot/receipt contract; run focused regression tests.
- [x] Write an English guided review of authorization -> competing landing -> refused stale recovery, including legitimate recovery, intentional fault and witness distinctions.
- [x] State exact source-version correspondence, finite scope and remaining original objectives without percentage claims.
- [x] Add a draft-enabled path-scoped CI lane with pinned TLC download verification and artifact retention.

### Task 3: Independent gates and publication

**Files:** complete branch diff, generated receipts outside Git, final evidence table in `COVERAGE.md`.

- [x] Independently verify raw TLC states and error identity, rerun the complete selected bank and meaningful runner regressions.
- [x] Independently review the original request, current SPEC and complete diff. Resolve confirmed findings and obtain same-finder rechecks (maximum two material repair iterations under workspace policy).
- [x] Inspect complete diff, path hygiene, source pins and preserved historical tree; commit only the new package/workflow/design/plan.
- [x] Push the new branch, open and read back a small draft PR with truthful validation/limits; retain all artifacts and keep the monitor disabled.
- [x] Stop after this bounded delivery. Any unfinished obligation is explicitly OPEN rather than silently counted as verified.

Publication: draft PR #22467; first implementation commit `4dcb87a0b1231ca65bb91711f380438657834878`.
Its hosted run `47288251260` passed; the official artifact digest, 21 raw outcomes
and all 26 executed input hashes were read back. Subsequent closure prose does
not change the executed models, CFGs, runner or source profile.

## Current-source follow-up (2026-12-09)

The user directly requested continuation after the English documentation update.
The original delivery above is complete. This follow-up qualifies the selected
claims against main `adbfaf8f4b5997ba0a1b762aa5ca06bcac976a52`; it does not
restart the historical monitor or expand the finite state spaces.

**Files:** update `packages/formal/etna/{source.json,README.md,COVERAGE.md}`;
add `packages/formal/etna/CONFORMANCE.md`; annotate this plan and its original
design with the new source boundary. Production code and protocol documentation
are inherited from main without authored changes. Preserve prior receipts.

- [x] Independently compare the old and current SPEC, including the CometBFT
      version change, before changing the source pin. Record which new behavior
      is outside the models and which selected rules remain applicable.
- [x] Observe the old pin reject the new SPEC, update the pin, then independently
      run the same 21 configurations and 12 gate regressions. Compare every
      model, CFG, runner and regression input to the published English-doc head.
- [x] Map the three claims to actual source entry points and existing acceptance
      vectors at the pinned main. For unavailable implementations, record the
      missing consumer and required observation; do not count an analogous older
      implementation or another model as a conformance test.
- [x] Independently review the complete effective PR diff and the new evidence,
      fix confirmed findings, and prepare the existing draft branch for
      publication. The vector 3a.c/3a.i expectation mismatch and FI-cursor wording
      were corrected and rechecked by their reviewer. Publication readback
      belongs in the PR description and execution ledger; keep the old monitor
      paused.
