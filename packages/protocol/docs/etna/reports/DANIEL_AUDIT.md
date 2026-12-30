# Etna contracts: consolidated audit report

## 1. Result

Eight audit runs reviewed the Etna contracts of `taikoxyz/taiko-mono` with the same prompt, at commit [`15158315`](https://github.com/taikoxyz/taiko-mono/tree/15158315ed5e48bf942ea5f18c4f702fe68eb383). The first version of this report covered seven of them and had 15 findings, F-01 to F-15. This version adds the eighth run, Fable 5.2 with Ultra Code ("Ultra Code" below). It also records what happened to the first 15.

Ultra Code raised 30 questions. Seven repeat earlier findings, one was already cleared, and the other 22 become 20 new findings, F-16 to F-35. Every finding was checked against the specification and the code. Each has a priority, a category, a status and a proposed change. This report changes no code and no specification.

- **No launch blocker was found.** On a chain deployed as `contracts/layer1/etna/README.md` describes, and under the trust model of the specification, none of the 35 lets an attacker take or lock funds, forge a checkpoint, or stop landing, recovery, exit or withdrawal. In F-16 and F-17, however, a call that the DAO or the multisig itself authorized can leave the chain stuck.
- **The first 15 are closed.** [#22624](https://github.com/taikoxyz/taiko-mono/pull/22624) fixed nine of them in the specification. Six need no change, for the reasons given in each finding.
- **The 20 new ones are open.** All are gaps, contradictions or wrong text in the specification and its supporting files. None is a code defect. The only code defect in this report is F-11, which cannot be reached in practice.
- **One open finding should be settled before launch** (F-16): the DAO cannot lift a pause of the L2 `SignalService`.
- **This is not a security clearance.** Section 7 lists what no auditor tested, above all real proof verification and gas under the Amsterdam rules.

The original reports sit next to this file ([section 8](#8-the-eight-source-reports)). You do not need them to act on a finding.

### Open findings

| ID                                                                                                | Finding                                                                                | Priority | Category               | Status                                                              |
| ------------------------------------------------------------------------------------------------- | -------------------------------------------------------------------------------------- | -------- | ---------------------- | ------------------------------------------------------------------- |
| [F-16](#f-16-the-dao-cannot-lift-a-pause-of-the-l2-signalservice)                                 | The DAO cannot lift a pause of the L2 `SignalService`                                  | P1       | Spec gap               | **Needs fix** in `SPEC.md`, `ANCHORLESS.md`, `SWITCH.md`            |
| [F-17](#f-17-an-l1-reorganization-can-pair-an-old-start-height-with-a-newer-block-hash)           | An L1 reorganization can pair an old start height with a newer block hash              | P2       | Spec gap               | **Needs fix** in `SWITCH.md`                                        |
| [F-18](#f-18-setter-calls-authorized-before-a-recovery-still-execute-after-it)                    | Setter calls authorized before a recovery still execute after it                       | P2       | Spec gap               | **Needs fix** in `SPEC.md`                                          |
| [F-19](#f-19-a-bond-id-can-be-issued-again-after-a-verifier-failure-rollback)                     | A bond id can be issued again after a verifier-failure rollback                        | P2       | Spec contradiction     | **Needs fix** in `SPEC.md`                                          |
| [F-20](#f-20-a-landing-made-through-a-contract-leaves-no-record-of-its-reference-block)           | A landing made through a contract leaves no record of its reference block              | P2       | Spec gap               | **Needs fix** in `SPEC.md`                                          |
| [F-21](#f-21-recover-without-a-new-ruleset-can-still-change-maxanchorage)                         | `recover` without a new ruleset can still change `maxAnchorAge`                        | P2       | Spec contradiction     | **Needs fix** in `SPEC.md`                                          |
| [F-22](#f-22-no-call-updates-the-config-hash-when-u-changes-and-no-step-rechecks-withdrawaldelay) | No call updates the config hash when U changes, and no step rechecks `withdrawalDelay` | P2       | Spec gap               | **Needs fix** in `SPEC.md`, vectors; perhaps `EtnaInbox.sol`        |
| [F-23](#f-23-the-dao-has-no-documented-way-to-read-lastfullstoreheight)                           | The DAO has no documented way to read `lastFullStoreHeight`                            | P2       | Spec gap               | **Needs fix** in `SPEC.md`                                          |
| [F-24](#f-24-the-pauser-can-lift-a-pause-that-the-rollback-relies-on)                             | The `pauser` can lift a pause that the rollback relies on                              | P2       | Spec gap               | **Needs fix** in `SPEC.md`, `ANCHORLESS.md`                         |
| [F-25](#f-25-rotating-bonds-avoids-every-missed-signature-penalty)                                | Rotating bonds avoids every missed-signature penalty                                   | P3       | Spec gap               | **Needs fix** in `SPEC.md`                                          |
| [F-26](#f-26-withdrawaldelay-can-pass-in-a-quarter-of-its-planned-time)                           | `withdrawalDelay` can pass in a quarter of its planned time                            | P3       | Spec gap               | **Needs fix** in `SPEC.md`                                          |
| [F-27](#f-27-discarded-evidence-does-not-reach-stake-bonded-above-c)                              | Discarded evidence does not reach stake bonded above c                                 | P3       | Spec contradiction     | **Needs fix** in `SPEC.md`                                          |
| [F-28](#f-28-raising-vp_unit-can-leave-seated-bonds-with-power-0)                                 | Raising `vp_unit` can leave seated bonds with power 0                                  | P3       | Spec gap               | **Needs fix** in `SPEC.md`                                          |
| [F-29](#f-29-renouncing-ownership-ends-recovery-and-no-rule-mentions-it)                          | Renouncing ownership ends recovery, and no rule mentions it                            | P3       | Spec gap               | **Needs fix** in `SPEC.md`                                          |
| [F-30](#f-30-a-paused-signalservice-still-serves-state-roots)                                     | A paused `SignalService` still serves state roots                                      | P3       | Spec gap               | **Needs fix** in `SPEC.md`                                          |
| [F-31](#f-31-a-short-storage-leaf-must-be-repeated-in-a-signal-proof)                             | A short storage leaf must be repeated in a signal proof                                | P3       | Spec gap               | **Needs fix** in `ANCHORLESS.md`                                    |
| [F-32](#f-32-moving-the-staking-contract-to-a-new-inbox-ends-old-evidence)                        | Moving the staking contract to a new Inbox ends old evidence                           | P3       | Spec gap               | **Needs fix** in `SPEC.md`                                          |
| [F-33](#f-33-appendix-a-leaves-parts-of-the-staking-abi-open)                                     | Appendix A leaves parts of the staking ABI open                                        | P3       | Spec gap               | **Needs fix** in `SPEC.md`                                          |
| [F-34](#f-34-a-checkpoint-saved-by-the-deployer-survives-the-handover-to-the-inbox)               | A checkpoint saved by the deployer survives the handover to the Inbox                  | P3       | Spec gap               | **Needs fix** in contracts README; perhaps `DeployEtnaDevnet.s.sol` |
| [F-35](#f-35-two-sentences-describe-a-fork-time-that-nothing-holds-or-checks)                     | Two sentences describe a fork time that nothing holds or checks                        | P3       | Doc or vector mismatch | **Needs fix** in `rules/vectors/9.md`, `ANCHORLESS.md`              |

### Closed findings

| ID                                                                                              | Finding                                                                            | Priority | Category               | Outcome                                                              |
| ----------------------------------------------------------------------------------------------- | ---------------------------------------------------------------------------------- | -------- | ---------------------- | -------------------------------------------------------------------- |
| [F-01](#f-01-the-readiness-gate-does-not-check-how-the-etnainbox-proxy-was-deployed)            | The readiness gate does not check how the `EtnaInbox` proxy was deployed           | P1       | Spec gap               | Fixed in [#22624](https://github.com/taikoxyz/taiko-mono/pull/22624) |
| [F-02](#f-02-pausing-etnainbox-or-etnastaking-stops-nothing-and-no-rule-says-so)                | Pausing `EtnaInbox` or `EtnaStaking` stops nothing, and no rule says so            | P1       | Spec gap               | Fixed in [#22624](https://github.com/taikoxyz/taiko-mono/pull/22624) |
| [F-03](#f-03-no-rule-says-which-evidence-generation-is-valid-before-the-first-block-start-call) | No rule says which evidence generation is valid before the first block-start call  | P1       | Spec gap               | Fixed in [#22624](https://github.com/taikoxyz/taiko-mono/pull/22624) |
| [F-04](#f-04-vector-6e-demands-an-unzen-check-in-land-that-other-rules-forbid)                  | Vector 6.e demands an Unzen check in `land` that other rules forbid                | P2       | Doc or vector mismatch | Fixed in [#22624](https://github.com/taikoxyz/taiko-mono/pull/22624) |
| [F-05](#f-05-appendix-b-does-not-say-where-slot-257-and-258-records-live)                       | Appendix B does not say where slot 257 and 258 records live                        | P2       | Spec gap               | Fixed in [#22624](https://github.com/taikoxyz/taiko-mono/pull/22624) |
| [F-06](#f-06-the-valid-range-of-a-votes-height-and-round-is-not-specified)                      | The valid range of a vote's height and round is not specified                      | P2       | Spec gap               | Fixed in [#22624](https://github.com/taikoxyz/taiko-mono/pull/22624) |
| [F-07](#f-07-recover-does-not-check-the-dao-authorization-its-rules-describe)                   | `recover` does not check the DAO authorization its rules describe                  | P2       | Spec gap               | Closed without a change                                              |
| [F-08](#f-08-forfeit-does-not-check-the-published-attribution-and-incidentid-is-not-unique)     | `forfeit` does not check the published attribution, and `incidentId` is not unique | P2       | Spec gap               | Closed without a change                                              |
| [F-09](#f-09-slot-261-is-in-use-but-missing-from-appendix-b)                                    | Slot 261 is in use but missing from Appendix B                                     | P2       | Spec gap               | Closed without a change                                              |
| [F-10](#f-10-a-start-written-too-low-leaves-higher-unzen-checkpoints-usable)                    | A start written too low leaves higher Unzen checkpoints usable                     | P2       | Spec gap               | Closed without a change                                              |
| [F-11](#f-11-etnastaking-mishandles-l2-heights-from-248--1)                                     | `EtnaStaking` mishandles L2 heights from 2^48 − 1                                  | P3       | Code                   | Closed without a change: unreachable                                 |
| [F-12](#f-12-the-rules-disagree-on-the-largest-l2-height)                                       | The rules disagree on the largest L2 height                                        | P3       | Spec contradiction     | Closed without a change: unreachable                                 |
| [F-13](#f-13-start-10-11-allows-l1_0--0-which-reads-as-no-start)                                | START-10-11 allows `L1_0 = 0`, which reads as "no start"                           | P3       | Spec contradiction     | Fixed in [#22624](https://github.com/taikoxyz/taiko-mono/pull/22624) |
| [F-14](#f-14-the-index-row-of-param-11-12-admits-a-forfeiture-rate-of-0)                        | The INDEX row of PARAM-11-12 admits a forfeiture rate of 0                         | P3       | Doc or vector mismatch | Fixed in [#22624](https://github.com/taikoxyz/taiko-mono/pull/22624) |
| [F-15](#f-15-three-wording-errors-in-supporting-documents)                                      | Three wording errors in supporting documents                                       | P3       | Doc or vector mismatch | Fixed in [#22624](https://github.com/taikoxyz/taiko-mono/pull/22624) |

### Priorities

| Priority                 | Meaning                                                                                                                                              | Open | Closed |
| ------------------------ | ---------------------------------------------------------------------------------------------------------------------------------------------------- | ---- | ------ |
| P0, launch blocker       | Loss, theft or lock of funds, a forged checkpoint, or broken landing, recovery, exit or withdrawal, reachable under the trust model                  | 0    | 0      |
| P1, settle before launch | Not exploitable, but the answer is fixed into deployed bytecode or a one-time deployment step, or can mislead operators during an incident           | 1    | 3      |
| P2, should fix           | The text leaves two readings or contradicts itself. The code behaves sensibly, but a second implementation, a test suite or a runbook could go wrong | 8    | 7      |
| P3, cleanup              | Unreachable in practice, an accepted consequence that the text does not mention, or a wording error with no effect on behaviour                      | 11   | 5      |

### Priority and category

|     | Code | Spec contradiction | Spec gap                                                               | Doc or vector mismatch |
| --- | ---- | ------------------ | ---------------------------------------------------------------------- | ---------------------- |
| P1  | –    | –                  | F-01, F-02, F-03, F-16                                                 | –                      |
| P2  | –    | F-19, F-21         | F-05, F-06, F-07, F-08, F-09, F-10, F-17, F-18, F-20, F-22, F-23, F-24 | F-04                   |
| P3  | F-11 | F-12, F-13, F-27   | F-25, F-26, F-28, F-29, F-30, F-31, F-32, F-33, F-34                   | F-14, F-15, F-35       |

## 2. Suggested order of work

Only the specification owner decides specification questions. The changes in this report are proposals. This section covers the open findings.

1. **Decide before the implementations are deployed: F-16, F-24, F-22, F-23.** F-16 and F-24 depend on the `pauser` of each `SignalService`, which is an immutable. For F-22 and F-23 the proposed answer keeps today's code, but the alternatives, a call that rewrites the config hash and a view of `lastFullStoreHeight`, would change it.
2. **In the switch procedure: F-17**, and the L2 `pauser` of F-16. The start write happens once, so the finality condition has to be in `SWITCH.md` before the rehearsal.
3. **In the recovery rules: F-18, F-19, F-20, F-21, F-30.** They all add a check or a warning to section 8, which the DAO follows under time pressure.
4. **In one cleanup change: F-25 to F-29 and F-31 to F-35.** Update the vectors and the INDEX in the same change, and run `python3 packages/protocol/docs/etna/rules/tools/check.py`.

## 3. How the findings were checked

**Reading.** I read `EtnaInbox`, `EtnaStaking`, `LibCometVote` and `EtnaSignalService` in full at the audited commit, and compared every quoted rule, vector and code line in the findings with its source. For the eighth run I read the whole report, traced each of its 30 questions to the rules and the code, and decided each one myself.

**Tests.** I wrote 36 Foundry tests for this report, 18 for F-01 to F-13 and 18 for F-16 to F-34. All 36 pass at the audited commit, which means each one shows the behaviour described here. F-04, F-14, F-15 and F-35 rest on reading and on existing tests. [Appendix A](#appendix-a-verification-tests) has the source and the commands. No test touches a live network.

**Baseline at the audited commit.** All suites passed:

| Suite                                    | Passed  | Failed |
| ---------------------------------------- | ------- | ------ |
| `test/layer1/etna/**` (profile `layer1`) | 135     | 0      |
| `test/layer2/etna/**` (profile `layer2`) | 170     | 0      |
| `test/layer2/core/EtnaGenesis.t.sol`     | 2       | 0      |
| `test/shared/etna/**`                    | 21      | 0      |
| `test/shared/signal/**`                  | 32      | 0      |
| **Total**                                | **360** | **0**  |

**Trial of contract changes.** In a separate copy I tried the change F-11 proposes and the alternative of F-02 that makes pausing revert, then reran the Etna suites of both layers. Only the tests that assert the old behaviour failed: three existing tests on ignoring pause, and six of my own.

**Current `main`.** At `84b841d` (2026-12-30) `contracts/layer1/etna`, `contracts/layer2/etna`, `contracts/shared/etna` and `contracts/shared/signal` hold the same Solidity as the audited commit. The 36 tests also pass at `74deb434`. Since then `packages/protocol` has changed only in the first version of this report and in [#22624](https://github.com/taikoxyz/taiko-mono/pull/22624), which touches documents alone.

**Conventions.** Paths are relative to `packages/protocol` unless they start with another top-level directory. Line numbers are those of the audited commit. In F-01 to F-15, "`main`" means `74deb434`, before the fixes, and quotes show the text as it was then. F-16 to F-35 quote the specification at `84b841d` and cite rules by ID; their code lines are the same at both commits. "Existing question" refers to `docs/etna/rules/review/`. U is the unsettled-block limit, S the Etna start height, `L1_0` the L1 block of the start write.

## 4. Findings

### P1: settle before launch

#### F-01: The readiness gate does not check how the `EtnaInbox` proxy was deployed

|                    |                                                                                                                                                                                                                                                                                                                                                                               |
| ------------------ | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Priority, category | P1, spec gap                                                                                                                                                                                                                                                                                                                                                                  |
| Status             | **Fixed** in [#22624](https://github.com/taikoxyz/taiko-mono/pull/22624): `SPEC.md` (START-10-1, START-10-5d), `SWITCH.md` and `ACCEPTANCE.md`. The creating transaction sets the DAO as owner, and the readiness check verifies the proxy code, the storage root and the implementation code on finalized L1. Q10-1 stays open for a new network and for partial deployments |
| Raised by          | DeepSeek B-02. Muse dismissed the takeover, because the deployment script leaves no window                                                                                                                                                                                                                                                                                    |
| Existing question  | Q10-1 (the proxy's owner at deployment)                                                                                                                                                                                                                                                                                                                                       |
| Verification       | Confirmed by test: `test_F01_bareProxyCanBeTakenOver`, `test_F01_ownerAndImplementationChecksMissPoisonedStorage`                                                                                                                                                                                                                                                             |

**What the text says.** START-10-1 (`SPEC.md:550`, `main` :543): "Deploy the Inbox proxy (not yet initialized; only its owner can initialize it)". START-10-5d (`SPEC.md:558`, `main` :551) lists what to verify before the scheduling proposal: the L2 `SignalService` and `EtnaStaking` implementation slots, the staking code, its immutables, its owner and minStake. It lists nothing about the L1 Inbox proxy.

**What the code does.** `EtnaInbox.init(address)` has no caller check (`contracts/layer1/etna/impl/EtnaInbox.sol:197`); the first caller becomes the owner. `activate`, which the README treats as initialization, is `onlyOwner` (`:202`). The recorded procedure is safe: `contracts/layer1/etna/README.md` and `script/layer1/etna/DeployEtnaDevnet.s.sol:61` pass `init(owner)` as the proxy's constructor data, so no window exists. On a switching network nothing in the specification requires that, and nothing checks it.

**What can go wrong.** Suppose the proxy is created without constructor data and initialized in a second transaction.

1. Someone calls `init` first and keeps ownership. The scheduling proposal then reverts, because its `upgradeToAndCall` is owner-only. `EtnaStaking` already fixes this proxy address (STAKE-4.1-37), so the repair is a new Inbox, a staking upgrade and new client builds.
2. Someone calls `init` first, installs an implementation that writes storage, restores the genuine implementation and transfers ownership to the DAO. A check of owner and implementation now passes. In the test, a planted `recoveryGeneration` of 7 survives `activate`.

**Proposed change.**

- START-10-1: "Deploy the Inbox proxy with `init(owner)` as its constructor data, where the owner is the DAO. Until `activate`, which only that owner can call, the Inbox is not initialized."
- START-10-5d and `SWITCH.md` section 3, readiness check: "On finalized L1, verify that the transaction that created the EtnaInbox proxy passed `init` with the DAO's address as constructor data, that the proxy has emitted `Upgraded` only once, at its creation, that its owner is the DAO and its pending owner is zero, and that slots 251 to 261 are zero."

The creation data is the check that matters. The slot check is only a cross-check, because records planted inside the mappings at slots 257 and 258 do not show up in it.

**Done when** the readiness checklist names the creation transaction of the Inbox proxy, and Q10-1 is closed.

#### F-02: Pausing `EtnaInbox` or `EtnaStaking` stops nothing, and no rule says so

|                    |                                                                                                                                                                                                 |
| ------------------ | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Priority, category | P1, spec gap                                                                                                                                                                                    |
| Status             | **Fixed** in [#22624](https://github.com/taikoxyz/taiko-mono/pull/22624): MODEL-1-3 and the contracts README. Q1-1 is closed. The proposed warning in `incident_response_plan.md` was not added |
| Raised by          | Muse B-01, DeepSeek B-01, Opus B-02. Gemini and Grok dismissed it as intended                                                                                                                   |
| Existing question  | Q1-1, which does not mention `EtnaStaking`                                                                                                                                                      |
| Verification       | Confirmed by test: `test_F02_pausedInboxStillRunsEveryEntryPoint`, `test_F02_pausedStakingStillRunsEveryEntryPoint`                                                                             |

**What the text says.** MODEL-1-3 (`SPEC.md:17`): "Pause does not affect `land`." The contracts README adds that `setFallbackKeys` and `setMinTotalStake` ignore pause. Nothing covers the other Inbox functions or any function of `EtnaStaking`.

**What the code does.** Both contracts inherit `pause()`, `unpause()`, `paused()` and the `Paused` event from `contracts/shared/common/EssentialContract.sol:150-165`. No function of either contract uses `whenNotPaused`. In the tests, with the contract paused:

- on `EtnaInbox`, the Unzen forwarder, `setEtnaGenesis`, `land`, both setters, both schedule calls, `invalidateRecoveryNonce` and `recover` all succeed;
- on `EtnaStaking`, `register`, `topUp`, `requestExit`, `withdraw`, `forfeit`, `setMinStake`, `slashDoubleSign` and `onBlockStart` all succeed;
- a paused L1 `SignalService` still stores the checkpoint of a landing, as MODEL-1-3 needs.

**Settling the disagreement.** Gemini and Grok are right that the code breaks no rule, and RECOV-8-25 does name other means of containment: pausing `SignalService` and the Bridge, and QuotaManager limits. The gap is still real. An operator who pauses `EtnaStaking` during an incident sees `paused() == true` and an event, while stake keeps leaving. `incident_response_plan.md` does not mention pausing at all.

**Proposed change.** Document the behaviour and leave the contracts as they are.

- MODEL-1-3: "Pausing `EtnaInbox` or `EtnaStaking` has no effect: every other function of both contracts keeps working. Pausing `SignalService` stops signal verification and not `saveCheckpoint`, so `land` keeps working."
- `contracts/layer1/etna/README.md`: state the same for both contracts. Today it names only the two setters.
- `incident_response_plan.md`: warn that pausing either Etna contract contains nothing, and name the controls that do: pausing `SignalService` and the Bridge, and QuotaManager limits (RECOV-8-25).

The switch stays and a call to it still succeeds, so the warning has to reach whoever is on call.

| Alternative                                             | Trade-off                                                                                                                                                                                                                                   |
| ------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Make `pause()` and `unpause()` revert in both contracts | The call can no longer look successful, but the bytecode of both contracts changes. In the trial only three existing tests had to change: `EtnaInboxSwitch.t.sol:331`, `EtnaInboxFallbackKeys.t.sol:44` and `EtnaStakingRegister.t.sol:183` |
| Make pause block some functions                         | Needs new rules on who may freeze exits and slashing. It must never cover `land` or `onBlockStart`: a failing block-start call hands signing to the fallback keys                                                                           |

**Done when** the three documents say so and Q1-1 is closed.

#### F-03: No rule says which evidence generation is valid before the first block-start call

|                    |                                                                                                                                                                                                                                        |
| ------------------ | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Priority, category | P1, spec gap                                                                                                                                                                                                                           |
| Status             | **Fixed** in [#22624](https://github.com/taikoxyz/taiko-mono/pull/22624): STAKE-4.1-32 (the stored generation is 0 before the first successful call), vectors 32.h and 32.i, and `SWITCH.md` (a rehearsal uses its own consensus keys) |
| Raised by          | Opus B-01. DeepSeek dismissed it: 0 is the only bound that fits the rules                                                                                                                                                              |
| Existing question  | None                                                                                                                                                                                                                                   |
| Verification       | Confirmed by test: `test_F03_slashBeforeFirstBlockStart`                                                                                                                                                                               |

**What the text says.** STAKE-4.1-32 (`SPEC.md:167`): "The generation must not exceed the generation that `onBlockStart` last stored". START-10-1 lets stakers register on a switching network before the fork, when `onBlockStart` has never run. LIMIT-12-29 describes the matching state after a recovery, where evidence of the new generation is rejected until the call first succeeds. No text covers generation 0.

**What the code does.** The stored value defaults to 0, so `require(_generation <= $.lastGeneration)` (`contracts/layer2/etna/EtnaStaking.sol:279`) accepts generation 0. In the test, a bond loses its whole stake and the reporter receives the bounty before any block-start call. Generation 1 is rejected.

**Who is exposed.** Only the holder of a registered key who really signed two conflicting votes under this deployment's chain id. That id binds both chain ids, the Inbox proxy and the generation. A rehearsal on a fork of mainnet keeps all four, so votes signed there with production keys are valid evidence on the real chain.

**Settling the disagreement.** DeepSeek is right that accepting generation 0 is the sensible behaviour: it is never a future generation, and rejecting it would let evidence go unpunished if early block-start calls fail. Opus is right that the rule refers to a value that does not exist yet, and the answer decides whether stake can be slashed before launch.

**Proposed change.** Keep the code and state the rule in STAKE-4.1-32: "Before `onBlockStart` first succeeds, the stored generation is 0: evidence of generation 0 is admissible and evidence of any later generation is rejected." Add one accept and one reject vector for that state. Add to the rehearsal instructions in `SWITCH.md` and `ACCEPTANCE.md` that production consensus keys never sign on a fork that keeps the chain ids and the Inbox address.

**Done when** the rule, both vectors and a repository test cover this state. Existing tests already slash under generation 0 without a block-start call (for example `EtnaStakingSlash.t.sol:85`), but none states that as the rule under test.

#### F-16: The DAO cannot lift a pause of the L2 `SignalService`

|                    |                                                                       |
| ------------------ | --------------------------------------------------------------------- |
| Priority, category | P1, spec gap                                                          |
| Status             | **Needs fix** in `SPEC.md`, `ANCHORLESS.md`, `SWITCH.md`              |
| Raised by          | Ultra Code B-17                                                       |
| Existing question  | None                                                                  |
| Verification       | Confirmed by test: `test_F16_pausedL2ServiceCannotBeUnpausedByTheDao` |

**What the text says.** RECOV-8-25: "Contain losses first by pausing `SignalService` and the Bridge and by QuotaManager limits." It does not say on which chain. The table in `ANCHORLESS.md` section 4 allows a zero `pauser` on both chains.

**What the code does.** On L2 the owner of `SignalService` is the `DelegateController`, which acts only inside a Bridge message from the L1 DAO (`contracts/layer2/governance/DelegateController.sol:40-52`). The Bridge accepts a new message only after `verifySignalReceived` succeeds (`contracts/shared/bridge/Bridge.sol:348`, `:650-662`, `:709-714`), and that function reverts while the service is paused (`contracts/shared/signal/SignalService.sol:135-147`). The DAO's own unpause is such a message, so it is refused. The genesis generator never sets the L2 `pauser`, so on a new network it is zero.

**What can go wrong.** The DAO follows RECOV-8-25 on both chains. From then on, every new L1 to L2 message fails on L2, including `forfeit`, `setMinStake`, deposits, upgrades and the unpause. With a zero `pauser`, no account can lift the pause. With a nonzero one, only that account can, and the DAO can no longer replace it. The one exception is a message left `RETRIABLE` before the pause, because a retry reads no proof. The test shows both the refusal and that exception. Pausing the L2 Bridge is worse: it also stops retries.

**Proposed change.**

- RECOV-8-25: "This means the L1 `SignalService` and the L1 Bridge. Do not pause them on L2: the DAO reaches L2 only through messages that the paused contracts refuse."
- `ANCHORLESS.md` section 4: state which `pauser` the L2 implementation carries, in the genesis of a new network and in the switching upgrade. A nonzero one is needed if L2 is ever to be paused. State who holds it.
- `SWITCH.md` section 3: add the L2 `pauser` to the values checked at readiness.

**Done when** the chain of RECOV-8-25 is named and the L2 `pauser` is a recorded decision. It is an immutable, so decide it before the L2 implementation is deployed.

### P2: should fix

#### F-04: Vector 6.e demands an Unzen check in `land` that other rules forbid

|                    |                                                                                                                        |
| ------------------ | ---------------------------------------------------------------------------------------------------------------------- |
| Priority, category | P2, doc or vector mismatch                                                                                             |
| Status             | **Fixed** in [#22624](https://github.com/taikoxyz/taiko-mono/pull/22624): vector 6.e is deleted                        |
| Raised by          | Fable B-01, Gemini B-02                                                                                                |
| Existing question  | None                                                                                                                   |
| Verification       | Confirmed by reading, and by the existing test `EtnaInboxSwitch.t.sol:349` (`test_land_FirstLandingReadsNoUnzenState`) |

**The conflict.** Three vectors describe the same landing from S and cannot all hold:

| Vector                                  | Text                                                                                                 |
| --------------------------------------- | ---------------------------------------------------------------------------------------------------- |
| `rules/vectors/6.1.md:69`, 6.e reject   | "on a switching network at c = S, an implementation omits the Unzen start check" violates LAND-6.1-6 |
| `rules/vectors/6.1.md:110`, 10.c reject | "the implementation performs a check that the toggle does not list" violates LAND-6.1-10             |
| `rules/vectors/10.md:103`, 8a.e accept  | The first landing from S "requires no further Unzen read"                                            |

`SPEC.md` sides with the last two. LAND-6.1-6 (`:285`) and the reference code of LAND-6.1-10 (`:287`) list no Unzen check. LAND-6.1-8a (`:555`, `main` :548) puts the Unzen checks in `setEtnaGenesis`, and the check at S belongs to the guest (PROOF-6.2-46a). The contract follows `SPEC.md`.

**Why it matters.** The vectors feed the conformance tests. A suite built from them fails the correct contract on 6.e.

**Proposed change.** Delete vector 6.e, which appears to survive from an earlier design.

**Done when** no vector of LAND-6.1-6 asks `land` for an Unzen check.

#### F-05: Appendix B does not say where slot 257 and 258 records live

|                    |                                                                                                                                          |
| ------------------ | ---------------------------------------------------------------------------------------------------------------------------------------- |
| Priority, category | P2, spec gap                                                                                                                             |
| Status             | **Fixed** in [#22624](https://github.com/taikoxyz/taiko-mono/pull/22624): STOR-B-9 and STOR-B-13 now give both formulas. Q-B-1 is closed |
| Raised by          | Grok B-01, Muse B-04                                                                                                                     |
| Existing question  | Q-B-1                                                                                                                                    |
| Verification       | Confirmed by test: `test_F05_elementSlotsOf257And258`                                                                                    |

**What the text says.** STOR-B-9 and STOR-B-13 (`SPEC.md:980-981`, `main` :945-946) call slot 257 a "landing mapping, lastHeight → three words" and give slot 258 "five consecutive words from the mapping base keyed by generation". They never say how to compute the base from the key. For the staking contract, STOR-B-21 does give the formula of its key-to-seat mapping.

**Why it matters.** Nodes and guests must read these records from storage proofs. An independent implementation that guesses another derivation finds zeros and refuses a valid chain. It fails closed, so no forged checkpoint is accepted. Today's implementations agree: the contract, `mapping_slots` in `testdata/etna_vectors/generate.py` and `mapping_words` in `packages/taiko-client-rs/crates/abci/src/l1/layout.rs:33-39` (`main`) use the same formula. Only the normative text lacks it.

**Proposed change.** Add to Appendix B: "Slots 257 and 258 are Solidity mappings with uint256 keys. Word i of the record of height h is at `keccak256(abi.encode(h, 257)) + i`, for i from 0 to 2. Word i of the record of generation g is at `keccak256(abi.encode(g, 258)) + i`, for i from 0 to 4."

**Done when** the formula is in `SPEC.md` and Q-B-1 is closed. The shared vectors already cover it.

#### F-06: The valid range of a vote's height and round is not specified

|                    |                                                                                                                                          |
| ------------------ | ---------------------------------------------------------------------------------------------------------------------------------------- |
| Priority, category | P2, spec gap                                                                                                                             |
| Status             | **Fixed** in [#22624](https://github.com/taikoxyz/taiko-mono/pull/22624): STAKE-4.1-32 now gives both ranges, with vectors 32.j and 32.k |
| Raised by          | Fable B-02, DeepSeek B-04. Opus dismissed it                                                                                             |
| Existing question  | None                                                                                                                                     |
| Verification       | Confirmed by test: `test_F06_outOfRangeVotesAreRejected`. DeepSeek's claim about `partsTotal` is refuted                                 |

**What the text says.** STAKE-4.1-31 and -32 (`SPEC.md:162`, `:167`) list the fields of a vote and what makes two votes conflict. They give no range for height or round. ENC-A-45 says "with no range check", in the comment on the timestamp's seconds and nanoseconds.

**What the code does.** `LibCometVote.checkRanges` (`contracts/layer2/etna/libs/LibCometVote.sol:59-68`) reverts with `InvalidVote` for height 0, a height from 2^63 or a round from 2^31. `contracts/layer1/etna/README.md` does not record this choice.

**Checked against CometBFT.** In v0.40.1, `Vote.ValidateBasic` rejects a height of 0 or below and a negative round. The contract accepts the same range as CometBFT. The rejected votes can never be part of consensus, so refusing them as evidence costs no safety.

**The refuted part.** DeepSeek also claimed that a `partsTotal` from 2^31 is encoded wrongly, because the grammar would sign-extend it as an int32. CometBFT v0.40.1 declares that field `uint32` in `types.proto`, `canonical.proto` and `PartSetHeader`, so a plain varint is correct. The shared vector `max_values`, signed by CometBFT itself, uses 4,294,967,295 and passes.

**Proposed change.** Keep the code. Add to STAKE-4.1-31: "A vote with a height of 0 or at least 2^63, or a round of at least 2^31, is rejected, as stock CometBFT rejects it." In ENC-A-45, limit "with no range check" to seconds and nanos. Add boundary vectors: heights 0, 1, 2^63 − 1 and 2^63; rounds 2^31 − 1 and 2^31.

**Done when** the range is in STAKE-4.1-31 with boundary vectors.

#### F-07: `recover` does not check the DAO authorization its rules describe

|                    |                                                                                                  |
| ------------------ | ------------------------------------------------------------------------------------------------ |
| Priority, category | P2, spec gap                                                                                     |
| Status             | **Closed without a change**. RECOV-8.3-3, -5 and -6 already say it. Q8.3-1 and Q8.3-2 are closed |
| Raised by          | Muse B-02                                                                                        |
| Existing question  | Q8.3-1, Q8.3-2                                                                                   |
| Verification       | Confirmed by test: `test_F07_recoverBindsNothingButCurrentState`                                 |

**What the text says.** RECOV-8.3-4 (`SPEC.md:507`): "validUntil is an absolute L1 Unix timestamp in seconds fixed at authorization." RECOV-8.3-9 (`:508`): `invalidateRecoveryNonce` requires "a match and increment to invalidate all unexecuted authorizations with that nonce."

**What the code does.** The Inbox stores no authorization, only the nonce (RECOV-8.3-5 says so). `recover` compares the checkpoint, the nonce and the deadline with current state (`contracts/layer1/etna/impl/EtnaInbox.sol:507-522`). In the test the owner recovers with a deadline of 2^256 − 1, and invalidates two nonces in a row with nothing pending.

**Why it matters.** This is sound, because only the DAO can call either function. But a reader can take "fixed at authorization" for an on-chain guarantee, and monitoring can take `RecoveryNonceInvalidated` as proof that something was cancelled.

**Proposed change.** Add to RECOV-8.3-5: "The Inbox checks these values only against its state at execution. That they equal what the DAO authorized is a duty of the governance process: the authorization is the calldata of the DAO proposal." Add to RECOV-8.3-9: "A matching nonce is enough. The call also succeeds when no authorization is pending, and it emits `RecoveryNonceInvalidated`."

**Done when** Q8.3-1 and Q8.3-2 are closed. No code change.

#### F-08: `forfeit` does not check the published attribution, and `incidentId` is not unique

|                    |                                                                                                                                                                                                                                      |
| ------------------ | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| Priority, category | P2, spec gap                                                                                                                                                                                                                         |
| Status             | **Closed without a change**. FORF-4.4-3 already says that the contract does not deduplicate incident ids, and section 1 leaves the attribution unchecked. Anything more would be new governance policy. Q4.4-2 and Q4.4-3 are closed |
| Raised by          | Muse B-03                                                                                                                                                                                                                            |
| Existing question  | Q4.4-2, Q4.4-3                                                                                                                                                                                                                       |
| Verification       | Confirmed by test: `test_F08_incidentIdIsNotCheckedOrUnique`                                                                                                                                                                         |

**What the text says.** FORF-4.4-3 (`SPEC.md:223`): "The DAO authorization binds the deployment, full call parameters and published attribution. incidentId identifies that attribution".

**What the code does.** `forfeit(bondId, incidentId, validUntil)` only puts `incidentId` in the `Forfeited` event (`contracts/layer2/etna/EtnaStaking.sol:297-323`). In the test the owner uses one id for two bonds a million blocks apart, and an id of zero for a third.

**Why it matters.** Forfeiture takes a staker's principal on the DAO's word. The link between the call and its public justification is a process duty, and the text reads as if the contract enforced it. An indexer that uses `incidentId` as a key can merge unrelated incidents.

**Proposed change.** Reword FORF-4.4-3: "The contract checks none of these bindings. The DAO's execution path is responsible for them, and the DAO publishes the attribution before the proposal executes. `incidentId` is a label chosen by the DAO, and the contract does not check that it is nonzero or unique." If the DAO wants a verifiable link, define `incidentId` as the keccak256 hash of the published attribution document. That needs no contract change.

**Done when** Q4.4-2 and Q4.4-3 are closed.

#### F-09: Slot 261 is in use but missing from Appendix B

|                    |                                                                                                                                                                                                                      |
| ------------------ | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Priority, category | P2, spec gap                                                                                                                                                                                                         |
| Status             | **Closed without a change**. STOR-B-5 already calls the key list other Inbox storage, the README and the generated layout record slot 261, and fixing slots 262 to 300 at zero would limit upgrades. Q-B-2 is closed |
| Raised by          | Muse B-05. Fable and GPT treated it as a recorded README choice                                                                                                                                                      |
| Existing question  | Q-B-2                                                                                                                                                                                                                |
| Verification       | Confirmed by test: `test_F09_slot261HoldsTheFallbackKeyList`                                                                                                                                                         |

**What the text says.** The storage table of Appendix B assigns Inbox slots 251 to 260. Nothing states what slots from 261 on hold, or whether they are free.

**What the code does.** Slot 261 holds the length of the fallback key array, with two words per key from `keccak256(261)`. Slots 262 to 300 are the storage gap (`contracts/layer1/etna/impl/EtnaInbox.sol:144-146`). The contracts README records the array, which is why two auditors saw no gap.

**Why it matters.** An upgrade author who works from the normative table can place a new variable in slot 261 and corrupt the key list that signs when the candidate is not usable. The generated layout file would show it, but the specification would not.

**Proposed change.** Add two rows to the table: "261: fallback key array. The length is here, and key i is at `keccak256(261) + 2i` (ckPrefix) and `+ 2i + 1` (ckX). No witness proves it; readers accept a list only by its hash in slot 255." and "262 to 300: reserved, zero, read by no node or guest."

**Done when** Q-B-2 is closed.

#### F-10: A start written too low leaves higher Unzen checkpoints usable

|                    |                                                                                                                                                                                      |
| ------------------ | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| Priority, category | P2, spec gap                                                                                                                                                                         |
| Status             | **Closed without a change**. The checkpoints are real Unzen roots, S is by definition the last Unzen block (START-10-4), and any other S already halts Etna until the DAO repairs it |
| Raised by          | DeepSeek B-03. Muse dismissed it as covered by LAND-6.1-8a                                                                                                                           |
| Existing question  | None. Q10-7 is related: it asks for a lower bound on landing checkpoints                                                                                                             |
| Verification       | Confirmed by test: `test_F10_lowStartLeavesHigherUnzenCheckpoints`                                                                                                                   |

**What the text says.** COMP-2-7 (`SPEC.md:34`): the L1 `SignalService` "also holds the checkpoints the Unzen Inbox wrote at or below S". LAND-6.1-8a accepts that the multisig can write a wrong S once: Etna then halts, and `setEtnaGenesis` cannot correct it. `SWITCH.md:106` says to escalate to the DAO.

**What the code does.** In the test the Unzen tip is S and the multisig writes S − 1. The start is recorded at S − 1, and the checkpoint at S, above the recorded start, stays readable. Existing test `EtnaInboxSwitch.t.sol:263` covers the write but not the leftover checkpoint.

**Settling the disagreement.** Muse is right that the halt is specified. What the text leaves open is the repair. The leftover root is a genuine Unzen root, so it is harmless while the chain is repaired to the true tip. If a repair continued from the lower height instead, L2 would lose the blocks above it while L1 still accepted withdrawals sent in them. That conclusion comes from reading the code, not from a test.

**Proposed change.**

- `SWITCH.md` section 7: "The repair upgrade must record the true Unzen tip as the start. It must never continue from a lower height, because L1 still holds checkpoints of the blocks above it."
- COMP-2-7: replace "at or below S" with "up to the Unzen tip, which is S unless the start write named another height (LAND-6.1-8a)".

**Done when** the failure table states the repair rule. No contract change is needed: the multisig is trusted for this value.

#### F-17: An L1 reorganization can pair an old start height with a newer block hash

|                    |                                                                 |
| ------------------ | --------------------------------------------------------------- |
| Priority, category | P2, spec gap                                                    |
| Status             | **Needs fix** in `SWITCH.md`                                    |
| Raised by          | Ultra Code B-01                                                 |
| Existing question  | None                                                            |
| Verification       | Confirmed by test: `test_F17_startPairsOldHeightWithNewTipHash` |

**What the text says.** `SWITCH.md` section 3, step 4: the multisig "verifies that S is the height of Unzen’s finalized tip and calls `setEtnaGenesis(S)`". The failure table in section 7 covers an L1 reorganization: "Discard the orphaned handoff, read the canonical cutoff, proof and checkpoint again, and retry if needed." No text says when the multisig may sign, or how an orphaned authorization is made unusable.

**What the code does.** `setEtnaGenesis` takes only a height. It requires a checkpoint at that height and stores it with the hash of the current Unzen tip (`contracts/layer1/etna/impl/EtnaInbox.sol:228-249`). The write happens once.

**What can go wrong.** The multisig sees tip S and signs. A reorganization of the last L1 blocks before the cutoff admits one more Unzen proposal, and a prover finalizes it. The signed call, sent again or first included now, passes every check and records height S with the hash of the later block. The correct call then reverts with `StartAlreadyWritten`. Etna halts and needs a DAO repair. No forged state is accepted, because the guests reject the mismatch.

**Why P2.** The outcome equals that of a wrong height, which LAND-6.1-8a accepts because the multisig is trusted. Here, however, the multisig made no mistake, and the procedure does not tell it how to avoid the case.

**Proposed change.** `SWITCH.md` section 3, step 4: "Sign only after L1 has finalized both the last block before the cutoff and the block with the final Unzen proof. If the wallet can still execute an earlier authorization, cancel it first, for example by using its nonce." Add to section 7 that an orphaned authorization must be cancelled before the retry. An expected-hash argument on `setEtnaGenesis` would close the case in code, at the price of a changed interface.

**Done when** step 4 names the finality condition and section 7 the cancellation.

#### F-18: Setter calls authorized before a recovery still execute after it

|                    |                                                           |
| ------------------ | --------------------------------------------------------- |
| Priority, category | P2, spec gap                                              |
| Status             | **Needs fix** in `SPEC.md`                                |
| Raised by          | Ultra Code B-02                                           |
| Existing question  | None                                                      |
| Verification       | Confirmed by test: `test_F18_setterCallsSurviveARecovery` |

**What the text says.** COMM-4.3-18 says of `setFallbackKeys` and `setMinTotalStake`: "Neither call takes a generation, and neither has a lead time." RECOV-8-21 has the DAO check for outstanding `forfeit` and `setMinStake` authorizations. It names neither of these two calls, and RECOV-8-22 names no such check at all.

**What the code does.** Both setters check only the owner and that the Inbox is initialized (`contracts/layer1/etna/impl/EtnaInbox.sol:356-367`). In the test, four calls are fixed in generation 0 and executed after a recovery. The schedule call and the second `recover` revert. Both setters succeed: they restore the old key list and the old threshold.

**What can go wrong.** A routine key rotation waits in the DAO's timelock. The fallback set then loses a third of its keys, and the emergency path installs a new set and recovers. When the old proposal matures, it puts the offline keys back, and consensus halts a second time.

**Proposed change.** Add to RECOV-8-21 and RECOV-8-22: "Before `recover` executes, the DAO confirms that no `setFallbackKeys` or `setMinTotalStake` authorization is outstanding, or cancels it." A generation argument on the setters would also work, but it changes COMM-4.3-18, vector 18.j and the contract.

**Done when** both rules name the check.

#### F-19: A bond id can be issued again after a verifier-failure rollback

|                    |                                                                  |
| ------------------ | ---------------------------------------------------------------- |
| Priority, category | P2, spec contradiction                                           |
| Status             | **Needs fix** in `SPEC.md`                                       |
| Raised by          | Ultra Code B-03                                                  |
| Existing question  | None. Q8-7 is related: it asks about the generation left above c |
| Verification       | Confirmed by test: `test_F19_F27_reissuedBondIdAndLostEvidence`  |

**The conflict.** FORF-4.4-16 says "The authorized id always denotes the same bond and registered key", and STAKE-4.1-13a says ids are "never reused". After a verifier failure, RECOV-8-27 restores an earlier checkpoint, and RECOV-8-34 starts a new generation from it. L2 state returns to that checkpoint, and so does the bond counter. The next registration gets an id that was already issued on the discarded chain.

**What the code does.** Ids come from `$.bondCount++` (`contracts/layer2/etna/EtnaStaking.sol:461`), and `forfeit` checks the id but not the key (`:299-323`). In the test, a `forfeit` authorized for one owner's bond executes against another owner's bond after the restore. The test models the rollback by restoring the L2 state, because the repository holds no rollback code yet.

**What can go wrong.** An unexpired `forfeit` message is delivered on the new chain and takes the stake of an innocent bond. An ordinary recovery is safe, because FORF-4.4-2 has the DAO verify the bond at a landed checkpoint, which such a recovery keeps.

**Proposed change.**

- FORF-4.4-16 and STAKE-4.1-13a: add "except after a verifier-failure rollback (RECOV-8-27), which can discard a landed checkpoint and the ids issued above the restored one".
- RECOV-8-34: "Before this recovery, the DAO lists every unexpired `forfeit` authorization for a bond issued above the restored c. It lets each expire, or makes its message unusable in the same upgrade, before new registrations can reuse the id."

**Done when** the exception and the duty are both stated.

#### F-20: A landing made through a contract leaves no record of its reference block

|                    |                                                                              |
| ------------------ | ---------------------------------------------------------------------------- |
| Priority, category | P2, spec gap                                                                 |
| Status             | **Needs fix** in `SPEC.md`                                                   |
| Raised by          | Ultra Code B-07                                                              |
| Existing question  | None. Q8.1-8 is related: it asks what happens when an audit input is missing |
| Verification       | Confirmed by test: `test_F20_landingThroughAContractHidesItsReference`       |

**What the text says.** RECOV-8.1-7 has the DAO check each landing "with the p, h and reference block in the LandInput of its own L1 transaction". That assumes the transaction calls `land` directly.

**What the code does.** Anyone can call `land`, also through a contract. The reference block enters only the hash of the proven statement. In the test, a contract computes it from the current block number. The number and its hash then appear in no transaction input and in no log. `Landed` carries only p, c and h.

**Why it matters.** The audit before a recovery is the check against bad landings. Whoever wrote its tooling to decode transaction inputs finds nothing for such a landing, and RECOV-8.1-7 then leaves the recovery pending. The value is not lost: tracing or re-executing the L1 transaction recovers it.

**Proposed change.** RECOV-8.1-7: "Where `land` was called by a contract, take the `LandInput` from a trace of the transaction." Add to the archive duties that landing transactions stay traceable. Also define `Landed(p, c, h)` in Appendix A, since today only the reference code of section 6.1 names it. Emitting the reference block in `Landed` would be simpler for auditors, but it changes the contract.

**Done when** the source of the `LandInput` is stated for an indirect call.

#### F-21: `recover` without a new ruleset can still change `maxAnchorAge`

|                    |                                                                                 |
| ------------------ | ------------------------------------------------------------------------------- |
| Priority, category | P2, spec contradiction                                                          |
| Status             | **Needs fix** in `SPEC.md`                                                      |
| Raised by          | Ultra Code B-08. Opus dismissed the part about the pending ruleset              |
| Existing question  | None                                                                            |
| Verification       | Confirmed by test: `test_F21_plainRecoveryChangesMaxAnchorAgeAndReopensTheLock` |

**The conflict.** START-10.1-3d lists `maxAnchorAge` among the values that only a structural upgrade may change, and START-10.1-14e requires a nonzero `rules` for one. RECOV-8-47 and RECOV-8.4-3 say that every `recover` copies the implementation's `maxAnchorAge` into the new generation record, whatever `rules` is.

**What the code does.** The code follows the second pair (`contracts/layer1/etna/impl/EtnaInbox.sol:301-307`). In the test the Inbox is upgraded to an implementation with a shorter `maxAnchorAge`, then recovered with `rules` = 0. The new record holds the shorter value. A pending ruleset is carried over, and a change to it that was locked under START-10.1-5a is accepted again.

**What can go wrong.** An emergency upgrade that replaces the verifier is built with a different `maxAnchorAge` by mistake. The plain recovery that follows then changes a consensus parameter that no ruleset number announces.

**Proposed change.** RECOV-8-47: "With `rules` = 0 the implementation's `maxAnchorAge` must equal the value in the current generation's record. The DAO checks this before it authorizes the call." Add the check to RECOV-8.1-7. If the owner prefers to allow the change, START-10.1-3d has to say so, and to say what then holds for a pending ruleset. A `require` in `recover` is the stronger form and changes the contract.

**Done when** the two pairs of rules agree.

#### F-22: No call updates the config hash when U changes, and no step rechecks `withdrawalDelay`

|                    |                                                                                                             |
| ------------------ | ----------------------------------------------------------------------------------------------------------- |
| Priority, category | P2, spec gap                                                                                                |
| Status             | **Needs fix** in `SPEC.md`, vectors; perhaps `EtnaInbox.sol`                                                |
| Raised by          | Ultra Code B-09 and B-10. Fable dismissed the first part                                                    |
| Existing question  | None. Q6.4-3 and Q10-3 are related: they ask which hash commits U and which inputs each constructor takes   |
| Verification       | Confirmed by test: `test_F22_upgradeThatChangesULeavesTheConfigHash`; the `withdrawalDelay` part by reading |

**What the text says.** START-10-16a corrects parameters outside the deployment core by an upgrade, and START-10.1-3d lists U and the config hash among the values a structural upgrade can change. BACKP-6.4-9 says "U is fixed at deployment". START-10-14 names only initialization as the writer of the config hash.

**What the code does.** Only `activate` writes the hash, and it runs once (`contracts/layer1/etna/impl/EtnaInbox.sol:202-210`). In the test an upgrade changes U to 100,000. `unsettledLimit()` returns the new value, while slot 252 and every landing statement still commit the old one. `recover` does not change that.

**The second part.** STAKE-4.1-28a requires "withdrawalDelay ≥ U + E + 1 + the evidence window". `withdrawalDelay` is an immutable of the staking contract, whose constructor checks only that it is not zero. If U rises, no step raises the delay. A bond could then withdraw while blocks it signed are still unsettled.

**Why it matters.** Nodes check the config hash against their own U (START-10-14). After such an upgrade, the view and the hash disagree, and the rules do not say which one a node follows.

**Proposed change.** Choose one:

- **U never changes in place.** Remove U and the config hash from the list in START-10.1-3d, and say in START-10-16a that a wrong U needs a new Inbox and that a replacement implementation must carry the committed U. No contract change.
- **U can change.** Name the call that rewrites slot 252 and its order relative to `recover`, and require the staking upgrade that restores the bound of STAKE-4.1-28a to execute first. This needs new Inbox code.

The first fits today's contracts and BACKP-6.4-9.

**Done when** one of the two is written down, with a START-10-16a vector for U.

#### F-23: The DAO has no documented way to read `lastFullStoreHeight`

|                    |                                                                     |
| ------------------ | ------------------------------------------------------------------- |
| Priority, category | P2, spec gap                                                        |
| Status             | **Needs fix** in `SPEC.md`                                          |
| Raised by          | Ultra Code B-12                                                     |
| Existing question  | None                                                                |
| Verification       | Confirmed by test: `test_F23_snapshotHeightIsNotTheFullStoreHeight` |

**What the text says.** The third step of RECOV-8-21 has the DAO compare the stored candidate's `lastFullStoreHeight` before it returns signing to the candidate. Appendix A has no view for it, and Appendix B no slot.

**What the code does.** The value sits in bits 176 to 223 of the word at T + 398 (`contracts/layer2/etna/EtnaStaking.sol:52-54`). The contracts README lists it without an offset. The height that `snapshot()` returns looks like the right value but moves with every block. In the test it is 1,282 while the last full store was made at 1,280.

**What can go wrong.** An operator compares the height from `snapshot()` instead. It is always recent, so the check passes although the candidate still counts the offline bonds. Signing goes back to that candidate, and consensus halts again.

**Proposed change.** Add the word to Appendix B: "T + 398: `occupied` (bits 0 to 127), `lastGeneration` (128 to 175), `lastFullStoreHeight` (176 to 223)." Add to RECOV-8-21: "The height that `snapshot()` returns is not this value." A view function would be easier to use, but it changes the contract.

**Done when** the rule names where the value is read.

#### F-24: The `pauser` can lift a pause that the rollback relies on

|                    |                                                         |
| ------------------ | ------------------------------------------------------- |
| Priority, category | P2, spec gap                                            |
| Status             | **Needs fix** in `SPEC.md`, `ANCHORLESS.md`             |
| Raised by          | Ultra Code B-16                                         |
| Existing question  | None                                                    |
| Verification       | Confirmed by test: `test_F24_pauserLiftsTheOwnersPause` |

**What the text says.** RECOV-8-27a: "`SignalService` and the Bridge, paused under RECOV-8-25, stay paused until the upgrade has executed." No rule says who may pause or unpause. `ANCHORLESS.md` section 4 says only that the L1 `pauser` may be zero.

**What the code does.** One check covers both directions: the owner or the immutable `pauser` can pause and unpause (`contracts/shared/signal/SignalService.sol:201`). In the test the owner pauses and the `pauser` lifts it. With a zero `pauser`, only the DAO can pause, after its full authorization delay.

**Why it matters.** After a bad landing, the pause is what keeps forged withdrawals out until the rollback executes. Whoever holds the `pauser` key can end it, by mistake or because the key was stolen. A zero `pauser` avoids that but makes the first reaction slow.

**Proposed change.** State in RECOV-8-25 who holds the L1 `pauser` and that this holder is trusted not to unpause before the rollback has executed. Record the choice of a zero or nonzero `pauser` in the deployment manifest. Letting the `pauser` only pause, and only the owner unpause, would remove the trust, but it changes shared code that is already deployed.

**Done when** the holder and its duty are stated. Decide it together with F-16, because both rest on the same immutable.

### P3: cleanup

#### F-11: `EtnaStaking` mishandles L2 heights from 2^48 − 1

|                    |                                                                                              |
| ------------------ | -------------------------------------------------------------------------------------------- |
| Priority, category | P3, code                                                                                     |
| Status             | **Closed without a change**. It cannot be reached: 2^48 blocks take about 35.7 million years |
| Raised by          | Gemini A-01, rated Low. DeepSeek dismissed it as unreachable                                 |
| Existing question  | None                                                                                         |
| Verification       | Confirmed by test: five `test_F11_*` tests, one of them a control                            |

**What the code does.** The contract stores heights as `uint48(block.number)` without a check, and marks "no exit" with 2^48 − 1 (`contracts/layer2/etna/EtnaStaking.sol:65`, `:234`, `:596`, `:617`).

| Height    | Effect shown by test                                                                     | Rule broken                |
| --------- | ---------------------------------------------------------------------------------------- | -------------------------- |
| 2^48 − 1  | `forfeit` leaves "no exit" set, so the owner can top up and take a seat again            | FORF-4.4-11, FORF-4.4-21   |
| 2^48 − 1  | `requestExit` leaves "no exit" set, so the bond can never be withdrawn through that exit | STAKE-4.1-27               |
| From 2^48 | `requestExit` stores a truncated height, so `withdraw` succeeds in the same block        | STAKE-4.1-23, STAKE-4.1-27 |
| From 2^48 | Every block makes a full store, not only boundary blocks                                 | STAKE-4.2-7a               |

By reading, `slashDoubleSign` has the first effect too, because it uses the same `_forceExit`.

**Settling the disagreement.** Both are right. The deviation is real, and 2^48 blocks at 4 s take about 35.7 million years. An L2 cannot start near that height either, since S is the height of a real Unzen block. One detail is open: STOR-B-25 ("Writing a value wider than its field reverts") follows a list of packed words that does not name these two fields, so it may not cover them. The other rules in the table are broken either way.

**Proposed change.** `SafeCast` is already imported. Use one checked helper at the three places:

```solidity
function _currentHeight() private view returns (uint48 height_) {
    height_ = SafeCast.toUint48(block.number);
    require(height_ != NO_EXIT, HeightLimitReached());
}
```

`requestExit` and `_writeSnapshot` store `_currentHeight()` in place of the cast. `_forceExit` must call it before its comparison, or the check never runs at 2^48 − 1:

```solidity
uint48 height = _currentHeight();
if (height < _bond.exitHeight) _bond.exitHeight = height;
```

With this, all four cases revert and every existing Etna test that does not concern pausing still passes. It is worth taking only before the implementation is frozen. If the team prefers no change, record the assumption of F-12 instead.

**Done when** the casts are checked, or the assumption is written down.

#### F-12: The rules disagree on the largest L2 height

|                    |                                                                               |
| ------------------ | ----------------------------------------------------------------------------- |
| Priority, category | P3, spec contradiction                                                        |
| Status             | **Closed without a change**. It concerns the same unreachable heights as F-11 |
| Raised by          | Gemini B-01                                                                   |
| Existing question  | None                                                                          |
| Verification       | Confirmed by test: `test_F12_maxStartCanNeverLand`                            |

**The conflict.**

- START-10-5a (`SPEC.md:554`, `main` :547) and vector 5a.d (`rules/vectors/10.md:91`) accept S = 2^48 − 1.
- LAND-6.1-10 requires a landing height below 2^48, so nothing can ever land after that start.
- STOR-B-22 uses 2^48 − 1 to mean "no exit", so a real height of 2^48 − 1 is ambiguous. Vector 22.b (`rules/vectors/B.md:172`) rejects reading it as an exit.
- CONS-3.4-6 puts no upper limit on L2 heights at all.

**Proposed change.** State one bound in Appendix B, next to STOR-B-22: "Every L2 height is below 2^48 − 1. At 4 s blocks the chain reaches it after about 35 million years." Change START-10-5a and START-10-11 to S < 2^48 − 2, so that the first Etna block, S + 1, also stays below the bound, and update vector 5a.d and the rule quoted in 11.g. Enforcing the bound in `setEtnaGenesis` is optional; `test_setEtnaGenesis_HeightBoundaries` (`EtnaInboxSwitch.t.sol:230`) would then change.

**Done when** one stated bound covers S, landings and exit heights.

#### F-13: START-10-11 allows `L1_0 = 0`, which reads as "no start"

|                    |                                                                                                                                           |
| ------------------ | ----------------------------------------------------------------------------------------------------------------------------------------- |
| Priority, category | P3, spec contradiction                                                                                                                    |
| Status             | **Fixed** in [#22624](https://github.com/taikoxyz/taiko-mono/pull/22624): START-10-11 now requires `L1_0` above 0, and vector 11.e uses 1 |
| Raised by          | Gemini B-03                                                                                                                               |
| Existing question  | None                                                                                                                                      |
| Verification       | Confirmed by test: `test_F13_startWrittenAtL1BlockZeroReadsAsUnwritten`                                                                   |

**The conflict.** Of `L1_0`, START-10-11 (`SPEC.md:586`, `main` :579) requires only `L1_0` < 2^48, with no lower bound. Vector 11.e (`rules/vectors/10.md:208`, `main` :202) accepts `L1_0` = 0. STOR-B-13 says the start is written "exactly when that word is nonzero", and vector 13.n (`rules/vectors/B.md:66`) rejects reading a zero as written.

**What the code does.** `_isStartWritten()` tests that word (`contracts/layer1/etna/impl/EtnaInbox.sol:697`). With the L1 block number forced to 0, the test writes the start twice and the forwarder stays open. No transaction executes in L1 block 0, so no real network reaches this.

**Proposed change.** START-10-11: "0 < `L1_0` < 2^48". Change vector 11.e to `L1_0` = 1 and add a reject vector for 0. No code change.

**Done when** the bound and the vectors exclude 0.

#### F-14: The INDEX row of PARAM-11-12 admits a forfeiture rate of 0

|                    |                                                                                                      |
| ------------------ | ---------------------------------------------------------------------------------------------------- |
| Priority, category | P3, doc or vector mismatch                                                                           |
| Status             | **Fixed** in [#22624](https://github.com/taikoxyz/taiko-mono/pull/22624): the INDEX row is corrected |
| Raised by          | Fable B-03, Opus B-03, GPT B-01                                                                      |
| Existing question  | None                                                                                                 |
| Verification       | Confirmed by reading, and by the existing test `EtnaStakingConstructor.t.sol:111`                    |

`docs/etna/rules/INDEX.md:592` (`main` :595) says "forfeitBps: 0 to 10000". PARAM-11-12 (`SPEC.md:643`, `main` :636) and FORF-4.4-7 (`:225`) say 0 < `forfeitBps` ≤ 10000, vector 12.b (`rules/vectors/11.md:225`) rejects 0, and the constructor reverts on 0 (`contracts/layer2/etna/EtnaStaking.sol:160`). Only the index is wrong.

**Proposed change.** Reword the row: "0 < forfeitBps <= 10000; proceeds to slashSink; no extra delay".

#### F-15: Three wording errors in supporting documents

|                    |                                                                                                             |
| ------------------ | ----------------------------------------------------------------------------------------------------------- |
| Priority, category | P3, doc or vector mismatch                                                                                  |
| Status             | **Fixed** in [#22624](https://github.com/taikoxyz/taiko-mono/pull/22624): all three sentences are corrected |
| Raised by          | Noted by Fable, Opus and Gemini among their dismissed items, not raised as findings                         |
| Existing question  | None                                                                                                        |
| Verification       | Confirmed by reading                                                                                        |

| Place                              | Error                                                                  | Correction                                                                                                                                                                                                 |
| ---------------------------------- | ---------------------------------------------------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `docs/etna/rules/vectors/8.3.md:7` | Quotes RECOV-8-39 as "Validate the list and all state before applying" | `SPEC.md:485` says "Validate all recovery conditions under 8.3 before applying this transition in one transaction."                                                                                        |
| `docs/etna/ACCEPTANCE.md:56`       | "the five-argument recover call (RECOV-8-37a)"                         | The call has four: `recover(expectedC, expectedRecoveryNonce, validUntil, rules)` (`SPEC.md:484`)                                                                                                          |
| `docs/etna/ANCHORLESS.md:82-84`    | Lists the closed-store check before the zero-root check                | The code checks the zero root first (`SignalService.sol:180`, then `EtnaSignalService.sol:63`). Both revert; only the error differs when both apply. Swap the lines, or note that the order is not binding |

#### F-25: Rotating bonds avoids every missed-signature penalty

|                    |                                                        |
| ------------------ | ------------------------------------------------------ |
| Priority, category | P3, spec gap                                           |
| Status             | **Needs fix** in `SPEC.md`                             |
| Raised by          | Ultra Code B-04                                        |
| Existing question  | None                                                   |
| Verification       | Confirmed by test: `test_F25_rotationAvoidsThePenalty` |

PARAM-11-7b says the penalty rate "is also the only cost of holding a seat without signing". That holds for one bond, not for an owner with several. In the test, an owner exits each bond one miss before `missLimit` and registers a fresh key in the freed seat. A member that never signs then stays in the candidate for the whole test, 377 blocks and three rotations, and no penalty is paid.

The harm is not new. LIMIT-12-36 already accepts a member that signs once in every `missLimit` blocks. Rotation costs more: about 15 bonds of `minStake` stay locked at the reference values. A nonzero `registrar` stops it, because each fresh key must first be allowed.

**Proposed change.** Add the sequence to LIMIT-12-36 as accepted, and limit the sentence in PARAM-11-7b to one bond.

#### F-26: `withdrawalDelay` can pass in a quarter of its planned time

|                    |                                                          |
| ------------------ | -------------------------------------------------------- |
| Priority, category | P3, spec gap                                             |
| Status             | **Needs fix** in `SPEC.md`                               |
| Raised by          | Ultra Code B-05                                          |
| Existing question  | None                                                     |
| Verification       | Confirmed by test: `test_F26_withdrawalDelayIgnoresTime` |

The delay counts L2 blocks, and PARAM-11-13 has it evaluated at the block-time target. Block validity only requires each timestamp to be one second later than its parent. A coalition with more than 2/3 of the power can therefore produce the 302,529 blocks in about 3.5 days instead of 14. If landings are slow, U holds it back.

Such a coalition is outside the trust model of section 1, and LIMIT-12-30 already says "No finite evidence window guarantees slashing". What is missing is the number the DAO should plan with.

**Proposed change.** Add to PARAM-11-13: "A signing majority can produce blocks as fast as one per second of block time, so the delay can pass in a quarter of the time it takes at a 4-second target."

#### F-27: Discarded evidence does not reach stake bonded above c

|                    |                                                                 |
| ------------------ | --------------------------------------------------------------- |
| Priority, category | P3, spec contradiction                                          |
| Status             | **Needs fix** in `SPEC.md`                                      |
| Raised by          | Ultra Code B-06                                                 |
| Existing question  | None                                                            |
| Verification       | Confirmed by test: `test_F19_F27_reissuedBondIdAndLostEvidence` |

LIMIT-12-25 says "Discarded double-sign evidence can be submitted again (RECOV-8-59)". For a bond that was first registered above c, that is not true. After the recovery the bond does not exist, so `slashDoubleSign` reverts with `InvalidSignature` (`contracts/layer2/etna/EtnaStaking.sol:642-646`), and the stake is back in its owner's account. A bond topped up above c loses only the part that c's state holds.

**Proposed change.** LIMIT-12-25: "... can be submitted again, but it reaches only stake that c's state holds. A bond registered above c, and a top-up made above c, stay unslashed."

#### F-28: Raising `vp_unit` can leave seated bonds with power 0

|                    |                                                          |
| ------------------ | -------------------------------------------------------- |
| Priority, category | P3, spec gap                                             |
| Status             | **Needs fix** in `SPEC.md`                               |
| Raised by          | Ultra Code B-11                                          |
| Existing question  | None                                                     |
| Verification       | Confirmed by test: `test_F28_raisedVpUnitGivesPowerZero` |

COMM-4.3-8a tells the DAO to raise `vp_unit` by an upgrade if the TAIKO supply grows. STAKE-4.1-14e relies on minStake ≥ vp_unit, "so every seated bond has power at least 1". The upgrade does not enforce that: the stored minStake stays, and only `setMinStake` compares the two (`contracts/layer2/etna/EtnaStaking.sol:581`). In the test two bonds enter the snapshot with power 0. COMM-4.3-8 then makes the candidate unusable, so the fallback keys sign until the DAO repairs it.

**Proposed change.** COMM-4.3-8a: "Raise minStake to at least the new `vp_unit` in the same transaction, with `upgradeToAndCall(implementation, setMinStake(...))`. Bonds below the new minStake lose their seats."

#### F-29: Renouncing ownership ends recovery, and no rule mentions it

|                    |                                                               |
| ------------------ | ------------------------------------------------------------- |
| Priority, category | P3, spec gap                                                  |
| Status             | **Needs fix** in `SPEC.md`                                    |
| Raised by          | Ultra Code B-14                                               |
| Existing question  | None. Q1-3 is related: it asks where DAO ownership is checked |
| Verification       | Confirmed by test: `test_F29_renouncedOwnershipEndsRecovery`  |

All three contracts inherit `transferOwnership`, `acceptOwnership` and `renounceOwnership`. If the owner of `EtnaInbox` renounces, `recover`, the setters, the schedule calls and every upgrade revert for everyone, while `land` keeps working. The next halt could then never be repaired. Only the owner can do this, so it is a matter of the DAO's own care.

**Proposed change.** Add to section 1 or section 10: "The owner of the Etna proxies never renounces ownership. A transfer is complete only when the new owner has accepted it."

#### F-30: A paused `SignalService` still serves state roots

|                    |                                                                   |
| ------------------ | ----------------------------------------------------------------- |
| Priority, category | P3, spec gap                                                      |
| Status             | **Needs fix** in `SPEC.md`                                        |
| Raised by          | Ultra Code B-15. Fable dismissed it                               |
| Existing question  | None                                                              |
| Verification       | Confirmed by test: `test_F30_pausedSignalServiceStillServesRoots` |

A pause stops `verifySignalReceived` and `proveSignalReceived`. `getStateRoot` and `getCheckpoint` still answer, and `land` still saves new checkpoints, which MODEL-1-3 now says. A third-party contract that checks its own proofs against `getStateRoot` is therefore not covered by the pause of RECOV-8-25. In this repository only the signal contracts and `setEtnaGenesis` read these values. RECOV-8-35 already accepts losses in contracts that read checkpoints directly.

**Proposed change.** RECOV-8-25: "The pause stops signal verification only. Contracts that read `getStateRoot` or `getCheckpoint` directly need their own pause."

#### F-31: A short storage leaf must be repeated in a signal proof

|                    |                                                                                                      |
| ------------------ | ---------------------------------------------------------------------------------------------------- |
| Priority, category | P3, spec gap                                                                                         |
| Status             | **Needs fix** in `ANCHORLESS.md`                                                                     |
| Raised by          | Ultra Code B-18                                                                                      |
| Existing question  | None                                                                                                 |
| Verification       | Contract side confirmed by test: `test_F31_embeddedLeafNeedsItsOwnElement`. Client side not verified |

`ANCHORLESS.md` section 4 has the relayer fetch `eth_getProof` and pass its node list on. A storage leaf shorter than 32 bytes is embedded in its parent node. The verifier still expects it as a separate list element and otherwise reverts with "MerkleTrie: ran out of proof elements". Whether a client's `eth_getProof` repeats such a leaf was not checked here.

A Bridge message hash never has so short a leaf. Only a signal with a very small value, whose slot shares a long prefix with another slot, is affected.

**Proposed change.** Add to `ANCHORLESS.md` section 4: "If the storage leaf is shorter than 32 bytes, the list must contain it as its own last element." Check what the supported clients return.

#### F-32: Moving the staking contract to a new Inbox ends old evidence

|                    |                                                                               |
| ------------------ | ----------------------------------------------------------------------------- |
| Priority, category | P3, spec gap                                                                  |
| Status             | **Needs fix** in `SPEC.md`                                                    |
| Raised by          | Ultra Code B-21                                                               |
| Existing question  | None. Q10-6 is related: it asks about signing state when the chain id changes |
| Verification       | Confirmed by test: `test_F32_newInboxEndsOldEvidence`                         |

START-10-16a lets the DAO upgrade the staking contract to point at a new Inbox. The chain id in a vote is derived from the Inbox address, so from that upgrade on, votes signed under the old Inbox are no longer evidence, and the bond can leave whole. The contract also keeps the generation stored for the old deployment, so evidence of the new deployment's generations up to that number is accepted early.

**Proposed change.** Add both effects to START-10-16a. If old evidence matters, the DAO has it submitted before the upgrade, or deploys a new staking contract and leaves the old one in place.

#### F-33: Appendix A leaves parts of the staking ABI open

|                    |                                                                       |
| ------------------ | --------------------------------------------------------------------- |
| Priority, category | P3, spec gap                                                          |
| Status             | **Needs fix** in `SPEC.md`                                            |
| Raised by          | Ultra Code B-22                                                       |
| Existing question  | None. Q8-9 is related: it asks for the event of `recover`             |
| Verification       | Events confirmed by test: `test_F33_eventTopics`; the rest by reading |

| Item                                                    | What Appendix A leaves open                                          | What the contract does                                                                                                               |
| ------------------------------------------------------- | -------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------ |
| `TopUpDeposited`, `Forfeited`, `SeatReleased`           | ENC-A-55 does not say which parameters are indexed                   | `bondId` is indexed in all three                                                                                                     |
| The vote argument of `slashDoubleSign`                  | The order and the integer types of the tuple                         | Seconds and nanos are `uint64` and `uint32` holding two's-complement patterns (`contracts/layer2/etna/iface/IEtnaStaking.sol:46-65`) |
| `bondAt`                                                | The layout of the returned record                                    | Seven fields, `IEtnaStaking.sol:78-90`                                                                                               |
| `scheduleRules`, `scheduleStop`, `RulesScheduleUpdated` | Their lines stand between ENC-A-50 and ENC-A-52 and carry no rule ID | Matches those lines                                                                                                                  |

**Proposed change.** Give the topics and data of the three events in the form ENC-A-55 uses for `KeyAllowedSet`, add the two tuples, and give the schedule lines an ID. Or name the interface files as the ABI of record.

#### F-34: A checkpoint saved by the deployer survives the handover to the Inbox

|                    |                                                                          |
| ------------------ | ------------------------------------------------------------------------ |
| Priority, category | P3, spec gap                                                             |
| Status             | **Needs fix** in contracts README; perhaps `DeployEtnaDevnet.s.sol`      |
| Raised by          | Ultra Code B-24                                                          |
| Existing question  | None. Q10-1 is related: it asks about the owner and a partial deployment |
| Verification       | Confirmed by test: `test_F34_deployerCheckpointOutlivesTheHandover`      |

START-10-5 wants the L1 `SignalService` deployed with the Inbox as its syncer. The script for a new network first names the deployer and upgrades the service once the Inbox proxy exists (`script/layer1/etna/DeployEtnaDevnet.s.sol:53-65`). A checkpoint that the deployer key saves in between stays usable for proofs afterwards. The script saves none, and the deployer is trusted at that point, so this concerns only a deployment outside the script or a stolen key.

**Proposed change.** Either compute the Inbox proxy's address first and name it from the start, or add a launch check that the service has emitted no `CheckpointSaved` event before `activate`.

#### F-35: Two sentences describe a fork time that nothing holds or checks

|                    |                                                              |
| ------------------ | ------------------------------------------------------------ |
| Priority, category | P3, doc or vector mismatch                                   |
| Status             | **Needs fix** in `rules/vectors/9.md`, `ANCHORLESS.md`       |
| Raised by          | Ultra Code B-27 and B-28                                     |
| Existing question  | None. Q10-2 is related: it asks where the genesis is checked |
| Verification       | Confirmed by reading                                         |

START-10-5 says "No L2 contract holds the fork time." Two places read as if one did:

| Place                                       | Text                                                               | Correction                                                                                                                                                                          |
| ------------------------------------------- | ------------------------------------------------------------------ | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `docs/etna/rules/vectors/9.md`, vector 5a.m | "The client and installed L2 implementation agree on the new time" | Drop the L2 implementation: "The client uses the new time, but the Inbox in finalized L1 state still has the old time."                                                             |
| `docs/etna/ANCHORLESS.md` section 9         | "Deployment and genesis take the Etna timestamp."                  | Say which genesis is meant. `script/layer2/build_etna_genesis.py:75` compares only the chain id, so also say who checks that block 1 of a new network already runs under Etna rules |

## 5. Who raised what

"R" means raised, with the auditor's own item number. "D" means examined and dismissed. A blank means the report does not discuss it.

| Finding                       | Fable  | Opus   | DeepSeek | Gemini | Grok   | Muse   | GPT    | Ultra Code   |
| ----------------------------- | ------ | ------ | -------- | ------ | ------ | ------ | ------ | ------------ |
| F-01 proxy deployment         |        |        | R B-02   |        |        | D      |        | D            |
| F-02 pause                    |        | R B-02 | R B-01   | D      | D      | R B-01 |        | R B-13       |
| F-03 evidence generation      |        | R B-01 | D        |        |        |        |        | R B-20       |
| F-04 vector 6.e               | R B-01 |        |          | R B-02 |        |        |        | R B-26       |
| F-05 record slots             |        |        |          |        | R B-01 | R B-04 |        | R B-23       |
| F-06 vote range               | R B-02 | D      | R B-04   |        |        |        |        | R B-19       |
| F-07 recovery authorization   |        |        |          |        |        | R B-02 |        |              |
| F-08 forfeiture attribution   |        |        |          |        |        | R B-03 |        |              |
| F-09 slot 261                 | D      |        |          |        |        | R B-05 | D      | D            |
| F-10 low start                |        |        | R B-03   |        |        | D      |        | D            |
| F-11 height arithmetic        |        |        | D        | R A-01 |        |        |        | D            |
| F-12 height bound             |        |        |          | R B-01 |        |        |        | D            |
| F-13 `L1_0` = 0               |        |        |          | R B-03 |        |        |        | D            |
| F-14 INDEX row                | R B-03 | R B-03 |          |        |        |        | R B-01 | R B-30       |
| F-15 wording                  | D      | D      |          | D      |        |        |        | R B-29       |
| F-16 L2 pause                 |        |        |          |        |        |        |        | R B-17       |
| F-17 start and reorganization |        |        |          |        |        |        |        | R B-01       |
| F-18 outstanding setters      |        |        |          |        |        |        |        | R B-02       |
| F-19 reissued bond id         |        |        |          |        |        |        |        | R B-03       |
| F-20 indirect landing         |        |        |          |        |        |        |        | R B-07       |
| F-21 `maxAnchorAge`           |        | D      |          |        |        |        |        | R B-08       |
| F-22 change of U              | D      |        |          |        |        |        |        | R B-09, B-10 |
| F-23 `lastFullStoreHeight`    |        |        |          |        |        |        |        | R B-12       |
| F-24 `pauser`                 |        |        |          |        |        |        |        | R B-16       |
| F-25 bond rotation            |        |        |          |        |        |        |        | R B-04       |
| F-26 fast blocks              |        |        |          |        |        |        |        | R B-05       |
| F-27 lost evidence            |        |        |          |        |        |        |        | R B-06       |
| F-28 `vp_unit`                |        |        |          |        |        |        |        | R B-11       |
| F-29 ownership                |        |        |          |        |        |        |        | R B-14       |
| F-30 reads while paused       | D      |        |          |        |        |        |        | R B-15       |
| F-31 short leaf               |        |        |          |        |        |        |        | R B-18       |
| F-32 new Inbox                |        |        |          |        |        |        |        | R B-21       |
| F-33 staking ABI              |        |        |          |        |        |        |        | R B-22       |
| F-34 deployer checkpoint      |        |        |          |        |        |        |        | R B-24       |
| F-35 fork time text           |        |        |          |        |        |        |        | R B-27, B-28 |

Six of the 15 were already open review questions in full or in part: F-01, F-02, F-05, F-07, F-08 and F-09. The other nine were new. None of F-16 to F-35 repeats an open review question; where one is related, the finding names it.

Ultra Code also raised B-25, which section 6 clears. Its own section 8 dismisses some of the points it raises, among them parts of F-18, F-19, F-23, F-27, F-29 and F-34, because the code follows the rules there. That does not conflict with this report: those findings concern the text.

## 6. Suspicions that were cleared

Do not reopen these without new evidence. "Rechecked" means I confirmed the reason myself; the others rest on the auditors named.

| Suspicion                                                                                | Why it is not a finding                                                                                                                                                                                                                | Basis                                                                                                |
| ---------------------------------------------------------------------------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ---------------------------------------------------------------------------------------------------- |
| `upgradeToAndCall` is payable, against LAND-6.1-1a                                       | It always delegatecalls the new implementation, which has no payable target and no `receive` or `fallback`, so a call with ETH reverts                                                                                                 | Fable, Opus, DeepSeek, Gemini, Muse, Ultra Code; existing tests `EtnaInboxGenesis.t.sol:229`, `:304` |
| The staking constructor checks only that `withdrawalDelay` is nonzero                    | The contract knows neither U nor the evidence window. START-10-13 puts the bound on the deployment, and the genesis generator enforces it (`test/genesis/generate/etna.ts:173-178`). A switching network relies on the readiness check | Rechecked; see section 7                                                                             |
| `setEtnaGenesis` cannot tell that S is not the Unzen tip                                 | LAND-6.1-8a trusts the multisig for the height and accepts the halt                                                                                                                                                                    | Rechecked; see F-10                                                                                  |
| `land` accepts a zero `lastBlockHash`                                                    | LAND-6.1-10 makes the listed checks exhaustive, and the proof binds the hash                                                                                                                                                           | DeepSeek, Grok                                                                                       |
| Miss counters can overflow uint16                                                        | A seat is released at `missReleaseLimit` ≤ 65,535 in the same call, so a stored count stays at or below 65,534                                                                                                                         | Rechecked                                                                                            |
| `decompress` returns Y = P when Y = 0                                                    | No such point exists: −7 is not a cube modulo the secp256k1 prime                                                                                                                                                                      | Rechecked by computation                                                                             |
| Seats at or above `nMax` keep stale snapshot records                                     | `nMax` is immutable. An upgrade that lowers it needs a migration, which the README records. STAKE-4.2-7 could refer to it                                                                                                              | Rechecked; raised by Ultra Code as B-25                                                              |
| A failing token transfer reverts the whole `onBlockStart`                                | Recorded README choice; CONS-3.2-13 defines the failed call                                                                                                                                                                            | Rechecked                                                                                            |
| A paused `SignalService` still stores checkpoints                                        | MODEL-1-3 needs it, since `land` saves its checkpoint in the same call                                                                                                                                                                 | Rechecked by test; F-30 covers the reads                                                             |
| On L2 a checkpoint id can be an L1 height or an L2 timestamp                             | The two number ranges are far apart, and both sources hold authenticated L1 state roots                                                                                                                                                | Opus, Fable, Gemini, Grok                                                                            |
| Sign bytes differ from stock CometBFT                                                    | They match for all 29 shared vectors; Opus also matched 400 random votes                                                                                                                                                               | Shared vectors pass in the baseline; random votes: Opus                                              |
| `recover` at generation 2^48 − 1 has no stated outcome                                   | Checked arithmetic reverts, as RECOV-8-47 requires, and reaching it takes 2^48 recoveries. Q8.3-4 is closed                                                                                                                            | Muse                                                                                                 |
| Anyone can call `init` on the `SignalService` implementation account of a new L2 genesis | The caller becomes the owner of that account only. The proxy has its own storage, and the upgrade functions refuse a direct call to the implementation                                                                                 | Ultra Code                                                                                           |

## 7. What remains untested

No report and no test here covers these. Each needs its own evidence before launch.

1. **Gas of `onBlockStart` under Amsterdam rules.** The specification prices Etna blocks with Amsterdam and EIP-8037. The pinned Foundry supports only Osaka, where the worst measured case, by Ultra Code with the real token contract, uses 7,826,249 of 40,000,000 gas. Measure it again in the real execution client.
2. **Real proofs.** Every landing test uses a verifier that accepts its proof. SGX, RISC0 and SP1 verification was not run, and verifier soundness is an assumption of the specification.
3. **`withdrawalDelay` on a switching network.** It must be at least U + 129 + the evidence window. No contract checks it. Add the formula, with the values used, to the readiness check of START-10-5d. See F-22 for a later change of U.
4. **Storage of the live L2 `SignalService`.** The implementation deployed before Etna is not in the repository, so its upgrade was checked only from the new contract's side.
5. **Everything outside the contracts.** The execution client, the CometBFT application, the guests, the DAO process and the switch rehearsal were out of scope.
6. **Changes after the audited commit.** On `main` the Unzen `Inbox.sol` has changed since: `saveForcedInclusion` now always reverts. The Etna contracts are unchanged. No auditor reviewed the new version.
7. **The verifier-failure rollback.** RECOV-8-24 to RECOV-8-36 describe an upgrade for which the repository holds no code yet. F-19 and F-24 concern it, and the tests only model it.
8. **Staking before the fork.** Nobody ran a full life cycle of `EtnaStaking` on a switching network before its first block-start call: registration, exit, withdrawal, `setMinStake`, forfeiture and allowlist changes, then the first call at S + 1. Ultra Code names this as a gap of its own.
9. **What clients return from `eth_getProof`** for a storage leaf shorter than 32 bytes (F-31).

**Limits of the consolidation itself.** I did not repeat the full rule-by-rule audits, so "no launch blocker" rests on the eight reports and on my reading of the contracts. All eight auditors worked from one prompt and one trust model, and can share blind spots. I ran as Claude Code, which shares a model family with three of the auditors: Fable, Opus and Ultra Code. Ultra Code is also the only source of F-16 to F-35. I judged their items by the same tests and quotes as the rest.

## 8. The eight source reports

The files are unchanged copies; only the file names were made uniform. Their "Track A" means contract findings and "Track B" means design questions. They mention attachments such as `applicability.csv`, `vectors.csv` and `poc/`, which were not part of the material I received. Where a source report disagrees with this one, use this one. In particular, the `partsTotal` claim in DeepSeek's B-04 is wrong (see F-06).

| Report                                                         | Auditor ID                     | Operator | Contract rules reviewed | Track A | Track B |
| -------------------------------------------------------------- | ------------------------------ | -------- | ----------------------- | ------- | ------- |
| [claude-fable-5.2-report.md](claude-fable-5.2-report.md)       | claude-fable-5-2               | dantaik  | 237 of 237              | 0       | 3       |
| [fable-5-2-ultracode-report.md](fable-5-2-ultracode-report.md) | claude-fable-5-2-ultracode     | dantaik  | 310 of 310              | 0       | 30      |
| [claude-opus-5.6-report.md](claude-opus-5.6-report.md)         | claude-opus-5-6                | dantaik  | 261 of 261              | 0       | 3       |
| [deepseek-v4-pro-report.md](deepseek-v4-pro-report.md)         | deepseek-v4-pro                | daniel   | 239 of 239              | 0       | 4       |
| [gemini-4-neon-report.md](gemini-4-neon-report.md)             | gemini-4-neon                  | dantaik  | 245 of 245              | 1 Low   | 3       |
| [grok-4.7-report.md](grok-4.7-report.md)                       | grok-4.7                       | dantaik  | 221 of 221              | 0       | 1       |
| [muse-wonder-report.md](muse-wonder-report.md)                 | Muse Wonder (meta/muse-wonder) | daniel   | 231 of 231              | 0       | 5       |
| [gpt-6-report.md](gpt-6-report.md)                             | GPT-6                          | dantaik  | **83 of 260**           | 0       | 1       |

The totals differ because each auditor decided for itself which of the 544 rules bind a contract. The GPT report is partial and excludes adversarial analysis, so its silence on a finding means little. All eight report the same green baseline of 360 tests.

Ultra Code used many review agents and reports 1,763 passing tests of its own, none failing. A usage limit cut its last stage short, so its per-vector ledger covers 1,054 of 1,874 vectors, and some of its late questions had no second check there. This report checked all 30.

## Appendix A: verification tests

Each test passes on today's code, so it shows the behaviour a finding describes. When a finding is fixed, its test has to change or go. The `F-nn` in a test's name is the finding it belongs to.

Run them from `packages/protocol` with the pinned Foundry 1.4.2, after saving the two files at the paths given:

```bash
FOUNDRY_PROFILE=layer1 forge test --match-path test/layer1/etna/ConsolidationPoC.t.sol
```

```bash
FOUNDRY_PROFILE=layer2 forge test --match-path test/layer2/etna/ConsolidationPoC.t.sol
```

Result at `15158315` and at `74deb434`: 18 passed and 0 failed in each file.

<details>
<summary><code>test/layer1/etna/ConsolidationPoC.t.sol</code>: F-01, F-02, F-05, F-07, F-09, F-10, F-12, F-13, F-17, F-18, F-20, F-21, F-22, F-24, F-29, F-30, F-34</summary>

```solidity
// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { EtnaInboxSwitchTestBase } from "./EtnaInboxSwitchTestBase.sol";
import { ERC1967Proxy } from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import { VmSafe } from "forge-std/src/Vm.sol";
import { IEtnaInbox } from "src/layer1/etna/iface/IEtnaInbox.sol";
import { EtnaInbox } from "src/layer1/etna/impl/EtnaInbox.sol";
import { EssentialContract } from "src/shared/common/EssentialContract.sol";
import { EtnaSignalService } from "src/shared/signal/EtnaSignalService.sol";
import { ICheckpointStore } from "src/shared/signal/ICheckpointStore.sol";
import { SignalService } from "src/shared/signal/SignalService.sol";

/// A hostile implementation that writes storage, then restores the genuine implementation and
/// hands the proxy to the expected owner.
contract PoisonImpl {
    function proxiableUUID() external pure returns (bytes32) {
        return 0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;
    }

    function poison(address _genuineImpl, address _owner) external {
        assembly {
            sstore(251, 7) // _recoveryGeneration
            sstore(51, _owner) // OwnableUpgradeable._owner
            sstore(0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc, _genuineImpl)
        }
    }
}

/// A lander that builds its LandInput inside the call.
contract LandingCaller {
    IEtnaInbox.LandInput private _input;
    bytes32[] private _leaves;

    function store(
        IEtnaInbox.LandInput calldata _in,
        bytes32[] calldata _leafList
    )
        external
    {
        (_input, _leaves) = (_in, _leafList);
    }

    function goBack(address _inbox, uint256 _blocks) external {
        IEtnaInbox.LandInput memory input = _input;
        input.l1ReferenceBlockNumber = block.number - _blocks;
        IEtnaInbox(_inbox).land(input, _leaves, "etna proof");
    }
}

/// Verification tests for the consolidated Etna audit report (L1 side).
contract ConsolidationPoCL1 is EtnaInboxSwitchTestBase {
    // F-13: a start written in L1 block 0 reads as unwritten.
    function test_F13_startWrittenAtL1BlockZeroReadsAsUnwritten() external {
        _finalizeUnzen();
        vm.warp(FORK_TIME);
        vm.roll(0);
        vm.prank(GENESIS_SETTER);
        _inbox().setEtnaGenesis(uint48(S));
        assertEq(_generationRecord(0).startHeight, S);
        assertEq(_generationRecord(0).l1BlockNumber, 0);

        // START-10-5c "written once" and START-10-5 "reverts for every height once written" fail.
        _forwardUnzenCheckpoint(S - 1, bytes32(uint256(1)), _stateRoot(S - 1));
        vm.prank(GENESIS_SETTER);
        _inbox().setEtnaGenesis(uint48(S - 1));
        assertEq(_generationRecord(0).startHeight, S - 1, "start rewritten");
    }

    // F-02: a paused Inbox (and a paused SignalService) blocks no Inbox entry point.
    function test_F02_pausedInboxStillRunsEveryEntryPoint() external {
        EssentialContract(inboxProxy).pause();
        signalService.pause();
        assertTrue(EssentialContract(inboxProxy).paused() && signalService.paused());

        _writeStart(); // saveCheckpoint forwarder and setEtnaGenesis
        _land(S, S + 6);
        _inbox().setFallbackKeys(_defaultFallbackKeys());
        _inbox().setMinTotalStake(1);
        _inbox().scheduleStop(0, uint48(block.timestamp + 30 days));
        _inbox().scheduleRules(0, 0, uint48(block.timestamp + 30 days));
        _inbox().invalidateRecoveryNonce(0);
        _inbox().recover(S + 6, 1, block.timestamp, 0);
        assertEq(_inbox().recoveryGeneration(), 1);
        assertTrue(EssentialContract(inboxProxy).paused());
    }

    // F-07: the Inbox records no authorization; any owner values that match state execute, and a
    // nonce is consumed with nothing pending.
    function test_F07_recoverBindsNothingButCurrentState() external {
        _writeStart();
        _inbox().invalidateRecoveryNonce(0);
        assertEq(_inbox().recoveryNonce(), 1);
        _inbox().invalidateRecoveryNonce(1);
        assertEq(_inbox().recoveryNonce(), 2);
        _inbox().recover(S, 2, type(uint256).max, 0);
        assertEq(_inbox().recoveryGeneration(), 1);
    }

    // F-05: slots 257 and 258 are Solidity mappings keyed by a uint256.
    function test_F05_elementSlotsOf257And258() external {
        _writeStart();
        _land(S, S + 6);
        uint256 base = uint256(keccak256(abi.encode(uint256(S + 6), uint256(257))));
        uint256 word1 = uint256(vm.load(inboxProxy, bytes32(base)));
        assertEq(uint48(word1), S, "parentHeight, bits 0-47");
        assertEq(uint48(word1 >> 48), 0, "generation, bits 48-95");
        (bytes32 el, bytes32 comet) = _cut(S + 6);
        assertEq(vm.load(inboxProxy, bytes32(base + 1)), el);
        assertEq(vm.load(inboxProxy, bytes32(base + 2)), comet);

        base = uint256(keccak256(abi.encode(uint256(0), uint256(258))));
        assertEq(uint256(vm.load(inboxProxy, bytes32(base))), S);
        assertEq(uint256(vm.load(inboxProxy, bytes32(base + 1))), block.number);
        assertEq(uint256(vm.load(inboxProxy, bytes32(base + 2))), block.timestamp);
        assertEq(vm.load(inboxProxy, bytes32(base + 3)), _inbox().fallbackKeysHash());
        assertEq(uint256(vm.load(inboxProxy, bytes32(base + 4))), MAX_ANCHOR_AGE);
    }

    // F-09: slot 261 holds the fallback key list, which appendix B does not name.
    function test_F09_slot261HoldsTheFallbackKeyList() external view {
        assertEq(uint256(vm.load(inboxProxy, bytes32(uint256(261)))), 1);
        uint256 base = uint256(keccak256(abi.encode(uint256(261))));
        assertEq(uint256(vm.load(inboxProxy, bytes32(base))), uint256(K1_PREFIX));
        assertEq(vm.load(inboxProxy, bytes32(base + 1)), K1_X);
    }

    // F-01: a proxy deployed without init data belongs to whoever calls init first.
    function test_F01_bareProxyCanBeTakenOver() external {
        EtnaInbox bare = EtnaInbox(address(new ERC1967Proxy(address(inboxImpl), "")));
        vm.prank(Carol);
        bare.init(Carol);
        assertEq(bare.owner(), Carol);
        vm.expectRevert("Initializable: contract is already initialized");
        bare.init(address(this));

        // The deployment that README.md records leaves no such window.
        EtnaInbox atomic = EtnaInbox(
            address(
                new ERC1967Proxy(
                    address(inboxImpl), abi.encodeCall(EtnaInbox.init, (address(this)))
                )
            )
        );
        vm.prank(Carol);
        vm.expectRevert("Initializable: contract is already initialized");
        atomic.init(Carol);
    }

    // F-01: owner and implementation checks alone do not detect an earlier takeover.
    function test_F01_ownerAndImplementationChecksMissPoisonedStorage() external {
        EtnaInbox bare = EtnaInbox(address(new ERC1967Proxy(address(inboxImpl), "")));
        PoisonImpl hostile = new PoisonImpl();
        vm.startPrank(Carol);
        bare.init(Carol);
        bare.upgradeToAndCall(
            address(hostile), abi.encodeCall(PoisonImpl.poison, (address(inboxImpl), address(this)))
        );
        vm.stopPrank();

        assertEq(bare.owner(), address(this), "expected owner");
        assertEq(bare.impl(), address(inboxImpl), "expected implementation");
        bare.upgradeToAndCall(
            address(inboxImpl), abi.encodeCall(EtnaInbox.activate, (_switchInitParams()))
        );
        assertEq(bare.recoveryGeneration(), 7, "poisoned generation survives activation");
    }

    // F-10: after a start written below the Unzen tip, checkpoints above it stay readable.
    function test_F10_lowStartLeavesHigherUnzenCheckpoints() external {
        _finalizeUnzen(); // checkpoint at S, the real tip
        _forwardUnzenCheckpoint(S - 1, bytes32(100 + S - 1), _stateRoot(S - 1));
        vm.warp(FORK_TIME);
        vm.prank(GENESIS_SETTER);
        _inbox().setEtnaGenesis(uint48(S - 1));
        assertEq(_generationRecord(0).startHeight, S - 1);
        assertEq(signalService.getCheckpoint(uint48(S)).stateRoot, _startStateRoot(), "above S");
    }

    // F-12: the start accepts 2^48 - 1, after which no landing height is legal.
    function test_F12_maxStartCanNeverLand() external {
        uint48 top = type(uint48).max;
        unzen.setProposeCutoff(FORK_TIME);
        unzen.setCoreState(8, 7, _startHash());
        _forwardUnzenCheckpoint(top, _startHash(), _startStateRoot());
        vm.warp(FORK_TIME);
        vm.prank(GENESIS_SETTER);
        _inbox().setEtnaGenesis(top);
        assertEq(_inbox().lastCheckpoint().height, top);

        IEtnaInbox.LandInput memory input = _input(top, uint256(top) + 1);
        vm.expectRevert(EtnaInbox.InvalidRange.selector);
        _inbox().land(input, new bytes32[](0), PROOF);
    }

    // F-17: an authorization that names only a height can record that height with the hash of a
    // later Unzen block, after an L1 reorganization admits one more proposal.
    function test_F17_startPairsOldHeightWithNewTipHash() external {
        _finalizeUnzen(); // both histories: the tip is S
        vm.warp(FORK_TIME);
        bytes memory authorized = abi.encodeCall(_inbox().setEtnaGenesis, (uint48(S)));

        // The canonical history holds one more proposal, first unproven, then proven.
        unzen.setCoreState(9, 7, _startHash());
        vm.prank(GENESIS_SETTER);
        vm.expectRevert(EtnaInbox.UnzenNotFinalized.selector);
        _inbox().setEtnaGenesis(uint48(S));
        bytes32 newTip = keccak256("block S + 6");
        unzen.setCoreState(9, 8, newTip);
        _forwardUnzenCheckpoint(S + 6, newTip, _stateRoot(S + 6));

        vm.prank(GENESIS_SETTER);
        (bool ok,) = inboxProxy.call(authorized);
        assertTrue(ok);
        assertEq(_inbox().lastCheckpoint().height, S, "old height");
        assertEq(_inbox().landings(S).elHash, newTip, "new tip's hash");
        vm.prank(GENESIS_SETTER);
        vm.expectRevert(EtnaInbox.StartAlreadyWritten.selector);
        _inbox().setEtnaGenesis(uint48(S + 6));
    }

    // F-18: owner calls fixed before a recovery. The two setters still execute after it, the
    // generation-bound calls do not.
    function test_F18_setterCallsSurviveARecovery() external {
        _writeStart();
        IEtnaInbox.FallbackKey[] memory oldList = _sortedKeys(2);
        bytes memory setKeys = abi.encodeCall(_inbox().setFallbackKeys, (oldList));
        bytes memory setMin = abi.encodeCall(_inbox().setMinTotalStake, (1));
        bytes memory stop =
            abi.encodeCall(_inbox().scheduleStop, (0, uint48(block.timestamp + 30 days)));
        bytes memory recovery =
            abi.encodeCall(_inbox().recover, (S, 0, block.timestamp + 30 days, 0));

        // The emergency path replaces the keys, forces the fallback set and recovers.
        _inbox().setFallbackKeys(_sortedKeys(3));
        _inbox().setMinTotalStake(type(uint256).max);
        _inbox().recover(S, 0, block.timestamp, 0);
        bytes32 recordHash = _generationRecord(1).fallbackKeysHash;
        assertEq(recordHash, _fallbackKeysHash(_sortedKeys(3)));

        (bool ok, bytes memory err) = inboxProxy.call(stop);
        assertFalse(ok);
        assertEq(bytes4(err), EtnaInbox.GenerationMismatch.selector);
        (ok, err) = inboxProxy.call(recovery);
        assertFalse(ok);
        assertEq(bytes4(err), EtnaInbox.RecoveryNonceMismatch.selector);

        (ok,) = inboxProxy.call(setKeys);
        assertTrue(ok, "stale key list accepted");
        (ok,) = inboxProxy.call(setMin);
        assertTrue(ok, "stale threshold accepted");
        assertEq(_inbox().fallbackKeysHash(), _fallbackKeysHash(oldList));
        assertEq(_inbox().minTotalStake(), 1);
        assertEq(_generationRecord(1).fallbackKeysHash, recordHash, "record unchanged");
    }

    // F-20: through a contract, the reference block is in no transaction input and no log.
    function test_F20_landingThroughAContractHidesItsReference() external {
        _writeStart();
        vm.roll(block.number + 78);
        LandingCaller caller = new LandingCaller();
        IEtnaInbox.LandInput memory input = _input(S, S + 6);
        uint256 refNumber = input.l1ReferenceBlockNumber;
        input.l1ReferenceBlockNumber = 0;
        caller.store(input, _leaves(S, S + 6));

        uint256 blocksBack = block.number - refNumber;
        vm.blobhashes(blobHashes);
        vm.recordLogs();
        vm.prank(Carol);
        caller.goBack(inboxProxy, blocksBack); // the whole transaction input
        assertEq(_inbox().lastCheckpoint().height, S + 6);
        assertTrue(blocksBack != refNumber);

        VmSafe.Log[] memory logs = vm.getRecordedLogs();
        assertEq(logs.length, 2, "CheckpointSaved and Landed");
        for (uint256 i; i < logs.length; ++i) {
            for (uint256 j; j < logs[i].topics.length; ++j) {
                assertTrue(uint256(logs[i].topics[j]) != refNumber);
                assertTrue(logs[i].topics[j] != l1ReferenceBlockHash);
            }
            for (uint256 k = 32; k <= logs[i].data.length; k += 32) {
                bytes memory data = logs[i].data;
                uint256 word;
                assembly {
                    word := mload(add(data, k))
                }
                assertTrue(word != refNumber && bytes32(word) != l1ReferenceBlockHash);
            }
        }
    }

    // F-21: recover with rules = 0 after an upgrade writes another maxAnchorAge and reopens a
    // locked ruleset change.
    function test_F21_plainRecoveryChangesMaxAnchorAgeAndReopensTheLock() external {
        _writeStart();
        uint48 rulesTime = uint48(block.timestamp + MAX_ANCHOR_AGE + 1);
        _inbox().scheduleRules(0, 1, rulesTime);
        vm.warp(block.timestamp + 1);
        vm.expectRevert(EtnaInbox.RulesLocked.selector);
        _inbox().scheduleRules(0, 1, type(uint48).max);

        IEtnaInbox.Config memory config = _switchConfig();
        config.signalService = address(signalService);
        config.maxAnchorAge = 1152;
        _inbox().upgradeTo(address(_newInboxImpl(config)));
        vm.expectRevert(EtnaInbox.RulesLocked.selector);
        _inbox().scheduleRules(0, 1, type(uint48).max);

        _inbox().recover(S, 0, block.timestamp, 0);
        assertEq(_generationRecord(0).maxAnchorAge, MAX_ANCHOR_AGE);
        assertEq(_generationRecord(1).maxAnchorAge, 1152, "changed with rules = 0");
        assertEq(_rulesSchedule().nextRules, 1, "pending ruleset carried");
        assertEq(_rulesSchedule().rulesTime, rulesTime);
        _inbox().scheduleRules(1, 1, type(uint48).max); // the change that was locked
    }

    // F-22: no call rewrites the config hash after an upgrade that changes U.
    function test_F22_upgradeThatChangesULeavesTheConfigHash() external {
        bytes32 committed = _inbox().configHash();
        IEtnaInbox.Config memory config = _switchConfig();
        config.signalService = address(signalService);
        config.unsettledLimit = 100_000;
        _inbox().upgradeTo(address(_newInboxImpl(config))); // before the start write
        assertEq(_inbox().unsettledLimit(), 100_000);
        IEtnaInbox.InitParams memory params = _switchInitParams();
        vm.expectRevert("Initializable: contract is already initialized");
        _inbox().activate(params);

        _writeStart();
        _land(S, S + 6); // the statement carries configHash()
        assertEq(_inbox().configHash(), committed, "still commits the old U");
        _inbox().recover(S + 6, 0, block.timestamp, 1); // the structural-upgrade form
        assertEq(_inbox().configHash(), committed, "recover leaves it too");
    }

    // F-24: the pauser can lift a pause that the owner set.
    function test_F24_pauserLiftsTheOwnersPause() external {
        signalService.upgradeTo(
            address(new EtnaSignalService(inboxProxy, REMOTE_SIGNAL_SERVICE, Carol, false))
        );
        signalService.pause();
        vm.prank(Bob);
        vm.expectRevert(EssentialContract.ACCESS_DENIED.selector);
        signalService.unpause();
        vm.prank(Carol);
        signalService.unpause();
        assertFalse(signalService.paused());
    }

    // F-29: the inherited renounceOwnership ends every owner call; landing goes on.
    function test_F29_renouncedOwnershipEndsRecovery() external {
        _writeStart();
        _inbox().renounceOwnership();
        assertEq(_inbox().owner(), address(0));
        bytes[4] memory calls = [
            abi.encodeCall(_inbox().recover, (S, 0, block.timestamp, 0)),
            abi.encodeCall(_inbox().setMinTotalStake, (1)),
            abi.encodeCall(_inbox().scheduleStop, (0, uint48(block.timestamp + 30 days))),
            abi.encodeCall(_inbox().upgradeTo, (address(inboxImpl)))
        ];
        for (uint256 i; i < calls.length; ++i) {
            (bool ok, bytes memory err) = inboxProxy.call(calls[i]);
            assertFalse(ok);
            assertEq(
                err, abi.encodeWithSignature("Error(string)", "Ownable: caller is not the owner")
            );
        }
        _land(S, S + 6);
    }

    // F-30: a paused SignalService refuses signal proofs but still serves and saves roots.
    function test_F30_pausedSignalServiceStillServesRoots() external {
        _writeStart();
        signalService.pause();
        _land(S, S + 6); // saves the checkpoint at S + 6
        assertEq(signalService.getStateRoot(uint64(S + 6)), _stateRoot(S + 6));
        assertEq(signalService.getCheckpoint(uint48(S + 6)).stateRoot, _stateRoot(S + 6));
        vm.expectRevert(EssentialContract.INVALID_PAUSE_STATUS.selector);
        signalService.verifySignalReceived(L2_CHAIN_ID, address(1), bytes32(uint256(1)), "");
    }

    // F-34: a checkpoint saved while the SignalService names the deployer as its syncer, as in
    // DeployEtnaDevnet, outlives the upgrade that hands the role to the Inbox.
    function test_F34_deployerCheckpointOutlivesTheHandover() external {
        EtnaSignalService service = _deploySignalService(address(this)); // syncer: the deployer
        bytes32 forged = keccak256("root of no block");
        service.saveCheckpoint(
            ICheckpointStore.Checkpoint({ blockNumber: 777_777, blockHash: 0, stateRoot: forged })
        );
        service.upgradeTo(
            address(new EtnaSignalService(inboxProxy, REMOTE_SIGNAL_SERVICE, address(0), false))
        );
        ICheckpointStore.Checkpoint memory next =
            ICheckpointStore.Checkpoint({ blockNumber: 1, blockHash: 0, stateRoot: forged });
        vm.expectRevert(SignalService.SS_UNAUTHORIZED.selector);
        service.saveCheckpoint(next);
        assertEq(service.getStateRoot(777_777), forged);
    }
}
```

</details>

<details>
<summary><code>test/layer2/etna/ConsolidationPoC.t.sol</code>: F-02, F-03, F-06, F-08, F-11, F-16, F-19, F-23, F-25, F-26, F-27, F-28, F-31, F-32, F-33</summary>

```solidity
// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { EtnaStakingTestBase } from "./EtnaStakingTestBase.sol";
import { EtnaVoteKeys } from "./EtnaVoteKeys.sol";
import { RLPWriter } from "@optimism/packages/contracts-bedrock/src/libraries/rlp/RLPWriter.sol";
import { MerkleTrie } from "@optimism/packages/contracts-bedrock/src/libraries/trie/MerkleTrie.sol";
import { VmSafe } from "forge-std/src/Vm.sol";
import { EtnaStaking } from "src/layer2/etna/EtnaStaking.sol";
import { IEtnaStaking } from "src/layer2/etna/iface/IEtnaStaking.sol";
import { LibCometVote } from "src/layer2/etna/libs/LibCometVote.sol";
import { LibEtnaKeys } from "src/shared/etna/LibEtnaKeys.sol";
import { EtnaSignalService } from "src/shared/signal/EtnaSignalService.sol";
import "test/layer2/Layer2Test.sol";

/// Verification tests for the consolidated Etna audit report (L2 side).
contract ConsolidationPoCL2 is EtnaStakingTestBase {
    uint256 private constant LAST48 = type(uint48).max; // 2^48 - 1
    bytes32 private constant INCIDENT = keccak256("incident");

    function _chainIdOfGen(uint48 _gen) private pure returns (bytes memory) {
        return LibCometVote.chainId(LibCometVote.chainDomain(L1_CHAIN_ID, L2_CHAIN_ID, INBOX, _gen));
    }

    function _vote(
        uint256 _pk,
        uint48 _gen,
        uint64 _height,
        uint32 _round,
        bytes32 _hash
    )
        private
        pure
        returns (IEtnaStaking.Vote memory v_)
    {
        v_.voteType = 2;
        v_.height = _height;
        v_.round = _round;
        v_.blockHash = abi.encodePacked(_hash);
        v_.partsTotal = 1;
        v_.partsHash = abi.encodePacked(keccak256("parts"));
        v_.timestampSeconds = 1_700_000_000;
        v_ = EtnaVoteKeys.signVote(_pk, v_, _chainIdOfGen(_gen));
    }

    // F-11: at block 2^48 - 1 the exit marker equals NO_EXIT.
    function test_F11_forfeitAtSentinelHeightLeavesNoExit() external {
        uint256 id = _register(1, Alice, MIN_STAKE * 2);
        vm.roll(LAST48);
        vm.prank(STAKING_OWNER);
        staking.forfeit(id, INCIDENT, type(uint256).max);
        assertTrue(_forfeited(id));
        assertEq(staking.bondAt(id).exitHeight, NO_EXIT, "reads as no exit");
        assertFalse(staking.bondAt(id).holdsSeat);

        // FORF-4.4-21: "a forfeited bond never holds a seat again".
        vm.roll(LAST48 + 1);
        _fund(Alice, 1);
        vm.prank(Alice);
        staking.topUp(id, 1);
        assertTrue(staking.bondAt(id).holdsSeat, "forfeited bond is seated again");
    }

    function test_F11_requestExitAtSentinelHeightLeavesNoExit() external {
        uint256 id = _register(1, Alice, MIN_STAKE);
        vm.roll(LAST48);
        _requestExit(id);
        assertEq(staking.bondAt(id).exitHeight, NO_EXIT);
        vm.roll(LAST48 + WITHDRAWAL_DELAY + 10);
        vm.prank(Alice);
        vm.expectRevert(EtnaStaking.ExitNotSet.selector);
        staking.withdraw(id, Alice);
    }

    // F-11: at 2^48 and above the cast truncates instead of reverting (STOR-B-25).
    function test_F11_requestExitAbove48BitsSkipsWithdrawalDelay() external {
        uint256 id = _register(1, Alice, MIN_STAKE);
        vm.roll(LAST48 + 6);
        _requestExit(id);
        assertEq(staking.bondAt(id).exitHeight, 5, "truncated");
        uint256 before = token.balanceOf(Alice);
        vm.prank(Alice);
        staking.withdraw(id, Alice); // same block as the exit
        assertEq(token.balanceOf(Alice) - before, MIN_STAKE);
    }

    function test_F11_fullStoreEveryBlockAbove48Bits() external {
        _register(1, Alice, MIN_STAKE);
        vm.roll(LAST48 + 256);
        _blockStart(0, 0);
        uint256 height;
        uint256 total;
        (height, total,) = staking.snapshot();
        assertEq(total, MIN_STAKE);
        // The next block is not a boundary block, yet a new seat enters the snapshot at once.
        _register(2, Bob, MIN_STAKE);
        _blockStart(0, 0);
        (height, total,) = staking.snapshot();
        assertTrue(height % 128 != 0, "not a boundary block");
        assertEq(total, 2 * MIN_STAKE, "full store outside a boundary block");
    }

    // Control for the test above, at a normal height.
    function test_F11_control_noFullStoreOutsideBoundary() external {
        _register(1, Alice, MIN_STAKE);
        vm.roll(1280);
        _blockStart(0, 0);
        _register(2, Bob, MIN_STAKE);
        _blockStart(0, 0);
        (, uint256 total,) = staking.snapshot();
        assertEq(total, MIN_STAKE, "still the boundary store");
    }

    // F-06: evidence outside CometBFT's own ranges is rejected as InvalidVote.
    function test_F06_outOfRangeVotesAreRejected() external {
        _register(1, Alice, MIN_STAKE);
        uint64[3] memory heights = [uint64(0), uint64(1) << 63, uint64(10)];
        uint32[3] memory rounds = [uint32(0), 0, uint32(1) << 31];
        for (uint256 i; i < 3; ++i) {
            IEtnaStaking.Vote memory a = _vote(1, 0, heights[i], rounds[i], keccak256("a"));
            IEtnaStaking.Vote memory b = _vote(1, 0, heights[i], rounds[i], keccak256("b"));
            vm.expectRevert(LibCometVote.InvalidVote.selector);
            staking.slashDoubleSign(0, a, b);
        }
        // Control: the largest values CometBFT can sign are accepted.
        IEtnaStaking.Vote memory c =
            _vote(1, 0, (uint64(1) << 63) - 1, (uint32(1) << 31) - 1, keccak256("a"));
        IEtnaStaking.Vote memory d =
            _vote(1, 0, (uint64(1) << 63) - 1, (uint32(1) << 31) - 1, keccak256("b"));
        staking.slashDoubleSign(0, c, d);
    }

    // F-03: generation-0 evidence slashes before any onBlockStart call stored a generation.
    function test_F03_slashBeforeFirstBlockStart() external {
        uint256 id = _register(1, Alice, MIN_STAKE);
        (uint256 height,,) = staking.snapshot();
        assertEq(height, 0, "onBlockStart never ran");
        IEtnaStaking.Vote memory a = _vote(1, 0, 10, 0, keccak256("a"));
        IEtnaStaking.Vote memory b = _vote(1, 0, 10, 0, keccak256("b"));
        vm.prank(Bob);
        staking.slashDoubleSign(0, a, b);
        assertEq(staking.bondAt(id).effStake, 0);
        assertEq(token.balanceOf(Bob), MIN_STAKE * SLASH_BOUNTY_BPS / 10_000);

        // Any later generation is still rejected.
        _register(2, Carol, MIN_STAKE);
        a = _vote(2, 1, 10, 0, keccak256("a"));
        b = _vote(2, 1, 10, 0, keccak256("b"));
        vm.expectRevert(EtnaStaking.FutureGeneration.selector);
        staking.slashDoubleSign(1, a, b);
    }

    // F-02: a paused EtnaStaking changes nothing.
    function test_F02_pausedStakingStillRunsEveryEntryPoint() external {
        vm.prank(STAKING_OWNER);
        staking.pause();
        assertTrue(staking.paused());

        uint256 id = _register(1, Alice, MIN_STAKE);
        _fund(Alice, 1);
        vm.prank(Alice);
        staking.topUp(id, 1);
        _blockStart(0, 1);
        uint256 id2 = _register(2, Bob, MIN_STAKE * 2);
        vm.prank(STAKING_OWNER);
        staking.forfeit(id2, INCIDENT, type(uint256).max);
        _setMinStake(MIN_STAKE + 1);
        _requestExit(id);
        vm.roll(block.number + WITHDRAWAL_DELAY);
        vm.prank(Alice);
        staking.withdraw(id, Alice);
        staking.slashDoubleSign(
            0, _vote(2, 0, 10, 0, keccak256("a")), _vote(2, 0, 10, 0, keccak256("b"))
        );
        assertTrue(staking.paused());
    }

    // F-08: the same incident id is accepted for any bonds; nothing on chain compares it.
    function test_F08_incidentIdIsNotCheckedOrUnique() external {
        uint256 a = _register(1, Alice, MIN_STAKE);
        uint256 b = _register(2, Bob, MIN_STAKE);
        vm.startPrank(STAKING_OWNER);
        staking.forfeit(a, INCIDENT, type(uint256).max);
        vm.roll(block.number + 1_000_000);
        staking.forfeit(b, INCIDENT, type(uint256).max);
        vm.stopPrank();
        uint256 c = _register(3, Carol, MIN_STAKE);
        vm.prank(STAKING_OWNER);
        staking.forfeit(c, bytes32(0), type(uint256).max);
        assertTrue(_forfeited(a) && _forfeited(b) && _forfeited(c));
    }

    // F-19 and F-27: what a recovery from an older checkpoint, modelled by restoring its state,
    // does to a bond registered above it.
    function test_F19_F27_reissuedBondIdAndLostEvidence() external {
        _register(1, Alice, MIN_STAKE);
        uint256 checkpoint = vm.snapshotState();
        uint256 named = _register(2, Bob, MIN_STAKE);
        bytes memory authorized =
            abi.encodeCall(staking.forfeit, (named, INCIDENT, block.timestamp + 30 days));
        IEtnaStaking.Vote memory a = _vote(2, 0, 10, 0, keccak256("a"));
        IEtnaStaking.Vote memory b = _vote(2, 0, 10, 0, keccak256("b"));
        uint256 beforeSlash = vm.snapshotState();
        staking.slashDoubleSign(0, a, b);
        assertEq(staking.bondAt(named).effStake, 0, "slashed above c");
        vm.revertToState(beforeSlash);

        vm.revertToState(checkpoint); // the new chain continues from c
        vm.expectRevert(LibEtnaKeys.InvalidSignature.selector);
        staking.slashDoubleSign(0, a, b);
        assertEq(_register(3, Carol, MIN_STAKE), named, "id issued again");
        vm.prank(STAKING_OWNER);
        (bool ok,) = address(staking).call(authorized);
        assertTrue(ok);
        assertEq(staking.bondAt(named).owner, Carol, "another owner's bond is forfeited");
        assertTrue(_forfeited(named));
    }

    // F-25: a key that never signs stays in the candidate without a penalty, by exiting each bond
    // before missLimit and registering a fresh key in the freed seat.
    function test_F25_rotationAvoidsThePenalty() external {
        IEtnaStaking.Config memory config = _config();
        (config.missLimit, config.missReleaseLimit) = (130, 390);
        staking = _deploy(config);
        vm.roll(1000);
        uint256 pk = 1;
        uint256 id = _register(pk, Alice, MIN_STAKE);
        for (uint256 i; i < 400; ++i) {
            // Seat 0 is always reported absent once its bond can be counted.
            _blockStart(0, 1);
            (,, IEtnaStaking.SeatMember[] memory members) = staking.snapshot();
            if (block.number >= 1024) assertEq(members.length, 1, "always one member");
            if (staking.missCount(0) == 129) {
                _requestExit(id);
                id = _register(++pk, Alice, MIN_STAKE);
                assertEq(staking.bondAt(id).seat, 0);
                assertEq(staking.missCount(0), 0);
            }
        }
        assertEq(pk, 4, "three rotations");
        assertEq(token.balanceOf(SLASH_SINK), 0, "no penalty");
    }

    // F-26: the withdrawal delay counts blocks only, whatever time they cover.
    function test_F26_withdrawalDelayIgnoresTime() external {
        uint256 id = _register(1, Alice, MIN_STAKE);
        _requestExit(id);
        vm.roll(block.number + WITHDRAWAL_DELAY);
        vm.warp(block.timestamp + WITHDRAWAL_DELAY); // one second a block: 3.5 days
        vm.prank(Alice);
        staking.withdraw(id, Alice);
        assertEq(token.balanceOf(Alice), MIN_STAKE);
    }

    // F-23: the height that snapshot() returns moves in every block; the height of the last full
    // store is only in bits 176 to 223 of the word at T + 398.
    function test_F23_snapshotHeightIsNotTheFullStoreHeight() external {
        _register(1, Alice, MIN_STAKE);
        vm.roll(1279);
        _blockStart(0, 0); // boundary block 1280
        uint256 id = _register(2, Bob, MIN_STAKE);
        vm.prank(STAKING_OWNER);
        staking.forfeit(id, INCIDENT, type(uint256).max);
        _blockStart(0, 0);
        _blockStart(0, 0);
        (uint256 height,,) = staking.snapshot();
        uint256 word = uint256(vm.load(address(staking), bytes32(uint256(T) + 398)));
        assertEq(height, 1282);
        assertEq(uint48(word >> 176), 1280);
    }

    // F-28: raising vp_unit above minStake by an upgrade leaves seated bonds with power 0.
    function test_F28_raisedVpUnitGivesPowerZero() external {
        IEtnaStaking.Config memory config = _config();
        staking = _deploy(config, 4e9);
        _register(1, Alice, 4e9);
        config.vpUnit = 5e9;
        address newImpl = address(new EtnaStaking(config));
        vm.prank(STAKING_OWNER);
        staking.upgradeTo(newImpl);
        assertEq(staking.minStake(), 4e9, "below the new unit");
        _register(2, Bob, 4e9);
        _blockStart(0, 0);
        (,, IEtnaStaking.SeatMember[] memory members) = staking.snapshot();
        assertEq(members.length, 2);
        assertEq(members[0].power, 0);
        assertEq(members[1].power, 0);
    }

    // F-32: pointing the staking contract at a new Inbox rejects evidence from the old one and
    // keeps the stored generation.
    function test_F32_newInboxEndsOldEvidence() external {
        uint256 id = _register(1, Alice, MIN_STAKE);
        _blockStart(2, 0);
        IEtnaStaking.Vote memory a = _vote(1, 2, 10, 0, keccak256("a"));
        IEtnaStaking.Vote memory b = _vote(1, 2, 10, 0, keccak256("b"));
        IEtnaStaking.Config memory config = _config();
        config.inbox = address(0x2222);
        address newImpl = address(new EtnaStaking(config));
        vm.prank(STAKING_OWNER);
        staking.upgradeTo(newImpl);
        vm.expectRevert(LibEtnaKeys.InvalidSignature.selector);
        staking.slashDoubleSign(2, a, b);
        assertEq(_lastGeneration(), 2);
        _requestExit(id);
        vm.roll(block.number + WITHDRAWAL_DELAY);
        vm.prank(Alice);
        staking.withdraw(id, Alice);
    }

    // F-33: bondId is a topic in the three events whose layout appendix A leaves open.
    function test_F33_eventTopics() external {
        uint256 id = _register(1, Alice, MIN_STAKE * 2);
        _fund(Alice, 1);
        vm.recordLogs();
        vm.prank(Alice);
        staking.topUp(id, 1);
        vm.prank(STAKING_OWNER);
        staking.forfeit(id, INCIDENT, type(uint256).max);
        VmSafe.Log[] memory logs = vm.getRecordedLogs();
        bytes32[3] memory names = [
            keccak256("TopUpDeposited(uint256,uint256)"),
            keccak256("SeatReleased(uint256,uint8)"),
            keccak256("Forfeited(uint256,bytes32,uint256,uint256)")
        ];
        uint256[3] memory words = [uint256(1), 1, 3];
        uint256 found;
        for (uint256 i; i < logs.length; ++i) {
            for (uint256 j; j < 3; ++j) {
                if (logs[i].topics[0] != names[j]) continue;
                ++found;
                assertEq(logs[i].topics.length, 2);
                assertEq(uint256(logs[i].topics[1]), id);
                assertEq(logs[i].data.length, words[j] * 32);
            }
        }
        assertEq(found, 3);
    }
}

/// F-16: a paused L2 SignalService, with the real EtnaSignalService, Bridge and
/// DelegateController.
contract ConsolidationPoCL2Bridge is Layer2Test {
    address private constant _BEACON_ROOTS = 0x000F3df6D732807Ef1319fB7B8bB8522d0Beac02;
    address private constant _L1_SERVICE = address(0x1111);
    address private _dao = randAddress();
    address private _l1Bridge = randAddress();
    EtnaSignalService private _service;
    Bridge private _bridge;
    DelegateController private _controller;

    function setUpOnEthereum() internal override {
        register("bridge", _l1Bridge);
    }

    function setUpOnTaiko() internal override {
        address impl = address(new EtnaSignalService(address(this), _L1_SERVICE, address(0), true));
        _service = EtnaSignalService(
            address(new ERC1967Proxy(impl, abi.encodeCall(SignalService.init, (deployer))))
        );
        _bridge = deployBridge(
            address(new Bridge(address(resolver), address(_service), address(0), address(0), false))
        );
        _controller = deployDelegateController(ethereumChainId, address(_bridge), _dao);
        _service.transferOwnership(address(_controller));
        _controller.acceptOwnershipOf(address(_service));
        vm.warp(1_800_000_000);
    }

    function test_F16_pausedL2ServiceCannotBeUnpausedByTheDao() external onTaiko {
        // An unpause delivered before any pause fails and stays RETRIABLE.
        bytes memory unpause = abi.encodeCall(EssentialContract.unpause, ());
        (IBridge.Message memory early, bytes memory proof) = _daoMessage(1, unpause);
        _bridge.processMessage(early, proof);
        assertTrue(_status(early) == IBridge.Status.RETRIABLE);

        // Control: a proven DAO message executes, here the pause.
        IBridge.Message memory message;
        (message, proof) = _daoMessage(2, abi.encodeCall(EssentialContract.pause, ()));
        _bridge.processMessage(message, proof);
        assertTrue(_status(message) == IBridge.Status.DONE);
        assertTrue(_service.paused());

        // A new unpause carries the same kind of proof and is refused.
        (message, proof) = _daoMessage(3, unpause);
        vm.expectRevert(Bridge.B_SIGNAL_NOT_RECEIVED.selector);
        _bridge.processMessage(message, proof);

        // Only the message left RETRIABLE before the pause still reaches the service.
        _bridge.retryMessage(early, false);
        assertFalse(_service.paused());
        _bridge.processMessage(message, proof);
        assertTrue(_status(message) == IBridge.Status.RETRIABLE, "same proof, now accepted");
    }

    // F-31: a storage leaf shorter than 32 bytes sits inside its branch node, and the verifier
    // wants it again as its own list element.
    function test_F31_embeddedLeafNeedsItsOwnElement() external {
        // Two keys that share 31 bytes and differ in the next nibble; one-byte values.
        bytes memory key = abi.encodePacked(bytes31(0), uint8(0x10));
        bytes[] memory leaf = new bytes[](2);
        leaf[0] = RLPWriter.writeBytes(hex"30"); // odd leaf path, nibble 0
        leaf[1] = RLPWriter.writeBytes(hex"01");
        bytes memory encodedLeaf = RLPWriter.writeList(leaf);
        assertLt(encodedLeaf.length, 32);

        bytes[] memory branch = new bytes[](17);
        for (uint256 i; i < 17; ++i) {
            branch[i] = RLPWriter.writeBytes("");
        }
        (branch[1], branch[2]) = (encodedLeaf, encodedLeaf);
        bytes memory encodedBranch = RLPWriter.writeList(branch);
        bytes[] memory extension = new bytes[](2);
        extension[0] = RLPWriter.writeBytes(abi.encodePacked(uint8(0), bytes31(0)));
        extension[1] = RLPWriter.writeBytes(abi.encodePacked(keccak256(encodedBranch)));
        if (encodedBranch.length < 32) extension[1] = encodedBranch;
        bytes memory encodedExtension = RLPWriter.writeList(extension);
        bytes32 root = keccak256(encodedExtension);

        bytes[] memory proof = new bytes[](2);
        (proof[0], proof[1]) = (encodedExtension, encodedBranch);
        vm.expectRevert("MerkleTrie: ran out of proof elements");
        this.trieGet(key, proof, root);

        bytes[] memory repeated = new bytes[](3);
        (repeated[0], repeated[1], repeated[2]) = (encodedExtension, encodedBranch, encodedLeaf);
        assertEq(this.trieGet(key, repeated, root), hex"01");
    }

    function trieGet(
        bytes memory _key,
        bytes[] memory _proof,
        bytes32 _root
    )
        external
        pure
        returns (bytes memory)
    {
        return MerkleTrie.get(_key, _proof, _root);
    }

    function _status(IBridge.Message memory _message) private view returns (IBridge.Status) {
        return _bridge.messageStatus(_bridge.hashMessage(_message));
    }

    /// @dev A message of the L1 DAO controller with one action on the service, and a proof of it
    /// against the EIP-4788 root of the current block. The L1 state holds this one signal.
    function _daoMessage(
        uint64 _id,
        bytes memory _call
    )
        private
        returns (IBridge.Message memory message_, bytes memory proof_)
    {
        Controller.Action[] memory actions = new Controller.Action[](1);
        actions[0] = Controller.Action({ target: address(_service), value: 0, data: _call });
        message_.id = _id;
        message_.from = _dao;
        message_.srcChainId = ethereumChainId;
        message_.destChainId = taikoChainId;
        message_.srcOwner = _dao;
        message_.destOwner = address(this);
        message_.to = address(_controller);
        message_.data = abi.encodeCall(
            DelegateController.onMessageInvocation,
            (abi.encodePacked(uint64(0), abi.encode(actions)))
        );
        bytes32 signal = _bridge.hashMessage(message_);
        bytes32 slot = _service.getSignalSlot(ethereumChainId, _l1Bridge, signal);

        (bytes32 storageRoot, bytes memory storageLeaf) =
            _trie(keccak256(abi.encode(slot)), RLPWriter.writeUint(uint256(signal)));
        bytes[] memory fields = new bytes[](4);
        (fields[0], fields[1]) = (RLPWriter.writeUint(1), RLPWriter.writeUint(0));
        fields[2] = RLPWriter.writeBytes(abi.encodePacked(storageRoot));
        fields[3] = RLPWriter.writeBytes(abi.encodePacked(keccak256("code")));
        (bytes32 stateRoot, bytes memory accountLeaf) =
            _trie(keccak256(abi.encodePacked(_L1_SERVICE)), RLPWriter.writeList(fields));

        vm.warp(block.timestamp + 4);
        vm.mockCall(_BEACON_ROOTS, abi.encode(block.timestamp), abi.encode(stateRoot));
        ISignalService.HopProof[] memory hops = new ISignalService.HopProof[](1);
        (hops[0].blockId, hops[0].rootHash) = (uint64(block.timestamp), stateRoot);
        (hops[0].accountProof, hops[0].storageProof) = (new bytes[](1), new bytes[](1));
        (hops[0].accountProof[0], hops[0].storageProof[0]) = (accountLeaf, storageLeaf);
        proof_ = abi.encode(hops);
    }

    function _trie(
        bytes32 _hashedKey,
        bytes memory _value
    )
        private
        pure
        returns (bytes32 root_, bytes memory leaf_)
    {
        bytes[] memory node = new bytes[](2);
        node[0] = RLPWriter.writeBytes(abi.encodePacked(hex"20", _hashedKey));
        node[1] = RLPWriter.writeBytes(_value);
        leaf_ = RLPWriter.writeList(node);
        root_ = keccak256(leaf_);
    }
}
```

</details>
