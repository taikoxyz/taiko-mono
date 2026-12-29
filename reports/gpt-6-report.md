# Etna contract conformance review

## Summary

| Run field | Value |
| --- | --- |
| AUDITOR_ID | GPT-6 |
| OPERATOR | dantaik (connected GitHub account) |
| Date | 2026-12-29 UTC |
| Repository | `https://github.com/taikoxyz/taiko-mono` |
| SHA | `15158315ed5e48bf942ea5f18c4f702fe68eb383` |
| REPORT_DIR | `/workspace/etna-reports/GPT-6` |
| Toolchain | Forge 1.4.2 (828441d2), solc 0.8.30+commit.73712a01, Node.js 22.23.4, pnpm 12.21.0, Python 3.12.14 |
| Review status | Partial, independent contract conformance review |

**No contract issue confirmed.** Track A has 0 Critical, 0 High, 0 Medium and 0 Low findings in the reviewed subset. Track B has 1 asset-mismatch question.

All 360 baseline tests passed. The separate Unzen cutoff test also passed. Of 260 applicable rules, 83 have a traced contract clause and a comparison with the relevant vectors. The other 177 remain unreviewed. This report provides no security clearance or launch recommendation.

## Scope

I worked alone on a detached checkout at the requested SHA. Paths below are relative to `packages/protocol` unless otherwise marked. The full specification was loaded and indexed by rule marker. I read the relevant text and examples for the reported checks. I did not complete a full line-by-line reading of every document or every contract path. The reviewed subset covers ordinary behavior, interfaces, encodings, layout and consistency of the documentation. Vulnerability discovery, attack scenarios and exploit tests against this real project were excluded.

| Area | Files at the pinned revision |
| --- | --- |
| L1 Etna | `contracts/layer1/etna/impl/EtnaInbox.sol`, `impl/EtnaInbox_Layout.sol`, `iface/IEtnaInbox.sol` under the same Etna directory |
| L2 Etna | `contracts/layer2/etna/EtnaStaking.sol`, `EtnaStaking_Layout.sol`, `iface/IEtnaStaking.sol`, `libs/LibCometVote.sol` under the same Etna directory |
| Shared keys | `contracts/shared/etna/LibEtnaKeys.sol` |
| SignalService | Under `contracts/shared/signal/` the files are `EtnaSignalService.sol`, `SignalService.sol`, `ICheckpointStore.sol`, `ISignalService.sol`, `SignalService_Layout.sol` and `SignalServiceForkRouter_Layout.sol` |
| Unzen handoff | `contracts/layer1/core/impl/Inbox.sol` and `contracts/layer1/core/iface/IInbox.sol` for the cutoff, checkpoint forwarding and views used by the start write |
| Initial configuration | `script/layer1/etna/DeployEtnaDevnet.s.sol` and `script/layer2/build_etna_genesis.py` for the L1 wiring and genesis account overlay |

`git grep -il etna -- contracts` returned 13 paths, including `contracts/layer1/etna/README.md`. It omitted the Unzen implementation, the base SignalService and both signal layout files. No extra Solidity implementation appeared. The fork-router file documents the legacy prefix. There is no separate EtnaSignalService layout file. Resolving imports with solc yielded 62 source units, including 35 local units and 27 dependencies, with 91 import edges. `imports.json` records those edges. Resolving an import does not establish behavioral coverage of its contents.

I assumed disabled forced inclusion, an empty queue and the two proposals executed as described in SWITCH §3. Proposal guards, scheduling operations, postponement and rehearsals were excluded. No other audit, project board, issue, pull request or later revision was consulted. The deployment README describes broadcast, genesis and RPC operations. I did not follow those instructions. No transaction was sent or result published.

## Commands and results

### Baseline

I used a fresh SHA-only clone because the preloaded working tree had a different HEAD and lacked the requested object. I left that tree untouched. The tool environment came from `source /workspace/.taiko-tools/activate`. The pinned root’s package manager was `pnpm@12.21.0`. I ran installation at the root before any build. `R` denotes REPORT_DIR. A dash means the command ran no test cases.

| Command | Exit | Passed | Failed | Skipped |
| --- | ---: | ---: | ---: | ---: |
| `git clone --revision=15158315ed5e48bf942ea5f18c4f702fe68eb383 --depth=1 https://github.com/taikoxyz/taiko-mono /workspace/etna-pinned` | 0 | — | — | — |
| `git checkout 15158315ed5e48bf942ea5f18c4f702fe68eb383` | 0 | — | — | — |
| `git rev-parse HEAD` | 0 | — | — | — |
| `pnpm install` | 0 | — | — | — |
| `FOUNDRY_PROFILE=layer1 forge test --match-path 'test/layer1/etna/**/*.t.sol'` | 0 | 135 | 0 | 0 |
| `FOUNDRY_PROFILE=layer2 forge test --match-path 'test/layer2/etna/**/*.t.sol'` | 0 | 170 | 0 | 0 |
| `FOUNDRY_PROFILE=layer2 forge test --match-path 'test/layer2/core/EtnaGenesis.t.sol'` | 0 | 2 | 0 | 0 |
| `FOUNDRY_PROFILE=shared forge test --match-path 'test/shared/etna/**/*.t.sol'` | 0 | 21 | 0 | 0 |
| `FOUNDRY_PROFILE=shared forge test --match-path 'test/shared/signal/**/*.t.sol'` | 0 | 32 | 0 | 0 |
| `python3 docs/etna/rules/tools/check.py` | 0 | 4 groups | 0 | 1 optional |
| **Foundry baseline** | **0** | **360** | **0** | **0** |

The checker printed `ALL CHECKS PASSED` for markers, index, assets and links/tables. Its optional migration-purity check requires a separate base revision and was skipped by the requested invocation. The independent count was 544 rules, 35 limitations, 10 assumptions and 164 retired entries, giving 589 live IDs.

### Supplemental verification

| Command | Exit | Result |
| --- | ---: | --- |
| `forge --version`, `"$FOUNDRY_SOLC" --version`, `node --version`, `pnpm --version`, `python3 --version` | 0 each | Versions in Summary |
| `git grep -il etna -- contracts` | 0 | 13 paths |
| `FOUNDRY_PROFILE=layer1 forge test --match-path 'test/layer1/core/inbox/InboxPropose.t.sol' --match-test test_propose_CutoffClosesProposalsButAllowsFinalProof` | 0 | 1 passed, 0 failed, 0 skipped |
| `FOUNDRY_PROFILE=layer1 forge inspect EtnaInbox storage-layout --json` | 0 | Layout obtained |
| `FOUNDRY_PROFILE=layer1 forge inspect Inbox storage-layout --json` | 0 | Layout obtained |
| `FOUNDRY_PROFILE=layer2 forge inspect EtnaStaking storage-layout --json` | 0 | Layout obtained |
| `FOUNDRY_PROFILE=shared forge inspect SignalService storage-layout --json` | 0 | Layout obtained |
| `FOUNDRY_PROFILE=shared forge inspect EtnaSignalService storage-layout --json` | 0 | Layout obtained |
| `python3 "$R/layout.py"` | 0 after correction | Direct solc compilation and namespace inspection |
| `python3 "$R/layout.py" --forge` | 0 | 5 Forge outputs compared, 0 differences in the tested fields |
| `node "$R/vectors.cjs"` | 0 | 16 comparison groups passed, 0 failed |
| `python3 "$R/validate.py"` | 0 | 544 unique rows in index order and 202 distinct test locations verified |
| `git diff --exit-code HEAD --` and `git status --porcelain` | 0 each | Clean. All 29 index-hidden protocol files were also byte-compared with HEAD |
 
**Blockers and corrections.** No baseline blocker remains. Initial tool lookup, lookup of the SHA in the preloaded tree, a probe for a root `.npmrc` and an optional Python Keccak import failed. The pinned clone, prepared toolchain and lockfile-installed ethers 5.7.2 supplied the needed inputs. The first local import-inventory script used the source file ID for an AST lookup and exited 1. I corrected it to use the source-unit AST ID and reran it successfully. A combined vector read exceeded the tool output limit. I reloaded the affected sections and checked that all 544 IDs had vector content. The command transcript and test logs are included in the evidence archive. No tracked file needed restoration.

## Coverage

| Topic | Applicable C | Reviewed | ANCHORLESS applicable | ANCHORLESS reviewed |
| --- | ---: | ---: | ---: | ---: |
| 1. Landing and settlement | 71 | 25 | — | — |
| 2. Recovery and governance | 90 | 21 | — | — |
| 3. Startup and switch | 52 | 18 | — | — |
| 4. Staking lifecycle | 85 | 18 | — | — |
| 5. Block start and committee | 72 | 17 | — | — |
| 6. Slashing and forfeiture | 66 | 16 | — | — |
| 7. Anchorless SignalService | 12 | 3 | 16 | 14 |
| **Overall** | 260 | 83 | 16 | 14 |

A rule appears in every topic touched by its contract clause and once overall. The CSV records 260 C and 284 X dispositions. No entire rule was exclusively E. START-10-5d has an in-scope cutoff and forwarding clause even though its proposal checks are excluded. The CSV identifies the component responsible for each X row. No limitation, assumption or retired ID enters the counts.

**Meaning of reviewed.** A `y` indicates a source trace, comparison with the applicable accept and reject cases, and a located test that ran successfully. A design vector describing a different implementation was evaluated against the actual declaration or code. This does not mean that every prose vector has a separate executable test. For mixed rules the result covers only the contract clause in the CSV. The 177 unreviewed C rows have navigation references only. I did not count a passing test, a resolved import or a source match alone as a review.

**Limits.** The landing harness uses MockLandProofVerifier. I checked the call shape against `contracts/layer1/verifiers/IProofVerifier.sol:18` and the statement encoding against the shared fixtures. I did not run production proofs. MockUnzenInbox was supplemented by the real Unzen implementation and its cutoff test. Genesis uses synthetic predeploys. The run did not reproduce a historical proxy migration, determine actual deployed immutables or verify node, guest or DAO behavior. The threat model and privileged actions described in SPEC §§1 and 8.1 were taken as given. Adversarial security analysis and exhaustive cross-contract sequences remain outside this report.

## Rule-to-code evidence

### Shared checks

- **Storage.** Direct solc output and Forge agreed on slot, byte offset and width. The checked-in layout files matched 22 rows for EtnaInbox, 11 for EtnaStaking and 15 for SignalService. EtnaSignalService retained those same 15 rows. I compiled a layout probe in memory to expose the otherwise invisible staking struct. No Solidity source was added to the checkout.
- **Inbox.** Slots 251–260 contain the Appendix B fields. The checkpoint takes two words, a landing takes three, and a generation record takes five. The dynamic fallback array starts at slot 261, with two words per element from the hashed base. The 39-word gap starts at 262. The inherited gap at 202 has 49 words.
- **Staking.** The calculated base for `taiko.etna.staking` is `0x5cfa9ae4fa3ccb6db5189dbaff84335bb566ebd2f7442638272a1d81ccb19e00`. T through T+2 are height, total and the key-to-seat mapping. T+3 through T+258 hold the 128 two-word records. Offsets 259, 260 and 261 hold the key lookup, bonds and count. Seat IDs occupy 262–389, counters 390–397, and occupancy, generation and last full store share 398 at bytes 0, 16 and 22. Forfeitures, minimum and allowlist occupy 399–401. The bond’s first word packs owner, prefix, presence, seat and exit at byte offsets 0, 20, 21, 22 and 23. X and principal occupy the next two words.
- **Shared vectors.** Using the compiled ABI and `<root>/testdata/etna_vectors/vectors.json` schema 13, I round-tripped 29 calls, 17 return payloads and 11 events. I compared five block-start payloads, one config, 19 leaves, six cut lists, two statements, four fallback lists, five domains, 12 registration digests, six compressed keys, 29 vote signers, three record slot examples, six mapping positions and seven forfeiture amounts. These are sample counts and overlap the Solidity suites.

Each table lists the reviewed rules for that topic. The CSV also carries the unreviewed rows. Source and test references use the exact pinned checkout. The first column names the contract clause being counted.

### 1. Landing and settlement

The `land` ABI takes a six-field tuple followed by `bytes32[]` and `bytes`. Its selector is `0x8c825a70`. The implementation reads the parent record at p, checks the interior list length and compares the current checkpoint leaf when c exceeds p. It hashes the supplied list in order. The one-block case hashes an empty byte string. Both 480-byte statement preimages reproduced the vector digests. The call to the verifier supplies age zero. These checks cover the statement passed to the verifier. Proof validity and the guest’s authentication of every other leaf remain outside this result.

| Rule and checked clause | Source | Test |
| --- | --- | --- |
| DATA-5.2-1 · One to six blob hashes | `contracts/layer1/etna/impl/EtnaInbox.sol:47`<br>`contracts/layer1/etna/impl/EtnaInbox.sol:628` | `test/layer1/etna/EtnaInboxLand.t.sol:376` |
| LAND-6.1-7 · Interior leaf count | `contracts/layer1/etna/impl/EtnaInbox.sol:472` | `test/layer1/etna/EtnaInboxLand.t.sol:49`<br>`test/layer1/etna/EtnaInboxLand.t.sol:89` |
| LAND-6.1-12 · Leaves checked before the verifier call | `contracts/layer1/etna/impl/EtnaInbox.sol:274`<br>`contracts/layer1/etna/impl/EtnaInbox.sol:277` | `test/layer1/etna/EtnaInboxLand.t.sol:89`<br>`test/layer1/etna/EtnaInboxLand.t.sol:270` |
| LAND-6.1-13 · LandInput tuple and cut encoding | `contracts/layer1/etna/iface/IEtnaInbox.sol:52`<br>`contracts/layer1/etna/impl/EtnaInbox.sol:262`<br>`contracts/layer1/etna/impl/EtnaInbox.sol:276`<br>`contracts/layer1/etna/impl/EtnaInbox.sol:477` | `test/layer1/etna/EtnaVectors.t.sol:244`<br>`test/layer1/etna/EtnaVectors.t.sol:219` |
| PROOF-6.2-1 · Verifier immutable in the implementation | `contracts/layer1/etna/impl/EtnaInbox.sol:84`<br>`contracts/layer1/etna/impl/EtnaInbox.sol:179` | `test/layer1/etna/EtnaInboxGenesis.t.sol:49`<br>`test/layer1/etna/EtnaInboxLand.t.sol:472` |
| PROOF-6.2-2 · Verifier call interface | `contracts/layer1/etna/impl/EtnaInbox.sol:277` | `test/layer1/etna/EtnaInboxLand.t.sol:472` |
| PROOF-6.2-7 · Checkpoint available to the bridge | `contracts/layer1/etna/impl/EtnaInbox.sol:600`<br>`contracts/shared/signal/EtnaSignalService.sol:70`<br>`contracts/shared/signal/EtnaSignalService.sol:82` | `test/layer1/etna/EtnaInboxLand.t.sol:118`<br>`test/shared/signal/SignalService.t.sol:307`<br>`test/shared/signal/SignalService.t.sol:286` |
| PROOF-6.2-8 · Statement parent fields | `contracts/layer1/etna/impl/EtnaInbox.sol:453`<br>`contracts/layer1/etna/impl/EtnaInbox.sol:570` | `test/layer1/etna/EtnaVectors.t.sol:304`<br>`test/layer1/etna/EtnaInboxLand.t.sol:70` |
| PROOF-6.2-38 · Ordered blob hash list in statement | `contracts/layer1/etna/impl/EtnaInbox.sol:579`<br>`contracts/layer1/etna/impl/EtnaInbox.sol:628` | `test/layer1/etna/EtnaInboxLand.t.sol:389` |
| PROOF-6.2-43 · Packed interior cut list in statement | `contracts/layer1/etna/impl/EtnaInbox.sol:276`<br>`contracts/layer1/etna/impl/EtnaInbox.sol:580` | `test/layer1/etna/EtnaVectors.t.sol:219` |
| BACKP-6.4-2 · Bounded U and commitment | `contracts/layer1/etna/impl/EtnaInbox.sol:62`<br>`contracts/layer1/etna/impl/EtnaInbox.sol:163`<br>`contracts/layer1/etna/impl/EtnaInbox.sol:207` | `test/layer1/etna/EtnaInboxGenesis.t.sol:31`<br>`test/layer1/etna/EtnaInboxGenesis.t.sol:39`<br>`test/layer1/etna/EtnaVectors.t.sol:181` |
| BACKP-6.4-9 · U fixed in implementation | `contracts/layer1/etna/impl/EtnaInbox.sol:107`<br>`contracts/layer1/etna/impl/EtnaInbox.sol:187`<br>`contracts/layer1/etna/impl/EtnaInbox.sol:207` | `test/layer1/etna/EtnaVectors.t.sol:181` |
| START-10-10 · U range only | `contracts/layer1/etna/impl/EtnaInbox.sol:62`<br>`contracts/layer1/etna/impl/EtnaInbox.sol:163` | `test/layer1/etna/EtnaInboxGenesis.t.sol:31`<br>`test/layer1/etna/EtnaInboxGenesis.t.sol:39` |
| START-10-18 · Lower bound on maximum batch size | `contracts/layer1/etna/impl/EtnaInbox.sol:171` | `test/layer1/etna/EtnaInboxGenesis.t.sol:88`<br>`test/layer1/etna/EtnaInboxGenesis.t.sol:100` |
| PARAM-11-8 · U range and config commitment | `contracts/layer1/etna/impl/EtnaInbox.sol:163`<br>`contracts/layer1/etna/impl/EtnaInbox.sol:207` | `test/layer1/etna/EtnaInboxGenesis.t.sol:31`<br>`test/layer1/etna/EtnaInboxGenesis.t.sol:39`<br>`test/layer1/etna/EtnaVectors.t.sol:181` |
| ENC-A-3 · Three landing words | `contracts/layer1/etna/iface/IEtnaInbox.sol:85`<br>`contracts/layer1/etna/impl/EtnaInbox.sol:132` | `test/layer1/etna/EtnaVectors.t.sol:83`<br>`test/layer1/etna/EtnaInboxGenesis.t.sol:141` |
| ENC-A-29 · Frontier leaf encoding | `contracts/layer1/etna/impl/EtnaInbox.sol:475`<br>`contracts/layer1/etna/impl/EtnaInbox.sol:477` | `test/layer1/etna/EtnaVectors.t.sol:219`<br>`test/layer1/etna/EtnaInboxLand.t.sol:270` |
| ENC-A-30 · Packed leaf hash | `contracts/layer1/etna/impl/EtnaInbox.sol:276` | `test/layer1/etna/EtnaVectors.t.sol:219` |
| ENC-A-32 · Empty leaf hash | `contracts/layer1/etna/impl/EtnaInbox.sol:276`<br>`contracts/layer1/etna/impl/EtnaInbox.sol:472` | `test/layer1/etna/EtnaInboxLand.t.sol:49`<br>`test/layer1/etna/EtnaVectors.t.sol:219` |
| ENC-A-33 · Length and settled boundary | `contracts/layer1/etna/impl/EtnaInbox.sol:449`<br>`contracts/layer1/etna/impl/EtnaInbox.sol:472` | `test/layer1/etna/EtnaInboxLand.t.sol:89`<br>`test/layer1/etna/EtnaInboxLand.t.sol:139` |
| ENC-A-34 · Frontier leaf comparison before verifier | `contracts/layer1/etna/impl/EtnaInbox.sol:474`<br>`contracts/layer1/etna/impl/EtnaInbox.sol:277` | `test/layer1/etna/EtnaInboxLand.t.sol:270`<br>`test/layer1/etna/EtnaInboxLand.t.sol:289` |
| ENC-A-35 · Ordered 15-word statement | `contracts/layer1/etna/impl/EtnaInbox.sol:24`<br>`contracts/layer1/etna/impl/EtnaInbox.sol:555`<br>`contracts/layer1/etna/impl/EtnaInbox.sol:628` | `test/layer1/etna/EtnaVectors.t.sol:270`<br>`test/layer1/etna/EtnaVectors.t.sol:304` |
| STOR-B-3 · Checkpoint layout | `contracts/layer1/etna/impl/EtnaInbox.sol:123`<br>`contracts/layer1/etna/iface/IEtnaInbox.sol:66`<br>`contracts/layer1/etna/impl/EtnaInbox.sol:495`<br>`contracts/layer1/etna/impl/EtnaInbox.sol:592` | `test/layer1/etna/EtnaVectors.t.sol:45`<br>`test/layer1/etna/EtnaVectors.t.sol:73` |
| STOR-B-23 · Packed order for the five word types | `contracts/layer1/etna/iface/IEtnaInbox.sol:73`<br>`contracts/layer1/etna/iface/IEtnaInbox.sol:85`<br>`contracts/layer1/etna/iface/IEtnaInbox.sol:96`<br>`contracts/layer2/etna/EtnaStaking.sol:26`<br>`contracts/layer2/etna/EtnaStaking.sol:31` | `test/layer1/etna/EtnaVectors.t.sol:73`<br>`test/layer1/etna/EtnaVectors.t.sol:83`<br>`test/layer1/etna/EtnaVectors.t.sol:114`<br>`test/layer2/etna/EtnaStakingVectors.t.sol:144` |
| STOR-B-24 · Packed field widths and padding | `contracts/layer1/etna/iface/IEtnaInbox.sol:73`<br>`contracts/layer1/etna/iface/IEtnaInbox.sol:85`<br>`contracts/layer1/etna/iface/IEtnaInbox.sol:96`<br>`contracts/layer2/etna/EtnaStaking.sol:26`<br>`contracts/layer2/etna/EtnaStaking.sol:31` | `test/layer1/etna/EtnaVectors.t.sol:73`<br>`test/layer2/etna/EtnaStakingVectors.t.sol:144` |

### 2. Recovery and governance

Slot 260 stores four 48-bit fields at byte offsets 0, 6, 12 and 18. The event packs those same offsets. For a pending rule or stop, the existing deadline must be strictly later than the current timestamp plus the applicable anchor age. A new nonzero time may equal that sum. The implementation reads the generation record after the start write. Before that write it uses the implementation value. The nonce at 259 is a separate uint256. Invalidation emits the prior nonce. The DAO proposal preview, authorization process and future rollback code are outside these observations.

| Rule and checked clause | Source | Test |
| --- | --- | --- |
| RECOV-8-27a · No Etna received-signal cache | `contracts/shared/signal/EtnaSignalService.sol:44`<br>`contracts/shared/signal/EtnaSignalService.sol:104` | `test/shared/signal/SignalService.t.sol:385` |
| RECOV-8-37a · Recovery call has four inputs | `contracts/layer1/etna/impl/EtnaInbox.sol:285` | `test/layer1/etna/EtnaGovernanceVectors.t.sol:22`<br>`test/layer1/etna/EtnaInboxRecover.t.sol:41` |
| RECOV-8.3-4 · L1 timestamp comparison | `contracts/layer1/etna/impl/EtnaInbox.sol:288`<br>`contracts/layer1/etna/impl/EtnaInbox.sol:520` | `test/layer1/etna/EtnaRecoveryAuthorization.t.sol:11`<br>`test/layer1/etna/EtnaRecoveryAuthorization.t.sol:23` |
| RECOV-8.3-8 · Successful recovery increments the nonce | `contracts/layer1/etna/impl/EtnaInbox.sol:300` | `test/layer1/etna/EtnaRecoveryAuthorization.t.sol:11` |
| RECOV-8.3-9 · Nonce invalidation | `contracts/layer1/etna/impl/EtnaInbox.sol:370` | `test/layer1/etna/EtnaRecoveryAuthorization.t.sol:42` |
| START-10-9 · Constructor age range | `contracts/layer1/etna/impl/EtnaInbox.sol:59`<br>`contracts/layer1/etna/impl/EtnaInbox.sol:175` | `test/layer1/etna/EtnaInboxGenesis.t.sol:73` |
| START-10.1-3e · Schedule fields and zero initial value | `contracts/layer1/etna/iface/IEtnaInbox.sol:73`<br>`contracts/layer1/etna/impl/EtnaInbox.sol:141`<br>`contracts/layer1/etna/impl/EtnaInbox.sol:543` | `test/layer1/etna/EtnaVectors.t.sol:73`<br>`test/layer1/etna/EtnaInboxGenesis.t.sol:141` |
| START-10.1-5a · Rules scheduling | `contracts/layer1/etna/impl/EtnaInbox.sol:314`<br>`contracts/layer1/etna/impl/EtnaInbox.sol:339` | `test/layer1/etna/EtnaInboxRulesSchedule.t.sol:33`<br>`test/layer1/etna/EtnaInboxRulesSchedule.t.sol:44`<br>`test/layer1/etna/EtnaInboxRulesSchedule.t.sol:55` |
| START-10.1-5b · Stop scheduling and cancellation in the contract | `contracts/layer1/etna/impl/EtnaInbox.sol:343`<br>`contracts/layer1/etna/impl/EtnaInbox.sol:348` | `test/layer1/etna/EtnaInboxRulesSchedule.t.sol:83`<br>`test/layer1/etna/EtnaInboxRulesSchedule.t.sol:90` |
| START-10.1-5c · Generation, initialization and selected age | `contracts/layer1/etna/impl/EtnaInbox.sol:684`<br>`contracts/layer1/etna/impl/EtnaInbox.sol:690`<br>`contracts/layer1/etna/impl/EtnaInbox.sol:543` | `test/layer1/etna/EtnaInboxRulesSchedule.t.sol:123`<br>`test/layer1/etna/EtnaInboxRulesSchedule.t.sol:156`<br>`test/layer1/etna/EtnaInboxSwitch.t.sol:169` |
| PARAM-11-14 · Two local block timestamps | `contracts/layer1/etna/impl/EtnaInbox.sol:520`<br>`contracts/layer2/etna/EtnaStaking.sol:311` | `test/layer1/etna/EtnaRecoveryAuthorization.t.sol:11`<br>`test/layer2/etna/EtnaStakingForfeit.t.sol:57` |
| ENC-A-36a · Typed fallback list and hash | `contracts/layer1/etna/impl/EtnaInbox.sol:655`<br>`contracts/layer1/etna/impl/EtnaInbox.sol:672` | `test/layer1/etna/EtnaVectors.t.sol:344`<br>`test/layer1/etna/EtnaVectors.t.sol:394` |
| ENC-A-36d · List hash topic and keys payload | `contracts/layer1/etna/iface/IEtnaInbox.sol:121`<br>`contracts/layer1/etna/impl/EtnaInbox.sol:211`<br>`contracts/layer1/etna/impl/EtnaInbox.sol:680` | `test/layer1/etna/EtnaVectors.t.sol:344`<br>`test/layer1/etna/EtnaGovernanceVectors.t.sol:102` |
| ENC-A-36e · Threshold log with one data word | `contracts/layer1/etna/iface/IEtnaInbox.sol:125`<br>`contracts/layer1/etna/impl/EtnaInbox.sol:213`<br>`contracts/layer1/etna/impl/EtnaInbox.sol:366` | `test/layer1/etna/EtnaGovernanceVectors.t.sol:102`<br>`test/layer1/etna/EtnaGovernanceVectors.t.sol:138` |
| ENC-A-52 · Invalidation call and old nonce log | `contracts/layer1/etna/impl/EtnaInbox.sol:370`<br>`contracts/layer1/etna/impl/EtnaInbox.sol:378` | `test/layer1/etna/EtnaRecoveryAuthorization.t.sol:42`<br>`test/layer1/etna/EtnaGovernanceVectors.t.sol:102` |
| ENC-A-53 · Nonce and expiry types | `contracts/layer1/etna/impl/EtnaInbox.sol:138`<br>`contracts/layer1/etna/impl/EtnaInbox.sol:288`<br>`contracts/layer1/etna/impl/EtnaInbox.sol:520` | `test/layer1/etna/EtnaRecoveryAuthorization.t.sol:11`<br>`test/layer1/etna/EtnaGovernanceVectors.t.sol:22` |
| STOR-B-5 · Threshold, hash and list | `contracts/layer1/etna/impl/EtnaInbox.sol:126`<br>`contracts/layer1/etna/impl/EtnaInbox.sol:129`<br>`contracts/layer1/etna/impl/EtnaInbox.sol:144`<br>`contracts/layer1/etna/impl/EtnaInbox.sol:672` | `test/layer1/etna/EtnaVectors.t.sol:45`<br>`test/layer1/etna/EtnaVectors.t.sol:344` |
| STOR-B-15a · Schedule slot and writers | `contracts/layer1/etna/impl/EtnaInbox.sol:141`<br>`contracts/layer1/etna/impl/EtnaInbox.sol:543` | `test/layer1/etna/EtnaVectors.t.sol:73`<br>`test/layer1/etna/EtnaInboxRulesSchedule.t.sol:27` |
| STOR-B-18 · Nonce only for invalidation. Separate schedule | `contracts/layer1/etna/impl/EtnaInbox.sol:138`<br>`contracts/layer1/etna/impl/EtnaInbox.sol:141`<br>`contracts/layer1/etna/impl/EtnaInbox.sol:370` | `test/layer1/etna/EtnaRecoveryAuthorization.t.sol:42`<br>`test/layer1/etna/EtnaVectors.t.sol:45` |
| STOR-B-23 · Packed order for the five word types | `contracts/layer1/etna/iface/IEtnaInbox.sol:73`<br>`contracts/layer1/etna/iface/IEtnaInbox.sol:85`<br>`contracts/layer1/etna/iface/IEtnaInbox.sol:96`<br>`contracts/layer2/etna/EtnaStaking.sol:26`<br>`contracts/layer2/etna/EtnaStaking.sol:31` | `test/layer1/etna/EtnaVectors.t.sol:73`<br>`test/layer1/etna/EtnaVectors.t.sol:83`<br>`test/layer1/etna/EtnaVectors.t.sol:114`<br>`test/layer2/etna/EtnaStakingVectors.t.sol:144` |
| STOR-B-24 · Packed field widths and padding | `contracts/layer1/etna/iface/IEtnaInbox.sol:73`<br>`contracts/layer1/etna/iface/IEtnaInbox.sol:85`<br>`contracts/layer1/etna/iface/IEtnaInbox.sol:96`<br>`contracts/layer2/etna/EtnaStaking.sol:26`<br>`contracts/layer2/etna/EtnaStaking.sol:31` | `test/layer1/etna/EtnaVectors.t.sol:73`<br>`test/layer2/etna/EtnaStakingVectors.t.sol:144` |

### 3. Startup and switch

The proxy initializer sets the owner. Activation computes the slot 252 commitment over the fixed tag, L2 chain ID, staking proxy and U. The new-network branch writes block zero and its checkpoint. In the switch branch the Unzen getter supplies the finalized hash and SignalService supplies the root at the specified height. I checked the real cutoff and final-proof test separately. I did not execute the two DAO proposals, and the Etna switch harness uses a mock for the Unzen side. The complete handoff remains uncounted.

| Rule and checked clause | Source | Test |
| --- | --- | --- |
| STAKE-4.1-37 · Immutable chain ID and proxy in vote domain | `contracts/layer2/etna/EtnaStaking.sol:104`<br>`contracts/layer2/etna/EtnaStaking.sol:107`<br>`contracts/layer2/etna/EtnaStaking.sol:164`<br>`contracts/layer2/etna/EtnaStaking.sol:638` | `test/layer2/etna/EtnaStakingConstructor.t.sol:14`<br>`test/layer2/etna/EtnaStakingVectors.t.sol:317` |
| BACKP-6.4-2 · Bounded U and commitment | `contracts/layer1/etna/impl/EtnaInbox.sol:62`<br>`contracts/layer1/etna/impl/EtnaInbox.sol:163`<br>`contracts/layer1/etna/impl/EtnaInbox.sol:207` | `test/layer1/etna/EtnaInboxGenesis.t.sol:31`<br>`test/layer1/etna/EtnaInboxGenesis.t.sol:39`<br>`test/layer1/etna/EtnaVectors.t.sol:181` |
| BACKP-6.4-9 · U fixed in implementation | `contracts/layer1/etna/impl/EtnaInbox.sol:107`<br>`contracts/layer1/etna/impl/EtnaInbox.sol:187`<br>`contracts/layer1/etna/impl/EtnaInbox.sol:207` | `test/layer1/etna/EtnaVectors.t.sol:181` |
| START-10-9 · Constructor age range | `contracts/layer1/etna/impl/EtnaInbox.sol:59`<br>`contracts/layer1/etna/impl/EtnaInbox.sol:175` | `test/layer1/etna/EtnaInboxGenesis.t.sol:73` |
| START-10-10 · U range only | `contracts/layer1/etna/impl/EtnaInbox.sol:62`<br>`contracts/layer1/etna/impl/EtnaInbox.sol:163` | `test/layer1/etna/EtnaInboxGenesis.t.sol:31`<br>`test/layer1/etna/EtnaInboxGenesis.t.sol:39` |
| START-10-14 · Config hash write | `contracts/layer1/etna/impl/EtnaInbox.sol:206`<br>`contracts/layer1/etna/impl/EtnaInbox.sol:210` | `test/layer1/etna/EtnaVectors.t.sol:181` |
| START-10-15 · 48 ASCII bytes for the staking domain | `contracts/layer2/etna/libs/LibCometVote.sol:52` | `test/layer2/etna/EtnaStakingVectors.t.sol:317` |
| START-10-18 · Lower bound on maximum batch size | `contracts/layer1/etna/impl/EtnaInbox.sol:171` | `test/layer1/etna/EtnaInboxGenesis.t.sol:88`<br>`test/layer1/etna/EtnaInboxGenesis.t.sol:100` |
| START-10.1-5c · Generation, initialization and selected age | `contracts/layer1/etna/impl/EtnaInbox.sol:684`<br>`contracts/layer1/etna/impl/EtnaInbox.sol:690`<br>`contracts/layer1/etna/impl/EtnaInbox.sol:543` | `test/layer1/etna/EtnaInboxRulesSchedule.t.sol:123`<br>`test/layer1/etna/EtnaInboxRulesSchedule.t.sol:156`<br>`test/layer1/etna/EtnaInboxSwitch.t.sol:169` |
| PARAM-11-8 · U range and config commitment | `contracts/layer1/etna/impl/EtnaInbox.sol:163`<br>`contracts/layer1/etna/impl/EtnaInbox.sol:207` | `test/layer1/etna/EtnaInboxGenesis.t.sol:31`<br>`test/layer1/etna/EtnaInboxGenesis.t.sol:39`<br>`test/layer1/etna/EtnaVectors.t.sol:181` |
| ENC-A-2 · Config preimage length | `contracts/layer1/etna/impl/EtnaInbox.sol:206` | `test/layer1/etna/EtnaVectors.t.sol:181` |
| ENC-A-3 · Three landing words | `contracts/layer1/etna/iface/IEtnaInbox.sol:85`<br>`contracts/layer1/etna/impl/EtnaInbox.sol:132` | `test/layer1/etna/EtnaVectors.t.sol:83`<br>`test/layer1/etna/EtnaInboxGenesis.t.sol:141` |
| ENC-A-36 · Four-word config commitment | `contracts/layer1/etna/impl/EtnaInbox.sol:50`<br>`contracts/layer1/etna/impl/EtnaInbox.sol:206` | `test/layer1/etna/EtnaVectors.t.sol:181`<br>`test/layer1/etna/EtnaVectors.t.sol:440` |
| ENC-A-36d · List hash topic and keys payload | `contracts/layer1/etna/iface/IEtnaInbox.sol:121`<br>`contracts/layer1/etna/impl/EtnaInbox.sol:211`<br>`contracts/layer1/etna/impl/EtnaInbox.sol:680` | `test/layer1/etna/EtnaVectors.t.sol:344`<br>`test/layer1/etna/EtnaGovernanceVectors.t.sol:102` |
| ENC-A-36e · Threshold log with one data word | `contracts/layer1/etna/iface/IEtnaInbox.sol:125`<br>`contracts/layer1/etna/impl/EtnaInbox.sol:213`<br>`contracts/layer1/etna/impl/EtnaInbox.sol:366` | `test/layer1/etna/EtnaGovernanceVectors.t.sol:102`<br>`test/layer1/etna/EtnaGovernanceVectors.t.sol:138` |
| STOR-B-3 · Checkpoint layout | `contracts/layer1/etna/impl/EtnaInbox.sol:123`<br>`contracts/layer1/etna/iface/IEtnaInbox.sol:66`<br>`contracts/layer1/etna/impl/EtnaInbox.sol:495`<br>`contracts/layer1/etna/impl/EtnaInbox.sol:592` | `test/layer1/etna/EtnaVectors.t.sol:45`<br>`test/layer1/etna/EtnaVectors.t.sol:73` |
| STOR-B-23 · Packed order for the five word types | `contracts/layer1/etna/iface/IEtnaInbox.sol:73`<br>`contracts/layer1/etna/iface/IEtnaInbox.sol:85`<br>`contracts/layer1/etna/iface/IEtnaInbox.sol:96`<br>`contracts/layer2/etna/EtnaStaking.sol:26`<br>`contracts/layer2/etna/EtnaStaking.sol:31` | `test/layer1/etna/EtnaVectors.t.sol:73`<br>`test/layer1/etna/EtnaVectors.t.sol:83`<br>`test/layer1/etna/EtnaVectors.t.sol:114`<br>`test/layer2/etna/EtnaStakingVectors.t.sol:144` |
| STOR-B-24 · Packed field widths and padding | `contracts/layer1/etna/iface/IEtnaInbox.sol:73`<br>`contracts/layer1/etna/iface/IEtnaInbox.sol:85`<br>`contracts/layer1/etna/iface/IEtnaInbox.sol:96`<br>`contracts/layer2/etna/EtnaStaking.sol:26`<br>`contracts/layer2/etna/EtnaStaking.sol:31` | `test/layer1/etna/EtnaVectors.t.sol:73`<br>`test/layer2/etna/EtnaStakingVectors.t.sol:144` |

### 4. Staking lifecycle

An issued bond starts with the caller as owner, its deposited amount and the 48-bit no-exit sentinel. The two stored key components are the prefix and X coordinate. The 33-byte input path retains leading zeros. The registration digest binds the L2 chain ID, staking address and owner. Seat and bond lookups use a presence flag, so a valid numeric zero remains distinguishable from absence. A released seat is cleared in the live table. The stored candidate changes on the next full store.

| Rule and checked clause | Source | Test |
| --- | --- | --- |
| STAKE-4.1-3 · Initial bond fields and seat | `contracts/layer2/etna/EtnaStaking.sol:450`<br>`contracts/layer2/etna/EtnaStaking.sol:464`<br>`contracts/layer2/etna/EtnaStaking.sol:469` | `test/layer2/etna/EtnaStakingRegister.t.sol:44`<br>`test/layer2/etna/EtnaStakingRegister.t.sol:31` |
| STAKE-4.1-5 · Compressed storage fields | `contracts/layer2/etna/EtnaStaking.sol:465`<br>`contracts/layer2/etna/EtnaStaking.sol:467`<br>`contracts/layer2/etna/EtnaStaking.sol:670` | `test/layer2/etna/EtnaStakingRegister.t.sol:44` |
| STAKE-4.1-6 · SEC1 input representation | `contracts/layer2/etna/EtnaStaking.sol:201`<br>`contracts/shared/etna/LibEtnaKeys.sol:38`<br>`contracts/shared/etna/LibEtnaKeys.sol:53` | `test/shared/etna/LibEtnaKeys.t.sol:64`<br>`test/shared/etna/LibEtnaKeys.t.sol:83`<br>`test/layer2/etna/EtnaStakingRegister.t.sol:318` |
| STAKE-4.1-7 · SEC1 input representation | `contracts/layer2/etna/EtnaStaking.sol:201`<br>`contracts/shared/etna/LibEtnaKeys.sol:38`<br>`contracts/shared/etna/LibEtnaKeys.sol:53` | `test/shared/etna/LibEtnaKeys.t.sol:64`<br>`test/shared/etna/LibEtnaKeys.t.sol:83`<br>`test/layer2/etna/EtnaStakingRegister.t.sol:318` |
| STAKE-4.1-10 · Address derivation | `contracts/layer2/etna/EtnaStaking.sol:202`<br>`contracts/shared/etna/LibEtnaKeys.sol:73` | `test/shared/etna/LibEtnaKeys.t.sol:222` |
| STAKE-4.1-12 · Proof of possession and registration domain | `contracts/layer2/etna/EtnaStaking.sol:204`<br>`contracts/layer2/etna/EtnaStaking.sol:408`<br>`contracts/shared/etna/LibEtnaKeys.sol:81` | `test/layer2/etna/EtnaStakingVectors.t.sol:43`<br>`test/layer2/etna/EtnaStakingVectors.t.sol:85`<br>`test/layer2/etna/EtnaStakingVectors.t.sol:113` |
| STAKE-4.1-14d · Live seat and key views | `contracts/layer2/etna/EtnaStaking.sol:355`<br>`contracts/layer2/etna/EtnaStaking.sol:360`<br>`contracts/layer2/etna/EtnaStaking.sol:388`<br>`contracts/layer2/etna/EtnaStaking.sol:479`<br>`contracts/layer2/etna/EtnaStaking.sol:506` | `test/layer2/etna/EtnaStakingRegister.t.sol:347`<br>`test/layer2/etna/EtnaStakingRegister.t.sol:377`<br>`test/layer2/etna/EtnaStakingLifecycle.t.sol:86`<br>`test/layer2/etna/EtnaStakingVectors.t.sol:144` |
| STAKE-4.2-6a · Release threshold | `contracts/layer2/etna/EtnaStaking.sol:550`<br>`contracts/layer2/etna/EtnaStaking.sol:506` | `test/layer2/etna/EtnaStakingOnBlockStart.t.sol:246`<br>`test/layer2/etna/EtnaStakingOnBlockStart.t.sol:283` |
| FORF-4.4-10 · Execution balance includes prior top-ups | `contracts/layer2/etna/EtnaStaking.sol:219`<br>`contracts/layer2/etna/EtnaStaking.sol:312` | `test/layer2/etna/EtnaStakingForfeit.t.sol:161` |
| PARAM-11-7 · Unit and seat immutable bounds | `contracts/layer2/etna/EtnaStaking.sol:110`<br>`contracts/layer2/etna/EtnaStaking.sol:113`<br>`contracts/layer2/etna/EtnaStaking.sol:151`<br>`contracts/layer2/etna/EtnaStaking.sol:152` | `test/layer2/etna/EtnaStakingConstructor.t.sol:37`<br>`test/layer2/etna/EtnaStakingConstructor.t.sol:50`<br>`test/layer2/etna/EtnaStakingConstructor.t.sol:194` |
| PARAM-11-13 · L2 block counter | `contracts/layer2/etna/EtnaStaking.sol:246` | `test/layer2/etna/EtnaStakingLifecycle.t.sol:131` |
| ENC-A-47 · Compressed input length and prefix | `contracts/shared/etna/LibEtnaKeys.sol:38`<br>`contracts/shared/etna/LibEtnaKeys.sol:53` | `test/shared/etna/LibEtnaKeys.t.sol:64`<br>`test/shared/etna/LibEtnaKeys.t.sol:83` |
| ENC-A-49a · EIP-712 registration digest | `contracts/layer2/etna/EtnaStaking.sol:86`<br>`contracts/layer2/etna/EtnaStaking.sol:204`<br>`contracts/layer2/etna/EtnaStaking.sol:408` | `test/layer2/etna/EtnaStakingVectors.t.sol:43`<br>`test/layer2/etna/EtnaStakingVectors.t.sol:85` |
| ENC-A-54 · Staking ABI and local deadline | `contracts/layer2/etna/EtnaStaking.sol:213`<br>`contracts/layer2/etna/EtnaStaking.sol:299`<br>`contracts/layer2/etna/EtnaStaking.sol:311`<br>`contracts/layer2/etna/EtnaStaking.sol:326`<br>`contracts/layer2/etna/EtnaStaking.sol:331` | `test/layer2/etna/EtnaStakingVectors.t.sol:408`<br>`test/layer2/etna/EtnaStakingForfeit.t.sol:57` |
| STOR-B-20 · ERC-7201 namespace | `contracts/layer2/etna/EtnaStaking.sol:37`<br>`contracts/layer2/etna/EtnaStaking.sol:77`<br>`contracts/layer2/etna/EtnaStaking.sol:422` | `test/layer2/etna/EtnaStakingVectors.t.sol:144`<br>`test/layer2/etna/EtnaStakingLayout.t.sol:38` |
| STOR-B-22 · Sentinel and unused IDs | `contracts/layer2/etna/EtnaStaking.sol:65`<br>`contracts/layer2/etna/EtnaStaking.sol:466`<br>`contracts/layer2/etna/EtnaStaking.sol:245` | `test/layer2/etna/EtnaStakingRegister.t.sol:44`<br>`test/layer2/etna/EtnaStakingRegister.t.sol:347`<br>`test/layer2/etna/EtnaStakingRegister.t.sol:393` |
| STOR-B-23 · Packed order for the five word types | `contracts/layer1/etna/iface/IEtnaInbox.sol:73`<br>`contracts/layer1/etna/iface/IEtnaInbox.sol:85`<br>`contracts/layer1/etna/iface/IEtnaInbox.sol:96`<br>`contracts/layer2/etna/EtnaStaking.sol:26`<br>`contracts/layer2/etna/EtnaStaking.sol:31` | `test/layer1/etna/EtnaVectors.t.sol:73`<br>`test/layer1/etna/EtnaVectors.t.sol:83`<br>`test/layer1/etna/EtnaVectors.t.sol:114`<br>`test/layer2/etna/EtnaStakingVectors.t.sol:144` |
| STOR-B-24 · Packed field widths and padding | `contracts/layer1/etna/iface/IEtnaInbox.sol:73`<br>`contracts/layer1/etna/iface/IEtnaInbox.sol:85`<br>`contracts/layer1/etna/iface/IEtnaInbox.sol:96`<br>`contracts/layer2/etna/EtnaStaking.sol:26`<br>`contracts/layer2/etna/EtnaStaking.sol:31` | `test/layer1/etna/EtnaVectors.t.sol:73`<br>`test/layer2/etna/EtnaStakingVectors.t.sol:144` |

### 5. Block start and committee

The canonical call uses selector `0xea987592` and two 32-byte words in generation, bitmap order. All five calldata examples matched. The EL supplies the exact length and selects the block’s fields. The contract compares the current and previous full-store heights in units of 128 blocks. The first successful call in a generation also stores the seats. A retry leaves subsequent absolute boundaries unchanged. A penalty due at release is applied first. The stored snapshot view scans the 128 records in ascending order and leaves out empty entries.

| Rule and checked clause | Source | Test |
| --- | --- | --- |
| STAKE-4.1-3 · Initial bond fields and seat | `contracts/layer2/etna/EtnaStaking.sol:450`<br>`contracts/layer2/etna/EtnaStaking.sol:464`<br>`contracts/layer2/etna/EtnaStaking.sol:469` | `test/layer2/etna/EtnaStakingRegister.t.sol:44`<br>`test/layer2/etna/EtnaStakingRegister.t.sol:31` |
| STAKE-4.1-14d · Live seat and key views | `contracts/layer2/etna/EtnaStaking.sol:355`<br>`contracts/layer2/etna/EtnaStaking.sol:360`<br>`contracts/layer2/etna/EtnaStaking.sol:388`<br>`contracts/layer2/etna/EtnaStaking.sol:479`<br>`contracts/layer2/etna/EtnaStaking.sol:506` | `test/layer2/etna/EtnaStakingRegister.t.sol:347`<br>`test/layer2/etna/EtnaStakingRegister.t.sol:377`<br>`test/layer2/etna/EtnaStakingLifecycle.t.sol:86`<br>`test/layer2/etna/EtnaStakingVectors.t.sol:144` |
| STAKE-4.2-6a · Release threshold | `contracts/layer2/etna/EtnaStaking.sol:550`<br>`contracts/layer2/etna/EtnaStaking.sol:506` | `test/layer2/etna/EtnaStakingOnBlockStart.t.sol:246`<br>`test/layer2/etna/EtnaStakingOnBlockStart.t.sol:283` |
| STAKE-4.2-7a · Full store interval and generation | `contracts/layer2/etna/EtnaStaking.sol:341`<br>`contracts/layer2/etna/EtnaStaking.sol:595` | `test/layer2/etna/EtnaStakingOnBlockStart.t.sol:479`<br>`test/layer2/etna/EtnaStakingVectors.t.sol:224` |
| PARAM-11-7 · Unit and seat immutable bounds | `contracts/layer2/etna/EtnaStaking.sol:110`<br>`contracts/layer2/etna/EtnaStaking.sol:113`<br>`contracts/layer2/etna/EtnaStaking.sol:151`<br>`contracts/layer2/etna/EtnaStaking.sol:152` | `test/layer2/etna/EtnaStakingConstructor.t.sol:37`<br>`test/layer2/etna/EtnaStakingConstructor.t.sol:50`<br>`test/layer2/etna/EtnaStakingConstructor.t.sol:194` |
| PARAM-11-7a · Configured miss threshold | `contracts/layer2/etna/EtnaStaking.sol:153`<br>`contracts/layer2/etna/EtnaStaking.sol:168` | `test/layer2/etna/EtnaStakingConstructor.t.sol:60` |
| PARAM-11-7c · Miss release range | `contracts/layer2/etna/EtnaStaking.sol:154`<br>`contracts/layer2/etna/EtnaStaking.sol:550` | `test/layer2/etna/EtnaStakingConstructor.t.sol:60`<br>`test/layer2/etna/EtnaStakingOnBlockStart.t.sol:246`<br>`test/layer2/etna/EtnaStakingOnBlockStart.t.sol:156` |
| PARAM-11-7d · Absolute 128-block intervals | `contracts/layer2/etna/EtnaStaking.sol:74`<br>`contracts/layer2/etna/EtnaStaking.sol:342` | `test/layer2/etna/EtnaStakingOnBlockStart.t.sol:479`<br>`test/layer2/etna/EtnaStakingVectors.t.sol:224` |
| ENC-A-10d · Canonical ABI bytes. EL selects fields and submits exact length | `contracts/layer2/etna/EtnaStaking.sol:338` | `test/layer2/etna/EtnaStakingVectors.t.sol:247` |
| ENC-A-36a · Typed fallback list and hash | `contracts/layer1/etna/impl/EtnaInbox.sol:655`<br>`contracts/layer1/etna/impl/EtnaInbox.sol:672` | `test/layer1/etna/EtnaVectors.t.sol:344`<br>`test/layer1/etna/EtnaVectors.t.sol:394` |
| ENC-A-36c · Ascending occupied records in snapshot | `contracts/layer2/etna/EtnaStaking.sol:365`<br>`contracts/layer2/etna/EtnaStaking.sol:375` | `test/layer2/etna/EtnaStakingVectors.t.sol:570`<br>`test/layer2/etna/EtnaStakingOnBlockStart.t.sol:499` |
| ENC-A-36d · List hash topic and keys payload | `contracts/layer1/etna/iface/IEtnaInbox.sol:121`<br>`contracts/layer1/etna/impl/EtnaInbox.sol:211`<br>`contracts/layer1/etna/impl/EtnaInbox.sol:680` | `test/layer1/etna/EtnaVectors.t.sol:344`<br>`test/layer1/etna/EtnaGovernanceVectors.t.sol:102` |
| ENC-A-36e · Threshold log with one data word | `contracts/layer1/etna/iface/IEtnaInbox.sol:125`<br>`contracts/layer1/etna/impl/EtnaInbox.sol:213`<br>`contracts/layer1/etna/impl/EtnaInbox.sol:366` | `test/layer1/etna/EtnaGovernanceVectors.t.sol:102`<br>`test/layer1/etna/EtnaGovernanceVectors.t.sol:138` |
| STOR-B-5 · Threshold, hash and list | `contracts/layer1/etna/impl/EtnaInbox.sol:126`<br>`contracts/layer1/etna/impl/EtnaInbox.sol:129`<br>`contracts/layer1/etna/impl/EtnaInbox.sol:144`<br>`contracts/layer1/etna/impl/EtnaInbox.sol:672` | `test/layer1/etna/EtnaVectors.t.sol:45`<br>`test/layer1/etna/EtnaVectors.t.sol:344` |
| STOR-B-20 · ERC-7201 namespace | `contracts/layer2/etna/EtnaStaking.sol:37`<br>`contracts/layer2/etna/EtnaStaking.sol:77`<br>`contracts/layer2/etna/EtnaStaking.sol:422` | `test/layer2/etna/EtnaStakingVectors.t.sol:144`<br>`test/layer2/etna/EtnaStakingLayout.t.sol:38` |
| STOR-B-23 · Packed order for the five word types | `contracts/layer1/etna/iface/IEtnaInbox.sol:73`<br>`contracts/layer1/etna/iface/IEtnaInbox.sol:85`<br>`contracts/layer1/etna/iface/IEtnaInbox.sol:96`<br>`contracts/layer2/etna/EtnaStaking.sol:26`<br>`contracts/layer2/etna/EtnaStaking.sol:31` | `test/layer1/etna/EtnaVectors.t.sol:73`<br>`test/layer1/etna/EtnaVectors.t.sol:83`<br>`test/layer1/etna/EtnaVectors.t.sol:114`<br>`test/layer2/etna/EtnaStakingVectors.t.sol:144` |
| STOR-B-24 · Packed field widths and padding | `contracts/layer1/etna/iface/IEtnaInbox.sol:73`<br>`contracts/layer1/etna/iface/IEtnaInbox.sol:85`<br>`contracts/layer1/etna/iface/IEtnaInbox.sol:96`<br>`contracts/layer2/etna/EtnaStaking.sol:26`<br>`contracts/layer2/etna/EtnaStaking.sol:31` | `test/layer1/etna/EtnaVectors.t.sol:73`<br>`test/layer2/etna/EtnaStakingVectors.t.sol:144` |

### 6. Slashing and forfeiture

The vote domain includes the full L1 and L2 IDs, Inbox address and generation. The 32-byte domain becomes 43 unpadded base64url characters after the five-character prefix. The Solidity test compares 29 vote payloads with the fixtures, including nil votes and signed timestamps. The independent check recovered the expected fixture signer for all 29. Forfeiture uses the L2 timestamp, a positive rate through 10,000 basis points and upward rounding on the execution balance. The seven fixture deductions matched. The entire deduction goes to the sink.

| Rule and checked clause | Source | Test |
| --- | --- | --- |
| CONS-3.1-4 · Staking computation of the domain and chain ID | `contracts/layer2/etna/libs/LibCometVote.sol:36`<br>`contracts/layer2/etna/libs/LibCometVote.sol:52`<br>`contracts/layer2/etna/EtnaStaking.sol:638` | `test/layer2/etna/EtnaStakingVectors.t.sol:317` |
| STAKE-4.1-37 · Immutable chain ID and proxy in vote domain | `contracts/layer2/etna/EtnaStaking.sol:104`<br>`contracts/layer2/etna/EtnaStaking.sol:107`<br>`contracts/layer2/etna/EtnaStaking.sol:164`<br>`contracts/layer2/etna/EtnaStaking.sol:638` | `test/layer2/etna/EtnaStakingConstructor.t.sol:14`<br>`test/layer2/etna/EtnaStakingVectors.t.sol:317` |
| FORF-4.4-6 · Inclusive L2 timestamp in seconds | `contracts/layer2/etna/EtnaStaking.sol:302`<br>`contracts/layer2/etna/EtnaStaking.sol:311` | `test/layer2/etna/EtnaStakingForfeit.t.sol:57` |
| FORF-4.4-7 · Positive rate and deduction rounded up | `contracts/layer2/etna/EtnaStaking.sol:160`<br>`contracts/layer2/etna/EtnaStaking.sol:315`<br>`contracts/layer2/etna/EtnaStaking.sol:316` | `test/layer2/etna/EtnaStakingVectors.t.sol:359`<br>`test/layer2/etna/EtnaStakingConstructor.t.sol:111`<br>`test/layer2/etna/EtnaStakingForfeit.t.sol:76` |
| FORF-4.4-9 · Full penalty transferred to the sink | `contracts/layer2/etna/EtnaStaking.sol:322` | `test/layer2/etna/EtnaStakingVectors.t.sol:359`<br>`test/layer2/etna/EtnaStakingForfeit.t.sol:76` |
| FORF-4.4-10 · Execution balance includes prior top-ups | `contracts/layer2/etna/EtnaStaking.sol:219`<br>`contracts/layer2/etna/EtnaStaking.sol:312` | `test/layer2/etna/EtnaStakingForfeit.t.sol:161` |
| START-10-15 · 48 ASCII bytes for the staking domain | `contracts/layer2/etna/libs/LibCometVote.sol:52` | `test/layer2/etna/EtnaStakingVectors.t.sol:317` |
| PARAM-11-12 · Positive basis points up to 10000 and immediate sink transfer | `contracts/layer2/etna/EtnaStaking.sol:160`<br>`contracts/layer2/etna/EtnaStaking.sol:315`<br>`contracts/layer2/etna/EtnaStaking.sol:322` | `test/layer2/etna/EtnaStakingConstructor.t.sol:111`<br>`test/layer2/etna/EtnaStakingVectors.t.sol:359` |
| PARAM-11-14 · Two local block timestamps | `contracts/layer1/etna/impl/EtnaInbox.sol:520`<br>`contracts/layer2/etna/EtnaStaking.sol:311` | `test/layer1/etna/EtnaRecoveryAuthorization.t.sol:11`<br>`test/layer2/etna/EtnaStakingForfeit.t.sol:57` |
| ENC-A-6 · Chain domain | `contracts/layer2/etna/libs/LibCometVote.sol:36`<br>`contracts/layer2/etna/EtnaStaking.sol:638` | `test/layer2/etna/EtnaStakingVectors.t.sol:317` |
| ENC-A-7 · URL-safe unpadded chain ID | `contracts/layer2/etna/libs/LibCometVote.sol:52` | `test/layer2/etna/EtnaStakingVectors.t.sol:317` |
| ENC-A-8 · URL-safe unpadded chain ID | `contracts/layer2/etna/libs/LibCometVote.sol:52` | `test/layer2/etna/EtnaStakingVectors.t.sol:317` |
| ENC-A-43 · Canonical vote length | `contracts/layer2/etna/libs/LibCometVote.sol:98`<br>`contracts/layer2/etna/libs/LibCometVote.sol:120`<br>`contracts/layer2/etna/libs/LibCometVote.sol:196` | `test/layer2/etna/EtnaStakingVectors.t.sol:297` |
| ENC-A-44 · Protobuf order and fields | `contracts/layer2/etna/libs/LibCometVote.sol:59`<br>`contracts/layer2/etna/libs/LibCometVote.sol:98`<br>`contracts/layer2/etna/libs/LibCometVote.sol:130` | `test/layer2/etna/EtnaStakingVectors.t.sol:297`<br>`test/layer2/etna/EtnaStakingSlash.t.sol:506` |
| ENC-A-45 · Zero, empty and signed timestamp representations | `contracts/layer2/etna/libs/LibCometVote.sol:146`<br>`contracts/layer2/etna/libs/LibCometVote.sol:153`<br>`contracts/layer2/etna/libs/LibCometVote.sol:161`<br>`contracts/layer2/etna/libs/LibCometVote.sol:174`<br>`contracts/layer2/etna/libs/LibCometVote.sol:182` | `test/layer2/etna/EtnaStakingVectors.t.sol:297`<br>`test/layer2/etna/LibCometVote.t.sol:39` |
| ENC-A-54 · Staking ABI and local deadline | `contracts/layer2/etna/EtnaStaking.sol:213`<br>`contracts/layer2/etna/EtnaStaking.sol:299`<br>`contracts/layer2/etna/EtnaStaking.sol:311`<br>`contracts/layer2/etna/EtnaStaking.sol:326`<br>`contracts/layer2/etna/EtnaStaking.sol:331` | `test/layer2/etna/EtnaStakingVectors.t.sol:408`<br>`test/layer2/etna/EtnaStakingForfeit.t.sol:57` |

### 7. Anchorless SignalService

The base checkpoint method checks the syncer and nonzero root and emits the supplied hash. The override writes only the root word and returns zero in the hash position. The proof resolver checks a stored height first and on L2 can use a full-width timestamp. The Etna override rejects empty proofs and the compatibility entry point returns zero. The separate statement list below groups repeated clauses by observable behavior.

| Rule and checked clause | Source | Test |
| --- | --- | --- |
| CONS-3.2-6 · Use the root recorded by the EL | `contracts/shared/signal/EtnaSignalService.sol:82`<br>`contracts/shared/signal/EtnaSignalService.sol:112`<br>`contracts/shared/signal/SignalService.sol:305` | `test/shared/signal/SignalService.t.sol:358` |
| PROOF-6.2-7 · Checkpoint available to the bridge | `contracts/layer1/etna/impl/EtnaInbox.sol:600`<br>`contracts/shared/signal/EtnaSignalService.sol:70`<br>`contracts/shared/signal/EtnaSignalService.sol:82` | `test/layer1/etna/EtnaInboxLand.t.sol:118`<br>`test/shared/signal/SignalService.t.sol:307`<br>`test/shared/signal/SignalService.t.sol:286` |
| RECOV-8-27a · No Etna received-signal cache | `contracts/shared/signal/EtnaSignalService.sol:44`<br>`contracts/shared/signal/EtnaSignalService.sol:104` | `test/shared/signal/SignalService.t.sol:385` |

### ANCHORLESS.md statements

I counted 16 distinct contract obligations, merging repeated descriptions of the same behavior. Section 8 “Checkpoint cutoff” and §10 “Fork boundary” repeat the current-block check in §4. Section 10 “Storage reset” repeats the namespace and cache clauses. The ring’s retention period, root production, client proof assembly and upgrade ordering are external duties. The two historical checks marked n need migration evidence beyond the local fixtures.

| Section and opening words | Contract obligation | Source | Test or related fixture | Reviewed |
| --- | --- | --- | --- | --- |
| §3 “There is no new system call…” | No dedicated anchor entry point in the compiled Etna service. Calls made by the EL are outside this check. | `contracts/shared/signal/EtnaSignalService.sol:37`<br>`contracts/shared/signal/SignalService.sol:178` | `test/layer2/core/EtnaGenesis.t.sol:34` | y |
| §4 “L1 and L2 use the same…” | Both modes use the inherited storage layout and the same checkpoint representation. | `contracts/shared/signal/EtnaSignalService.sol:12`<br>`contracts/shared/signal/SignalService.sol:24`<br>`contracts/shared/signal/SignalService.sol:74` | `test/shared/signal/SignalService.t.sol:286`<br>`test/shared/signal/SignalService.t.sol:334` | y |
| §4 “Both expose…” | The public uint64 getter delegates to the resolver used by proof verification. | `contracts/shared/signal/EtnaSignalService.sol:37`<br>`contracts/shared/signal/EtnaSignalService.sol:82`<br>`contracts/shared/signal/SignalService.sol:305` | `test/shared/signal/SignalService.t.sol:325`<br>`test/shared/signal/SignalService.t.sol:358` | y |
| §4 “They are fixed at implementation deployment…” | The syncer, peer, pauser and beacon flag are constructor immutables. L1 deployment wiring was read. Actual L2 installations were outside this run. | `contracts/shared/signal/SignalService.sol:87`<br>`contracts/shared/signal/EtnaSignalService.sol:24`<br>`script/layer1/etna/DeployEtnaDevnet.s.sol:64` | `test/layer1/etna/DeployEtnaDevnet.t.sol:39`<br>`test/shared/signal/SignalService.t.sol:334` | y |
| §4 “With `usesBeaconRoots` false…” | L1 uses stored roots exclusively. The store has no time cutoff in this mode. | `contracts/shared/signal/EtnaSignalService.sol:60`<br>`contracts/shared/signal/EtnaSignalService.sol:82` | `test/shared/signal/SignalService.t.sol:325`<br>`test/shared/signal/SignalService.t.sol:307` | y |
| §4 “With it true…” | On L2 the current block must have a successful zero-root read for storage. A missing return value or nonzero root closes writes. | `contracts/shared/signal/EtnaSignalService.sol:60`<br>`contracts/shared/signal/EtnaSignalService.sol:112` | `test/shared/signal/SignalService.t.sol:334`<br>`test/layer2/core/EtnaGenesis.t.sol:34` | y |
| §4 “Every `SignalService` has one syncer…” | One syncer per implementation. Unzen forwarding is performed by EtnaInbox. | `contracts/shared/signal/SignalService.sol:91`<br>`contracts/shared/signal/SignalService.sol:178`<br>`contracts/layer1/etna/impl/EtnaInbox.sol:253` | `test/shared/signal/SignalService.t.sol:307`<br>`test/layer1/etna/EtnaInboxSwitch.t.sol:293` | y |
| §4 “Proof format…” | The inherited verifier decodes one HopProof and checks its resolved root, peer and storage slot. | `contracts/shared/signal/SignalService.sol:296`<br>`contracts/shared/signal/SignalService.sol:305`<br>`contracts/shared/signal/SignalService.sol:310` | `test/shared/signal/SignalService.t.sol:358`<br>`test/shared/signal/SignalService.t.sol:286` | y |
| §4 “Root resolution…” | A saved checkpoint has priority. Only the checkpoint path narrows to uint48. The timestamp remains uint64 and an unresolved root reverts. | `contracts/shared/signal/EtnaSignalService.sol:82`<br>`contracts/shared/signal/EtnaSignalService.sol:112` | `test/shared/signal/SignalService.t.sol:334`<br>`test/shared/signal/SignalService.t.sol:358` | y |
| §4 “No received-signal cache…” | The override rejects empty proofs, verifies fresh inputs and returns zero without writing the cache. | `contracts/shared/signal/EtnaSignalService.sol:44`<br>`contracts/shared/signal/EtnaSignalService.sol:94` | `test/shared/signal/SignalService.t.sol:385` | y |
| §4 “Storage…” | VERSION remains 1. The checkpoint store writes the second word. The getter returns zero for the hash while the event carries the supplied hash. | `contracts/shared/signal/SignalService.sol:52`<br>`contracts/shared/signal/SignalService.sol:183`<br>`contracts/shared/signal/EtnaSignalService.sol:60`<br>`contracts/shared/signal/EtnaSignalService.sol:70` | `test/shared/signal/SignalService.t.sol:286`<br>`test/shared/signal/SignalService.t.sol:307` | y |
| §4 “Fork time…” | The service has no fork-time field. Its block-level input is the timestamp used to read EIP-4788. | `contracts/shared/signal/EtnaSignalService.sol:16`<br>`contracts/shared/signal/EtnaSignalService.sol:60` | `test/shared/signal/SignalService.t.sol:334`<br>`test/layer2/core/EtnaGenesis.t.sol:34` | y |
| §8 “Checkpoints…” | The post-upgrade, pre-fork roots stay readable and L1 forwarding ends at the start write. No complete historical migration was replayed. | `contracts/shared/signal/EtnaSignalService.sol:82`<br>`contracts/layer1/etna/impl/EtnaInbox.sol:253`<br>`contracts/layer1/etna/impl/EtnaInbox.sol:697` | `test/shared/signal/SignalService.t.sol:334`<br>`test/layer1/etna/EtnaInboxSwitch.t.sol:301` | n |
| §8 “Storage namespace…” | The new versioned layout is visible. A historical flat L2 deployment was not imported. | `contracts/shared/signal/SignalService.sol:52`<br>`contracts/shared/signal/SignalService.sol:74`<br>`contracts/shared/signal/EtnaSignalService.sol:70` | `test/shared/signal/SignalService.t.sol:93`<br>`test/shared/signal/SignalService.t.sol:286` | n |
| §10 “Proof checks…” | The signal slot includes the source chain, app and signal. Account and storage paths must be present and the library checks inclusion. | `contracts/shared/signal/SignalService.sol:174`<br>`contracts/shared/signal/SignalService.sol:301`<br>`contracts/shared/libs/LibTrieProof.sol:38`<br>`contracts/shared/libs/LibTrieProof.sol:68` | `test/shared/signal/SignalService.t.sol:182`<br>`test/shared/signal/SignalService.t.sol:286` | y |
| §10 “EIP-4788 entries…” | Read the canonical address with a single ABI word. A failed or absent result supplies no usable root. | `contracts/shared/signal/EtnaSignalService.sol:13`<br>`contracts/shared/signal/EtnaSignalService.sol:112` | `test/shared/signal/SignalService.t.sol:334`<br>`test/shared/signal/SignalService.t.sol:358` | y |

## Track A findings

No contract issue confirmed in the reviewed subset. Rows marked `n` are outside this verdict. No proof-of-concept files were generated.

## Track B questions

### B-01: Should the index state that zero is excluded from the forfeiture rate?

- Kind: asset-mismatch
- Text: `docs/etna/rules/INDEX.md:592` summarizes PARAM-11-12 as “forfeitBps: 0 to 10000; proceeds to slashSink; no extra delay”. The governing PARAM-11-12 at `docs/etna/SPEC.md:643` says “0 < forfeitBps ≤ 10000”. FORF-4.4-7 at `docs/etna/SPEC.md:225` says “The deployment fixes `0 < forfeitBps <= 10000`.” Vector 12.b at `docs/etna/rules/vectors/11.md:225` rejects “forfeitBps = 0 or 10001”. Vector 7.d at `docs/etna/rules/vectors/4.4.md:68` agrees.
- Scenario: A deployment checker treats the index endpoints as inclusive. It accepts a configuration with all other inputs valid and `forfeitBps = 0`. The deployer supplies that configuration to the staking constructor.
- Why it matters: The index-derived check and the binding range give opposite answers for the same input. The difference is observable at deployment.
- Code today: `contracts/layer2/etna/EtnaStaking.sol:160` rejects zero with `InvalidConfig`. The passing test at `test/layer2/etna/EtnaStakingConstructor.t.sol:111` checks zero, 10,001 and 10,000. The code agrees with the governing text.
- Would close it: A lower endpoint in the index that unambiguously states whether zero is included, consistent with the governing text and both vectors.
- Existing question: none. I found no match in the review files, including Q11-1, Q11-3, Q11-5, Q11-9, Q4.4-2, Q4.4-3 and Q4.4-4.
- Raised by: GPT-6 (dantaik)

## Investigated and dismissed

- The ordinary staking layout ends at inherited storage. STOR-B-20 and `contracts/layer2/etna/EtnaStaking.sol:422` place the remaining fields in the ERC-7201 namespace.
- Slot 261 could be mistaken for another witness input. The recorded choice in `contracts/layer1/etna/README.md:14` and STOR-B-5 place the fallback array outside the witness.
- The Etna checkpoint getter returns a zero hash for a previously saved hash. ANCHORLESS §4 “The three-field checkpoint ABI is preserved” explicitly requires this, and `contracts/shared/signal/EtnaSignalService.sol:78` implements it.
- A retry after a missed full store could appear to shift the next interval. STAKE-4.2-7a uses absolute height buckets, implemented at `contracts/layer2/etna/EtnaStaking.sol:342`.
- Counting a delay from an authorization time would alter the deadline. FORF-4.4-6 uses the absolute L2 timestamp at `contracts/layer2/etna/EtnaStaking.sol:311`. Recovery uses L1 time at `contracts/layer1/etna/impl/EtnaInbox.sol:520`.
- The Unzen cutoff might appear to end proof submission. The cutoff applies to proposals at `contracts/layer1/core/impl/Inbox.sol:276`. The final-proof test at `test/layer1/core/inbox/InboxPropose.t.sol:37` passed.
