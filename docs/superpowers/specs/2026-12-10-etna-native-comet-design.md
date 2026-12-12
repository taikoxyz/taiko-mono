# Native checks for selected CometBFT contracts

The user requested continued Etna verification. The three selected Etna
consumers remain unavailable in main `dce9a68fe625deb242ab70a075a88a3bbd46d7d6`;
its Etna source is unchanged from the package's pinned main. Check two concrete
upstream assumptions while preserving that implementation boundary.

## Source and scope

Use official CometBFT v0.40.1, commit
`22a34944f1b94d090d8a485433716cea8029a596`, as required by the pinned SPEC.
The official annotated tag and Go module Origin were independently read back.
Module sum: `h1:mYA1p9Ud0nkh3cMdC9z+ruiGkpEB+dSjIZ/jegMnsz4=`.
Official module ZIP SHA-256:
`07ce788725a4cf39f4a0721c1bf12fb3c7a897b12c78cfb023e20796a2c3ec39`.

1. Execute real `state.updateState` over fixed consecutive validator-update
   programs, with initial heights 1 and 11. Assert Last/current/next public
   members and powers and `LastHeightValidatorsChanged` against literal
   expectations. Cover no update, replacement and adjacent updates. A tiny
   test-only bridge may forward to private functions in a disposable source
   copy; it must not replace their algorithms.
2. Execute real `State.MakeBlock`, `MedianTime`, `MedianTimeLegacy` and the
   time branch of `validateBlock`. Two equal-power, distinct-time commit
   records select the later time for proposals; validation accepts either
   median and rejects a third time for the expected reason. Exclude nil/absent
   votes from the median. Validation bypasses `LastValidators.VerifyCommit`, including signatures,
   quorum/count and expected commit height/BlockID checks. Structural
   `Block.ValidateBasic` and header/time checks remain; this is unsigned
   structural/time validation, not commit admission.

Keep expected observations independent of the observed native output. Reuse
the historical handover approach, not its old source pin, large literal bank
or controller stack. The finite TLA modules, CFGs, runner and 21-case inventory
do not change.

## Execution and evidence

Add a small standalone Go test module and an offline Python-standard-library
runner. Downloads are a separate preparation step. The runner verifies the
ZIP digest, extracts only safe regular paths into a fresh evidence directory,
copies test inputs and adds only a forwarding bridge. It executes only the
external test module: upstream test packages and their TestMain/init fixtures
must not run. Use existing Go 1.25+ and the managed Python 3.11+.

The runner uses a minimal environment, `GOTOOLCHAIN=local`, `GOENV=off`,
`GOWORK=off`, `GOPROXY=off`, `GOSUMDB=off`, `GOVCS=*:off`, `CGO_ENABLED=0`,
fresh writable build/output directories and an explicit prepared module cache.
No signing, wallet access, node, RPC, chain transaction or network execution.
Pin dependency versions/sums in the test module; record actual tools, source,
test/bridge/module inputs, Go JSON output and source restoration hashes.

Require the exact four top-level native tests with no skipped or missing test.
Check sensitivity using three isolated edits of the real copied source:
early validator activation, legacy-median proposing, and strict-only median
validation. Each must fail its relevant unchanged test by assertion, with no
compile/tool/timeout substitute. Restore the same source copy and rerun the
normal suite after each fault. A timeout or execution error is inconclusive,
never an expected counterexample. Focused Python regressions cover that gate.

Independent adversarial review and independent native execution precede pushing
the existing draft branch. Retain receipts and raw logs; preserve historical
trees and keep the old monitor paused. Add a separate path-scoped CI lane with
explicit dependency preparation and artifact retention.

## Limits and stop

These checks do not execute Etna staking/ABCI/EL, authenticate real commits,
verify arbitrary proposer priorities or app hashes, establish a deployed
executable identity, exercise WAL/session admission, or prove composition and
liveness. The conformance handoff must keep the Etna consumer rows open.
Deliver these two selected dependency contracts and stop this increment.
