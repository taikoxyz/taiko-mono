# Etna contracts: consolidated audit report

## 1. Result

Seven models audited the Etna contracts of `taikoxyz/taiko-mono` with the same prompt, at commit [`15158315`](https://github.com/taikoxyz/taiko-mono/tree/15158315ed5e48bf942ea5f18c4f702fe68eb383). Together they raised 21 items. After merging duplicates these are 14 distinct findings, plus one group of wording errors that the auditors noted without raising. This report checks each of the 15 against the specification and the code, and gives each a priority, a category, a status and a proposed change. It changes no code and no specification: every finding is marked **Needs fix** with the files concerned, and the fixes are left to later work.

- **No launch blocker was found.** On a chain deployed as `contracts/layer1/etna/README.md` describes, and under the trust model of the specification, none of the 15 lets anyone take or lock funds, forge a checkpoint, or stop landing, recovery, exit or withdrawal.
- **Only one finding is a code defect** (F-11), and it needs an L2 height of 2^48 − 1, about 35.7 million years away at 4 s blocks. The other 14 are gaps, contradictions or wrong text in the specification and its supporting files.
- **Three findings should be settled before launch** (F-01 to F-03). F-01 concerns a deployment step that happens once, F-02 can mislead operators during an incident, and F-03 decides whether stake can be slashed before launch.
- **All 15 are still open on `main`** at `74deb434` (2026-12-29). The Etna contract sources there are identical to the audited commit, and the tests of this report give the same results.
- **This is not a security clearance.** Section 7 lists what no auditor tested, above all real proof verification and gas under the Amsterdam rules.

The original reports sit next to this file ([section 8](#8-the-seven-source-reports)). You do not need them to act on a finding.

### Findings by priority

| ID                                                                                              | Finding                                                                            | Priority | Category               | Verification                              | Status                                                                    |
| ----------------------------------------------------------------------------------------------- | ---------------------------------------------------------------------------------- | -------- | ---------------------- | ----------------------------------------- | ------------------------------------------------------------------------- |
| [F-01](#f-01-the-readiness-gate-does-not-check-how-the-etnainbox-proxy-was-deployed)            | The readiness gate does not check how the `EtnaInbox` proxy was deployed           | P1       | Spec gap               | Confirmed by test                         | **Needs fix** in `SPEC.md`, `SWITCH.md`                                   |
| [F-02](#f-02-pausing-etnainbox-or-etnastaking-stops-nothing-and-no-rule-says-so)                | Pausing `EtnaInbox` or `EtnaStaking` stops nothing, and no rule says so            | P1       | Spec gap               | Confirmed by test                         | **Needs fix** in `SPEC.md`, contracts README, `incident_response_plan.md` |
| [F-03](#f-03-no-rule-says-which-evidence-generation-is-valid-before-the-first-block-start-call) | No rule says which evidence generation is valid before the first block-start call  | P1       | Spec gap               | Confirmed by test                         | **Needs fix** in `SPEC.md`, vectors, `SWITCH.md`, `ACCEPTANCE.md`, tests  |
| [F-04](#f-04-vector-6e-demands-an-unzen-check-in-land-that-other-rules-forbid)                  | Vector 6.e demands an Unzen check in `land` that other rules forbid                | P2       | Doc or vector mismatch | Confirmed by reading and an existing test | **Needs fix** in `rules/vectors/6.1.md`                                   |
| [F-05](#f-05-appendix-b-does-not-say-where-slot-257-and-258-records-live)                       | Appendix B does not say where slot 257 and 258 records live                        | P2       | Spec gap               | Confirmed by test                         | **Needs fix** in `SPEC.md`                                                |
| [F-06](#f-06-the-valid-range-of-a-votes-height-and-round-is-not-specified)                      | The valid range of a vote's height and round is not specified                      | P2       | Spec gap               | Confirmed by test; one sub-claim refuted  | **Needs fix** in `SPEC.md`, vectors                                       |
| [F-07](#f-07-recover-does-not-check-the-dao-authorization-its-rules-describe)                   | `recover` does not check the DAO authorization its rules describe                  | P2       | Spec gap               | Confirmed by test                         | **Needs fix** in `SPEC.md`                                                |
| [F-08](#f-08-forfeit-does-not-check-the-published-attribution-and-incidentid-is-not-unique)     | `forfeit` does not check the published attribution, and `incidentId` is not unique | P2       | Spec gap               | Confirmed by test                         | **Needs fix** in `SPEC.md`                                                |
| [F-09](#f-09-slot-261-is-in-use-but-missing-from-appendix-b)                                    | Slot 261 is in use but missing from Appendix B                                     | P2       | Spec gap               | Confirmed by test                         | **Needs fix** in `SPEC.md`                                                |
| [F-10](#f-10-a-start-written-too-low-leaves-higher-unzen-checkpoints-usable)                    | A start written too low leaves higher Unzen checkpoints usable                     | P2       | Spec gap               | Confirmed by test                         | **Needs fix** in `SPEC.md`, `SWITCH.md`                                   |
| [F-11](#f-11-etnastaking-mishandles-l2-heights-from-248--1)                                     | `EtnaStaking` mishandles L2 heights from 2^48 − 1                                  | P3       | Code                   | Confirmed by test                         | **Needs fix** in `EtnaStaking.sol`                                        |
| [F-12](#f-12-the-rules-disagree-on-the-largest-l2-height)                                       | The rules disagree on the largest L2 height                                        | P3       | Spec contradiction     | Confirmed by test                         | **Needs fix** in `SPEC.md`, vectors                                       |
| [F-13](#f-13-start-10-11-allows-l1_0--0-which-reads-as-no-start)                                | START-10-11 allows `L1_0 = 0`, which reads as "no start"                           | P3       | Spec contradiction     | Confirmed by test                         | **Needs fix** in `SPEC.md`, vectors                                       |
| [F-14](#f-14-the-index-row-of-param-11-12-admits-a-forfeiture-rate-of-0)                        | The INDEX row of PARAM-11-12 admits a forfeiture rate of 0                         | P3       | Doc or vector mismatch | Confirmed by reading and an existing test | **Needs fix** in `rules/INDEX.md`                                         |
| [F-15](#f-15-three-wording-errors-in-supporting-documents)                                      | Three wording errors in supporting documents                                       | P3       | Doc or vector mismatch | Confirmed by reading                      | **Needs fix** in `rules/vectors/8.3.md`, `ACCEPTANCE.md`, `ANCHORLESS.md` |

### Priorities

| Priority                 | Meaning                                                                                                                                              | Count |
| ------------------------ | ---------------------------------------------------------------------------------------------------------------------------------------------------- | ----- |
| P0, launch blocker       | Loss, theft or lock of funds, a forged checkpoint, or broken landing, recovery, exit or withdrawal, reachable under the trust model                  | 0     |
| P1, settle before launch | Not exploitable, but the answer is fixed into deployed bytecode or a one-time deployment step, or can mislead operators during an incident           | 3     |
| P2, should fix           | The text leaves two readings or contradicts itself. The code behaves sensibly, but a second implementation, a test suite or a runbook could go wrong | 7     |
| P3, cleanup              | Unreachable in practice, or a wording error with no effect on behaviour                                                                              | 5     |

### Priority and category

|     | Code | Spec contradiction | Spec gap                           | Doc or vector mismatch |
| --- | ---- | ------------------ | ---------------------------------- | ---------------------- |
| P1  | –    | –                  | F-01, F-02, F-03                   | –                      |
| P2  | –    | –                  | F-05, F-06, F-07, F-08, F-09, F-10 | F-04                   |
| P3  | F-11 | F-12, F-13         | –                                  | F-14, F-15             |

## 2. Suggested order of work

Only the specification owner decides specification questions. The changes in this report are proposals.

1. **Decide before the implementations are frozen: F-02, F-03, F-06, F-11.** The recommended answers to F-02, F-03 and F-06 keep today's code, so F-11 is the only proposed contract change. A different decision on any of them would change the bytecode of `EtnaStaking`. Clients and guests build in its implementation address (PARAM-11-12a), so a later change means a new client and guest release.
2. **In the switch procedure: F-01, F-10.** Add the deployment check to the readiness gate, and add the repair rule for a wrong start to the failure table of `SWITCH.md`.
3. **In one specification change: F-04, F-05, F-07, F-08, F-09, F-12 to F-15**, together with the text for F-02, F-03 and F-06. Update the vectors and the INDEX in the same change, delete the review questions it closes, and run `python3 packages/protocol/docs/etna/rules/tools/check.py`.

## 3. How the findings were checked

**Reading.** I read `EtnaInbox`, `EtnaStaking`, `LibCometVote` and `EtnaSignalService` in full at the audited commit, and compared every quoted rule, vector and code line in the findings with its source.

**Tests.** I wrote 18 Foundry tests for this report. All 18 pass at the audited commit, which means each one shows the behaviour described here. [Appendix A](#appendix-a-verification-tests) has the source and the commands. No test touches a live network.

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

**Current `main`.** I compared the audited commit with `74deb434`. `contracts/layer1/etna`, `contracts/layer2/etna`, `contracts/shared/etna` and `contracts/shared/signal` have no difference. Every rule, vector and document line that a finding rests on still says the same, though some line numbers moved. The 18 tests also pass there.

**Conventions.** Paths are relative to `packages/protocol` unless they start with another top-level directory. Line numbers are those of the audited commit; where `main` differs, both are given. "Existing question" refers to `docs/etna/rules/review/`. U is the unsettled-block limit, S the Etna start height, `L1_0` the L1 block of the start write.

## 4. Findings

### P1: settle before launch

#### F-01: The readiness gate does not check how the `EtnaInbox` proxy was deployed

|                    |                                                                                                                   |
| ------------------ | ----------------------------------------------------------------------------------------------------------------- |
| Priority, category | P1, spec gap                                                                                                      |
| Status             | **Needs fix** in `SPEC.md`, `SWITCH.md`                                                                           |
| Raised by          | DeepSeek B-02. Muse dismissed the takeover, because the deployment script leaves no window                        |
| Existing question  | Q10-1 (the proxy's owner at deployment)                                                                           |
| Verification       | Confirmed by test: `test_F01_bareProxyCanBeTakenOver`, `test_F01_ownerAndImplementationChecksMissPoisonedStorage` |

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

|                    |                                                                                                                     |
| ------------------ | ------------------------------------------------------------------------------------------------------------------- |
| Priority, category | P1, spec gap                                                                                                        |
| Status             | **Needs fix** in `SPEC.md`, contracts README, `incident_response_plan.md`                                           |
| Raised by          | Muse B-01, DeepSeek B-01, Opus B-02. Gemini and Grok dismissed it as intended                                       |
| Existing question  | Q1-1, which does not mention `EtnaStaking`                                                                          |
| Verification       | Confirmed by test: `test_F02_pausedInboxStillRunsEveryEntryPoint`, `test_F02_pausedStakingStillRunsEveryEntryPoint` |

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

|                    |                                                                           |
| ------------------ | ------------------------------------------------------------------------- |
| Priority, category | P1, spec gap                                                              |
| Status             | **Needs fix** in `SPEC.md`, vectors, `SWITCH.md`, `ACCEPTANCE.md`, tests  |
| Raised by          | Opus B-01. DeepSeek dismissed it: 0 is the only bound that fits the rules |
| Existing question  | None                                                                      |
| Verification       | Confirmed by test: `test_F03_slashBeforeFirstBlockStart`                  |

**What the text says.** STAKE-4.1-32 (`SPEC.md:167`): "The generation must not exceed the generation that `onBlockStart` last stored". START-10-1 lets stakers register on a switching network before the fork, when `onBlockStart` has never run. LIMIT-12-29 describes the matching state after a recovery, where evidence of the new generation is rejected until the call first succeeds. No text covers generation 0.

**What the code does.** The stored value defaults to 0, so `require(_generation <= $.lastGeneration)` (`contracts/layer2/etna/EtnaStaking.sol:279`) accepts generation 0. In the test, a bond loses its whole stake and the reporter receives the bounty before any block-start call. Generation 1 is rejected.

**Who is exposed.** Only the holder of a registered key who really signed two conflicting votes under this deployment's chain id. That id binds both chain ids, the Inbox proxy and the generation. A rehearsal on a fork of mainnet keeps all four, so votes signed there with production keys are valid evidence on the real chain.

**Settling the disagreement.** DeepSeek is right that accepting generation 0 is the sensible behaviour: it is never a future generation, and rejecting it would let evidence go unpunished if early block-start calls fail. Opus is right that the rule refers to a value that does not exist yet, and the answer decides whether stake can be slashed before launch.

**Proposed change.** Keep the code and state the rule in STAKE-4.1-32: "Before `onBlockStart` first succeeds, the stored generation is 0: evidence of generation 0 is admissible and evidence of any later generation is rejected." Add one accept and one reject vector for that state. Add to the rehearsal instructions in `SWITCH.md` and `ACCEPTANCE.md` that production consensus keys never sign on a fork that keeps the chain ids and the Inbox address.

**Done when** the rule, both vectors and a repository test cover this state. Existing tests already slash under generation 0 without a block-start call (for example `EtnaStakingSlash.t.sol:85`), but none states that as the rule under test.

### P2: should fix

#### F-04: Vector 6.e demands an Unzen check in `land` that other rules forbid

|                    |                                                                                                                        |
| ------------------ | ---------------------------------------------------------------------------------------------------------------------- |
| Priority, category | P2, doc or vector mismatch                                                                                             |
| Status             | **Needs fix** in `rules/vectors/6.1.md`                                                                                |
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

|                    |                                                       |
| ------------------ | ----------------------------------------------------- |
| Priority, category | P2, spec gap                                          |
| Status             | **Needs fix** in `SPEC.md`                            |
| Raised by          | Grok B-01, Muse B-04                                  |
| Existing question  | Q-B-1                                                 |
| Verification       | Confirmed by test: `test_F05_elementSlotsOf257And258` |

**What the text says.** STOR-B-9 and STOR-B-13 (`SPEC.md:980-981`, `main` :945-946) call slot 257 a "landing mapping, lastHeight → three words" and give slot 258 "five consecutive words from the mapping base keyed by generation". They never say how to compute the base from the key. For the staking contract, STOR-B-21 does give the formula of its key-to-seat mapping.

**Why it matters.** Nodes and guests must read these records from storage proofs. An independent implementation that guesses another derivation finds zeros and refuses a valid chain. It fails closed, so no forged checkpoint is accepted. Today's implementations agree: the contract, `mapping_slots` in `testdata/etna_vectors/generate.py` and `mapping_words` in `packages/taiko-client-rs/crates/abci/src/l1/layout.rs:33-39` (`main`) use the same formula. Only the normative text lacks it.

**Proposed change.** Add to Appendix B: "Slots 257 and 258 are Solidity mappings with uint256 keys. Word i of the record of height h is at `keccak256(abi.encode(h, 257)) + i`, for i from 0 to 2. Word i of the record of generation g is at `keccak256(abi.encode(g, 258)) + i`, for i from 0 to 4."

**Done when** the formula is in `SPEC.md` and Q-B-1 is closed. The shared vectors already cover it.

#### F-06: The valid range of a vote's height and round is not specified

|                    |                                                                                                          |
| ------------------ | -------------------------------------------------------------------------------------------------------- |
| Priority, category | P2, spec gap                                                                                             |
| Status             | **Needs fix** in `SPEC.md`, vectors                                                                      |
| Raised by          | Fable B-02, DeepSeek B-04. Opus dismissed it                                                             |
| Existing question  | None                                                                                                     |
| Verification       | Confirmed by test: `test_F06_outOfRangeVotesAreRejected`. DeepSeek's claim about `partsTotal` is refuted |

**What the text says.** STAKE-4.1-31 and -32 (`SPEC.md:162`, `:167`) list the fields of a vote and what makes two votes conflict. They give no range for height or round. ENC-A-45 says "with no range check", in the comment on the timestamp's seconds and nanoseconds.

**What the code does.** `LibCometVote.checkRanges` (`contracts/layer2/etna/libs/LibCometVote.sol:59-68`) reverts with `InvalidVote` for height 0, a height from 2^63 or a round from 2^31. `contracts/layer1/etna/README.md` does not record this choice.

**Checked against CometBFT.** In v0.40.1, `Vote.ValidateBasic` rejects a height of 0 or below and a negative round. The contract accepts the same range as CometBFT. The rejected votes can never be part of consensus, so refusing them as evidence costs no safety.

**The refuted part.** DeepSeek also claimed that a `partsTotal` from 2^31 is encoded wrongly, because the grammar would sign-extend it as an int32. CometBFT v0.40.1 declares that field `uint32` in `types.proto`, `canonical.proto` and `PartSetHeader`, so a plain varint is correct. The shared vector `max_values`, signed by CometBFT itself, uses 4,294,967,295 and passes.

**Proposed change.** Keep the code. Add to STAKE-4.1-31: "A vote with a height of 0 or at least 2^63, or a round of at least 2^31, is rejected, as stock CometBFT rejects it." In ENC-A-45, limit "with no range check" to seconds and nanos. Add boundary vectors: heights 0, 1, 2^63 − 1 and 2^63; rounds 2^31 − 1 and 2^31.

**Done when** the range is in STAKE-4.1-31 with boundary vectors.

#### F-07: `recover` does not check the DAO authorization its rules describe

|                    |                                                                  |
| ------------------ | ---------------------------------------------------------------- |
| Priority, category | P2, spec gap                                                     |
| Status             | **Needs fix** in `SPEC.md`                                       |
| Raised by          | Muse B-02                                                        |
| Existing question  | Q8.3-1, Q8.3-2                                                   |
| Verification       | Confirmed by test: `test_F07_recoverBindsNothingButCurrentState` |

**What the text says.** RECOV-8.3-4 (`SPEC.md:507`): "validUntil is an absolute L1 Unix timestamp in seconds fixed at authorization." RECOV-8.3-9 (`:508`): `invalidateRecoveryNonce` requires "a match and increment to invalidate all unexecuted authorizations with that nonce."

**What the code does.** The Inbox stores no authorization, only the nonce (RECOV-8.3-5 says so). `recover` compares the checkpoint, the nonce and the deadline with current state (`contracts/layer1/etna/impl/EtnaInbox.sol:507-522`). In the test the owner recovers with a deadline of 2^256 − 1, and invalidates two nonces in a row with nothing pending.

**Why it matters.** This is sound, because only the DAO can call either function. But a reader can take "fixed at authorization" for an on-chain guarantee, and monitoring can take `RecoveryNonceInvalidated` as proof that something was cancelled.

**Proposed change.** Add to RECOV-8.3-5: "The Inbox checks these values only against its state at execution. That they equal what the DAO authorized is a duty of the governance process: the authorization is the calldata of the DAO proposal." Add to RECOV-8.3-9: "A matching nonce is enough. The call also succeeds when no authorization is pending, and it emits `RecoveryNonceInvalidated`."

**Done when** Q8.3-1 and Q8.3-2 are closed. No code change.

#### F-08: `forfeit` does not check the published attribution, and `incidentId` is not unique

|                    |                                                              |
| ------------------ | ------------------------------------------------------------ |
| Priority, category | P2, spec gap                                                 |
| Status             | **Needs fix** in `SPEC.md`                                   |
| Raised by          | Muse B-03                                                    |
| Existing question  | Q4.4-2, Q4.4-3                                               |
| Verification       | Confirmed by test: `test_F08_incidentIdIsNotCheckedOrUnique` |

**What the text says.** FORF-4.4-3 (`SPEC.md:223`): "The DAO authorization binds the deployment, full call parameters and published attribution. incidentId identifies that attribution".

**What the code does.** `forfeit(bondId, incidentId, validUntil)` only puts `incidentId` in the `Forfeited` event (`contracts/layer2/etna/EtnaStaking.sol:297-323`). In the test the owner uses one id for two bonds a million blocks apart, and an id of zero for a third.

**Why it matters.** Forfeiture takes a staker's principal on the DAO's word. The link between the call and its public justification is a process duty, and the text reads as if the contract enforced it. An indexer that uses `incidentId` as a key can merge unrelated incidents.

**Proposed change.** Reword FORF-4.4-3: "The contract checks none of these bindings. The DAO's execution path is responsible for them, and the DAO publishes the attribution before the proposal executes. `incidentId` is a label chosen by the DAO, and the contract does not check that it is nonzero or unique." If the DAO wants a verifiable link, define `incidentId` as the keccak256 hash of the published attribution document. That needs no contract change.

**Done when** Q4.4-2 and Q4.4-3 are closed.

#### F-09: Slot 261 is in use but missing from Appendix B

|                    |                                                                 |
| ------------------ | --------------------------------------------------------------- |
| Priority, category | P2, spec gap                                                    |
| Status             | **Needs fix** in `SPEC.md`                                      |
| Raised by          | Muse B-05. Fable and GPT treated it as a recorded README choice |
| Existing question  | Q-B-2                                                           |
| Verification       | Confirmed by test: `test_F09_slot261HoldsTheFallbackKeyList`    |

**What the text says.** The storage table of Appendix B assigns Inbox slots 251 to 260. Nothing states what slots from 261 on hold, or whether they are free.

**What the code does.** Slot 261 holds the length of the fallback key array, with two words per key from `keccak256(261)`. Slots 262 to 300 are the storage gap (`contracts/layer1/etna/impl/EtnaInbox.sol:144-146`). The contracts README records the array, which is why two auditors saw no gap.

**Why it matters.** An upgrade author who works from the normative table can place a new variable in slot 261 and corrupt the key list that signs when the candidate is not usable. The generated layout file would show it, but the specification would not.

**Proposed change.** Add two rows to the table: "261: fallback key array. The length is here, and key i is at `keccak256(261) + 2i` (ckPrefix) and `+ 2i + 1` (ckX). No witness proves it; readers accept a list only by its hash in slot 255." and "262 to 300: reserved, zero, read by no node or guest."

**Done when** Q-B-2 is closed.

#### F-10: A start written too low leaves higher Unzen checkpoints usable

|                    |                                                                          |
| ------------------ | ------------------------------------------------------------------------ |
| Priority, category | P2, spec gap                                                             |
| Status             | **Needs fix** in `SPEC.md`, `SWITCH.md`                                  |
| Raised by          | DeepSeek B-03. Muse dismissed it as covered by LAND-6.1-8a               |
| Existing question  | None. Q10-7 is related: it asks for a lower bound on landing checkpoints |
| Verification       | Confirmed by test: `test_F10_lowStartLeavesHigherUnzenCheckpoints`       |

**What the text says.** COMP-2-7 (`SPEC.md:34`): the L1 `SignalService` "also holds the checkpoints the Unzen Inbox wrote at or below S". LAND-6.1-8a accepts that the multisig can write a wrong S once: Etna then halts, and `setEtnaGenesis` cannot correct it. `SWITCH.md:106` says to escalate to the DAO.

**What the code does.** In the test the Unzen tip is S and the multisig writes S − 1. The start is recorded at S − 1, and the checkpoint at S, above the recorded start, stays readable. Existing test `EtnaInboxSwitch.t.sol:263` covers the write but not the leftover checkpoint.

**Settling the disagreement.** Muse is right that the halt is specified. What the text leaves open is the repair. The leftover root is a genuine Unzen root, so it is harmless while the chain is repaired to the true tip. If a repair continued from the lower height instead, L2 would lose the blocks above it while L1 still accepted withdrawals sent in them. That conclusion comes from reading the code, not from a test.

**Proposed change.**

- `SWITCH.md` section 7: "The repair upgrade must record the true Unzen tip as the start. It must never continue from a lower height, because L1 still holds checkpoints of the blocks above it."
- COMP-2-7: replace "at or below S" with "up to the Unzen tip, which is S unless the start write named another height (LAND-6.1-8a)".

**Done when** the failure table states the repair rule. No contract change is needed: the multisig is trusted for this value.

### P3: cleanup

#### F-11: `EtnaStaking` mishandles L2 heights from 2^48 − 1

|                    |                                                                   |
| ------------------ | ----------------------------------------------------------------- |
| Priority, category | P3, code                                                          |
| Status             | **Needs fix** in `EtnaStaking.sol`                                |
| Raised by          | Gemini A-01, rated Low. DeepSeek dismissed it as unreachable      |
| Existing question  | None                                                              |
| Verification       | Confirmed by test: five `test_F11_*` tests, one of them a control |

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

|                    |                                                    |
| ------------------ | -------------------------------------------------- |
| Priority, category | P3, spec contradiction                             |
| Status             | **Needs fix** in `SPEC.md`, vectors                |
| Raised by          | Gemini B-01                                        |
| Existing question  | None                                               |
| Verification       | Confirmed by test: `test_F12_maxStartCanNeverLand` |

**The conflict.**

- START-10-5a (`SPEC.md:554`, `main` :547) and vector 5a.d (`rules/vectors/10.md:91`) accept S = 2^48 − 1.
- LAND-6.1-10 requires a landing height below 2^48, so nothing can ever land after that start.
- STOR-B-22 uses 2^48 − 1 to mean "no exit", so a real height of 2^48 − 1 is ambiguous. Vector 22.b (`rules/vectors/B.md:172`) rejects reading it as an exit.
- CONS-3.4-6 puts no upper limit on L2 heights at all.

**Proposed change.** State one bound in Appendix B, next to STOR-B-22: "Every L2 height is below 2^48 − 1. At 4 s blocks the chain reaches it after about 35 million years." Change START-10-5a and START-10-11 to S < 2^48 − 2, so that the first Etna block, S + 1, also stays below the bound, and update vector 5a.d and the rule quoted in 11.g. Enforcing the bound in `setEtnaGenesis` is optional; `test_setEtnaGenesis_HeightBoundaries` (`EtnaInboxSwitch.t.sol:230`) would then change.

**Done when** one stated bound covers S, landings and exit heights.

#### F-13: START-10-11 allows `L1_0 = 0`, which reads as "no start"

|                    |                                                                         |
| ------------------ | ----------------------------------------------------------------------- |
| Priority, category | P3, spec contradiction                                                  |
| Status             | **Needs fix** in `SPEC.md`, vectors                                     |
| Raised by          | Gemini B-03                                                             |
| Existing question  | None                                                                    |
| Verification       | Confirmed by test: `test_F13_startWrittenAtL1BlockZeroReadsAsUnwritten` |

**The conflict.** Of `L1_0`, START-10-11 (`SPEC.md:586`, `main` :579) requires only `L1_0` < 2^48, with no lower bound. Vector 11.e (`rules/vectors/10.md:208`, `main` :202) accepts `L1_0` = 0. STOR-B-13 says the start is written "exactly when that word is nonzero", and vector 13.n (`rules/vectors/B.md:66`) rejects reading a zero as written.

**What the code does.** `_isStartWritten()` tests that word (`contracts/layer1/etna/impl/EtnaInbox.sol:697`). With the L1 block number forced to 0, the test writes the start twice and the forwarder stays open. No transaction executes in L1 block 0, so no real network reaches this.

**Proposed change.** START-10-11: "0 < `L1_0` < 2^48". Change vector 11.e to `L1_0` = 1 and add a reject vector for 0. No code change.

**Done when** the bound and the vectors exclude 0.

#### F-14: The INDEX row of PARAM-11-12 admits a forfeiture rate of 0

|                    |                                                                                   |
| ------------------ | --------------------------------------------------------------------------------- |
| Priority, category | P3, doc or vector mismatch                                                        |
| Status             | **Needs fix** in `rules/INDEX.md`                                                 |
| Raised by          | Fable B-03, Opus B-03, GPT B-01                                                   |
| Existing question  | None                                                                              |
| Verification       | Confirmed by reading, and by the existing test `EtnaStakingConstructor.t.sol:111` |

`docs/etna/rules/INDEX.md:592` (`main` :595) says "forfeitBps: 0 to 10000". PARAM-11-12 (`SPEC.md:643`, `main` :636) and FORF-4.4-7 (`:225`) say 0 < `forfeitBps` ≤ 10000, vector 12.b (`rules/vectors/11.md:225`) rejects 0, and the constructor reverts on 0 (`contracts/layer2/etna/EtnaStaking.sol:160`). Only the index is wrong.

**Proposed change.** Reword the row: "0 < forfeitBps <= 10000; proceeds to slashSink; no extra delay".

#### F-15: Three wording errors in supporting documents

|                    |                                                                                     |
| ------------------ | ----------------------------------------------------------------------------------- |
| Priority, category | P3, doc or vector mismatch                                                          |
| Status             | **Needs fix** in `rules/vectors/8.3.md`, `ACCEPTANCE.md`, `ANCHORLESS.md`           |
| Raised by          | Noted by Fable, Opus and Gemini among their dismissed items, not raised as findings |
| Existing question  | None                                                                                |
| Verification       | Confirmed by reading                                                                |

| Place                              | Error                                                                  | Correction                                                                                                                                                                                                 |
| ---------------------------------- | ---------------------------------------------------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `docs/etna/rules/vectors/8.3.md:7` | Quotes RECOV-8-39 as "Validate the list and all state before applying" | `SPEC.md:485` says "Validate all recovery conditions under 8.3 before applying this transition in one transaction."                                                                                        |
| `docs/etna/ACCEPTANCE.md:56`       | "the five-argument recover call (RECOV-8-37a)"                         | The call has four: `recover(expectedC, expectedRecoveryNonce, validUntil, rules)` (`SPEC.md:484`)                                                                                                          |
| `docs/etna/ANCHORLESS.md:82-84`    | Lists the closed-store check before the zero-root check                | The code checks the zero root first (`SignalService.sol:180`, then `EtnaSignalService.sol:63`). Both revert; only the error differs when both apply. Swap the lines, or note that the order is not binding |

## 5. Who raised what

"R" means raised, with the auditor's own item number. "D" means examined and dismissed. A blank means the report does not discuss it.

| Finding                     | Fable  | Opus   | DeepSeek | Gemini | Grok   | Muse   | GPT    |
| --------------------------- | ------ | ------ | -------- | ------ | ------ | ------ | ------ |
| F-01 proxy deployment       |        |        | R B-02   |        |        | D      |        |
| F-02 pause                  |        | R B-02 | R B-01   | D      | D      | R B-01 |        |
| F-03 evidence generation    |        | R B-01 | D        |        |        |        |        |
| F-04 vector 6.e             | R B-01 |        |          | R B-02 |        |        |        |
| F-05 record slots           |        |        |          |        | R B-01 | R B-04 |        |
| F-06 vote range             | R B-02 | D      | R B-04   |        |        |        |        |
| F-07 recovery authorization |        |        |          |        |        | R B-02 |        |
| F-08 forfeiture attribution |        |        |          |        |        | R B-03 |        |
| F-09 slot 261               | D      |        |          |        |        | R B-05 | D      |
| F-10 low start              |        |        | R B-03   |        |        | D      |        |
| F-11 height arithmetic      |        |        | D        | R A-01 |        |        |        |
| F-12 height bound           |        |        |          | R B-01 |        |        |        |
| F-13 `L1_0` = 0             |        |        |          | R B-03 |        |        |        |
| F-14 INDEX row              | R B-03 | R B-03 |          |        |        |        | R B-01 |
| F-15 wording                | D      | D      |          | D      |        |        |        |

Six of the 15 were already open review questions in full or in part: F-01, F-02, F-05, F-07, F-08 and F-09. The other nine are new.

## 6. Suspicions that were cleared

Do not reopen these without new evidence. "Rechecked" means I confirmed the reason myself; the others rest on the auditors named.

| Suspicion                                                             | Why it is not a finding                                                                                                                                                                                                                | Basis                                                                                    |
| --------------------------------------------------------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ---------------------------------------------------------------------------------------- |
| `upgradeToAndCall` is payable, against LAND-6.1-1a                    | It always delegatecalls the new implementation, which has no payable target and no `receive` or `fallback`, so a call with ETH reverts                                                                                                 | Fable, Opus, DeepSeek, Gemini, Muse; existing tests `EtnaInboxGenesis.t.sol:229`, `:304` |
| The staking constructor checks only that `withdrawalDelay` is nonzero | The contract knows neither U nor the evidence window. START-10-13 puts the bound on the deployment, and the genesis generator enforces it (`test/genesis/generate/etna.ts:173-178`). A switching network relies on the readiness check | Rechecked; see section 7                                                                 |
| `setEtnaGenesis` cannot tell that S is not the Unzen tip              | LAND-6.1-8a trusts the multisig for the height and accepts the halt                                                                                                                                                                    | Rechecked; see F-10                                                                      |
| `land` accepts a zero `lastBlockHash`                                 | LAND-6.1-10 makes the listed checks exhaustive, and the proof binds the hash                                                                                                                                                           | DeepSeek, Grok                                                                           |
| Miss counters can overflow uint16                                     | A seat is released at `missReleaseLimit` ≤ 65,535 in the same call, so a stored count stays at or below 65,534                                                                                                                         | Rechecked                                                                                |
| `decompress` returns Y = P when Y = 0                                 | No such point exists: −7 is not a cube modulo the secp256k1 prime                                                                                                                                                                      | Rechecked by computation                                                                 |
| Seats at or above `nMax` keep stale snapshot records                  | `nMax` is immutable. An upgrade that lowers it needs a migration, which the README records                                                                                                                                             | Rechecked                                                                                |
| A failing token transfer reverts the whole `onBlockStart`             | Recorded README choice; CONS-3.2-13 defines the failed call                                                                                                                                                                            | Rechecked                                                                                |
| A paused `SignalService` still stores checkpoints                     | MODEL-1-3 needs it, since `land` saves its checkpoint in the same call                                                                                                                                                                 | Rechecked by test                                                                        |
| On L2 a checkpoint id can be an L1 height or an L2 timestamp          | The two number ranges are far apart, and both sources hold authenticated L1 state roots                                                                                                                                                | Opus, Fable, Gemini, Grok                                                                |
| Sign bytes differ from stock CometBFT                                 | They match for all 29 shared vectors; Opus also matched 400 random votes                                                                                                                                                               | Shared vectors pass in the baseline; random votes: Opus                                  |
| `recover` at generation 2^48 − 1 has no stated outcome                | Checked arithmetic reverts, and reaching it takes 2^48 recoveries. Open as Q8.3-4                                                                                                                                                      | Muse                                                                                     |

## 7. What remains untested

No report and no test here covers these. Each needs its own evidence before launch.

1. **Gas of `onBlockStart` under Amsterdam rules.** The specification prices Etna blocks with Amsterdam and EIP-8037. The pinned Foundry supports only Osaka, where the worst measured case uses 7,769,731 of 40,000,000 gas. Measure it again in the real execution client.
2. **Real proofs.** Every landing test uses a verifier that accepts its proof. SGX, RISC0 and SP1 verification was not run, and verifier soundness is an assumption of the specification.
3. **`withdrawalDelay` on a switching network.** It must be at least U + 129 + the evidence window. No contract checks it. Add the formula, with the values used, to the readiness check of START-10-5d.
4. **Storage of the live L2 `SignalService`.** The implementation deployed before Etna is not in the repository, so its upgrade was checked only from the new contract's side.
5. **Everything outside the contracts.** The execution client, the CometBFT application, the guests, the DAO process and the switch rehearsal were out of scope.
6. **Changes after the audited commit.** On `main` the Unzen `Inbox.sol` has changed since: `saveForcedInclusion` now always reverts. The Etna contracts are unchanged. No auditor reviewed the new version.

**Limits of the consolidation itself.** I did not repeat the full rule-by-rule audits, so "no launch blocker" rests on the seven reports and on my reading of the contracts. All seven auditors worked from one prompt and one trust model, and can share blind spots. I ran as Claude Code, which shares a model family with two of the auditors, Fable and Opus. I judged their items by the same tests and quotes as the rest.

## 8. The seven source reports

The files are unchanged copies; only the file names were made uniform. Their "Track A" means contract findings and "Track B" means design questions. They mention attachments such as `applicability.csv` and `poc/`, which were not part of the material I received. Where a source report disagrees with this one, use this one. In particular, the `partsTotal` claim in DeepSeek's B-04 is wrong (see F-06).

| Report                                                   | Auditor ID                     | Operator | Contract rules reviewed | Track A | Track B |
| -------------------------------------------------------- | ------------------------------ | -------- | ----------------------- | ------- | ------- |
| [claude-fable-5.2-report.md](claude-fable-5.2-report.md) | claude-fable-5-2               | dantaik  | 237 of 237              | 0       | 3       |
| [claude-opus-5.6-report.md](claude-opus-5.6-report.md)   | claude-opus-5-6                | dantaik  | 261 of 261              | 0       | 3       |
| [deepseek-v4-pro-report.md](deepseek-v4-pro-report.md)   | deepseek-v4-pro                | daniel   | 239 of 239              | 0       | 4       |
| [gemini-4-neon-report.md](gemini-4-neon-report.md)       | gemini-4-neon                  | dantaik  | 245 of 245              | 1 Low   | 3       |
| [grok-4.7-report.md](grok-4.7-report.md)                 | grok-4.7                       | dantaik  | 221 of 221              | 0       | 1       |
| [muse-wonder-report.md](muse-wonder-report.md)           | Muse Wonder (meta/muse-wonder) | daniel   | 231 of 231              | 0       | 5       |
| [gpt-6-report.md](gpt-6-report.md)                       | GPT-6                          | dantaik  | **83 of 260**           | 0       | 1       |

The totals differ because each auditor decided for itself which of the 544 rules bind a contract. The GPT report is partial and excludes adversarial analysis, so its silence on a finding means little. All seven report the same green baseline of 360 tests.

## Appendix A: verification tests

Each test passes on today's code, so it shows the behaviour a finding describes. When a finding is fixed, its test has to change or go. The `F-nn` in a test's name is the finding it belongs to.

Run them from `packages/protocol` with the pinned Foundry 1.4.2, after saving the two files at the paths given:

```bash
FOUNDRY_PROFILE=layer1 forge test --match-path test/layer1/etna/ConsolidationPoC.t.sol
```

```bash
FOUNDRY_PROFILE=layer2 forge test --match-path test/layer2/etna/ConsolidationPoC.t.sol
```

Result at `15158315` and at `74deb434`: 9 passed and 0 failed in each file.

<details>
<summary><code>test/layer1/etna/ConsolidationPoC.t.sol</code>: F-01, F-02, F-05, F-07, F-09, F-10, F-12, F-13</summary>

```solidity
// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { EtnaInboxSwitchTestBase } from "./EtnaInboxSwitchTestBase.sol";
import { ERC1967Proxy } from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import { IEtnaInbox } from "src/layer1/etna/iface/IEtnaInbox.sol";
import { EtnaInbox } from "src/layer1/etna/impl/EtnaInbox.sol";
import { EssentialContract } from "src/shared/common/EssentialContract.sol";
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
}
```

</details>

<details>
<summary><code>test/layer2/etna/ConsolidationPoC.t.sol</code>: F-02, F-03, F-06, F-08, F-11</summary>

```solidity
// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { EtnaStakingTestBase } from "./EtnaStakingTestBase.sol";
import { EtnaVoteKeys } from "./EtnaVoteKeys.sol";
import { EtnaStaking } from "src/layer2/etna/EtnaStaking.sol";
import { IEtnaStaking } from "src/layer2/etna/iface/IEtnaStaking.sol";
import { LibCometVote } from "src/layer2/etna/libs/LibCometVote.sol";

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
        // `_blockStart` first rolls one block, so this call runs at 2^48 + 257, which is not a
        // boundary block. A new seat enters the snapshot all the same.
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
}
```

</details>
