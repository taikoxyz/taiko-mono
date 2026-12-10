# Selected Inbox conformance implementation plan

> **For agentic workers:** Use superpowers:subagent-driven-development for the coherent test/runner task, then independent adversarial review and behavioral verification.

**Goal:** Execute selected landing/recovery histories on exact unmerged Inbox/SignalService code.

**Architecture:** A small standalone Foundry project imports a checksum-verified closure of the pinned implementation and public dependencies. Statement-bound proof doubles preserve the model's proving premise; full fixture storage and actual access traces observe execution. A shared namespace launcher runs both native Go and Foundry commands offline.

**Tech stack:** Existing Foundry v1.4.2, separately prepared Solidity 0.8.30, managed Python 3.11+, public source dependencies.

**Spec:** [Inbox conformance design](../specs/2026-12-10-etna-inbox-conformance-design.md).

## Global constraints

- Contracts head `d543d2f16946be91a1989953edc6f36688f498d9`; SPEC content SHA-256 `0d7557ac484ac267c987c1b2ea2ff975653c97c1c9af926edd59b541a50c9c8e`.
- English documentation and portable paths; no production/SPEC/implementation-PR writes or old monitor resume.
- No private keys, signing, wallet/address derivation, RPC/fork, node, FFI or deployment scripts.
- Execute only a standalone key-free test contract with explicit mocks and exact named cases; all actual source inputs and tool/dependency identities retained.
- Leave guest validity, real proving, DA, DAO authorization-byte binding and full client pairing open.

## Review focus

- Reusing helper encoders must not make expected statements self-confirming; independently check the field order against SPEC.
- Observe full original inputs/blobs and actual-c post-state, not only a proof hash or success flag.
- Recovery arguments accepted from the owner do not prove external DAO authorization correctness.
- Refusal snapshots include both FI entry words and all fixture mappings; call/write traces expose projection gaps.
- Isolation/source checks and the existing native lane continue working after sharing the launcher.

## Task 1: Source closure, standalone tests and isolated replay

**Owner/files:** implementer owns `packages/formal/etna/inbox_conformance/**` and the minimal generic-launcher change in `native_comet/isolate.py` (plus necessary native gate regressions only).

- [x] Inspect actual init/land/recover imports, fix the exact source/dependency closure and record its hashes. Fetch compiler/dependencies separately into temporary storage; no global installation or package lifecycle hooks.
- [x] Add the five histories from the design using fixed addresses and public points. Expect exact revert reasons and inspect actual storage/call/write observations. Do not reuse CommonTest's key-dependent initialization.
- [x] Add a small runner with exact Foundry case inventory, input/tool snapshots and retained raw JSON/logs. Exercise source-drift and missing/error outcome rejection before accepting the complete replay.
- [x] Extend the authoritative namespace launcher for an explicit command/env/cwd without changing the existing Go wrapper's behavior. Run the existing native bank and focused launcher/gate regressions.

## Task 2: Independent evidence and qualified publication

**Owner/files:** root owns plan/design, coverage/handoff/reproduction documentation and any narrowly scoped workflow added after the replay succeeds.

- [x] Independently execute and inspect the exact test source, target implementation, manifests, mocks and raw observations. Fix/recheck confirmed in-scope test/tool findings.
- [x] Update the handoff: main remains unimplemented; these PR revisions have real consumers; client fixture pairing and real-backend FI remain separate open obligations.
- [x] Inspect the effective diff and source identities and prepare the existing draft branch for publication. Record final head/body/CI readback in the execution ledger when publication completes. Do not start another increment automatically.
