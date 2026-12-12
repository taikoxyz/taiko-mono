# Selected Inbox conformance at an implementation PR

The user requested continued Etna verification. Main still lacks the selected
consumers, but unmerged contracts PR #22286 now supplies a concrete target:
`d543d2f16946be91a1989953edc6f36688f498d9`. Client PR #22280 is separately pinned
at `f412fed338791f9e8e97a2ac3e558c5edf1eef63`; its artifact pin is older, so it
must not be presented as a tested current-head contract/client pair.

Build a narrow offline Foundry replay of `LandingRecovery` claims against the
current contracts. The authority for the expected behavior remains the common
SPEC content pin. No production, SPEC or implementation-PR changes are allowed.

## Actual consumers and trust premises

Call the real `EtnaInbox.land`, `recover`, bootstrap/proxy initialization and
L1 `EtnaSignalService`. A statement-bound verifier double stands in for the
proof system. BLOBHASH cheat inputs test the complete ordered blob-hash list;
they do not authenticate blob bodies, KZG, DA, STF execution or real proofs.
Use a standalone `forge-std/Test.sol` base and fixed neutral addresses/public
fallback points. Do not inherit CommonTest, derive private-key addresses, sign,
generate keys, fork, read credentials or invoke deployment scripts/FFI.

The Inbox checks execution-time generation/c/nonce/deadline. It does not store
a pre-authorized hash of arbitrary recovery arguments. Exact authorization of
the calldata belongs to the external DAO layer and remains an explicit premise.
The client currently rejects consumed/pending FI in its real Raiko2 backend;
that restricted profile is distinct from this mocked-verifier contract replay.

## Required histories

1. Capture a complete `(p,h]` call, statement, leaves, proof and ordered blob
   hashes; advance c strictly inside it; send the byte-identical original.
   Observe actual-c parent recording, terminal EL/Comet/FI identity, immutable
   statement and actual SignalService root. Dropped/reordered blobs cannot
   satisfy the captured statement.
2. Independently vary the actual-c EL hash, Comet hash and FI cursor; expect
   the checkpoint-identity failure before a verifier configured to reject.
3. Capture recovery, land, reject stale c; independently reject stale generation,
   invalidated nonce and expired deadline; then recover with fresh coordinates
   at the inclusive deadline. Observe one generation/nonce increment, fixed new
   origin and unchanged settled checkpoint/FI cursor/SignalService roots.
4. Invalid nonempty FI lists and invalid rules leave the complete fixture's
   fixed and mapping storage unchanged, including both FI entry words. Record
   actual state accesses/writes rather than claiming arbitrary storage coverage
   from a few selected getters.
5. A downstream SignalService failure rolls back Inbox landing writes. State
   snapshots and call/write traces must identify what the replay actually saw.

Keep standalone tests and their input/source manifests small. Reuse the existing
namespace mechanism through a small generic command interface; preserve and
rerun the Go lane after that helper refactor. No duplicate isolation framework.
The runner accepts explicit prepared protocol/dependency/tool paths, verifies
the imported source closure against pinned hashes, snapshots actual inputs and
executes only the chosen test contract with FFI/network disabled in a disposable
filesystem. Downloads and dependency preparation are separate from execution.

## Acceptance and stop

Independent source/adversarial review and independent execution must inspect
raw Foundry outcomes and actual post-state assertions. Missing/skipped cases,
compile errors, setup failures and timeouts do not establish conformance.
Record compiler, Foundry, source/dependency/test hashes and raw logs. Retain
evidence and publish only to the existing draft formal branch. Keep historical
receipts and the paused monitor intact; do not comment on or modify the target
implementation PRs. Stop after this selected replay and its qualified handoff.
