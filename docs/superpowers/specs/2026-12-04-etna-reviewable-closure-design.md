# Reviewable Etna closure

The user authorized continuing the bounded closure discussed in chat, while they
read the TLA+ learning material. The hourly PR monitor remains paused.

Use main `5d4f33e88b8843d208172077f93d24ff46d7f852` and Etna SPEC SHA-256
`9e9c6b0ac263b34ece41eb2bb04bde46b3f696cc814216eb72055ee60a1d8b91`.
The source is `packages/protocol/docs/etna/SPEC.md` at that commit.

This is the original delivery baseline. The directly authorized 2026-12-09
follow-up in the [plan](../plans/2026-12-04-etna-reviewable-closure.md) reviews
source drift before refreshing `source.json`; earlier receipts keep their
original source identities.

## Delivery choice

Keep PR #22387 and its historical worktree intact. Build a separate small draft
PR on main, rather than importing its approximately 204,000 added lines. The
alternative of adding another chapter to that branch retains excessive reviewer
load; rewriting its historical evidence would lose version boundaries.

The new package, `packages/formal/etna`, contains three small finite interface
models, explicit configurations, a fail-closed offline runner, a source/claim
map, and an English reviewer walkthrough. It assumes authenticated inputs, sound
proofs and stock CometBFT contracts; it does not implement or certify them.

## Selected obligations

1. Committee pipeline: block-start state versus transactions, H+2/X+3 updates,
   candidate failure/fallback, missed signatures and released-seat reuse.
2. Landing/recovery: immutable full-range jobs, matching actual-c cuts including
   both EL and Comet identities, competing landings, and execution-time recovery
   authorization. Accepted jobs never acquire new proof inputs at submission.
3. Signer admission: restart does not erase durable anti-double-sign state;
   loss of continuity closes admission; a generation change requires the node's
   own authenticated recovery/origin/checkpoint knowledge.

Every claim states its finite bounds and abstractions. Each family needs an
exhausted normal graph, legitimate-operation witnesses, and named-invariant
failures after meaningful isolated faults. These are separate result categories.
Old Free searches (0/12 exhausted), native clients, cryptography, resource
acceptance, arbitrary lifecycle amounts and unbounded liveness remain open.

## Acceptance and stop

The reader can follow SPEC rule -> action -> invariant -> configuration -> raw
trace -> limited conclusion. Normal runs must finish; timeout, parser error,
wrong-invariant failure or an absent required case fails the gate. An independent
source reviewer and behavioral verifier inspect the actual artifacts before
publication. Publish only this selected evidence and stop; no automatic next
batch, monitor restart, merge, deployment, production, SPEC or Notion changes.
