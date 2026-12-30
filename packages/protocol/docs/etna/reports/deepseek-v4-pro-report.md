# Etna contract audit report

## 1. Summary

- **AUDITOR_ID:** deepseek-v4-pro
- **OPERATOR:** daniel
- **Date:** 2026-12-28 (Asia/Singapore)
- **SHA:** 15158315ed5e48bf942ea5f18c4f702fe68eb383 (HEAD throughout; no commit after the SHA was consulted)
- **Tools:** git 2.54.0 (Apple Git-157), pnpm 12.21.0 (matches `packageManager`), node v26.14.0, forge 1.4.2 (commit 828441d243f552f82c5a89bdc818e52bdd57b26b, maxperf, 2025-10-18), solc 0.8.30 (bundled, per foundry.toml), Python 3.15.3

**Verdict: No contract issue confirmed.** Track A: 0 findings at any severity. Track B: 4 design questions (B-01 to B-04, no severity assigned).

The audit was split across eight sub-auditors (one per topic), each tracing its C rules end to end
against the contracts at the SHA, re-checking the accept/reject vectors and the existing tests, and
adding new untracked Foundry probes; the lead independently read every in-scope contract in full and
verified the merged applicability table against INDEX.md. No rule row disagrees with the code in a way
that survives refutation under the trust model (SPEC.md section 1 and 8.1).

## 2. Scope

`git grep -il etna -- contracts` (from packages/protocol) returns 11 files:
contracts/layer1/core/iface/IInbox.sol, contracts/layer1/etna/README.md,
contracts/layer1/etna/iface/IEtnaInbox.sol, contracts/layer1/etna/impl/EtnaInbox.sol,
contracts/layer2/etna/EtnaStaking.sol, contracts/layer2/etna/iface/IEtnaStaking.sol,
contracts/layer2/etna/libs/LibCometVote.sol, contracts/shared/etna/LibEtnaKeys.sol,
contracts/shared/signal/EtnaSignalService.sol, contracts/shared/signal/ICheckpointStore.sol,
contracts/shared/signal/ISignalService.sol.

The files the prompt lists that the grep does not match are reached through imports of these and were
reviewed the same way, exactly as section 2 anticipates: EtnaInbox_Layout.sol, EtnaStaking_Layout.sol,
SignalService.sol, SignalService_Layout.sol, SignalServiceForkRouter_Layout.sol,
contracts/layer1/core/impl/Inbox.sol (the handoff side: the propose cutoff, the checkpoint `prove` saves
through the EtnaInbox, and getCoreState). Contracts audited in full: EtnaInbox.sol (738 lines),
EtnaStaking.sol (706), LibEtnaKeys.sol (121), LibCometVote.sol (214), EtnaSignalService.sol (119),
SignalService.sol (326), the four layout files, and the cited ranges of the Unzen Inbox and its interface.
Deployment scripts and script/layer2/build_etna_genesis.py were consulted only where they decide a
contract's initial state. No difference from the section 2 contract list to report.

## 3. Commands and results

All commands run from packages/protocol unless stated. No blockers; every command exited 0.

| # | Command | Result |
| --- | --- | --- |
| 1 | `pnpm install` (repo root) | exit 0; "Already up to date" (17 ms, pnpm 12.21.0) |
| 2 | `python3 docs/etna/rules/tools/check.py` | exit 0; markers (589), index (589 live, 164 retired), assets, links — **ALL CHECKS PASSED** |
| 3 | `FOUNDRY_PROFILE=layer1 forge test --match-path 'test/layer1/etna/**/*.t.sol'` | exit 0; **135 passed, 0 failed** (13 suites) |
| 4 | `FOUNDRY_PROFILE=layer2 forge test --match-path 'test/layer2/etna/**/*.t.sol'` | exit 0; **170 passed, 0 failed** (31 suites) |
| 5 | `FOUNDRY_PROFILE=layer2 forge test --match-path 'test/layer2/core/EtnaGenesis.t.sol'` | exit 0; **2 passed, 0 failed** |
| 6 | `FOUNDRY_PROFILE=shared forge test --match-path 'test/shared/etna/**/*.t.sol'` | exit 0; **21 passed, 0 failed** |
| 7 | `FOUNDRY_PROFILE=shared forge test --match-path 'test/shared/signal/**/*.t.sol'` | exit 0; **32 passed, 0 failed** |

Baseline total: 360 tests, 0 failed. The eight topic auditors re-ran their suites from unique --out
directories and added 66 new untracked audit tests, all passing at the SHA:
AuditT1_EthEntryPoints 4, AuditT2_Recovery 7, AuditT3_Startup 13, AuditT4_EtnaStaking 7,
AuditT5_BlockStart 17, AuditT6_SlashForfeit 12, AuditT7_SignalService 9 (t5 additionally measured the
STAKE-4.2-8 worst case at 6,368,731 gas, far under the 40,000,000 frame). Combined runs:
layer1/etna 159/159, layer2/etna 189/189 (before t5's file was added: 177/177 with t4's), shared/signal 32/32,
layer1/core inbox 113/113 — no failures.

## 4. Coverage

Applicable = C rules touching the topic; reviewed = traced end to end with vectors and tests. E rules
(11: the excluded switch proposals/rehearsals and the future rollback-upgrade rows) are excluded,
as are retired/limitation/assumption rows, which the applicability table does not contain.

| Topic | Applicable rules (C) | Reviewed | ANCHORLESS statements | Reviewed |
| --- | --- | --- | --- | --- |
| 1. Landing and settlement | 47 | 47 | — | — |
| 2. Recovery and governance | 45 | 45 | — | — |
| 3. Startup and switch | 31 | 31 | — | — |
| 4. Staking lifecycle | 64 | 64 | — | — |
| 5. Block start and committee | 34 | 34 | — | — |
| 6. Slashing and forfeiture | 41 | 41 | — | — |
| 7. Anchorless SignalService | 5 | 5 | 41 | 41 |
| Shared (SPEC 1, 2, 11, App. A/B) | 74 | 74 | — | — |
| **Overall** | **239** (unique rules) | **239** | 41 | 41 |

A rule touching several topics counts in each and once overall. The full disposition of all 544 rule
rows (239 C / 294 X / 11 E; every X row names the component) is in applicability.csv.

What limits a conclusion: (1) X rows were dispositioned from the SPEC text without node/EL/guest code,
which lives outside this repository; (2) the switch proposals, their readiness evidence and rehearsals are
out of scope by assignment, so START-10-5d and the rollback-upgrade rows are E; (3) the pre-upgrade L1
SignalService bytecode is not in the repo, so VERSION=1 continuity rests on the in-repo layout files and
comments; (4) vote vectors are generated by the repo's votegen tool (the appendix-A equality assertion and
the passing vector tests were verified; the Go generator was not re-run). None of these limits a Track A
conclusion: every C rule was traced against the contracts themselves.

## 5. Rule-to-code evidence

C rules per topic, each with the implementing code and the test that exercises it (the merged
applicability.csv carries the same data; vectors were checked per rule by the topic auditors).

### Topic Landing and settlement

- BACKP-6.4-10 — code: `contracts/layer1/etna/impl/EtnaInbox.sol:449,592`; tests: `test/layer1/etna/invariants/EtnaInboxInvariant.t.sol:79-98`
- BACKP-6.4-2 — code: `contracts/layer1/etna/impl/EtnaInbox.sol:62,162-165,206-208`; tests: `test/layer1/etna/invariants/EtnaInboxInvariant.t.sol:37-44; test/layer1/etna/EtnaInboxTestBase.sol:76-77`
- BACKP-6.4-9 — code: `contracts/layer1/etna/impl/EtnaInbox.sol:107,187`; tests: `-`
- BATCH-6.3-1 — code: `contracts/layer1/etna/impl/EtnaInbox.sol:449`; tests: `test/layer1/etna/EtnaInboxLand.t.sol:49-68`
- BATCH-6.3-10 — code: `contracts/layer1/etna/impl/EtnaInbox.sol:449-451,565-581`; tests: `test/layer1/etna/EtnaInboxLand.t.sol:70-87`
- BATCH-6.3-11 — code: `contracts/layer1/etna/impl/EtnaInbox.sol:449`; tests: `test/layer1/etna/EtnaInboxLand.t.sol:139-149`
- BATCH-6.3-14 — code: `contracts/layer1/etna/impl/EtnaInbox.sol:262-282,628-640`; tests: `test/layer1/etna/EtnaInboxLand.t.sol:389-410`
- BATCH-6.3-4 — code: `contracts/layer1/etna/impl/EtnaInbox.sol:612-625`; tests: `test/layer1/etna/EtnaInboxLand.t.sol:317-374`
- BATCH-6.3-9 — code: `contracts/layer1/etna/impl/EtnaInbox.sol:447,450`; tests: `test/layer1/etna/EtnaInboxLand.t.sol:151-163; test/layer1/etna/EtnaInboxRecover.t.sol:239-267`
- COMP-2-5 — code: `contracts/layer1/etna/impl/EtnaInbox.sol:202-225;228-249;262-282;285-311;314-353;356-367`; tests: `test/layer1/etna/EtnaInboxGenesis.t.sol:141;test/layer1/etna/EtnaInboxSwitch.t.sol:94`
- COMP-2-7 — code: `contracts/shared/signal/SignalService.sol:178-184;205-211;contracts/layer1/etna/impl/EtnaInbox.sol:253-259;600-604`; tests: `test/layer1/etna/EtnaInboxSwitch.t.sol:293;301;315`
- COST-C-5 — code: `contracts/layer1/etna/impl/EtnaInbox.sol:24-40;555-582;262-282`; tests: `test/layer1/etna/EtnaVectors.t.sol:270-338`
- ENC-A-29 — code: `contracts/layer1/etna/impl/EtnaInbox.sol:477`; tests: `test/layer1/etna/EtnaVectors.t.sol:219-242`
- ENC-A-30 — code: `contracts/layer1/etna/impl/EtnaInbox.sol:276`; tests: `test/layer1/etna/EtnaVectors.t.sol:219-242`
- ENC-A-31 — code: `contracts/layer1/etna/impl/EtnaInbox.sol:472`; tests: `test/layer1/etna/EtnaVectors.t.sol:219-242`
- ENC-A-32 — code: `contracts/layer1/etna/impl/EtnaInbox.sol:276`; tests: `test/layer1/etna/EtnaVectors.t.sol:219-242`
- ENC-A-33 — code: `contracts/layer1/etna/impl/EtnaInbox.sol:449;472`; tests: `test/layer1/etna/EtnaVectors.t.sol:244-267`
- ENC-A-34 — code: `contracts/layer1/etna/impl/EtnaInbox.sol:474-479`; tests: `test/layer1/etna/EtnaVectors.t.sol:270-301`
- ENC-A-35 — code: `contracts/layer1/etna/impl/EtnaInbox.sol:24-40;555-582`; tests: `test/layer1/etna/EtnaVectors.t.sol:270-338`
- LAND-6.1-1 — code: `contracts/layer1/etna/impl/EtnaInbox.sol:262-269`; tests: `test/layer1/etna/EtnaInboxLand.t.sol:49-68; test/layer1/etna/audit/AuditT1_EthEntryPoints.t.sol:13-22`
- LAND-6.1-10 — code: `contracts/layer1/etna/impl/EtnaInbox.sol:262-282`; tests: `test/layer1/etna/EtnaInboxLand.t.sol:139-203,259-287,335-387,416-447`
- LAND-6.1-11 — code: `contracts/layer1/etna/impl/EtnaInbox.sol:262-282,588`; tests: `test/layer1/etna/EtnaInboxLand.t.sol:102-116,192-208,416-427`
- LAND-6.1-12 — code: `contracts/layer1/etna/impl/EtnaInbox.sol:274-279`; tests: `test/layer1/etna/EtnaInboxLand.t.sol:270-287`
- LAND-6.1-13 — code: `contracts/layer1/etna/iface/IEtnaInbox.sol:52-63,170-175; contracts/layer1/etna/impl/EtnaInbox.sol:276,477`; tests: `test/layer1/etna/EtnaVectors.t.sol:244-253; test/layer1/etna/LibEtnaLandStatement.sol:17-31`
- LAND-6.1-1a — code: `contracts/layer1/etna/impl/EtnaInbox.sol:195-424; contracts/shared/common/EssentialContract.sol:150-179`; tests: `test/layer1/etna/audit/AuditT1_EthEntryPoints.t.sol:24-49; test/layer1/etna/EtnaInboxLand.t.sol:472-511`
- LAND-6.1-2 — code: `contracts/layer1/etna/impl/EtnaInbox.sol:565-581`; tests: `test/layer1/etna/EtnaInboxLand.t.sol:70-87`
- LAND-6.1-3 — code: `contracts/layer1/etna/impl/EtnaInbox.sol:270-271,588-598`; tests: `test/layer1/etna/EtnaInboxLand.t.sol:70-87`
- LAND-6.1-4 — code: `contracts/layer1/etna/impl/EtnaInbox.sol:449-451`; tests: `test/layer1/etna/EtnaInboxLand.t.sol:70-87`
- LAND-6.1-5 — code: `contracts/layer1/etna/impl/EtnaInbox.sol:449-451,472`; tests: `test/layer1/etna/EtnaInboxLand.t.sol:49-68`
- LAND-6.1-6 — code: `contracts/layer1/etna/impl/EtnaInbox.sol:273-279,436-455,462-481,612-640`; tests: `test/layer1/etna/EtnaInboxLand.t.sol:89-96,139-163,259-287,335-387,416-447`
- LAND-6.1-7 — code: `contracts/layer1/etna/impl/EtnaInbox.sol:472`; tests: `test/layer1/etna/EtnaInboxLand.t.sol:89-96`
- LAND-6.1-8 — code: `contracts/layer1/etna/impl/EtnaInbox.sol:474-480`; tests: `test/layer1/etna/EtnaInboxLand.t.sol:270-287,289-311`
- LAND-6.1-8a — code: `contracts/layer1/etna/impl/EtnaInbox.sol:228-249,486-499; contracts/shared/signal/EtnaSignalService.sol:70-79`; tests: `test/layer1/etna/EtnaInboxSwitch.t.sol:94-124,247-259,263-287; test/layer1/etna/audit/AuditT3_Startup.t.sol (t3)`
- LAND-6.1-9 — code: `contracts/layer1/etna/impl/EtnaInbox.sol:588-607`; tests: `test/layer1/etna/EtnaInboxLand.t.sol:102-133,416-427`
- MODEL-1-3 — code: `contracts/layer1/etna/impl/EtnaInbox.sol:262-282`; tests: `test/layer1/etna/EtnaInboxLand.t.sol:430`
- PARAM-11-6 — code: `contracts/layer1/etna/impl/EtnaInbox.sol:66;95;170-173`; tests: `test/layer1/etna/EtnaInboxGenesis.t.sol:88-112`
- PARAM-11-8 — code: `contracts/layer1/etna/impl/EtnaInbox.sol:62;162-165;206-208`; tests: `test/layer1/etna/EtnaInboxGenesis.t.sol:31;39;test/layer1/etna/EtnaVectors.t.sol:181`
- PROOF-6.2-1 — code: `contracts/layer1/etna/impl/EtnaInbox.sol:84,166,179`; tests: `test/layer1/etna/EtnaInboxLand.t.sol:472-511`
- PROOF-6.2-10 — code: `contracts/layer1/etna/impl/EtnaInbox.sol:449-451,565-581`; tests: `test/layer1/etna/EtnaInboxLand.t.sol:70-87`
- PROOF-6.2-2 — code: `contracts/layer1/etna/impl/EtnaInbox.sol:277-279; contracts/layer1/verifiers/IProofVerifier.sol:18-24`; tests: `test/layer1/etna/EtnaInboxLand.t.sol:472-511`
- PROOF-6.2-35 — code: `contracts/layer1/etna/impl/EtnaInbox.sol:579,628-640`; tests: `test/layer1/etna/EtnaInboxLand.t.sol:389-410`
- PROOF-6.2-38 — code: `contracts/layer1/etna/impl/EtnaInbox.sol:579,639`; tests: `test/layer1/etna/EtnaInboxLand.t.sol:389-410`
- PROOF-6.2-43 — code: `contracts/layer1/etna/impl/EtnaInbox.sol:276`; tests: `test/layer1/etna/EtnaInboxLand.t.sol:49-53; test/layer1/etna/LibEtnaLandStatement.sol:29-31`
- PROOF-6.2-46 — code: `contracts/layer1/etna/impl/EtnaInbox.sol:453-454`; tests: `test/layer1/etna/EtnaInboxLand.t.sol:259-263`
- PROOF-6.2-7 — code: `contracts/layer1/etna/impl/EtnaInbox.sol:600-604; contracts/shared/signal/EtnaSignalService.sol:60-67,70-79; contracts/shared/signal/SignalService.sol:178-184`; tests: `test/layer1/etna/EtnaInboxLand.t.sol:129-132; test/layer1/etna/EtnaInboxSwitch.t.sol:410-415`
- PROOF-6.2-8 — code: `contracts/layer1/etna/impl/EtnaInbox.sol:570-572`; tests: `test/layer1/etna/EtnaInboxLand.t.sol:70-87; test/layer1/etna/LibEtnaLandStatement.sol:70-88`
- RECOV-8-27a — code: `contracts/shared/signal/EtnaSignalService.sol:44-55 (proveSignalReceived writes nothing), 94-105 (empty proof rejected); base cache unused`; tests: `test/shared/signal/SignalService.t.sol:189; baseline t5_shared_signal.log (32 passed)`

### Topic Recovery and governance

- COMP-2-5 — code: `contracts/layer1/etna/impl/EtnaInbox.sol:202-225;228-249;262-282;285-311;314-353;356-367`; tests: `test/layer1/etna/EtnaInboxGenesis.t.sol:141;test/layer1/etna/EtnaInboxSwitch.t.sol:94`
- ENC-A-36a — code: `contracts/layer1/etna/impl/EtnaInbox.sol:53;655-669;672-681`; tests: `test/layer1/etna/EtnaVectors.t.sol:344-433`
- ENC-A-36d — code: `contracts/layer1/etna/impl/EtnaInbox.sol:680;contracts/layer1/etna/iface/IEtnaInbox.sol:121`; tests: `test/layer1/etna/EtnaVectors.t.sol:344-392`
- ENC-A-36e — code: `contracts/layer1/etna/impl/EtnaInbox.sol:213;366;contracts/layer1/etna/iface/IEtnaInbox.sol:125`; tests: `test/layer1/etna/EtnaGovernanceVectors.t.sol:138-151`
- ENC-A-52 — code: `contracts/layer1/etna/impl/EtnaInbox.sol:370-379`; tests: `test/layer1/etna/EtnaRecoveryAuthorization.t.sol:42-84`
- ENC-A-53 — code: `contracts/layer1/etna/impl/EtnaInbox.sol:138;507-522`; tests: `test/layer1/etna/EtnaRecoveryAuthorization.t.sol:11-41`
- PARAM-11-11b — code: `contracts/layer2/etna/EtnaStaking.sol:137;175;331-335`; tests: `test/layer2/etna/EtnaStakingConstructor.t.sol:150`
- PARAM-11-14 — code: `contracts/layer1/etna/impl/EtnaInbox.sol:520;contracts/layer2/etna/EtnaStaking.sol:311`; tests: `test/layer1/etna/EtnaRecoveryAuthorization.t.sol:11;23`
- PARAM-11-5 — code: `contracts/layer1/etna/impl/EtnaInbox.sol:110;174-177;188;301-307;492-493`; tests: `test/layer1/etna/EtnaInboxGenesis.t.sol:73-86;test/layer1/etna/EtnaInboxSwitch.t.sol:158`
- PARAM-11-6a — code: `contracts/layer1/etna/impl/EtnaInbox.sol:655-669;356-360`; tests: `test/layer1/etna/EtnaVectors.t.sol:344;394`
- PARAM-11-6b — code: `contracts/layer1/etna/impl/EtnaInbox.sol:363-367;412-414`; tests: `test/layer1/etna/EtnaGovernanceVectors.t.sol:138-151`
- PARAM-11-6c — code: `contracts/layer2/etna/EtnaStaking.sol:185-188;326-328;580-591`; tests: `test/layer2/etna/EtnaStakingConstructor.t.sol:161-194`
- RECOV-8-37a — code: `contracts/layer1/etna/impl/EtnaInbox.sol:285-290; iface/IEtnaInbox.sol:181-188`; tests: `test/layer1/etna/EtnaInboxRecover.t.sol:41; test/layer1/etna/EtnaGovernanceVectors.t.sol:22`
- RECOV-8-39 — code: `contracts/layer1/etna/impl/EtnaInbox.sol:294-297 (all 8.3 checks) before 299-308 (writes)`; tests: `test/layer1/etna/EtnaInboxRecover.t.sol:66,152`
- RECOV-8-42 — code: `contracts/layer1/etna/impl/EtnaInbox.sol:285-308 (recover makes no external calls); contracts/layer2/etna/EtnaStaking.sol:261 (slashDoubleSign), 299 (forfeit)`; tests: `test/layer1/etna/EtnaInboxRecover.t.sol:183 (no external call)`
- RECOV-8-47 — code: `contracts/layer1/etna/impl/EtnaInbox.sol:299-305 (generation, record), 521 (uint48 +1), 306 (Recovered event)`; tests: `test/layer1/etna/EtnaInboxRecover.t.sol:41,152; test/layer1/etna/EtnaInboxFallbackKeys.t.sol:78`
- RECOV-8-47a — code: `contracts/layer1/etna/impl/EtnaInbox.sol:527-541 (_recoveredRulesSchedule), 543-547 (_setRulesSchedule emits packed slot 260)`; tests: `test/layer1/etna/EtnaInboxRulesSchedule.t.sol:212,218,223; test/layer1/etna/audit/AuditT2_Recovery.t.sol (zero-rules event test)`
- RECOV-8-48 — code: `contracts/layer1/etna/impl/EtnaInbox.sol:285-308 (writes only slots 251, 259, 258-record, 260)`; tests: `test/layer1/etna/EtnaInboxRecover.t.sol:66-103 (write-set assertion)`
- RECOV-8-56 — code: `contracts/layer1/etna/impl/EtnaInbox.sol:285-308 (no writes to 253/254/257); 436-450 (land requires p <= c)`; tests: `test/layer1/etna/EtnaInboxRecover.t.sol:66-103; test/layer1/etna/EtnaInboxRecover.t.sol:215,239`
- RECOV-8.1-11 — code: `contracts/layer1/etna/impl/EtnaInbox.sol:285-308 (no external calls, no waiting)`; tests: `test/layer1/etna/EtnaInboxRecover.t.sol:183`
- RECOV-8.1-3 — code: `contracts/layer1/etna/impl/EtnaInbox.sol:507-525 (no stall-duration check; only validUntil)`; tests: `test/layer1/etna/EtnaRecoveryAuthorization.t.sol:11`
- RECOV-8.1-4 — code: `contracts/layer1/etna/impl/EtnaInbox.sol:517 (expectedC == slot 253 height); land advances it at 588-601 (_settle)`; tests: `test/layer1/etna/EtnaInboxRecover.t.sol:124`
- RECOV-8.3-1 — code: `contracts/layer1/etna/impl/EtnaInbox.sol:285-293 (onlyOwner)`; tests: `test/layer1/etna/EtnaInboxRecover.t.sol:105`
- RECOV-8.3-10 — code: `(vacuous) nonce written only at contracts/layer1/etna/impl/EtnaInbox.sol:299,377`; tests: `-`
- RECOV-8.3-11 — code: `contracts/layer1/etna/impl/EtnaInbox.sol:299,377 (checked arithmetic)`; tests: `test/layer1/etna/EtnaRecoveryAuthorization.t.sol:60`
- RECOV-8.3-12 — code: `contracts/layer1/etna/impl/EtnaInbox.sol:299-305 (generation +1 only); 588-601 (_settle changes c only via land)`; tests: `test/layer1/etna/EtnaInboxRecover.t.sol:41,135`
- RECOV-8.3-13 — code: `contracts/layer1/etna/impl/EtnaInbox.sol:517 (replay gated on the nonce, not on c)`; tests: `-`
- RECOV-8.3-14 — code: `contracts/layer1/etna/impl/EtnaInbox.sol:507-525 (every call re-runs all checks)`; tests: `-`
- RECOV-8.3-15 — code: `contracts/layer1/etna/impl/EtnaInbox.sol:138 vs EtnaStaking forfeiture flags (disjoint contracts/slots)`; tests: `-`
- RECOV-8.3-16 — code: `contracts/layer1/etna/impl/EtnaInbox.sol:294-308 (single call)`; tests: `test/layer1/etna/EtnaInboxRecover.t.sol:66-103,152`
- RECOV-8.3-18 — code: `contracts/layer1/etna/impl/EtnaInbox.sol:285-308 (no external calls)`; tests: `test/layer1/etna/EtnaInboxRecover.t.sol:183`
- RECOV-8.3-19 — code: `contracts/layer1/etna/impl/EtnaInbox.sol:262 (land), 293 (recover), 375 (invalidate) all nonReentrant; shared EIP-1153 lock contracts/shared/common/EssentialContract.sol:20-22,75-79,214-219`; tests: `test/layer1/etna/EtnaRecoveryAuthorization.t.sol:73; test/layer1/etna/EtnaInboxLand.t.sol:465; test/layer1/etna/audit/AuditT2_Recovery.t.sol (reentrant recover)`
- RECOV-8.3-2 — code: `contracts/layer1/etna/impl/EtnaInbox.sol:373 (NotInitialized), 514 (StartNotWritten)`; tests: `test/layer1/etna/EtnaRecoveryAuthorization.t.sol:85; test/layer1/etna/EtnaInboxRecover.t.sol:164; test/layer1/etna/audit/AuditT2_Recovery.t.sol (switching pre-start)`
- RECOV-8.3-3 — code: `contracts/layer1/etna/impl/EtnaInbox.sol:515-518`; tests: `test/layer1/etna/EtnaRecoveryAuthorization.t.sol:11,23,33`
- RECOV-8.3-4 — code: `contracts/layer1/etna/impl/EtnaInbox.sol:518 (block.timestamp <= _validUntil)`; tests: `test/layer1/etna/EtnaRecoveryAuthorization.t.sol:11`
- RECOV-8.3-5 — code: `contracts/layer1/etna/impl/EtnaInbox.sol:138 (slot 259), 299, 377`; tests: `-`
- RECOV-8.3-6 — code: `contracts/layer1/etna/impl/EtnaInbox.sol:285 (single entry point)`; tests: `test/layer1/etna/EtnaGovernanceVectors.t.sol:22 (ABI selectors)`
- RECOV-8.3-7 — code: `contracts/layer1/etna/impl/EtnaInbox.sol:262-279 (land reads no nonce/queue)`; tests: `-`
- RECOV-8.3-8 — code: `contracts/layer1/etna/impl/EtnaInbox.sol:299`; tests: `test/layer1/etna/EtnaRecoveryAuthorization.t.sol:11`
- RECOV-8.3-9 — code: `contracts/layer1/etna/impl/EtnaInbox.sol:370-380`; tests: `test/layer1/etna/EtnaRecoveryAuthorization.t.sol:42; test/layer1/etna/audit/AuditT2_Recovery.t.sol (invalidate kills the authorization)`
- RECOV-8.4-3 — code: `contracts/layer1/etna/impl/EtnaInbox.sol:300-305 (recover), 486-503 (_writeStart)`; tests: `test/layer1/etna/EtnaInboxRecover.t.sol:41; test/layer1/etna/EtnaInboxFallbackKeys.t.sol:78; test/layer1/etna/EtnaInboxSwitch.t.sol (start-write records)`
- RECOV-8.4-4 — code: `contracts/layer1/etna/impl/EtnaInbox.sol:521 (strictly increasing checked uint48 +1)`; tests: `test/layer1/etna/EtnaInboxRecover.t.sol:135`
- RECOV-8.4-5 — code: `contracts/layer1/etna/impl/EtnaInbox.sol:690-695, 436-450 (direct current-generation record reads)`; tests: `-`
- RECOV-8.4-6 — code: `contracts/layer1/etna/impl/EtnaInbox.sol:447 (startHeight), 692-694 (maxAnchorAge) direct mapping reads, no cache`; tests: `-`
- STAKE-4.1-40 — code: `contracts/layer2/etna/EtnaStaking.sol:185-188,305-306,326-327,331-335; contracts/shared/common/EssentialContract.sol:10,207`; tests: `test/layer2/etna/EtnaStakingConstructor.t.sol:161-203; test/layer2/etna/EtnaStakingSetMinStake.t.sol:174-184; test/layer2/etna/EtnaStakingRegistrar.t.sol`

### Topic Startup and switch

- COMP-2-5 — code: `contracts/layer1/etna/impl/EtnaInbox.sol:202-225;228-249;262-282;285-311;314-353;356-367`; tests: `test/layer1/etna/EtnaInboxGenesis.t.sol:141;test/layer1/etna/EtnaInboxSwitch.t.sol:94`
- COMP-2-7 — code: `contracts/shared/signal/SignalService.sol:178-184;205-211;contracts/layer1/etna/impl/EtnaInbox.sol:253-259;600-604`; tests: `test/layer1/etna/EtnaInboxSwitch.t.sol:293;301;315`
- ENC-A-36 — code: `contracts/layer1/etna/impl/EtnaInbox.sol:50;206-208`; tests: `test/layer1/etna/EtnaVectors.t.sol:181-213`
- LAND-6.1-8a — code: `contracts/layer1/etna/impl/EtnaInbox.sol:228-249,486-499; contracts/shared/signal/EtnaSignalService.sol:70-79`; tests: `test/layer1/etna/EtnaInboxSwitch.t.sol:94-124,247-259,263-287; test/layer1/etna/audit/AuditT3_Startup.t.sol (t3)`
- PARAM-11-12a — code: `contracts/layer1/etna/impl/EtnaInbox.sol:155-161;contracts/shared/signal/EtnaSignalService.sol:60-67`; tests: `test/layer1/etna/EtnaInboxSwitch.t.sol:60`
- PARAM-11-5 — code: `contracts/layer1/etna/impl/EtnaInbox.sol:110;174-177;188;301-307;492-493`; tests: `test/layer1/etna/EtnaInboxGenesis.t.sol:73-86;test/layer1/etna/EtnaInboxSwitch.t.sol:158`
- PARAM-11-6a — code: `contracts/layer1/etna/impl/EtnaInbox.sol:655-669;356-360`; tests: `test/layer1/etna/EtnaVectors.t.sol:344;394`
- PARAM-11-8 — code: `contracts/layer1/etna/impl/EtnaInbox.sol:62;162-165;206-208`; tests: `test/layer1/etna/EtnaInboxGenesis.t.sol:31;39;test/layer1/etna/EtnaVectors.t.sol:181`
- RECOV-8-47a — code: `contracts/layer1/etna/impl/EtnaInbox.sol:527-541 (_recoveredRulesSchedule), 543-547 (_setRulesSchedule emits packed slot 260)`; tests: `test/layer1/etna/EtnaInboxRulesSchedule.t.sol:212,218,223; test/layer1/etna/audit/AuditT2_Recovery.t.sol (zero-rules event test)`
- START-10-1 — code: `EtnaInbox.sol:197-201,202-226; EtnaStaking.sol:104-107,145-151; contracts/layer1/etna/README.md (init(owner) at deployment)`; tests: `test/layer1/etna/EtnaInboxGenesis.t.sol:118-141,185-196; test/layer2/etna/EtnaStakingConstructor.t.sol`
- START-10-10 — code: `EtnaInbox.sol:66,158-161`; tests: `test/layer1/etna/EtnaInboxGenesis.t.sol:40-55`
- START-10-11 — code: `EtnaInbox.sol:228-232,457,486 (S<2^48 by uint48 param/cast); EtnaStaking.sol:71,151 (1<=nMax<=128)`; tests: `test/layer1/etna/EtnaInboxSwitch.t.sol:151-167; test/layer2/etna/EtnaStakingConstructor.t.sol`
- START-10-12 — code: `EtnaStaking.sol:82,152,185-188,580-582`; tests: `test/layer2/etna/EtnaStakingConstructor.t.sol; test/genesis/data/genesis_config_etna.js:23-24`
- START-10-13 — code: `EtnaStaking.sol:153-158,161`; tests: `test/layer2/etna/EtnaStakingConstructor.t.sol`
- START-10-14 — code: `EtnaInbox.sol:206-212 (keccak256 over tag,l2ChainId,etnaStaking,U -> slot 252); IEtnaInbox.sol:222-225 (Layout slot 252)`; tests: `test/layer1/etna/EtnaInboxGenesis.t.sol:96-171; EtnaVectors.t.sol:181-217; AuditT3_Startup.t.sol:test_audit_activate_ConfigHashIsTheFourWords`
- START-10-15 — code: `LibCometVote.sol:18,36-43,52-55; EtnaStaking.sol:638-639`; tests: `test/layer2/etna/LibCometVote.t.sol`
- START-10-16a — code: `EtnaInbox.sol:93-127 (all config immutables), 486-497, 293-297, 690-694`; tests: `test/layer1/etna/EtnaInboxSwitch.t.sol:70-92,102-107`
- START-10-18 — code: `EtnaInbox.sol:162-164`; tests: `test/layer1/etna/EtnaInboxGenesis.t.sol:78-95`
- START-10-3 — code: `EtnaSignalService.sol:14,60-67,112-118; SignalService.sol:178-185`; tests: `test/layer2/core/EtnaGenesis.t.sol:15-33,34-56`
- START-10-4 — code: `EtnaInbox.sol:228-248,486-497`; tests: `test/layer1/etna/EtnaInboxSwitch.t.sol:98-127`
- START-10-5 — code: `EtnaInbox.sol:202-226,253-259,285-297,486-497; SignalService.sol:52,87-92,178-185,205-213,216-231; EtnaSignalService.sol:60-91`; tests: `test/layer1/etna/EtnaInboxGenesis.t.sol:96-171; EtnaInboxSwitch.t.sol:195-243; AuditT3_Startup.t.sol`
- START-10-5a — code: `EtnaInbox.sol:154-171,228-236`; tests: `test/layer1/etna/EtnaInboxSwitch.t.sol:75-193; AuditT3_Startup.t.sol:test_audit_setEtnaGenesis_OpenProposalSetCannotSupplyAStart`
- START-10-5b — code: `EtnaInbox.sol:486-497,697-699`; tests: `test/layer1/etna/EtnaInboxSwitch.t.sol:70-92,109-127,131-149; EtnaInboxGenesis.t.sol:96-171; AuditT3_Startup.t.sol:test_audit_startWrite_RecordsSlot255AndMaxAnchorAgeAtomically`
- START-10-5c — code: `EtnaInbox.sol:246-248 (view read only), 486-497; 262-283/588-612 (land); 285-304 (recover)`; tests: `test/layer1/etna/EtnaInboxSwitch.t.sol:140-156,232-243; AuditT3_Startup.t.sol:test_audit_startWrite_LeavesTheCheckpointAtS_AndSurvivesLanding`
- START-10-9 — code: `EtnaInbox.sol:62,164-167,171`; tests: `test/layer1/etna/EtnaInboxGenesis.t.sol:63-76`
- START-10.1-3e — code: `contracts/layer1/etna/impl/EtnaInbox.sol:141 (slot 260); layout contracts/layer1/etna/impl/EtnaInbox_Layout.sol:29`; tests: `test/layer1/etna/EtnaInboxRulesSchedule.t.sol:27`
- START-10.1-3f — code: `contracts/layer1/etna/impl/EtnaInbox.sol:141, 543-547 (storage half)`; tests: `-`
- START-10.1-3g — code: `contracts/layer1/etna/impl/EtnaInbox.sol:285-293, 314-315, 343 (onlyOwner on the three writers)`; tests: `test/layer1/etna/EtnaInboxRulesSchedule.t.sol:106`
- START-10.1-5a — code: `contracts/layer1/etna/impl/EtnaInbox.sol:314-328`; tests: `test/layer1/etna/EtnaInboxRulesSchedule.t.sol:27,33,44,55,61; test/layer1/etna/audit/AuditT2_Recovery.t.sol (promote-then-cancel)`
- START-10.1-5b — code: `contracts/layer1/etna/impl/EtnaInbox.sol:343-350`; tests: `test/layer1/etna/EtnaInboxRulesSchedule.t.sol:70,83,90,97`
- START-10.1-5c — code: `contracts/layer1/etna/impl/EtnaInbox.sol:684-695`; tests: `test/layer1/etna/EtnaInboxRulesSchedule.t.sol:106,123,136,144,156; test/layer1/etna/EtnaInboxSwitch.t.sol (implementation maxAnchorAge while the start is unwritten)`

### Topic Staking lifecycle

- COMP-2-6 — code: `contracts/layer2/etna/EtnaStaking.sol:191-210;213-226;229-237;240-258;261-296;299-323;338-352`; tests: `test/layer2/etna/EtnaStakingVectors.t.sol:144`
- ENC-A-47 — code: `contracts/shared/etna/LibEtnaKeys.sol:38-47`; tests: `test/shared/etna/LibEtnaKeys.t.sol:64-122`
- ENC-A-48 — code: `contracts/shared/etna/LibEtnaKeys.sol:53-67`; tests: `test/shared/etna/LibEtnaKeys.t.sol:144-201`
- ENC-A-49 — code: `contracts/shared/etna/LibEtnaKeys.sol:73-75`; tests: `test/shared/etna/LibEtnaKeys.t.sol:222-234`
- ENC-A-49a — code: `contracts/layer2/etna/EtnaStaking.sol:86-94;408-414`; tests: `test/layer2/etna/EtnaStakingVectors.t.sol:43-83`
- ENC-A-50 — code: `contracts/shared/etna/LibEtnaKeys.sol:99-113`; tests: `test/shared/etna/LibEtnaKeys.t.sol:240-314`
- ENC-A-54 — code: `contracts/layer2/etna/EtnaStaking.sol:213;299;326;331`; tests: `test/layer2/etna/EtnaStakingVectors.t.sol:408-569`
- ENC-A-55 — code: `contracts/layer2/etna/EtnaStaking.sol:299-323;326-328;331-335;355-405`; tests: `test/layer2/etna/EtnaStakingVectors.t.sol:408-569;570-621`
- FORF-4.4-11 — code: `contracts/layer2/etna/EtnaStaking.sol:316-320`; tests: `test/layer2/etna/EtnaStakingForfeit.t.sol:76-107`
- FORF-4.4-14 — code: `contracts/layer2/etna/EtnaStaking.sol:616-618,240-258`; tests: `test/layer2/etna/EtnaStakingForfeit.t.sol:139-159`
- FORF-4.4-21 — code: `contracts/layer2/etna/EtnaStaking.sol:216,460`; tests: `test/layer2/etna/EtnaStakingForfeit.t.sol:310-321`
- PARAM-11-11 — code: `contracts/layer2/etna/EtnaStaking.sol:145-161`; tests: `test/layer2/etna/EtnaStakingConstructor.t.sol:100;122;131`
- PARAM-11-11a — code: `contracts/layer2/etna/EtnaStaking.sol:101;163`; tests: `test/layer2/etna/EtnaStakingConstructor.t.sol:131`
- PARAM-11-11b — code: `contracts/layer2/etna/EtnaStaking.sol:137;175;331-335`; tests: `test/layer2/etna/EtnaStakingConstructor.t.sol:150`
- PARAM-11-13 — code: `contracts/layer2/etna/EtnaStaking.sol:246`; tests: `test/layer2/etna/EtnaStakingLifecycle.t.sol`
- PARAM-11-6c — code: `contracts/layer2/etna/EtnaStaking.sol:185-188;326-328;580-591`; tests: `test/layer2/etna/EtnaStakingConstructor.t.sol:161-194`
- PARAM-11-7 — code: `contracts/layer2/etna/EtnaStaking.sol:82;151-152`; tests: `test/layer2/etna/EtnaStakingConstructor.t.sol:37;50`
- PARAM-11-7a — code: `contracts/layer2/etna/EtnaStaking.sol:153-157`; tests: `test/layer2/etna/EtnaStakingConstructor.t.sol:60`
- PARAM-11-7b — code: `contracts/layer2/etna/EtnaStaking.sol:158`; tests: `test/layer2/etna/EtnaStakingConstructor.t.sol:89`
- PARAM-11-7c — code: `contracts/layer2/etna/EtnaStaking.sol:153-157`; tests: `test/layer2/etna/EtnaStakingConstructor.t.sol:60`
- STAKE-4.1-1 — code: `contracts/layer2/etna/EtnaStaking.sol:191-210,450-471`; tests: `test/layer2/etna/EtnaStakingRegister.t.sol:78-92,123-162`
- STAKE-4.1-10 — code: `contracts/shared/etna/LibEtnaKeys.sol:73-75`; tests: `test/shared/etna/LibEtnaKeys.t.sol`
- STAKE-4.1-11 — code: `contracts/shared/etna/LibEtnaKeys.sol:81-113; contracts/layer2/etna/EtnaStaking.sol:203-206`; tests: `test/layer2/etna/EtnaStakingVectors.t.sol:85-142; test/shared/etna/LibEtnaKeys.t.sol`
- STAKE-4.1-12 — code: `contracts/layer2/etna/EtnaStaking.sol:408-414`; tests: `test/layer2/etna/EtnaStakingVectors.t.sol:43-83`
- STAKE-4.1-13a — code: `contracts/layer2/etna/EtnaStaking.sol:213-226,229-237,240-258,432-441,450-471,679-681`; tests: `test/layer2/etna/EtnaStakingRegister.t.sol:68-76,393-438`
- STAKE-4.1-13b — code: `contracts/layer2/etna/EtnaStaking.sol:479-499,506-521,550-574,580-591`; tests: `test/layer2/etna/EtnaStakingSetMinStake.t.sol:24-62; test/layer2/etna/EtnaStakingOnBlockStart.t.sol; test/layer2/etna/invariants/EtnaStakingInvariant.t.sol:67-82`
- STAKE-4.1-14a — code: `contracts/layer2/etna/EtnaStaking.sol:479-499`; tests: `test/layer2/etna/EtnaStakingRegister.t.sol:31-42,123-162,241-274`
- STAKE-4.1-14c — code: `contracts/layer2/etna/EtnaStaking.sol:213-226,550-574,580-591`; tests: `test/layer2/etna/EtnaStakingOnBlockStart.t.sol; test/layer2/etna/EtnaStakingSetMinStake.t.sol:64-85`
- STAKE-4.1-14d — code: `contracts/layer2/etna/EtnaStaking.sol:355-362,388-390,479-521`; tests: `test/layer2/etna/EtnaStakingRegister.t.sol:347-392; test/layer2/etna/EtnaStakingLifecycle.t.sol:86-125; test/layer2/etna/invariants/EtnaStakingInvariant.t.sol:85-130`
- STAKE-4.1-14e — code: `contracts/layer2/etna/EtnaStaking.sol:82,145-176,580-591,608`; tests: `test/layer2/etna/EtnaStakingConstructor.t.sol:50-59,183-203; test/layer2/etna/EtnaStakingSetMinStake.t.sol:161-172`
- STAKE-4.1-15 — code: `contracts/layer2/etna/EtnaStaking.sol:213-226,432-441`; tests: `test/layer2/etna/EtnaStakingLifecycle.t.sol:53-80`
- STAKE-4.1-16 — code: `contracts/layer2/etna/EtnaStaking.sol:213-226`; tests: `test/layer2/etna/EtnaStakingLifecycle.t.sol:20-51; test/layer2/etna/EtnaStakingRegister.t.sol:278-318`
- STAKE-4.1-2 — code: `contracts/layer2/etna/EtnaStaking.sol:450-471`; tests: `test/layer2/etna/EtnaStakingRegister.t.sol:31-66`
- STAKE-4.1-20 — code: `contracts/layer2/etna/EtnaStaking.sol:216`; tests: `test/layer2/etna/EtnaStakingLifecycle.t.sol:53-80`
- STAKE-4.1-21 — code: `contracts/layer2/etna/EtnaStaking.sol:283-296,312-323,550-574`; tests: `test/layer2/etna/EtnaStakingForfeit.t.sol; test/layer2/etna/EtnaStakingSlash.t.sol`
- STAKE-4.1-23 — code: `contracts/layer2/etna/EtnaStaking.sol:229-237`; tests: `test/layer2/etna/EtnaStakingLifecycle.t.sol:86-125`
- STAKE-4.1-23a — code: `contracts/layer2/etna/EtnaStaking.sol:229-237,338-352,595-612`; tests: `test/layer2/etna/EtnaStakingOnBlockStart.t.sol:457-498; test/layer2/etna/audit/AuditT4_EtnaStaking.t.sol:23-57`
- STAKE-4.1-24 — code: `contracts/layer2/etna/EtnaStaking.sol:232,616-618`; tests: `test/layer2/etna/EtnaStakingLifecycle.t.sol:86-125`
- STAKE-4.1-27 — code: `contracts/layer2/etna/EtnaStaking.sol:240-258`; tests: `test/layer2/etna/EtnaStakingLifecycle.t.sol:131-180; test/layer2/etna/audit/AuditT4_EtnaStaking.t.sol:120-145`
- STAKE-4.1-28 — code: `contracts/layer2/etna/EtnaStaking.sol:250-257`; tests: `test/layer2/etna/EtnaStakingLifecycle.t.sol:131-160`
- STAKE-4.1-28a — code: `contracts/layer2/etna/EtnaStaking.sol:240-258`; tests: `test/layer2/etna/EtnaStakingLifecycle.t.sol:131-180`
- STAKE-4.1-3 — code: `contracts/layer2/etna/EtnaStaking.sol:463-468`; tests: `test/layer2/etna/EtnaStakingRegister.t.sol:44-66`
- STAKE-4.1-30 — code: `contracts/layer2/etna/EtnaStaking.sol:450-471`; tests: `test/layer2/etna/invariants/EtnaStakingInvariant.t.sol:205-212`
- STAKE-4.1-31 — code: `contracts/layer2/etna/EtnaStaking.sol:261-267; contracts/layer2/etna/iface/IEtnaStaking.sol:46-65`; tests: `test/layer2/etna/EtnaStakingSlash.t.sol:97-120,506-543`
- STAKE-4.1-32 — code: `contracts/layer2/etna/EtnaStaking.sol:273-279`; tests: `test/layer2/etna/EtnaStakingSlash.t.sol:180-202,336-364`
- STAKE-4.1-33 — code: `contracts/layer2/etna/EtnaStaking.sol:628-648,654-665; contracts/layer2/etna/libs/LibCometVote.sol:36-55; contracts/shared/etna/LibEtnaKeys.sol:81-92`; tests: `test/layer2/etna/EtnaStakingSlash.t.sol:320-333,367-406,409-428,443-456`
- STAKE-4.1-34 — code: `contracts/layer2/etna/EtnaStaking.sol:281-295`; tests: `test/layer2/etna/EtnaStakingSlash.t.sol:57-72,85-95,204-232,485-503; test/layer2/etna/audit/AuditT6_SlashForfeit.t.sol:39-56,79-95,173-189,192-211`
- STAKE-4.1-35 — code: `contracts/layer2/etna/EtnaStaking.sol:261-296`; tests: `test/layer2/etna/EtnaStakingSlash.t.sol:123-148`
- STAKE-4.1-37 — code: `contracts/layer2/etna/EtnaStaking.sol:104-107,628-648`; tests: `test/layer2/etna/EtnaStakingVectors.t.sol:317-359`
- STAKE-4.1-37a — code: `contracts/layer2/etna/EtnaStaking.sol:101,209,225,256,295,322,351`; tests: `test/layer2/etna/EtnaStakingLifecycle.t.sol:131-160; test/layer2/etna/EtnaStakingSlash.t.sol; test/layer2/etna/EtnaStakingForfeit.t.sol`
- STAKE-4.1-4 — code: `contracts/layer2/etna/EtnaStaking.sol:355-357,460-462,679-681`; tests: `test/layer2/etna/EtnaStakingRegister.t.sol:94-121; test/layer2/etna/invariants/EtnaStakingInvariant.t.sol:205-212`
- STAKE-4.1-40 — code: `contracts/layer2/etna/EtnaStaking.sol:185-188,305-306,326-327,331-335; contracts/shared/common/EssentialContract.sol:10,207`; tests: `test/layer2/etna/EtnaStakingConstructor.t.sol:161-203; test/layer2/etna/EtnaStakingSetMinStake.t.sol:174-184; test/layer2/etna/EtnaStakingRegistrar.t.sol`
- STAKE-4.1-40a — code: `contracts/layer2/etna/EtnaStaking.sol:326-328,580-591`; tests: `test/layer2/etna/EtnaStakingSetMinStake.t.sol:24-255`
- STAKE-4.1-40b — code: `contracts/layer2/etna/EtnaStaking.sol:331-335,403-405,488`; tests: `test/layer2/etna/EtnaStakingRegistrar.t.sol:32-228`
- STAKE-4.1-5 — code: `contracts/layer2/etna/EtnaStaking.sol:465-467,670-673`; tests: `test/layer2/etna/EtnaStakingRegister.t.sol:44-66`
- STAKE-4.1-6 — code: `contracts/shared/etna/LibEtnaKeys.sol:38-47`; tests: `test/shared/etna/LibEtnaKeys.t.sol`
- STAKE-4.1-7 — code: `contracts/shared/etna/LibEtnaKeys.sol:43-44,55`; tests: `test/layer2/etna/EtnaStakingRegister.t.sol:318-326; test/shared/etna/LibEtnaKeys.t.sol`
- STAKE-4.1-8 — code: `contracts/shared/etna/LibEtnaKeys.sol:53-67`; tests: `test/shared/etna/LibEtnaKeys.t.sol`
- STAKE-4.1-9 — code: `contracts/layer2/etna/EtnaStaking.sol:191-210`; tests: `test/layer2/etna/EtnaStakingRegister.t.sol:78-92,123-162,393-438`
- START-10-11 — code: `EtnaInbox.sol:228-232,457,486 (S<2^48 by uint48 param/cast); EtnaStaking.sol:71,151 (1<=nMax<=128)`; tests: `test/layer1/etna/EtnaInboxSwitch.t.sol:151-167; test/layer2/etna/EtnaStakingConstructor.t.sol`
- START-10-12 — code: `EtnaStaking.sol:82,152,185-188,580-582`; tests: `test/layer2/etna/EtnaStakingConstructor.t.sol; test/genesis/data/genesis_config_etna.js:23-24`
- START-10-13 — code: `EtnaStaking.sol:153-158,161`; tests: `test/layer2/etna/EtnaStakingConstructor.t.sol`
- START-10-15 — code: `LibCometVote.sol:18,36-43,52-55; EtnaStaking.sol:638-639`; tests: `test/layer2/etna/LibCometVote.t.sol`
- STOR-B-22 — code: `contracts/layer2/etna/EtnaStaking.sol:65;234;466`; tests: `test/layer2/etna/EtnaStakingLifecycle.t.sol`

### Topic Block start and committee

- BACKP-6.4-10 — code: `contracts/layer1/etna/impl/EtnaInbox.sol:449,592`; tests: `test/layer1/etna/invariants/EtnaInboxInvariant.t.sol:79-98`
- COMM-4.3-18 — code: `contracts/layer1/etna/impl/EtnaInbox.sol:356-361 (setFallbackKeys), 363-368 (setMinTotalStake), 402-404 (getFallbackKeys), 655-682 (checks/store), 202-226 (activate); contracts/shared/etna/LibEtnaKeys.sol:53-71`; tests: `test/layer1/etna/EtnaInboxFallbackKeys.t.sol; test/layer1/etna/EtnaVectors.t.sol:341-431 (vector-driven accepted/rejected lists and event bytes)`
- COMM-4.3-3 — code: `contracts/layer2/etna/EtnaStaking.sol:595-612`; tests: `test/layer2/etna/audit/AuditT5_BlockStart.t.sol:353`
- COMM-4.3-7 — code: `contracts/layer2/etna/EtnaStaking.sol:608`; tests: `test/layer2/etna/audit/AuditT5_BlockStart.t.sol:353`
- COMP-2-6 — code: `contracts/layer2/etna/EtnaStaking.sol:191-210;213-226;229-237;240-258;261-296;299-323;338-352`; tests: `test/layer2/etna/EtnaStakingVectors.t.sol:144`
- CONS-3.1-10 — code: `contracts/layer2/etna/EtnaStaking.sol:338-352`; tests: `test/layer2/etna/audit/AuditT5_BlockStart.t.sol:56`
- CONS-3.1-3 — code: `contracts/layer2/etna/EtnaStaking.sol:608`; tests: `test/layer2/etna/audit/AuditT5_BlockStart.t.sol:353`
- CONS-3.1-4 — code: `contracts/layer2/etna/libs/LibCometVote.sol:36-55`; tests: `test/layer2/etna/audit/AuditT5_BlockStart.t.sol:23`
- CONS-3.2-13 — code: `contracts/layer2/etna/EtnaStaking.sol:338-339,68`; tests: `test/layer2/etna/audit/AuditT5_BlockStart.t.sol:56,40`
- CONS-3.4-7a — code: `contracts/layer2/etna/EtnaStaking.sol:496-497,515-517,346`; tests: `test/layer2/etna/audit/AuditT5_BlockStart.t.sol:95,179`
- ENC-A-10c — code: `contracts/layer2/etna/EtnaStaking.sol:346`; tests: `test/layer2/etna/EtnaStakingOnBlockStart.t.sol:65-94`
- ENC-A-10d — code: `contracts/layer2/etna/EtnaStaking.sol:338`; tests: `test/layer2/etna/EtnaStakingVectors.t.sol:247`
- ENC-A-36c — code: `contracts/layer2/etna/EtnaStaking.sol:365-385;contracts/layer2/etna/iface/IEtnaStaking.sol:68-75`; tests: `test/layer2/etna/EtnaStakingVectors.t.sol:570-621`
- PARAM-11-7 — code: `contracts/layer2/etna/EtnaStaking.sol:82;151-152`; tests: `test/layer2/etna/EtnaStakingConstructor.t.sol:37;50`
- PARAM-11-7a — code: `contracts/layer2/etna/EtnaStaking.sol:153-157`; tests: `test/layer2/etna/EtnaStakingConstructor.t.sol:60`
- PARAM-11-7b — code: `contracts/layer2/etna/EtnaStaking.sol:158`; tests: `test/layer2/etna/EtnaStakingConstructor.t.sol:89`
- PARAM-11-7c — code: `contracts/layer2/etna/EtnaStaking.sol:153-157`; tests: `test/layer2/etna/EtnaStakingConstructor.t.sol:60`
- PARAM-11-7d — code: `contracts/layer2/etna/EtnaStaking.sol:74;341-343`; tests: `test/layer2/etna/EtnaStakingOnBlockStart.t.sol:479`
- STAKE-4.1-13b — code: `contracts/layer2/etna/EtnaStaking.sol:479-499,506-521,550-574,580-591`; tests: `test/layer2/etna/EtnaStakingSetMinStake.t.sol:24-62; test/layer2/etna/EtnaStakingOnBlockStart.t.sol; test/layer2/etna/invariants/EtnaStakingInvariant.t.sol:67-82`
- STAKE-4.1-14c — code: `contracts/layer2/etna/EtnaStaking.sol:213-226,550-574,580-591`; tests: `test/layer2/etna/EtnaStakingOnBlockStart.t.sol; test/layer2/etna/EtnaStakingSetMinStake.t.sol:64-85`
- STAKE-4.1-14e — code: `contracts/layer2/etna/EtnaStaking.sol:82,145-176,580-591,608`; tests: `test/layer2/etna/EtnaStakingConstructor.t.sol:50-59,183-203; test/layer2/etna/EtnaStakingSetMinStake.t.sol:161-172`
- STAKE-4.1-23a — code: `contracts/layer2/etna/EtnaStaking.sol:229-237,338-352,595-612`; tests: `test/layer2/etna/EtnaStakingOnBlockStart.t.sol:457-498; test/layer2/etna/audit/AuditT4_EtnaStaking.t.sol:23-57`
- STAKE-4.1-28a — code: `contracts/layer2/etna/EtnaStaking.sol:240-258`; tests: `test/layer2/etna/EtnaStakingLifecycle.t.sol:131-180`
- STAKE-4.1-40a — code: `contracts/layer2/etna/EtnaStaking.sol:326-328,580-591`; tests: `test/layer2/etna/EtnaStakingSetMinStake.t.sol:24-255`
- STAKE-4.2-4 — code: `contracts/layer2/etna/EtnaStaking.sol:338-352`; tests: `test/layer2/etna/audit/AuditT5_BlockStart.t.sol:56,75`
- STAKE-4.2-5 — code: `contracts/layer2/etna/EtnaStaking.sol:346,527-544`; tests: `test/layer2/etna/audit/AuditT5_BlockStart.t.sol:95,122`
- STAKE-4.2-6 — code: `contracts/layer2/etna/EtnaStaking.sol:550-574,351`; tests: `test/layer2/etna/audit/AuditT5_BlockStart.t.sol:145,179`
- STAKE-4.2-6a — code: `contracts/layer2/etna/EtnaStaking.sol:570-572,506-521`; tests: `test/layer2/etna/audit/AuditT5_BlockStart.t.sol:145`
- STAKE-4.2-7 — code: `contracts/layer2/etna/EtnaStaking.sol:349,595-612,365-385`; tests: `test/layer2/etna/audit/AuditT5_BlockStart.t.sol:333,353,382`
- STAKE-4.2-7a — code: `contracts/layer2/etna/EtnaStaking.sol:341-343,74`; tests: `test/layer2/etna/audit/AuditT5_BlockStart.t.sol:218,233,259,301`
- STAKE-4.2-8 — code: `contracts/layer2/etna/EtnaStaking.sol:533,557,599`; tests: `test/layer2/etna/audit/AuditT5_BlockStart.t.sol:453,478`
- STOR-B-21 — code: `contracts/layer2/etna/EtnaStaking.sol:38-58`; tests: `test/layer2/etna/EtnaStakingVectors.t.sol:144-159;test/layer2/etna/EtnaStakingLayout.t.sol:11-36`
- STOR-B-21a — code: `contracts/layer2/etna/EtnaStaking.sol:31-35;595-612`; tests: `test/layer2/etna/EtnaStakingVectors.t.sol:144-159`
- STOR-B-21b — code: `contracts/layer2/etna/EtnaStaking.sol:338-352;479-521;595-612`; tests: `test/layer2/etna/EtnaStakingLayout.t.sol:11-36`

### Topic Slashing and forfeiture

- COMP-2-6 — code: `contracts/layer2/etna/EtnaStaking.sol:191-210;213-226;229-237;240-258;261-296;299-323;338-352`; tests: `test/layer2/etna/EtnaStakingVectors.t.sol:144`
- ENC-A-43 — code: `contracts/layer2/etna/libs/LibCometVote.sol:120`; tests: `test/layer2/etna/EtnaStakingVectors.t.sol:297-315`
- ENC-A-44 — code: `contracts/layer2/etna/libs/LibCometVote.sol:98-140`; tests: `test/layer2/etna/EtnaStakingVectors.t.sol:297-315`
- ENC-A-45 — code: `contracts/layer2/etna/libs/LibCometVote.sol:146-207`; tests: `test/layer2/etna/LibCometVote.t.sol:39;test/layer2/etna/EtnaStakingVectors.t.sol:297-315`
- ENC-A-46 — code: `contracts/shared/etna/LibEtnaKeys.sol:81-92;contracts/layer2/etna/EtnaStaking.sol:654-665`; tests: `test/layer2/etna/EtnaStakingVectors.t.sol:297;312`
- ENC-A-54 — code: `contracts/layer2/etna/EtnaStaking.sol:213;299;326;331`; tests: `test/layer2/etna/EtnaStakingVectors.t.sol:408-569`
- ENC-A-55 — code: `contracts/layer2/etna/EtnaStaking.sol:299-323;326-328;331-335;355-405`; tests: `test/layer2/etna/EtnaStakingVectors.t.sol:408-569;570-621`
- FORF-4.4-1 — code: `contracts/layer2/etna/EtnaStaking.sol:299-307`; tests: `test/layer2/etna/EtnaStakingForfeit.t.sol:44-54`
- FORF-4.4-10 — code: `contracts/layer2/etna/EtnaStaking.sol:312`; tests: `test/layer2/etna/EtnaStakingForfeit.t.sol:161-169`
- FORF-4.4-11 — code: `contracts/layer2/etna/EtnaStaking.sol:316-320`; tests: `test/layer2/etna/EtnaStakingForfeit.t.sol:76-107`
- FORF-4.4-12 — code: `contracts/layer2/etna/EtnaStaking.sol:317,240-258`; tests: `test/layer2/etna/EtnaStakingForfeit.t.sol:139-159,310-321`
- FORF-4.4-13 — code: `contracts/layer2/etna/EtnaStaking.sol:299-323`; tests: `test/layer2/etna/EtnaStakingForfeit.t.sol:282-307`
- FORF-4.4-14 — code: `contracts/layer2/etna/EtnaStaking.sol:616-618,240-258`; tests: `test/layer2/etna/EtnaStakingForfeit.t.sol:139-159`
- FORF-4.4-15 — code: `contracts/layer2/etna/EtnaStaking.sol:261-296,313`; tests: `test/layer2/etna/EtnaStakingForfeit.t.sol:353-382`
- FORF-4.4-16 — code: `contracts/layer2/etna/EtnaStaking.sol:310,460-461`; tests: `test/layer2/etna/EtnaStakingForfeit.t.sol:226-235,310-321`
- FORF-4.4-17 — code: `contracts/layer2/etna/EtnaStaking.sol:311`; tests: `test/layer2/etna/EtnaStakingForfeit.t.sol:57-69,226-264`
- FORF-4.4-18 — code: `contracts/layer2/etna/EtnaStaking.sol:299-323`; tests: `test/layer2/etna/EtnaStakingForfeit.t.sol:183-199`
- FORF-4.4-19 — code: `contracts/layer2/etna/EtnaStaking.sol:306,316-322`; tests: `test/layer2/etna/EtnaStakingForfeit.t.sol:266-276,389-425`
- FORF-4.4-2 — code: `contracts/layer2/etna/EtnaStaking.sol:309-313`; tests: `test/layer2/etna/EtnaStakingForfeit.t.sol:226-264`
- FORF-4.4-20 — code: `contracts/layer2/etna/EtnaStaking.sol:310-313`; tests: `test/layer2/etna/EtnaStakingForfeit.t.sol:201-219`
- FORF-4.4-21 — code: `contracts/layer2/etna/EtnaStaking.sol:216,460`; tests: `test/layer2/etna/EtnaStakingForfeit.t.sol:310-321`
- FORF-4.4-3 — code: `contracts/layer2/etna/EtnaStaking.sol:299-323`; tests: `test/layer2/etna/EtnaStakingForfeit.t.sol:183-199`
- FORF-4.4-4 — code: `contracts/layer2/etna/EtnaStaking.sol:310-313`; tests: `test/layer2/etna/EtnaStakingForfeit.t.sol:226-264`
- FORF-4.4-5 — code: `contracts/layer2/etna/EtnaStaking.sol:299-323`; tests: `test/layer2/etna/EtnaStakingForfeit.t.sol:109-159`
- FORF-4.4-6 — code: `contracts/layer2/etna/EtnaStaking.sol:311`; tests: `test/layer2/etna/EtnaStakingForfeit.t.sol:57-69`
- FORF-4.4-7 — code: `contracts/layer2/etna/EtnaStaking.sol:315`; tests: `test/layer2/etna/EtnaStakingVectors.t.sol:359-402`
- FORF-4.4-9 — code: `contracts/layer2/etna/EtnaStaking.sol:322`; tests: `test/layer2/etna/EtnaStakingForfeit.t.sol:76-107`
- PARAM-11-11 — code: `contracts/layer2/etna/EtnaStaking.sol:145-161`; tests: `test/layer2/etna/EtnaStakingConstructor.t.sol:100;122;131`
- PARAM-11-12 — code: `contracts/layer2/etna/EtnaStaking.sol:160;315-323`; tests: `test/layer2/etna/EtnaStakingConstructor.t.sol:111`
- PARAM-11-14 — code: `contracts/layer1/etna/impl/EtnaInbox.sol:520;contracts/layer2/etna/EtnaStaking.sol:311`; tests: `test/layer1/etna/EtnaRecoveryAuthorization.t.sol:11;23`
- STAKE-4.1-21 — code: `contracts/layer2/etna/EtnaStaking.sol:283-296,312-323,550-574`; tests: `test/layer2/etna/EtnaStakingForfeit.t.sol; test/layer2/etna/EtnaStakingSlash.t.sol`
- STAKE-4.1-31 — code: `contracts/layer2/etna/EtnaStaking.sol:261-267; contracts/layer2/etna/iface/IEtnaStaking.sol:46-65`; tests: `test/layer2/etna/EtnaStakingSlash.t.sol:97-120,506-543`
- STAKE-4.1-32 — code: `contracts/layer2/etna/EtnaStaking.sol:273-279`; tests: `test/layer2/etna/EtnaStakingSlash.t.sol:180-202,336-364`
- STAKE-4.1-33 — code: `contracts/layer2/etna/EtnaStaking.sol:628-648,654-665; contracts/layer2/etna/libs/LibCometVote.sol:36-55; contracts/shared/etna/LibEtnaKeys.sol:81-92`; tests: `test/layer2/etna/EtnaStakingSlash.t.sol:320-333,367-406,409-428,443-456`
- STAKE-4.1-34 — code: `contracts/layer2/etna/EtnaStaking.sol:281-295`; tests: `test/layer2/etna/EtnaStakingSlash.t.sol:57-72,85-95,204-232,485-503; test/layer2/etna/audit/AuditT6_SlashForfeit.t.sol:39-56,79-95,173-189,192-211`
- STAKE-4.1-35 — code: `contracts/layer2/etna/EtnaStaking.sol:261-296`; tests: `test/layer2/etna/EtnaStakingSlash.t.sol:123-148`
- STAKE-4.1-37 — code: `contracts/layer2/etna/EtnaStaking.sol:104-107,628-648`; tests: `test/layer2/etna/EtnaStakingVectors.t.sol:317-359`
- STAKE-4.1-37a — code: `contracts/layer2/etna/EtnaStaking.sol:101,209,225,256,295,322,351`; tests: `test/layer2/etna/EtnaStakingLifecycle.t.sol:131-160; test/layer2/etna/EtnaStakingSlash.t.sol; test/layer2/etna/EtnaStakingForfeit.t.sol`
- SYNC-9.1-10 — code: `contracts/layer2/etna/EtnaStaking.sol:273-277`; tests: `test/layer2/etna/EtnaStakingSlash.t.sol:276-317`
- SYNC-9.1-7 — code: `contracts/layer2/etna/EtnaStaking.sol:261-267`; tests: `test/layer2/etna/EtnaStakingSlash.t.sol:75-83,180-202`
- SYNC-9.1-8 — code: `contracts/layer2/etna/EtnaStaking.sol:281-284`; tests: `test/layer2/etna/EtnaStakingSlash.t.sol:485-503`

### Topic Anchorless SignalService

- COMP-2-7 — code: `contracts/shared/signal/SignalService.sol:178-184;205-211;contracts/layer1/etna/impl/EtnaInbox.sol:253-259;600-604`; tests: `test/layer1/etna/EtnaInboxSwitch.t.sol:293;301;315`
- PARAM-11-12a — code: `contracts/layer1/etna/impl/EtnaInbox.sol:155-161;contracts/shared/signal/EtnaSignalService.sol:60-67`; tests: `test/layer1/etna/EtnaInboxSwitch.t.sol:60`
- PROOF-6.2-7 — code: `contracts/layer1/etna/impl/EtnaInbox.sol:600-604; contracts/shared/signal/EtnaSignalService.sol:60-67,70-79; contracts/shared/signal/SignalService.sol:178-184`; tests: `test/layer1/etna/EtnaInboxLand.t.sol:129-132; test/layer1/etna/EtnaInboxSwitch.t.sol:410-415`
- START-10-3 — code: `EtnaSignalService.sol:14,60-67,112-118; SignalService.sol:178-185`; tests: `test/layer2/core/EtnaGenesis.t.sol:15-33,34-56`
- START-10-5 — code: `EtnaInbox.sol:202-226,253-259,285-297,486-497; SignalService.sol:52,87-92,178-185,205-213,216-231; EtnaSignalService.sol:60-91`; tests: `test/layer1/etna/EtnaInboxGenesis.t.sol:96-171; EtnaInboxSwitch.t.sol:195-243; AuditT3_Startup.t.sol`

### Topic undefined

- COMP-2-5 — code: `contracts/layer1/etna/impl/EtnaInbox.sol:202-225;228-249;262-282;285-311;314-353;356-367`; tests: `test/layer1/etna/EtnaInboxGenesis.t.sol:141;test/layer1/etna/EtnaInboxSwitch.t.sol:94`
- COMP-2-6 — code: `contracts/layer2/etna/EtnaStaking.sol:191-210;213-226;229-237;240-258;261-296;299-323;338-352`; tests: `test/layer2/etna/EtnaStakingVectors.t.sol:144`
- COMP-2-7 — code: `contracts/shared/signal/SignalService.sol:178-184;205-211;contracts/layer1/etna/impl/EtnaInbox.sol:253-259;600-604`; tests: `test/layer1/etna/EtnaInboxSwitch.t.sol:293;301;315`
- COST-C-5 — code: `contracts/layer1/etna/impl/EtnaInbox.sol:24-40;555-582;262-282`; tests: `test/layer1/etna/EtnaVectors.t.sol:270-338`
- ENC-A-1 — code: `contracts/layer1/etna/impl/EtnaInbox.sol:50;53;69;contracts/layer2/etna/libs/LibCometVote.sol:18`; tests: `test/layer1/etna/EtnaVectors.t.sol:440`
- ENC-A-10c — code: `contracts/layer2/etna/EtnaStaking.sol:346`; tests: `test/layer2/etna/EtnaStakingOnBlockStart.t.sol:65-94`
- ENC-A-10d — code: `contracts/layer2/etna/EtnaStaking.sol:338`; tests: `test/layer2/etna/EtnaStakingVectors.t.sol:247`
- ENC-A-2 — code: `contracts/layer1/etna/impl/EtnaInbox.sol:206-208`; tests: `test/layer1/etna/EtnaVectors.t.sol:181`
- ENC-A-29 — code: `contracts/layer1/etna/impl/EtnaInbox.sol:477`; tests: `test/layer1/etna/EtnaVectors.t.sol:219-242`
- ENC-A-3 — code: `contracts/layer1/etna/iface/IEtnaInbox.sol:85-93`; tests: `test/layer1/etna/EtnaVectors.t.sol:83`
- ENC-A-30 — code: `contracts/layer1/etna/impl/EtnaInbox.sol:276`; tests: `test/layer1/etna/EtnaVectors.t.sol:219-242`
- ENC-A-31 — code: `contracts/layer1/etna/impl/EtnaInbox.sol:472`; tests: `test/layer1/etna/EtnaVectors.t.sol:219-242`
- ENC-A-32 — code: `contracts/layer1/etna/impl/EtnaInbox.sol:276`; tests: `test/layer1/etna/EtnaVectors.t.sol:219-242`
- ENC-A-33 — code: `contracts/layer1/etna/impl/EtnaInbox.sol:449;472`; tests: `test/layer1/etna/EtnaVectors.t.sol:244-267`
- ENC-A-34 — code: `contracts/layer1/etna/impl/EtnaInbox.sol:474-479`; tests: `test/layer1/etna/EtnaVectors.t.sol:270-301`
- ENC-A-35 — code: `contracts/layer1/etna/impl/EtnaInbox.sol:24-40;555-582`; tests: `test/layer1/etna/EtnaVectors.t.sol:270-338`
- ENC-A-36 — code: `contracts/layer1/etna/impl/EtnaInbox.sol:50;206-208`; tests: `test/layer1/etna/EtnaVectors.t.sol:181-213`
- ENC-A-36a — code: `contracts/layer1/etna/impl/EtnaInbox.sol:53;655-669;672-681`; tests: `test/layer1/etna/EtnaVectors.t.sol:344-433`
- ENC-A-36c — code: `contracts/layer2/etna/EtnaStaking.sol:365-385;contracts/layer2/etna/iface/IEtnaStaking.sol:68-75`; tests: `test/layer2/etna/EtnaStakingVectors.t.sol:570-621`
- ENC-A-36d — code: `contracts/layer1/etna/impl/EtnaInbox.sol:680;contracts/layer1/etna/iface/IEtnaInbox.sol:121`; tests: `test/layer1/etna/EtnaVectors.t.sol:344-392`
- ENC-A-36e — code: `contracts/layer1/etna/impl/EtnaInbox.sol:213;366;contracts/layer1/etna/iface/IEtnaInbox.sol:125`; tests: `test/layer1/etna/EtnaGovernanceVectors.t.sol:138-151`
- ENC-A-43 — code: `contracts/layer2/etna/libs/LibCometVote.sol:120`; tests: `test/layer2/etna/EtnaStakingVectors.t.sol:297-315`
- ENC-A-44 — code: `contracts/layer2/etna/libs/LibCometVote.sol:98-140`; tests: `test/layer2/etna/EtnaStakingVectors.t.sol:297-315`
- ENC-A-45 — code: `contracts/layer2/etna/libs/LibCometVote.sol:146-207`; tests: `test/layer2/etna/LibCometVote.t.sol:39;test/layer2/etna/EtnaStakingVectors.t.sol:297-315`
- ENC-A-46 — code: `contracts/shared/etna/LibEtnaKeys.sol:81-92;contracts/layer2/etna/EtnaStaking.sol:654-665`; tests: `test/layer2/etna/EtnaStakingVectors.t.sol:297;312`
- ENC-A-47 — code: `contracts/shared/etna/LibEtnaKeys.sol:38-47`; tests: `test/shared/etna/LibEtnaKeys.t.sol:64-122`
- ENC-A-48 — code: `contracts/shared/etna/LibEtnaKeys.sol:53-67`; tests: `test/shared/etna/LibEtnaKeys.t.sol:144-201`
- ENC-A-49 — code: `contracts/shared/etna/LibEtnaKeys.sol:73-75`; tests: `test/shared/etna/LibEtnaKeys.t.sol:222-234`
- ENC-A-49a — code: `contracts/layer2/etna/EtnaStaking.sol:86-94;408-414`; tests: `test/layer2/etna/EtnaStakingVectors.t.sol:43-83`
- ENC-A-5 — code: `contracts/layer1/etna/impl/EtnaInbox.sol:206-208;276;581;639;678;contracts/layer2/etna/libs/LibCometVote.sol:46`; tests: `test/layer1/etna/EtnaVectors.t.sol:219;344`
- ENC-A-50 — code: `contracts/shared/etna/LibEtnaKeys.sol:99-113`; tests: `test/shared/etna/LibEtnaKeys.t.sol:240-314`
- ENC-A-52 — code: `contracts/layer1/etna/impl/EtnaInbox.sol:370-379`; tests: `test/layer1/etna/EtnaRecoveryAuthorization.t.sol:42-84`
- ENC-A-53 — code: `contracts/layer1/etna/impl/EtnaInbox.sol:138;507-522`; tests: `test/layer1/etna/EtnaRecoveryAuthorization.t.sol:11-41`
- ENC-A-54 — code: `contracts/layer2/etna/EtnaStaking.sol:213;299;326;331`; tests: `test/layer2/etna/EtnaStakingVectors.t.sol:408-569`
- ENC-A-55 — code: `contracts/layer2/etna/EtnaStaking.sol:299-323;326-328;331-335;355-405`; tests: `test/layer2/etna/EtnaStakingVectors.t.sol:408-569;570-621`
- ENC-A-6 — code: `contracts/layer2/etna/libs/LibCometVote.sol:36-47`; tests: `test/layer2/etna/EtnaStakingVectors.t.sol:317-353`
- ENC-A-7 — code: `contracts/layer2/etna/libs/LibCometVote.sol:52-55`; tests: `test/layer2/etna/EtnaStakingVectors.t.sol:317;337-338`
- ENC-A-8 — code: `contracts/layer2/etna/libs/LibCometVote.sol:52-55;node_modules/solady/src/utils/Base64.sol:17-76`; tests: `test/layer2/etna/EtnaStakingVectors.t.sol:317`
- ENC-A-9 — code: `contracts/layer1/etna/impl/EtnaInbox.sol:521;contracts/layer2/etna/libs/LibCometVote.sol:36-47`; tests: `test/layer2/etna/EtnaStakingVectors.t.sol:317`
- MODEL-1-3 — code: `contracts/layer1/etna/impl/EtnaInbox.sol:262-282`; tests: `test/layer1/etna/EtnaInboxLand.t.sol:430`
- PARAM-11-11 — code: `contracts/layer2/etna/EtnaStaking.sol:145-161`; tests: `test/layer2/etna/EtnaStakingConstructor.t.sol:100;122;131`
- PARAM-11-11a — code: `contracts/layer2/etna/EtnaStaking.sol:101;163`; tests: `test/layer2/etna/EtnaStakingConstructor.t.sol:131`
- PARAM-11-11b — code: `contracts/layer2/etna/EtnaStaking.sol:137;175;331-335`; tests: `test/layer2/etna/EtnaStakingConstructor.t.sol:150`
- PARAM-11-12 — code: `contracts/layer2/etna/EtnaStaking.sol:160;315-323`; tests: `test/layer2/etna/EtnaStakingConstructor.t.sol:111`
- PARAM-11-12a — code: `contracts/layer1/etna/impl/EtnaInbox.sol:155-161;contracts/shared/signal/EtnaSignalService.sol:60-67`; tests: `test/layer1/etna/EtnaInboxSwitch.t.sol:60`
- PARAM-11-13 — code: `contracts/layer2/etna/EtnaStaking.sol:246`; tests: `test/layer2/etna/EtnaStakingLifecycle.t.sol`
- PARAM-11-14 — code: `contracts/layer1/etna/impl/EtnaInbox.sol:520;contracts/layer2/etna/EtnaStaking.sol:311`; tests: `test/layer1/etna/EtnaRecoveryAuthorization.t.sol:11;23`
- PARAM-11-5 — code: `contracts/layer1/etna/impl/EtnaInbox.sol:110;174-177;188;301-307;492-493`; tests: `test/layer1/etna/EtnaInboxGenesis.t.sol:73-86;test/layer1/etna/EtnaInboxSwitch.t.sol:158`
- PARAM-11-6 — code: `contracts/layer1/etna/impl/EtnaInbox.sol:66;95;170-173`; tests: `test/layer1/etna/EtnaInboxGenesis.t.sol:88-112`
- PARAM-11-6a — code: `contracts/layer1/etna/impl/EtnaInbox.sol:655-669;356-360`; tests: `test/layer1/etna/EtnaVectors.t.sol:344;394`
- PARAM-11-6b — code: `contracts/layer1/etna/impl/EtnaInbox.sol:363-367;412-414`; tests: `test/layer1/etna/EtnaGovernanceVectors.t.sol:138-151`
- PARAM-11-6c — code: `contracts/layer2/etna/EtnaStaking.sol:185-188;326-328;580-591`; tests: `test/layer2/etna/EtnaStakingConstructor.t.sol:161-194`
- PARAM-11-7 — code: `contracts/layer2/etna/EtnaStaking.sol:82;151-152`; tests: `test/layer2/etna/EtnaStakingConstructor.t.sol:37;50`
- PARAM-11-7a — code: `contracts/layer2/etna/EtnaStaking.sol:153-157`; tests: `test/layer2/etna/EtnaStakingConstructor.t.sol:60`
- PARAM-11-7b — code: `contracts/layer2/etna/EtnaStaking.sol:158`; tests: `test/layer2/etna/EtnaStakingConstructor.t.sol:89`
- PARAM-11-7c — code: `contracts/layer2/etna/EtnaStaking.sol:153-157`; tests: `test/layer2/etna/EtnaStakingConstructor.t.sol:60`
- PARAM-11-7d — code: `contracts/layer2/etna/EtnaStaking.sol:74;341-343`; tests: `test/layer2/etna/EtnaStakingOnBlockStart.t.sol:479`
- PARAM-11-8 — code: `contracts/layer1/etna/impl/EtnaInbox.sol:62;162-165;206-208`; tests: `test/layer1/etna/EtnaInboxGenesis.t.sol:31;39;test/layer1/etna/EtnaVectors.t.sol:181`
- STOR-B-13 — code: `contracts/layer1/etna/iface/IEtnaInbox.sol:96-106;contracts/layer1/etna/impl/EtnaInbox.sol:301-307;488-494;697-699`; tests: `test/layer1/etna/EtnaVectors.t.sol:114-137;test/layer1/etna/EtnaInboxSwitch.t.sol:146;158`
- STOR-B-15 — code: `contracts/layer1/etna/impl/EtnaInbox_Layout.sol:28;contracts/layer1/etna/impl/EtnaInbox.sol:300;377`; tests: `test/layer1/etna/EtnaRecoveryAuthorization.t.sol:11-41;60-71`
- STOR-B-15a — code: `contracts/layer1/etna/impl/EtnaInbox_Layout.sol:29;contracts/layer1/etna/impl/EtnaInbox.sol:543-547`; tests: `test/layer1/etna/EtnaVectors.t.sol:73-81;139-174`
- STOR-B-18 — code: `contracts/layer1/etna/impl/EtnaInbox.sol:138;146`; tests: `test/layer1/etna/EtnaInboxGenesis.t.sol:163-167`
- STOR-B-2 — code: `contracts/layer1/etna/impl/EtnaInbox_Layout.sol:21-22;contracts/layer1/etna/impl/EtnaInbox.sol:117-120;210`; tests: `test/layer1/etna/EtnaVectors.t.sol:45-71`
- STOR-B-20 — code: `contracts/layer2/etna/EtnaStaking.sol:77-78;422-426`; tests: `test/layer2/etna/EtnaStakingVectors.t.sol:144-153`
- STOR-B-21 — code: `contracts/layer2/etna/EtnaStaking.sol:38-58`; tests: `test/layer2/etna/EtnaStakingVectors.t.sol:144-159;test/layer2/etna/EtnaStakingLayout.t.sol:11-36`
- STOR-B-21a — code: `contracts/layer2/etna/EtnaStaking.sol:31-35;595-612`; tests: `test/layer2/etna/EtnaStakingVectors.t.sol:144-159`
- STOR-B-21b — code: `contracts/layer2/etna/EtnaStaking.sol:338-352;479-521;595-612`; tests: `test/layer2/etna/EtnaStakingLayout.t.sol:11-36`
- STOR-B-22 — code: `contracts/layer2/etna/EtnaStaking.sol:65;234;466`; tests: `test/layer2/etna/EtnaStakingLifecycle.t.sol`
- STOR-B-23 — code: `contracts/layer1/etna/impl/EtnaInbox.sol:545-546;contracts/layer1/etna/iface/IEtnaInbox.sol:73-93;96-106;contracts/layer2/etna/EtnaStaking.sol:26-35`; tests: `test/layer1/etna/EtnaVectors.t.sol:73-112;test/layer2/etna/EtnaStakingVectors.t.sol:144-159`
- STOR-B-24 — code: `contracts/layer2/etna/EtnaStaking.sol:26-35;contracts/layer1/etna/iface/IEtnaInbox.sol:73-82`; tests: `test/layer1/etna/EtnaVectors.t.sol:452-460`
- STOR-B-25 — code: `contracts/layer2/etna/EtnaStaking.sol:608;234;617;contracts/layer1/etna/impl/EtnaInbox.sol:589;594`; tests: `test/layer2/etna/EtnaStakingOnBlockStart.t.sol:522-543`
- STOR-B-3 — code: `contracts/layer1/etna/impl/EtnaInbox_Layout.sol:23;contracts/layer1/etna/iface/IEtnaInbox.sol:66-70`; tests: `test/layer1/etna/EtnaVectors.t.sol:45-71`
- STOR-B-5 — code: `contracts/layer1/etna/impl/EtnaInbox_Layout.sol:24-25;contracts/layer1/etna/impl/EtnaInbox.sol:125-129;356-367;672-681`; tests: `test/layer1/etna/EtnaInboxGenesis.t.sol:141-161`
- STOR-B-9 — code: `contracts/layer1/etna/iface/IEtnaInbox.sol:85-93;contracts/layer1/etna/impl/EtnaInbox.sol:486-499;588-598`; tests: `test/layer1/etna/EtnaVectors.t.sol:83-112`

### Topic 7: ANCHORLESS.md statements binding the SignalService contracts (41, counted separately from rule IDs)

- S3: Because the root is in parentBeaconBlockRoot, the EIP-4788 pre-execution call stores it in the beacon roots contract at 0x000F3df6D73280 — C; code: `contracts/shared/signal/EtnaSignalService.sol:13,112-116`; tests: `test/shared/signal/SignalService.t.sol:334-383`
- S4: L1 and L2 use the same EtnaSignalService implementation and storage layout — C; code: `contracts/shared/signal/EtnaSignalService.sol:12; contracts/shared/signal/SignalService_Layout.sol:21-24`; tests: `test/shared/signal/SignalService.t.sol:286-305`
- S4: Each stores only the counterpart chain's state root under the checkpoint height — C; code: `contracts/shared/signal/EtnaSignalService.sol:60-67`; tests: `test/shared/signal/SignalService.t.sol:307-323; test/layer1/etna/EtnaInboxSwitch.t.sol:410-415`
- S4: Both expose getStateRoot(uint64) with the same lookup and missing-root behavior as signal verification — C; code: `contracts/shared/signal/EtnaSignalService.sol:37-39,82-90`; tests: `test/shared/signal/SignalService.t.sol:325-332,358-383`
- S4: The SignalService resolves every root itself: from its own checkpoint store, and on L2 also from EIP-4788 — C; code: `contracts/shared/signal/EtnaSignalService.sol:82-90; contracts/shared/signal/SignalService.sol:305`; tests: `test/shared/etna/audit/AuditT7_SignalService.t.sol:59-77`
- S4: One immutable flag, usesBeaconRoots, turns on the L2 behavior: the contract then accepts a checkpoint only in a block whose own EIP-4788 — C; code: `contracts/shared/signal/EtnaSignalService.sol:16,31,61-64`; tests: `test/shared/signal/SignalService.t.sol:334-356; test/layer2/core/EtnaGenesis.t.sol:34-56`
- S4: It reads the boundary from the block, so no contract holds the fork time and the contract cannot disagree with the execution engines abo — C; code: `contracts/shared/signal/EtnaSignalService.sol:62`; tests: `test/layer2/core/EtnaGenesis.t.sol:34-56`
- S4: immutable configuration table (syncer Inbox/Anchor proxy, usesBeaconRoots false/true, remote counterpart proxy, pauser may be zero) — C; code: `contracts/shared/signal/SignalService.sol:37,40,43,87-94`; tests: `test/shared/signal/SignalService.t.sol:411-449; test/layer1/etna/EtnaInboxTestBase.sol:155-161`
- S4: These are all of the immutables the SignalService declares itself; fixed at implementation deployment, with no setter — C; code: `contracts/shared/signal/EtnaSignalService.sol:16; contracts/shared/signal/SignalService.sol:37-43`; tests: `-`
- S4: With usesBeaconRoots false, as on L1, the checkpoint store is the only root source and never closes — C; code: `contracts/shared/signal/EtnaSignalService.sol:61,86`; tests: `test/shared/signal/SignalService.t.sol:325-332; test/shared/etna/audit/AuditT7_SignalService.t.sol:101-113`
- S4: With it true, as on L2, the store closes by itself at the first Etna block — C; code: `contracts/shared/signal/EtnaSignalService.sol:61-64`; tests: `test/layer2/core/EtnaGenesis.t.sol:34-56`
- S4: Every SignalService has one syncer and reads no Inbox state — C; code: `contracts/shared/signal/SignalService.sol:178-180`; tests: `test/shared/signal/SignalService.t.sol:55-70,318-319`
- S4: on a switching L1 the Unzen Inbox's final checkpoints reach it through the EtnaInbox — C; code: `contracts/layer1/etna/impl/EtnaInbox.sol:253-259; contracts/layer1/core/impl/Inbox.sol:371-377; contracts/layer1/etna/README.md:44-46`; tests: `test/layer1/etna/EtnaInboxSwitch.t.sol:293-343`
- S4: Proof format: the existing single-hop HopProof. Its blockId is the remote block number of a saved checkpoint, or on L2 the timestamp of  — C; code: `contracts/shared/signal/ISignalService.sol:24-42`; tests: `test/shared/signal/SignalService.t.sol:358-383`
- S4: The SignalService uses a checkpoint when it holds one for that id and reads EIP-4788 otherwise; the choice does not depend on the block  — C; code: `contracts/shared/signal/EtnaSignalService.sol:82-90`; tests: `test/shared/etna/audit/AuditT7_SignalService.t.sol:59-77,79-99; test/shared/signal/SignalService.t.sol:354-355`
- S4: rootHash must equal the resolved root, and the account and storage proofs are checked against the counterpart SignalService. No caller-s — C; code: `contracts/shared/signal/SignalService.sol:301-312`; tests: `test/shared/signal/SignalService.t.sol:210-225,227-241`
- S4: No new checkpoints from the fork on: the L2 SignalService saves none in an Etna block. The checkpoints it saved before the fork stay usa — C; code: `contracts/shared/signal/EtnaSignalService.sol:61-64,82-90`; tests: `test/layer2/core/EtnaGenesis.t.sol:34-56; test/shared/signal/SignalService.t.sol:334-356`
- S4: Root resolution: _verifySignalReceived uses _getStateRoot for both the rootHash comparison and Merkle-proof verification — C; code: `contracts/shared/signal/SignalService.sol:305-312`; tests: `test/shared/signal/SignalService.t.sol:210-225`
- S4: The uint48 bound belongs only to the checkpoint lookup; the EIP-4788 path takes the full uint64 timestamp — C; code: `contracts/shared/signal/EtnaSignalService.sol:83-88`; tests: `test/shared/signal/SignalService.t.sol:358-383; test/shared/etna/audit/AuditT7_SignalService.t.sol:79-99`
- S4: An id with no checkpoint and no live EIP-4788 entry, a missing return value or a zero root rejects the proof with SS_CHECKPOINT_NOT_FOUN — C; code: `contracts/shared/signal/EtnaSignalService.sol:89,102-116; contracts/shared/signal/SignalService.sol:319`; tests: `test/shared/signal/SignalService.t.sol:195-208,358-383; test/shared/etna/audit/AuditT7_SignalService.t.sol:139-148`
- S4: No received-signal cache: the SignalService checks every proof against a root it resolves and writes nothing when it accepts one — C; code: `contracts/shared/signal/EtnaSignalService.sol:44-57,94-106`; tests: `test/shared/signal/SignalService.t.sol:385-405`
- S4: It rejects an empty proof with SS_EMPTY_PROOF, including for a signal that an Unzen implementation cached as received — C; code: `contracts/shared/signal/EtnaSignalService.sol:104`; tests: `test/shared/signal/SignalService.t.sol:385-405; test/shared/etna/audit/AuditT7_SignalService.t.sol:164-182`
- S4: proveSignalReceived verifies exactly like verifySignalReceived and returns 0, so a Bridge that still calls it keeps working — C; code: `contracts/shared/signal/EtnaSignalService.sol:44-57`; tests: `test/shared/etna/audit/AuditT7_SignalService.t.sol:184-199`
- S4: Checkpoint authorization: the shared implementation accepts checkpoints only from _authorizedSyncer, while its checkpoint store is open — C; code: `contracts/shared/signal/SignalService.sol:178-180`; tests: `test/shared/signal/SignalService.t.sol:55-70`
- S4: Storage: the shared SignalService keeps checkpoints in its current VERSION storage namespace, and the received-signal mapping of earlier — C; code: `contracts/shared/signal/SignalService.sol:52,68-74; contracts/shared/signal/SignalService_Layout.sol:21-24`; tests: `test/shared/signal/SignalService.t.sol:93-110,286-305`
- S4: L1 keeps VERSION = 1 so Unzen roots stay readable — C; code: `contracts/shared/signal/SignalService.sol:52; contracts/shared/signal/EtnaSignalService.sol:66,76`; tests: `test/shared/signal/SignalService.t.sol:286-305`
- S4: The record retains its old block-hash word and writes only the following stateRoot word. A nonzero stateRoot marks an existing record — C; code: `contracts/shared/signal/EtnaSignalService.sol:65-66,76-77`; tests: `test/shared/etna/audit/AuditT7_SignalService.t.sol:115-137`
- S4: The three-field checkpoint ABI is preserved: getCheckpoint returns zero in its hash field, including for legacy records, so reusing a he — C; code: `contracts/shared/signal/EtnaSignalService.sol:70-79`; tests: `test/shared/signal/SignalService.t.sol:286-305; test/layer1/etna/EtnaInboxSwitch.t.sol:410-415`
- S4: CheckpointSaved still emits the caller-supplied hash for indexers — C; code: `contracts/shared/signal/SignalService.sol:183`; tests: `test/shared/signal/SignalService.t.sol:307-323`
- S8: Checkpoint cutoff: the L2 SignalService rejects every saveCheckpoint in an Etna block, which it recognizes by the block's own nonzero EI — C; code: `contracts/shared/signal/EtnaSignalService.sol:61-64`; tests: `test/layer2/core/EtnaGenesis.t.sol:34-56; test/shared/etna/audit/AuditT7_SignalService.t.sol:150-162`
- S8: With it, such an anchorV4 reverts whenever it advances the anchor; otherwise it only rewrites the Anchor's own block state from real blo — C; code: `contracts/layer2/core/Anchor.sol:182-185; contracts/shared/signal/EtnaSignalService.sol:61-64`; tests: `test/layer2/core/EtnaGenesis.t.sol:34-56`
- S8: Checkpoints: the checkpoints the upgraded L2 SignalService saved before the fork stay in storage and usable in proofs; from the fork on  — C; code: `contracts/shared/signal/EtnaSignalService.sol:61-64,82-90`; tests: `test/shared/signal/SignalService.t.sol:334-356`
- S8: SignalService.saveCheckpoint and its authorized syncer stay for L1, where the EtnaInbox saves L2 to L1 checkpoints above the Etna start  — C; code: `contracts/layer1/etna/impl/EtnaInbox.sol:588-607,253-259; contracts/shared/signal/SignalService.sol:178-184`; tests: `test/layer1/etna/EtnaInboxSwitch.t.sol:293-343; test/layer1/etna/EtnaInboxLand.t.sol:102-116`
- S8: Storage namespace: The shared SignalService uses the VERSION storage namespace, while the L2 SignalService deployed before Etna uses fla — C; code: `contracts/shared/signal/SignalService.sol:73-74`; tests: `test/shared/signal/SignalService.t.sol:93-110,286-305`
- S8: In every block before Etna the new implementation accepts the Anchor's checkpoints and resolves roots from them as before, so the upgrad — C; code: `contracts/shared/signal/EtnaSignalService.sol:61-64,82-90`; tests: `test/shared/signal/SignalService.t.sol:334-356`
- S8: Checkpoints saved before the SignalService upgrade are no longer readable, so L1 to L2 processing waits until a post-upgrade CheckpointS — C; code: `contracts/shared/signal/SignalService.sol:319; contracts/shared/signal/EtnaSignalService.sol:76-77`; tests: `test/shared/signal/SignalService.t.sol:93-110`
- S8: A proof built against a checkpoint that the upgraded SignalService holds stays valid across the fork, and a timestamp that has left the  — C; code: `contracts/shared/signal/EtnaSignalService.sol:82-90`; tests: `test/shared/signal/SignalService.t.sol:354-355,358-383`
- S10: Proof checks: rootHash must equal the resolved root, the account proof must be non-empty, and an exclusion proof reverts. The signal sl — C; code: `contracts/shared/signal/SignalService.sol:301-312,164-175`; tests: `test/shared/signal/SignalService.t.sol:182-225,227-241`
- S10: Fork boundary: the L2 SignalService closes its checkpoint store in every block whose own EIP-4788 root is nonzero. It reads the boundar — C; code: `contracts/shared/signal/EtnaSignalService.sol:61-64`; tests: `test/layer2/core/EtnaGenesis.t.sol:34-56; test/shared/etna/audit/AuditT7_SignalService.t.sol:150-162`
- S10: EIP-4788 entries: a missing or overwritten entry reverts, and a missing EIP-4788 contract fails closed — C; code: `contracts/shared/signal/EtnaSignalService.sol:102-116`; tests: `test/shared/signal/SignalService.t.sol:334-356,358-383; test/shared/etna/audit/AuditT7_SignalService.t.sol:139-148`
- S10: Storage reset: switching the L2 SignalService to the VERSION namespace leaves the pre-upgrade checkpoints unreadable, and no Etna Signa — C; code: `contracts/shared/signal/EtnaSignalService.sol:104; contracts/shared/signal/SignalService.sol:68-74`; tests: `test/shared/signal/SignalService.t.sol:144-162,385-405`

## 6. Track A findings

**None.** No confirmed error in Etna's behaviour was found at the SHA: no caller without a privileged role
can cause loss, theft or lock of bridged funds or staked TAIKO, settle or record a checkpoint the rules
forbid, or break landing, recovery, exit, withdrawal or the start write; no privileged role can do more
than the specification permits; no storage or encoding difference from Appendices A/B that an off-chain
reader would hit. The strongest candidates (permissionless first `init` on the Inbox proxy; the payable
UUPS upgradeToAndCall surface; the pre-first-call double-sign bound; forfeit's check order; the wrong-S
start write) were all refuted by the rule text, a recorded choice or another guard on the call path, and
are itemised in section 8 (the two that show genuine ungoverned territory were kept as Track B items
B-02/B-03 instead of findings).

## 7. Track B questions

No decision and no severity are written for any Track B item; they are questions for the specification
owner.

### B-01: no rule states what the Inbox pause gates, and today it gates nothing
- Kind: gap
- Text: MODEL-1-3: "Pause does not affect `land`." contracts/layer1/etna/README.md records only that "`setFallbackKeys` and `setMinTotalStake` require initialization, ignore pause and are nonpayable." No rule states what the Inbox pause gates.
- Scenario: the Inbox owner pauses the Inbox (EssentialContract pause, owner- or pauser-only). The owner then calls any of recover, scheduleRules, scheduleStop, invalidateRecoveryNonce, setFallbackKeys, setMinTotalStake, setEtnaGenesis, saveCheckpoint, or anyone calls land. Every call executes normally; the pause changes nothing observable on any EtnaInbox entry point at the SHA.
- Why it matters: the specification binds "pause" only negatively for land (and only for the two setters in the contracts README) and nowhere positively. An operator who pauses the Inbox expecting recovery or scheduling to stop is not stopped, and no rule says what the pause is for. The SignalService's pause, by contrast, gates signal verification (SignalService.sol:124,141).
- Code today: no EtnaInbox function reads the pause flag; the gate exists only in EssentialContract (contracts/shared/common/EssentialContract.sol:150-158,209) and is applied by no Inbox entry point (EtnaInbox.sol:262-269 land, 285-294 recover, 314-353 schedule calls, 370-379 invalidateRecoveryNonce, 228-249 setEtnaGenesis, 253-259 saveCheckpoint).
- Would close it: a rule stating which Inbox entry points the pause gates (or that the Inbox pause is reserved/unused and why), aligned with MODEL-1-3.
- Existing question: Q1-1 ("'Not affected by pause' names no pause mechanism")
- Raised by: deepseek-v4-pro (daniel)

### B-02: START-10-1's "only its owner can initialize it" is unenforceable on-chain; the Inbox `init` is a permissionless first-caller-wins initializer
- Kind: gap
- Text: START-10-1: "Deploy the Inbox proxy (not yet initialized; only its owner can initialize it)". Vector 1.b rejects a non-owner initializing the proxy.
- Scenario: on a switching network the EtnaInbox proxy is deployed before the scheduling proposal (SWITCH.md section 3). If the deployment transaction did not run init(owner) in the proxy creation data, the proxy sits on-chain with _initialized = 0 and no owner; the first caller of init(attacker) becomes owner; proposal 2's upgradeToAndCall(impl, activate(...)) then reverts "Ownable: caller is not the owner" on every retry, so the config hash can never be written and setEtnaGenesis reverts NotInitialized forever. Because the L2 staking contract fixes this Inbox proxy (STAKE-4.1-37, EtnaStaking.sol:107) and chain_id binds it (ENC-A-6), the remedy is a new Inbox plus a staking re-point (START-10-16a).
- Why it matters: Inbox ownership controls the fallback key set that signs S + 1 and S + 2 (COMM-4.3-9), minTotalStake, upgrades and the rules schedule; the rule's one precondition is enforced nowhere on chain. The recorded choice (contracts/layer1/etna/README.md "The Inbox proxy is deployed on EtnaInbox with init(owner)"; DeployEtnaDevnet.s.sol:52-56) closes the window at deployment, so the residual is a deployment-procedure gap, not a live defect.
- Code today: init is a plain OpenZeppelin initializer (EtnaInbox.sol:197-201 via EssentialContract __Essential_init) — first caller wins.
- Would close it: a readiness-gate check that the L1 proxy's owner slot holds the DAO's address before proposal 2 executes (SWITCH.md section 3's readiness gate already checks the L2 staking proxy's owner and minStake but no L1 Inbox ownership), or documenting init-in-the-creation-transaction as a mandatory precondition of START-10-1.
- Existing question: Q10-1 ("The Inbox proxy's owner at deployment and recovery from a partial deployment are not stated")
- Raised by: deepseek-v4-pro (daniel)

### B-03: a low start write leaves Unzen-written checkpoints above the written start readable in the L1 SignalService, and no rule governs reading or voiding them
- Kind: gap
- Text: COMP-2-7: "Stores the checkpoints the Inbox writes (height, stateRoot) ... on a network that switched from Unzen it also holds the checkpoints the Unzen Inbox wrote at or below S (START-10-5)". START-10-5: its "`saveCheckpoint` accepts calls only from the Unzen Inbox, accepts any height while the start is unwritten and reverts for every height once it is written". Vector 8a.c: "The write succeeds. Nodes halt under SYNC-9-5a/7 and guests reject S's header." START-10-5c: "The start write reads the checkpoint at S saved by the Unzen proof and leaves it untouched."
- Scenario: the Unzen tip is S and checkpoints at S and S-1 were saved through the forwarder before the start. The designated multisig calls setEtnaGenesis(S-1) after ETNA_FORK_TIME with the cutoff reached and Unzen finalized: every on-chain gate passes (EtnaInbox.sol:228-249), the start is written at S-1 (test test_setEtnaGenesis_LatchesAnEarlierCheckpointedHeightOnce, EtnaInboxSwitch.t.sol:263-278). The forwarder now rejects new writes at every height (EtnaInbox.sol:257), but the Unzen-written checkpoint at height S (the true tip, above the written start) remains readable in the L1 SignalService: getCheckpoint(S)/getStateRoot(S) keep returning it.
- Why it matters: after a wrong (low) start write the SignalService holds Unzen-written checkpoints above the written start — a state COMP-2-7 does not describe — and no rule governs reading or voiding them. The stored root is a genuine Unzen-proven root, so it can only prove messages that existed on the abandoned chain, and Etna halts anyway under SYNC-9-5a/7 (the spec sanctions the latches-once behaviour), so the exposure is bounded; but nothing can remove or re-examine the records.
- Code today: stored records above the written start remain readable indefinitely (EtnaSignalService.sol:70-90; the L1 store never closes); the forwarder gate (EtnaInbox.sol:253-259) stops only new writes, and RECOV-8-27's voiding mechanism covers landing-written checkpoints and is "not bound here".
- Would close it: a rule that a low start write voids (or marks unreadable) Unzen-forwarded checkpoints above the written start, preserving the checkpoint at the written S (START-10-5c).
- Existing question: none (adjacent: Q10-7 asks the mirror-image case for Inbox landing writes at or below S once the start is written)
- Raised by: deepseek-v4-pro (daniel)

### B-04: the Vote ABI and checkRanges narrow the spec's full-range vote grammar, so a key holder's conflicting votes with out-of-stock-range height, round or partsTotal cannot be submitted for slashing
- Kind: gap
- Text: ENC-A-45: "every int64 and int32 value is encoded this way, with no range check, including timestamps that stock CometBFT itself would not sign: only the key holder can have signed them". ENC-A-44: "cv = [0x08 varint type] || [0x11 int64_le(height)] || [0x19 int64_le(round)] || ... psh = [0x08 varint total] || [0x12 len partsHash]". STAKE-4.1-31 names the vote fields without ranges.
- Scenario: a bond's key holder signs two conflicting votes (same type, height and round, different block ids) whose height carries a negative int64 pattern (>= 2^63), whose round carries a negative int64 pattern (>= 2^31), or whose partsTotal is in [2^31, 2^32). A reporter calls slashDoubleSign(generation, voteA, voteB).
- What happens: for height and round the call reverts InvalidVote in checkRanges (LibCometVote.sol:59-68: height == 0 or >= 2^63, round >= 2^31); for partsTotal the ABI field is uint32 (IEtnaStaking.sol:56) and the contract re-encodes the value as a plain uvarint (LibCometVote.sol:146-148) where the spec's int32 grammar sign-extends, so the recomputed sign bytes differ and ecrecover fails. In all cases the conflicting votes cannot slash, although the spec's encoding grammar covers them ("no range check") and only the key holder can have signed them.
- Why it matters: the slashing surface is narrower than the spec's own signature-possession principle; a key holder can sign conflicting out-of-stock-range votes with impunity. No consensus harm follows (such votes can appear in no stock commit; LIMIT-12-3 already notes slashing is same-round only), so this is a gap in the slashing grammar, not in safety. The shared vectors pin the contract's uint32 behaviour (vectors.json votes.cases[14] carries partsTotal = 4294967295), so code and vectors agree with each other and the divergence is against SPEC.md's int64/int32 grammar.
- Code today: IEtnaStaking.sol:46-65 (uint64 height, uint32 round, uint32 partsTotal, uint64 seconds, uint32 nanos); LibCometVote.sol:59-68 (checkRanges) and 146-168 (unsigned encodings for partsTotal/height/round, sign-extension only for timestampNanos).
- Would close it: state the submittable domain of height, round and partsTotal in STAKE-4.1-31 (stock ranges, or the full int64/int32 two's-complement domains with a matching ABI), and align ENC-A-45's "no range check" sentence with that decision.
- Existing question: none
- Raised by: deepseek-v4-pro (daniel)

## 8. Investigated and dismissed

One line each: the suspicion, then the rule, code line or recorded choice that clears it.

- OZ 4.9.6's payable UUPS upgradeToAndCall seemingly accepting ETH (LAND-6.1-1a) — cleared: no payable function, receive or fallback exists anywhere in the inheritance chain and every value-carrying path reverts end-to-end (probe test/layer1/etna/audit/AuditT1_EthEntryPoints.t.sol, 4/4 pass).
- land lacking a nonzero-lastBlockHash check — cleared: LAND-6.1-10 makes the reference toggle's check list exhaustive; adding a check the toggle does not list would itself violate the rule.
- The pre-first-block-start double-sign bound defaulting to lastGeneration == 0 (STAKE-4.1-32) — cleared: generation 0 is never a future generation and STAKE-4.1-32 keeps historical generation-0 evidence admissible forever, so 0 is the only conformant initial bound (EtnaStaking.sol:279).
- forfeit's ungoverned check order (flag, then validUntil, then balance) — cleared: FORF-4.4-17 ("Expired calls revert without cleanup") and STAKE-4.1-13a ("reverts without writing any state") hold under every order; only the error selector differs, which no rule binds (EtnaStaking.sol:310-313).
- setEtnaGenesis not checking S against the Unzen tip — cleared: LAND-6.1-8a trusts the multisig only for the height and sanctions the latches-once outcome; vector 8a.c accepts it (EtnaInbox.sol:243-245).
- uint48 truncations (exitHeight, lastFullStoreHeight, land h) at block.number >= 2^48 — cleared: unreachable (2^48 L2 blocks at 4 s is ~35.7M years; h < 2^48 is checked before the cast at EtnaInbox.sol:450).
- miss-count uint16 overflow at 65,535 — cleared: release fires at count >= missReleaseLimit <= 65,535 in the same call, discarding the counter before a wrap (EtnaStaking.sol:559-573).
- _countMisses word-rebuild mis-handling two missed seats in one 16-seat word — cleared: the rebuild writes only the incremented missed seats and resets the rest; probed with a two-seat test (EtnaStaking.sol:527-544).
- topUp overflow / snapshotTotalStake overflow / SafeCast.toUint64 power revert — cleared: checked arithmetic (EtnaStaking.sol:219), TAIKO's 10^27 supply bound, and a failing call hands signing to the fallback set (COMM-4.3-3a backstop).
- withdrawalDelay >= U + E + 1 + evidence window not checked in the constructor — cleared: U is L1-only state invisible on L2; STAKE-4.1-28a assigns the bound to deployment ("deployment requires"), the genesis generator enforces it, and the recorded value 302,529 satisfies it (contracts/layer1/etna/README.md:99-100).
- Re-registering a key after withdrawal — cleared: keyBond is written once and never cleared; KeyAlreadyUsed (STAKE-4.1-4, EtnaStaking.sol:460).
- base64 chain_id padding (49 vs 48 bytes) — cleared: solady Base64's third argument is noPadding; chain_id is exactly 48 ASCII bytes, pinned by vectors.
- Nil-vote 0x22 block_id omission differing from stock CometBFT — cleared: generate.py asserts byte-equality between the appendix-A reference and stock CometBFT v0.40.1 VoteSignBytes for all 29 vector cases.
- High-S or V >= 2 vote signatures being rejected — cleared: CONS-3.1-3 and ENC-A-46 require low-s and V in {0,1}, and stock secp256k1eth produces only such signatures.
- Base SignalService._storeCheckpoint requiring a nonzero blockHash while the Etna override writes only stateRoot — cleared: the Etna override replaces _storeCheckpoint (EtnaSignalService.sol:60-67); ANCHORLESS.md section 4 "Storage" documents the root-only store and the zero-hash ABI.
- L1 getStateRoot reverting SS_CHECKPOINT_NOT_FOUND (not SS_INVALID_BLOCK_ID) above uint48.max — cleared: no rule binds error selectors; ANCHORLESS.md section 8 documents NOT_FOUND as the transient signal relayers retry.
- saveCheckpoint and the forwarder ignoring pause — cleared: intentional under MODEL-1-3 (pause does not affect land); no rule pauses checkpoint saves (kept as B-01, which covers the Inbox-side gap).
- Ring-buffer aliasing letting a fabricated future blockId resolve to an older authenticated root — cleared: the resolved root is always an authenticated L1 root and L1 signal slots are never cleared, so an older root can never accept an unsent signal (ANCHORLESS.md sections 3, 5).
- The golden-touch key forging checkpoints through a pre-fork anchorV4 — cleared: the L2 cutoff closes saves in Etna blocks and anchorV4 saves only when the anchor advances (EtnaSignalService.sol:61-64, Anchor.sol:182-185).
- Old flat received-signal caches surviving the L2 upgrade enabling empty-proof replay — cleared: EtnaSignalService rejects empty proofs before the cache read and the VERSION-namespaced store cannot see flat records (EtnaSignalService.sol:94-106).
- Direct calls to the implementation's init/activate/setEtnaGenesis — cleared: _disableInitializers leaves the implementation's _configHash zero forever; the forwarder's pass-through dies at the SignalService (SS_UNAUTHORIZED) (probe AuditT3_Startup.t.sol).
- Unzen prove saving a checkpoint before verifier success — cleared: the whole prove call reverts atomically, so no unproven checkpoint can persist (Inbox.sol:328-397).
- recover's reentrancy against land/invalidateRecoveryNonce — cleared: the three share one nonReentrant lock (RECOV-8.3-19, EssentialContract.sol:214-219); probed by AuditT2_Recovery.t.sol.
- recover's generation+1 or nonce+1 wrapping — cleared: checked arithmetic reverts the whole call (RECOV-8-47, RECOV-8.3-11).
- generation-record overwrite by a second recover — cleared: each recover writes a fresh generation (incremented), and land/recover never touch the start's record (RECOV-8.4-4).
- Landings or recover rewriting the start (START-10-5c) — cleared: land settles only h > c >= S, recover writes only generations >= 1, and _writeStart runs once (EtnaInbox.sol:436-483, 285-308).

## Appendix: files written by this audit

- applicability.csv — one row per `rule` in INDEX.md (544 rows: id, disposition, topics, code, tests, reviewed, note).
- poc/ — copies of the seven new untracked Foundry audit files (66 tests, all passing at the SHA):
  AuditT1_EthEntryPoints.t.sol, AuditT2_Recovery.t.sol, AuditT3_Startup.t.sol, AuditT4_EtnaStaking.t.sol,
  AuditT5_BlockStart.t.sol, AuditT6_SlashForfeit.t.sol, AuditT7_SignalService.t.sol.

Working tree at finish: git status --porcelain shows only the untracked audit files under
test/layer1/etna/audit/, test/layer2/etna/audit/, test/shared/etna/audit/ plus the pre-existing
untracked etna-audit-report-15158315.md at the repo root, which predates this audit and was left
untouched. No tracked file was modified.