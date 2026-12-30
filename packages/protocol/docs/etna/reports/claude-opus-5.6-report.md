# Etna contract audit report

## 1. Summary

| | |
| --- | --- |
| AUDITOR_ID | `claude-opus-5-6` |
| OPERATOR | `dantaik` |
| Date | 2026-12-29 (UTC) |
| Repository | https://github.com/taikoxyz/taiko-mono |
| SHA | `15158315ed5e48bf942ea5f18c4f702fe68eb383` |
| forge | 1.4.2-v1.4.2 (commit `828441d243f552f82c5a89bdc818e52bdd57b26b`, build 2025-10-18) |
| solc | 0.8.30 (`foundry.toml:9`) |
| node / pnpm | v22.24.0 / 12.21.0 |
| go | 1.27.5 (only to sign votes with stock CometBFT) |

**Verdict: No contract issue confirmed.** Track A: 0 Critical, 0 High, 0 Medium, 0 Low. Track B: 3 questions (2 `gap`, 1 `asset-mismatch`).

All paths are relative to `packages/protocol` unless they start with `<root>/`. A bare file name in a table means the file listed under that name in section 2; test names resolve under `test/layer1/etna/`, `test/layer2/etna/`, `test/layer2/core/` and `test/shared/`. Files named `Audit*.t.sol` are the tests of this audit. They are not in the repository; copies are in `poc/`.

## 2. Scope

Confirmed with `git grep --cached -il etna -- contracts` and by following the imports.

| File | Role in this audit |
| --- | --- |
| `contracts/layer1/etna/impl/EtnaInbox.sol` | topics 1, 2, 3 |
| `contracts/layer1/etna/impl/EtnaInbox_Layout.sol` | storage check |
| `contracts/layer1/etna/iface/IEtnaInbox.sol` | ABI, structs, events |
| `contracts/layer1/etna/README.md` | recorded implementation choices |
| `contracts/layer2/etna/EtnaStaking.sol` | topics 4, 5, 6 |
| `contracts/layer2/etna/EtnaStaking_Layout.sol` | storage check |
| `contracts/layer2/etna/iface/IEtnaStaking.sol` | ABI, structs, events |
| `contracts/layer2/etna/libs/LibCometVote.sol` | vote sign bytes, chain id |
| `contracts/shared/etna/LibEtnaKeys.sol` | keys and signatures |
| `contracts/shared/signal/EtnaSignalService.sol` | topic 7 |
| `contracts/shared/signal/SignalService.sol`, `ISignalService.sol`, `ICheckpointStore.sol`, `SignalService_Layout.sol` | inherited by topic 7 |
| `contracts/layer1/core/impl/Inbox.sol`, `contracts/layer1/core/iface/IInbox.sol` | handoff only: propose cutoff, `prove` saving a checkpoint, `getCoreState` |

Differences from section 2 of the prompt:

- `contracts/layer1/core/impl/Inbox.sol` does not contain the word "etna", so the grep does not list it. It was reviewed as the prompt asks.
- `EtnaSignalService` has no `*_Layout.sol` of its own. It adds no storage, so `SignalService_Layout.sol` applies; `forge inspect` prints the same layout for both.
- `contracts/shared/signal/SignalServiceForkRouter_Layout.sol` exists and is unrelated to Etna.
- Followed imports: `contracts/shared/common/EssentialContract.sol`, `contracts/shared/libs/LibTrieProof.sol`, `contracts/layer1/verifiers/IProofVerifier.sol`, OpenZeppelin 4.9.6 (UUPS, Ownable2Step, SafeERC20, Math, SafeCast) and Solady `LibBit`.

`script/layer1/etna/DeployEtnaDevnet.s.sol` and `script/layer2/build_etna_genesis.py` were read only where they set a contract's initial state.

## 3. Commands and results

Baseline, run before anything else:

| Command | Exit | Result |
| --- | --- | --- |
| `git rev-parse HEAD` | 0 | equals SHA |
| `pnpm install` (repository root) | 0 | |
| `FOUNDRY_PROFILE=layer1 forge test --match-path 'test/layer1/etna/**/*.t.sol'` | 0 | 135 passed, 0 failed, 0 skipped (13 suites) |
| `FOUNDRY_PROFILE=layer2 forge test --match-path 'test/layer2/etna/**/*.t.sol'` | 0 | 170 passed, 0 failed, 0 skipped (31 suites) |
| `FOUNDRY_PROFILE=layer2 forge test --match-path 'test/layer2/core/EtnaGenesis.t.sol'` | 0 | 2 passed, 0 failed, 0 skipped |
| `FOUNDRY_PROFILE=shared forge test --match-path 'test/shared/etna/**/*.t.sol'` | 0 | 21 passed, 0 failed, 0 skipped |
| `FOUNDRY_PROFILE=shared forge test --match-path 'test/shared/signal/**/*.t.sol'` | 0 | 32 passed, 0 failed, 0 skipped |
| `python3 docs/etna/rules/tools/check.py` | 0 | `ALL CHECKS PASSED` |

INDEX.md holds 544 `rule`, 35 `limitation`, 10 `assumption` and 164 `retired` rows, as the prompt states.

Audit checks:

| Command | Exit | Result |
| --- | --- | --- |
| `FOUNDRY_BLOCK_GAS_LIMIT=1000000000000 FOUNDRY_PROFILE=layer1 forge test --match-path 'test/layer1/etna/audit/*.t.sol'` | 0 | 5 passed, 0 failed, 0 skipped |
| `FOUNDRY_BLOCK_GAS_LIMIT=1000000000000 FOUNDRY_PROFILE=layer2 forge test --match-path 'test/layer2/etna/audit/*.t.sol'` | 0 | 7 passed, 0 failed, 0 skipped |
| `FOUNDRY_BLOCK_GAS_LIMIT=1000000000000 FOUNDRY_PROFILE=shared forge test --match-path 'test/shared/etna/audit/*.t.sol'` | 0 | 3 passed, 0 failed, 0 skipped |
| `forge inspect <Contract> storage-layout` and `abi` for `EtnaInbox`, `EtnaStaking`, `EtnaSignalService`, `SignalService` | 0 | compared in 5.8; a first attempt with a wrong path (`src/...`) exited 1 |
| `python3 -I testdata/etna_vectors/generate.py` in a scratch copy | 0 | output byte-identical to the committed `<root>/testdata/etna_vectors/vectors.json` |
| `python3 poc/genvotes.py audit_votes.txt` in a scratch copy of `<root>/testdata/etna_vectors/votegen` | 0 | 400 votes signed by stock CometBFT v0.40.1 |

What the audit tests do:

- `AuditInboxModel.t.sol`: random call sequences (400 runs of 120 steps) on `EtnaInbox` against a model written from SPEC 6.1, 8.3, 8.4, 10 and 10.1. Every success, revert and stored word is compared, with the Inbox pause toggled at random.
- `AuditRealUnzenSwitch.t.sol`: the full switch with the real Unzen `Inbox`, the real `SignalService` proxy upgraded to `EtnaSignalService`, the real `EtnaInbox` and the real `ZkRequiredVerifier`; then the first landing, a recovery and a landing in generation 1.
- `AuditStakingModel.t.sol`: random staking sequences (300 runs of 150 steps) on the real bridged TAIKO token against a model written from SPEC 4.1, 4.2 and 4.4.
- `AuditStakingSequences.t.sol`: every order of slash, forfeit, exit and withdrawal; a paused L2 TAIKO token; evidence before the first block-start call; constants; 400 random votes signed by stock CometBFT v0.40.1 (`audit_votes.txt`).
- `AuditSignalService.t.sol`: L2 checkpoint cutoff and ring-buffer expiry across the fork, with the published EIP-4788 runtime code; L1 root source, syncer-only saves with the pause on and off.

**Blockers:** none. The baseline is green and every planned check ran.

**Working tree.** No tracked file was edited. After all runs `git status --porcelain` lists only the three untracked `audit/` directories. `pnpm install` set git's skip-worktree bit on 29 files (`*_Layout.sol`, gas reports, layout files), which hides them from `git status`; each was compared with the index by hash and none differs.

## 4. Coverage

`applicability.csv` has one row for each of the 544 `rule` rows of INDEX.md: 261 `C`, 283 `X`, 0 `E`. For 71 of the `C` rules only a clause binds a contract; the `note` column names it. No rule is excluded as a whole. The proposal checks inside START-10-5d are excluded (`E`), and its row says so.

| Topic | Applicable rules (`C`) | Reviewed | ANCHORLESS.md statements | Reviewed |
| --- | --- | --- | --- | --- |
| 1 Landing and settlement | 61 | 61 | - | - |
| 2 Recovery and governance | 76 | 76 | - | - |
| 3 Startup and switch | 43 | 43 | - | - |
| 4 Staking lifecycle | 56 | 56 | - | - |
| 5 Block start and committee | 41 | 41 | - | - |
| 6 Slashing and forfeiture | 65 | 65 | - | - |
| 7 Anchorless SignalService | 8 | 8 | 37 | 37 |
| shared (config, tags, layouts) | 8 | 8 | - | - |
| **Overall** (each rule once) | **261** | **261** | **37** | **37** |

A rule counts once in every topic it touches, so the topic rows add up to more than the overall row. The ANCHORLESS.md statements are the ones that bind the SignalService contracts, listed in 5.7 and counted apart from rule IDs.

What limits a conclusion:

- The worst case of `onBlockStart` (STAKE-4.2-8) was measured under Osaka rules only. The pinned Foundry has no Amsterdam rules, so state-gas pricing is not measured. The margin is about fivefold.
- The switch test uses the real `ZkRequiredVerifier`, but its sub-verifiers accept a proof that repeats the statement hash. Real SGX, RISC0 and SP1 verification was not run.
- Nothing was checked against a live network or a mainnet fork.
- The L2 fork boundary was tested with the published EIP-4788 runtime code and simulated system calls in Foundry, not inside an Etna execution client.

## 5. Rule-to-code evidence

The tables list the rules that carry each topic. `applicability.csv` holds the same data for every `C` rule, with full paths. The "What it binds" column repeats the INDEX title.

### 5.1 Topic 1: Landing and settlement

| Rule | What it binds | Code | Tests |
| --- | --- | --- | --- |
| MODEL-1-3 | Pause does not affect land | `EtnaInbox.sol:262-282`<br>`SignalService.sol:178-184` | `AuditInboxModel.t.sol:43`<br>`AuditSignalService.t.sol:91`<br>`EtnaInboxSwitch.t.sol:331` |
| LAND-6.1-1 | land is permissionless and nonpayable | `EtnaInbox.sol:262-268` | `EtnaInboxLand.t.sol:118`<br>`EtnaInboxGenesis.t.sol:229` |
| LAND-6.1-1a | Every other Inbox entry point rejects ETH | `EtnaInbox.sol:202`<br>`EtnaInbox.sol:228`<br>`EtnaInbox.sol:253-256`<br>`EtnaInbox.sol:285-292`<br>`EtnaInbox.sol:314-320`<br>`EtnaInbox.sol:343`<br>`EtnaInbox.sol:356`<br>`EtnaInbox.sol:363`<br>`EtnaInbox.sol:370-373` | `EtnaInboxGenesis.t.sol:229`<br>`EtnaInboxGenesis.t.sol:304`<br>`EtnaInboxFallbackKeys.t.sol:53`<br>`AuditRealUnzenSwitch.t.sol:258` |
| LAND-6.1-3 | c is read atomically at execution; only suffix (c,h] settles | `EtnaInbox.sol:271`<br>`EtnaInbox.sol:592-598` | `EtnaInboxLand.t.sol:70` |
| LAND-6.1-4 | Concurrent landing that advances c does not invalidate the transaction | `EtnaInbox.sol:273-281`<br>`EtnaInbox.sol:445-453` | `EtnaInboxLand.t.sol:70`<br>`EtnaInboxRecover.t.sol:239` |
| LAND-6.1-6 | Check list: range/parent, leaves, reference/blobs, proofs | `EtnaInbox.sol:273-281`<br>`EtnaInbox.sol:449-454` | `EtnaInboxLand.t.sol:139`<br>`EtnaInboxLand.t.sol:151`<br>`EtnaInboxLand.t.sol:259` |
| LAND-6.1-7 | Leaves are exactly those of the heights strictly inside (p,h) | `EtnaInbox.sol:472` | `EtnaInboxLand.t.sol:89` |
| LAND-6.1-8 | The leaf at c matches the current checkpoint record | `EtnaInbox.sol:474-480` | `EtnaInboxLand.t.sol:270`<br>`EtnaInboxLand.t.sol:289` |
| LAND-6.1-9 | Atomic update: checkpoint, slot 257, SignalService | `EtnaInbox.sol:592-604` | `EtnaInboxLand.t.sol:102`<br>`EtnaInboxLand.t.sol:118` |
| LAND-6.1-10 | Reference Solidity lists every check; the checks are normative | `EtnaInbox.sol:436-481`<br>`EtnaInbox.sol:612-640` | `EtnaInboxLand.t.sol:151`<br>`EtnaInboxLand.t.sol:166`<br>`EtnaInboxLand.t.sol:205`<br>`EtnaInboxLand.t.sol:259`<br>`EtnaInboxLand.t.sol:335`<br>`EtnaInboxLand.t.sol:376` |
| LAND-6.1-11 | All checks precede any state change | `EtnaInbox.sol:273-281` | `EtnaInboxLand.t.sol:416`<br>`EtnaInboxLand.t.sol:102` |
| LAND-6.1-12 | The leaf checks precede proof verification | `EtnaInbox.sol:274-279` | `EtnaInboxLand.t.sol:89`<br>`EtnaInboxLand.t.sol:270` |
| LAND-6.1-13 | Interface: land signature, LandInput's six fields, cutLeaf/cutHash | `EtnaInbox.sol:262-266`<br>`IEtnaInbox.sol:170` | `EtnaVectors.t.sol:244`<br>`EtnaVectors.t.sol:219` |
| PROOF-6.2-2 | land only calls verifyProof and does not check the implementation | `EtnaInbox.sol:277-279` | `EtnaInboxLand.t.sol:472`<br>`AuditRealUnzenSwitch.t.sol:214` |
| PROOF-6.2-7 | Withdrawals use land's SignalService checkpoint directly | `EtnaInbox.sol:600-604`<br>`SignalService.sol:305-312` | `EtnaInboxLand.t.sol:118`<br>`SignalService.t.sol:227`<br>`AuditRealUnzenSwitch.t.sol:95` |
| PROOF-6.2-8 | parentHeight, parentHash and parentCometHash come from parent p | `EtnaInbox.sol:570-572`<br>`EtnaInbox.sol:453` | `EtnaVectors.t.sol:304`<br>`EtnaInboxLand.t.sol:70` |
| PROOF-6.2-9 | Both sub-proofs authenticate the same statement, including cutHash | `EtnaInbox.sol:277-279`<br>`EtnaInbox.sol:580` | `EtnaVectors.t.sol:304`<br>`AuditRealUnzenSwitch.t.sol:214` |
| PROOF-6.2-38 | The statement's blobHashes hash is computed from the same list | `EtnaInbox.sol:579`<br>`EtnaInbox.sol:628-640` | `EtnaInboxLand.t.sol:389` |
| PROOF-6.2-43 | cutHash over the cuts at every height strictly inside (p,h) | `EtnaInbox.sol:276`<br>`EtnaInbox.sol:472` | `EtnaVectors.t.sol:219` |
| BATCH-6.3-4 | l1ReferenceBlockNumber may be any recent L1 block | `EtnaInbox.sol:612-625` | `EtnaInboxLand.t.sol:317`<br>`EtnaInboxLand.t.sol:324`<br>`EtnaInboxLand.t.sol:335`<br>`EtnaInboxLand.t.sol:342` |
| BATCH-6.3-9 | p cannot precede the generation start; the proof cannot span generations | `EtnaInbox.sol:447`<br>`EtnaInbox.sol:450`<br>`EtnaInbox.sol:569` | `EtnaInboxLand.t.sol:151`<br>`EtnaInboxRecover.t.sol:215`<br>`EtnaInboxRecover.t.sol:239` |
| DATA-5.2-1 | Each batch uses 1-6 blobs | `EtnaInbox.sol:47`<br>`EtnaInbox.sol:628-640` | `EtnaInboxLand.t.sol:376` |
| PARAM-11-6 | maxBatchBlocks at least 1 and calldata-bounded | `EtnaInbox.sol:170-173`<br>`EtnaInbox.sol:451` | `EtnaInboxGenesis.t.sol:88`<br>`EtnaInboxGenesis.t.sol:100`<br>`EtnaInboxLand.t.sol:205`<br>`EtnaInboxLand.t.sol:227` |
| ENC-A-30 | cutHash: keccak256 of the packed cut leaves, with no tag, generation, p or h | `EtnaInbox.sol:276`<br>`EtnaInbox.sol:472` | `EtnaVectors.t.sol:219`<br>`EtnaInboxLand.t.sol:49` |
| ENC-A-34 | land overlap: leaves[c-p-1] equals cutLeaf(c) from slot 257 | `EtnaInbox.sol:474-480` | `EtnaInboxLand.t.sol:270` |
| ENC-A-35 | statement: keccak256(abi.encode(...)) over the landing inputs, 15 static words, 480 bytes | `EtnaInbox.sol:565-581` | `EtnaVectors.t.sol:270`<br>`EtnaVectors.t.sol:304` |
| STOR-B-9 | Slot 257: landing record, three words per height, start record and retention | `EtnaInbox.sol:132`<br>`EtnaInbox.sol:593-598`<br>`EtnaInbox.sol:496-497` | `EtnaVectors.t.sol:83`<br>`EtnaInboxInvariant.t.sol:102` |

### 5.2 Topic 2: Recovery and governance

| Rule | What it binds | Code | Tests |
| --- | --- | --- | --- |
| RECOV-8-37a | recover takes expected checkpoint, recovery nonce, deadline and rules | `EtnaInbox.sol:285-290` | `EtnaGovernanceVectors.t.sol:22` |
| RECOV-8-39 | Validate all recovery conditions before applying the transition in the same transaction | `EtnaInbox.sol:295-297` | `EtnaInboxRecover.t.sol:105`<br>`EtnaRecoveryAuthorization.t.sol:23` |
| RECOV-8-42 | recover slashes, forfeits and exits no bond; forfeiture and double-sign evidence remain available on L2 | `EtnaInbox.sol:285-311` | `EtnaInboxRecover.t.sol:183`<br>`EtnaInboxRecover.t.sol:66` |
| RECOV-8-47 | Increment generation (uint48), write the generation record with slot 255 and maxAnchorAge, and emit execution details | `EtnaInbox.sol:299-309`<br>`EtnaInbox.sol:521` | `EtnaInboxRecover.t.sol:41`<br>`EtnaInboxRecover.t.sol:152`<br>`EtnaInboxFallbackKeys.t.sol:78`<br>`EtnaInboxRulesSchedule.t.sol:177` |
| RECOV-8-47a | Recover clears the stop; a nonzero rules equal to nextRules + 1 takes effect at once | `EtnaInbox.sol:527-547` | `EtnaInboxRulesSchedule.t.sol:212`<br>`EtnaInboxRulesSchedule.t.sol:218`<br>`EtnaInboxRulesSchedule.t.sol:223` |
| RECOV-8-48 | Preserve checkpoint c's landing record | `EtnaInbox.sol:299-310` | `EtnaInboxRecover.t.sol:66` |
| RECOV-8-58 | Do not rewind the settled prefix | `EtnaInbox.sol:299-310` | `EtnaInboxRecover.t.sol:66`<br>`EtnaInboxInvariant.t.sol:79` |
| RECOV-8.1-1 | Only the DAO authorizes recovery | `EtnaInbox.sol:292` | `EtnaInboxRecover.t.sol:105` |
| RECOV-8.1-4 | expectedC fixed at authorization; a later landing makes it unexecutable | `EtnaInbox.sol:518` | `EtnaInboxRecover.t.sol:124` |
| RECOV-8.3-2 | recover and invalidateRecoveryNonce need initialization; recover also needs the start | `EtnaInbox.sol:516`<br>`EtnaInbox.sol:375` | `EtnaInboxRecover.t.sol:164`<br>`EtnaRecoveryAuthorization.t.sol:85`<br>`EtnaInboxSwitch.t.sol:22` |
| RECOV-8.3-3 | At execution: expected c and recovery nonce must match, which fixes the generation; timestamp ≤ validUntil | `EtnaInbox.sol:518-520` | `EtnaRecoveryAuthorization.t.sol:11`<br>`EtnaRecoveryAuthorization.t.sol:23`<br>`EtnaRecoveryAuthorization.t.sol:33`<br>`EtnaInboxRecover.t.sol:124` |
| RECOV-8.3-8 | Replay: increment recoveryNonce on successful recover | `EtnaInbox.sol:300` | `EtnaRecoveryAuthorization.t.sol:11`<br>`EtnaInboxRecover.t.sol:41` |
| RECOV-8.3-9 | Only owner may invalidate; match and increment voids authorizations | `EtnaInbox.sol:370-379` | `EtnaRecoveryAuthorization.t.sol:42` |
| RECOV-8.3-11 | No path may restore an older nonce or wrap it | `EtnaInbox.sol:300`<br>`EtnaInbox.sol:377` | `EtnaRecoveryAuthorization.t.sol:60` |
| RECOV-8.3-12 | Landing changes c; recovery changes generation; it never decreases | `EtnaInbox.sol:299`<br>`EtnaInbox.sol:521`<br>`EtnaInbox.sol:592` | `EtnaInboxRecover.t.sol:152`<br>`EtnaInboxInvariant.t.sol:128` |
| RECOV-8.3-16 | Atomicity: all effects in one call; failure reverts everything | `EtnaInbox.sol:295-310` | `EtnaInboxRecover.t.sol:152`<br>`EtnaInboxRulesSchedule.t.sol:223` |
| RECOV-8.3-19 | Reject cross-function reentrancy during recovery | `EtnaInbox.sol:268`<br>`EtnaInbox.sol:293`<br>`EtnaInbox.sol:373` | `EtnaInboxLand.t.sol:449`<br>`EtnaRecoveryAuthorization.t.sol:73`<br>`EtnaInboxRecover.t.sol:183` |
| RECOV-8.4-3 | Slot 258 stores (c, R.number, R.timestamp, fallbackKeysHash, maxAnchorAge) per generation; the fifth word fixes its anchor age | `EtnaInbox.sol:301-307`<br>`EtnaInbox.sol:488-494` | `EtnaInboxRecover.t.sol:41`<br>`EtnaInboxSwitch.t.sol:146`<br>`EtnaInboxSwitch.t.sol:158`<br>`EtnaInboxRulesSchedule.t.sol:177`<br>`EtnaVectors.t.sol:114` |
| RECOV-8.4-4 | Each generation record is written once, never overwritten or deleted | `EtnaInbox.sol:299-301`<br>`EtnaInbox.sol:231` | `EtnaInboxInvariant.t.sol:128`<br>`EtnaInboxFallbackKeys.t.sol:91` |
| RECOV-8.4-5 | Missing record rejected; defaults and latest checkpoint not substitutes | `EtnaInbox.sol:454`<br>`EtnaInbox.sol:516`<br>`EtnaInbox.sol:691` | `EtnaInboxLand.t.sol:259`<br>`EtnaInboxRecover.t.sol:164` |
| COMM-4.3-18 | Inbox fallback keys and minTotalStake: owner-only setters, key checks, events, set and announced at initialization | `EtnaInbox.sol:204-213`<br>`EtnaInbox.sol:356-367`<br>`EtnaInbox.sol:402-404`<br>`EtnaInbox.sol:655-681` | `EtnaInboxFallbackKeys.t.sol:21`<br>`EtnaInboxFallbackKeys.t.sol:32`<br>`EtnaVectors.t.sol:344`<br>`EtnaVectors.t.sol:394`<br>`EtnaGovernanceVectors.t.sol:138` |
| START-10.1-3g | Only the Inbox owner writes the schedule; nodes and guests enforce it; manifests are insufficient | `EtnaInbox.sol:320`<br>`EtnaInbox.sol:343`<br>`EtnaInbox.sol:292` | `EtnaInboxRulesSchedule.t.sol:106`<br>`EtnaInboxRecover.t.sol:105` |
| START-10.1-5a | scheduleRules: promote, change only until maxAnchorAge before rulesTime, rules is nextRules or +1 | `EtnaInbox.sol:314-340` | `EtnaInboxRulesSchedule.t.sol:27`<br>`EtnaInboxRulesSchedule.t.sol:33`<br>`EtnaInboxRulesSchedule.t.sol:44`<br>`EtnaInboxRulesSchedule.t.sol:55`<br>`EtnaInboxRulesSchedule.t.sol:61` |
| START-10.1-5b | scheduleStop(expectedGeneration, time): change only until maxAnchorAge before stopTime | `EtnaInbox.sol:343-353` | `EtnaInboxRulesSchedule.t.sol:70`<br>`EtnaInboxRulesSchedule.t.sol:83`<br>`EtnaInboxRulesSchedule.t.sol:90`<br>`EtnaInboxRulesSchedule.t.sol:97` |
| START-10.1-5c | Schedule calls: initialized, matching generation, maxAnchorAge from the generation record (else the implementation's), no overflow, emit, revert | `EtnaInbox.sol:684-693`<br>`EtnaInbox.sol:543-547` | `EtnaInboxRulesSchedule.t.sol:106`<br>`EtnaInboxRulesSchedule.t.sol:123`<br>`EtnaInboxRulesSchedule.t.sol:156`<br>`EtnaInboxSwitch.t.sol:169` |
| PARAM-11-6a | fallbackKeys: 1 to 128 distinct compressed keys, strictly ascending; Inbox storage changed only by the DAO | `EtnaInbox.sol:655-669` | `EtnaVectors.t.sol:344`<br>`EtnaVectors.t.sol:394` |
| PARAM-11-6b | minTotalStake: any uint256 in Inbox storage changed only by the DAO; at 2^256-1 the fallback key set signs | `EtnaInbox.sol:212`<br>`EtnaInbox.sol:363-367` | `EtnaGovernanceVectors.t.sol:138`<br>`EtnaInboxFallbackKeys.t.sol:21` |
| STOR-B-13 | Slot 258: generation record, five words: start height, L1 block, L1 time, fallbackKeysHash, maxAnchorAge; start written iff gen 0's L1 block | `EtnaInbox.sol:135`<br>`EtnaInbox.sol:301-307`<br>`EtnaInbox.sol:488-494` | `EtnaVectors.t.sol:114`<br>`EtnaInboxInvariant.t.sol:128` |
| STOR-B-15a | Slot 260: the rules schedule, zero at initialization, owner-written, in every anchor witness | `EtnaInbox.sol:141`<br>`EtnaInbox.sol:543-547` | `EtnaVectors.t.sol:73`<br>`EtnaInboxRulesSchedule.t.sol:27` |

### 5.3 Topic 3: Startup and switch

| Rule | What it binds | Code | Tests |
| --- | --- | --- | --- |
| START-10-1 | Step 1: Inbox proxy, then EtnaStaking with it fixed, in the L2 genesis or deployed and initialized in one CREATE2 transaction before the fork | `EtnaStaking.sol:185-188`<br>`EtnaInbox.sol:197-199`<br>`EtnaInbox.sol:202` | `EtnaStakingConstructor.t.sol:161`<br>`EtnaInboxGenesis.t.sol:118`<br>`EtnaInboxGenesis.t.sol:208` |
| START-10-4 | Step 3: the Etna start S; block 0 on a new network, the last Unzen block otherwise | `EtnaInbox.sol:216`<br>`EtnaInbox.sol:232` | `EtnaInboxGenesis.t.sol:141`<br>`EtnaInboxSwitch.t.sol:230` |
| START-10-5 | Step 4: SignalService, Inbox initialization with fallbackKeys and minTotalStake, recovery state, new-network start | `EtnaInbox.sol:210-223`<br>`EtnaInbox.sol:253-259`<br>`EtnaSignalService.sol:23-32` | `EtnaInboxGenesis.t.sol:141`<br>`EtnaInboxSwitch.t.sol:22`<br>`EtnaInboxSwitch.t.sol:293`<br>`EtnaInboxSwitch.t.sol:301`<br>`EtnaInboxSwitch.t.sol:315`<br>`SignalService.t.sol:334` |
| START-10-5a | Designated multisig writes the switching start once after fork time and proposal closure | `EtnaInbox.sol:228-236` | `EtnaInboxSwitch.t.sol:127`<br>`EtnaInboxSwitch.t.sol:186`<br>`EtnaInboxSwitch.t.sol:192`<br>`EtnaInboxSwitch.t.sol:207`<br>`EtnaInboxSwitch.t.sol:216`<br>`EtnaInboxSwitch.t.sol:230`<br>`AuditRealUnzenSwitch.t.sol:95` |
| START-10-5b | Start write: generation-0 record with S, L1_0, slot 255's fallbackKeysHash and maxAnchorAge, lastCheckpoint, slot 257; written iff that record is | `EtnaInbox.sol:486-499`<br>`EtnaInbox.sol:697-699` | `EtnaInboxSwitch.t.sol:94`<br>`EtnaInboxSwitch.t.sol:146`<br>`EtnaInboxSwitch.t.sol:158` |
| START-10-5c | Switching start write preserves the proven checkpoint and fixes S | `EtnaInbox.sol:231`<br>`EtnaInbox.sol:246-248` | `EtnaInboxSwitch.t.sol:216`<br>`EtnaInboxSwitch.t.sol:263`<br>`EtnaInboxSwitch.t.sol:358` |
| START-10-5d | Switching: register parent-anchor guests before root-only writes; verify L2 and no Unzen forced inclusion before scheduling the cutoff | `Inbox.sol:124`<br>`Inbox.sol:177`<br>`Inbox.sol:275-276`<br>`Inbox.sol:371` | `AuditRealUnzenSwitch.t.sol:95` |
| START-10-9 | maxAnchorAge at least 1152 s and below 2^48, checked when the Inbox implementation is constructed | `EtnaInbox.sol:174-177` | `EtnaInboxGenesis.t.sol:73` |
| START-10-10 | 1 at most U at most 262,144; target U=151,200 | `EtnaInbox.sol:162-165` | `EtnaInboxGenesis.t.sol:31`<br>`EtnaInboxGenesis.t.sol:39` |
| START-10-14 | Inbox initialization writes the config hash over l2ChainId, the staking address and U; nodes and guests check it | `EtnaInbox.sol:206-210` | `EtnaVectors.t.sol:181`<br>`EtnaInboxGenesis.t.sol:141` |
| START-10-16a | Wrong deployment-core parameters need a new Inbox/genesis; others a structural or pre-start upgrade; a new maxAnchorAge reaches the next generation | `EtnaInbox.sol:306`<br>`EtnaInbox.sol:493`<br>`EtnaInbox.sol:690-693` | `EtnaInboxRulesSchedule.t.sol:156`<br>`EtnaInboxRulesSchedule.t.sol:177`<br>`EtnaInboxSwitch.t.sol:158` |
| START-10-18 | Pin maxBatchBlocks at least 1 | `EtnaInbox.sol:170-173` | `EtnaInboxGenesis.t.sol:88` |
| START-10-22 | Initial state: anchor L1_0, checkpoint (S, start hash) | `EtnaInbox.sol:486-498` | `EtnaInboxGenesis.t.sol:141`<br>`EtnaInboxSwitch.t.sol:94` |
| LAND-6.1-8a | Start takes the closed Unzen tip hash and needs a checkpoint at the multisig-supplied height | `EtnaInbox.sol:238-248` | `EtnaInboxSwitch.t.sol:247`<br>`EtnaInboxSwitch.t.sol:263`<br>`EtnaInboxSwitch.t.sol:280`<br>`AuditRealUnzenSwitch.t.sol:95` |
| PARAM-11-12a | Unzen Inbox, ETNA_FORK_TIME, built-in L2 SignalService and EtnaStaking implementations; nonzero when switching | `EtnaInbox.sol:155-161`<br>`EtnaInbox.sol:255` | `EtnaInboxSwitch.t.sol:60`<br>`EtnaInboxSwitch.t.sol:315` |
| BACKP-6.4-2 | U is a config-hash parameter: 1 <= U <= 262,144 | `EtnaInbox.sol:162-165`<br>`EtnaInbox.sol:207` | `EtnaInboxGenesis.t.sol:31`<br>`EtnaInboxGenesis.t.sol:39`<br>`EtnaVectors.t.sol:181` |

### 5.4 Topic 4: Staking lifecycle

| Rule | What it binds | Code | Tests |
| --- | --- | --- | --- |
| STAKE-4.1-1 | EtnaStaking is an L2 contract at the built-in proxy address holding L2 TAIKO; register needs amount >= minStake and an allowed key under a registrar | `EtnaStaking.sol:191-210`<br>`EtnaStaking.sol:200` | `EtnaStakingRegister.t.sol:31`<br>`EtnaStakingRegister.t.sol:78`<br>`EtnaStakingRegistrar.t.sol:108` |
| STAKE-4.1-4 | Lifetime key registration maps to a bond id with a presence flag, including bond 0 | `EtnaStaking.sol:460-462`<br>`EtnaStaking.sol:355-357` | `EtnaStakingRegister.t.sol:94`<br>`EtnaStakingLifecycle.t.sol:131`<br>`EtnaStakingInvariant.t.sol:205` |
| STAKE-4.1-6 | publicKey is exactly 33 canonical SEC1 compressed bytes | `LibEtnaKeys.sol:38-47` | `LibEtnaKeys.t.sol:64`<br>`LibEtnaKeys.t.sol:83`<br>`EtnaStakingRegister.t.sol:318` |
| STAKE-4.1-8 | Decompression, point, parity and recompression checks | `LibEtnaKeys.sol:53-67` | `LibEtnaKeys.t.sol:98`<br>`LibEtnaKeys.t.sol:158`<br>`LibEtnaKeys.t.sol:182`<br>`EtnaStakingRegister.t.sol:327` |
| STAKE-4.1-11 | popSig format and recovery to ckAddr | `LibEtnaKeys.sol:81-113`<br>`EtnaStaking.sol:203-206` | `EtnaStakingVectors.t.sol:85`<br>`EtnaStakingVectors.t.sol:113`<br>`LibEtnaKeys.t.sol:296` |
| STAKE-4.1-12 | Registration digest binds L2 chain id, staking contract and sender | `EtnaStaking.sol:408-414`<br>`EtnaStaking.sol:204` | `EtnaStakingVectors.t.sol:43`<br>`EtnaStakingVectors.t.sol:113` |
| STAKE-4.1-13a | Issued nonreused bond ids, unissued-id rejection and bondForKey | `EtnaStaking.sol:461`<br>`EtnaStaking.sol:243`<br>`EtnaStaking.sol:440-441`<br>`EtnaStaking.sol:313` | `EtnaStakingRegister.t.sol:68`<br>`EtnaStakingRegister.t.sol:393` |
| STAKE-4.1-13b | n_max seats, at most 128; taken at registration or by a top-up, released when a condition ends or at missReleaseLimit; taking one resets its count | `EtnaStaking.sol:151`<br>`EtnaStaking.sol:479-521`<br>`EtnaStaking.sol:222-224`<br>`EtnaStaking.sol:236`<br>`EtnaStaking.sol:570-572`<br>`EtnaStaking.sol:587-589` | `EtnaStakingConstructor.t.sol:37`<br>`EtnaStakingInvariant.t.sol:67`<br>`EtnaStakingOnBlockStart.t.sol:377` |
| STAKE-4.1-14a | Admission takes the lowest empty seat in call order, whatever the stake; every seat can be held; no empty seat or a key not allowed reverts the call | `EtnaStaking.sol:488-492` | `EtnaStakingRegister.t.sol:31`<br>`EtnaStakingRegister.t.sol:123`<br>`EtnaStakingRegister.t.sol:241`<br>`EtnaStakingRegistrar.t.sol:108` |
| STAKE-4.1-14c | A penalty below minStake, a count at missReleaseLimit or a setMinStake raise releases the seat, no exit; a top-up takes one again while one is empty | `EtnaStaking.sol:570-572`<br>`EtnaStaking.sol:587-589`<br>`EtnaStaking.sol:222-224` | `EtnaStakingOnBlockStart.t.sol:156`<br>`EtnaStakingOnBlockStart.t.sol:319`<br>`EtnaStakingSetMinStake.t.sol:64`<br>`EtnaStakingRegistrar.t.sol:131` |
| STAKE-4.1-14d | bondAt's holdsSeat and seat, bondInSeat and the key-to-seat mapping are live; (false, 0) means absent | `EtnaStaking.sol:355-362`<br>`EtnaStaking.sol:388-390`<br>`EtnaStaking.sol:496`<br>`EtnaStaking.sol:517` | `EtnaStakingRegister.t.sol:347`<br>`EtnaStakingRegister.t.sol:377`<br>`EtnaStakingInvariant.t.sol:85` |
| STAKE-4.1-14e | Power = floor(effStake / vp_unit); vp_unit >= 867,361,738; initialization, genesis and setMinStake keep minStake >= vp_unit | `EtnaStaking.sol:152`<br>`EtnaStaking.sol:581`<br>`EtnaStaking.sol:608` | `EtnaStakingConstructor.t.sol:50`<br>`EtnaStakingConstructor.t.sol:194`<br>`EtnaStakingSetMinStake.t.sol:161` |
| STAKE-4.1-15 | topUp is owner-only; issued, unwithdrawn, no exit, amount > 0 | `EtnaStaking.sol:215-217`<br>`EtnaStaking.sol:440-441` | `EtnaStakingLifecycle.t.sol:53` |
| STAKE-4.1-16 | topUp adds to effStake at once and rejects overflow; a seatless bond it leaves at minStake or more takes a seat, or the call reverts | `EtnaStaking.sol:219-225` | `EtnaStakingLifecycle.t.sol:20`<br>`EtnaStakingLifecycle.t.sol:45`<br>`EtnaStakingRegister.t.sol:278`<br>`EtnaStakingSetMinStake.t.sol:114` |
| STAKE-4.1-23 | requestExit is owner-only; exitHeight is the current L2 block and the seat is released | `EtnaStaking.sol:229-237` | `EtnaStakingLifecycle.t.sol:86` |
| STAKE-4.1-24 | requestExit needs no exit set; exitHeight only moves earlier | `EtnaStaking.sol:232`<br>`EtnaStaking.sol:616-618` | `EtnaStakingLifecycle.t.sol:53`<br>`EtnaStakingInvariant.t.sol:180` |
| STAKE-4.1-27 | withdraw needs block.number >= exitHeight + withdrawalDelay; the two balance branches | `EtnaStaking.sol:240-258` | `EtnaStakingLifecycle.t.sol:131`<br>`EtnaStakingLifecycle.t.sol:163`<br>`EtnaStakingSlash.t.sol:204` |
| STAKE-4.1-28 | Withdrawal zeros funds and clears the owner, which marks it withdrawn; keeps issued status, key registration, exitHeight, forfeiture flag | `EtnaStaking.sol:250-251` | `EtnaStakingLifecycle.t.sol:131`<br>`EtnaStakingSlash.t.sol:485`<br>`AuditStakingSequences.t.sol:104` |
| STAKE-4.1-28a | withdrawalDelay counts L2 blocks and is at least U + E + 1 + the evidence window; candidate-member signatures, except after a rollback | `EtnaStaking.sol:125`<br>`EtnaStaking.sol:161`<br>`EtnaStaking.sol:246` | `EtnaStakingLifecycle.t.sol:131`<br>`EtnaStakingConstructor.t.sol:122` |
| STAKE-4.1-37a | Staking token: immutable token, the bridged L2 TAIKO token; stake moves only in it and counts at face value | `EtnaStaking.sol:101`<br>`EtnaStaking.sol:209`<br>`EtnaStaking.sol:225`<br>`EtnaStaking.sol:256`<br>`EtnaStaking.sol:294-295`<br>`EtnaStaking.sol:322`<br>`EtnaStaking.sol:351` | `EtnaStakingConstructor.t.sol:14`<br>`EtnaStakingInvariant.t.sol:51` |
| STAKE-4.1-40 | Upgradeable proxy owned by the DAO's L2 execution address; the owner alone upgrades, forfeits, sets minStake; registrar alone calls setKeyAllowed | `EtnaStaking.sol:305`<br>`EtnaStaking.sol:326`<br>`EtnaStaking.sol:332`<br>`EssentialContract.sol:207` | `EtnaStakingForfeit.t.sol:44`<br>`EtnaStakingSetMinStake.t.sol:174`<br>`EtnaStakingRegistrar.t.sol:74`<br>`EtnaStakingRegistrar.t.sol:165` |
| STAKE-4.1-40a | Owner-only setMinStake releases seats below the minimum. Serialize updates and check combined seat releases across batches and routes | `EtnaStaking.sol:326-328`<br>`EtnaStaking.sol:580-591` | `EtnaStakingSetMinStake.t.sol:24`<br>`EtnaStakingSetMinStake.t.sol:87`<br>`EtnaStakingSetMinStake.t.sol:114`<br>`EtnaStakingSetMinStake.t.sol:161`<br>`EtnaStakingSetMinStake.t.sol:174` |
| STAKE-4.1-40b | Immutable registrar; while nonzero, a bond takes a seat only if setKeyAllowed allowed its key; removal keeps a held seat; nodes ignore the flags | `EtnaStaking.sol:137`<br>`EtnaStaking.sol:331-335`<br>`EtnaStaking.sol:488` | `EtnaStakingRegistrar.t.sol:40`<br>`EtnaStakingRegistrar.t.sol:56`<br>`EtnaStakingRegistrar.t.sol:86`<br>`EtnaStakingRegistrar.t.sol:131`<br>`EtnaStakingRegistrar.t.sol:165`<br>`EtnaStakingRegistrar.t.sol:207` |
| PARAM-11-6c | minStake: L2 staking storage changed only by the DAO, at least vp_unit; a raise releases the seats of bonds below it | `EtnaStaking.sol:580-591` | `EtnaStakingSetMinStake.t.sol:24`<br>`EtnaStakingSetMinStake.t.sol:87`<br>`EtnaStakingSetMinStake.t.sol:161` |
| ENC-A-49a | registerDigest: EIP-712 Register(address owner) under the EtnaStaking domain and the L2 chain id | `EtnaStaking.sol:86-94`<br>`EtnaStaking.sol:408-414` | `EtnaStakingVectors.t.sol:43` |

### 5.5 Topic 5: Block start and committee

| Rule | What it binds | Code | Tests |
| --- | --- | --- | --- |
| CONS-3.2-13 | onBlockStart after the 4788/2935 writes, one shared 40M frame outside both block budgets, no intrinsic gas, failure rolls back the call | `EtnaStaking.sol:338-352`<br>`EtnaStaking.sol:68` | `EtnaStakingOnBlockStart.t.sol:36`<br>`EtnaStakingOnBlockStart.t.sol:570`<br>`EtnaStakingVectors.t.sol:247`<br>`EtnaStakingGas.t.sol:178` |
| STAKE-4.2-4 | onBlockStart: system caller only; stores generation; three steps in order | `EtnaStaking.sol:338-344` | `EtnaStakingOnBlockStart.t.sol:36`<br>`EtnaStakingOnBlockStart.t.sol:47` |
| STAKE-4.2-5 | Bit 1 adds a miss to an occupied seat, bit 0 resets it; bits come from the parent's live seat mapping; empty seats are ignored | `EtnaStaking.sol:346-347`<br>`EtnaStaking.sol:527-544` | `EtnaStakingOnBlockStart.t.sol:65`<br>`EtnaStakingOnBlockStart.t.sol:399`<br>`EtnaStakingOnBlockStart.t.sol:583`<br>`EtnaStakingVectors.t.sol:224` |
| STAKE-4.2-6 | At each positive multiple of missLimit, deduct ceil(effStake × missSlashBps / 10000) to slashSink, no reset; below minStake releases the seat | `EtnaStaking.sol:153-158`<br>`EtnaStaking.sol:557-569`<br>`EtnaStaking.sol:351` | `EtnaStakingConstructor.t.sol:60`<br>`EtnaStakingConstructor.t.sol:89`<br>`EtnaStakingOnBlockStart.t.sol:102`<br>`EtnaStakingOnBlockStart.t.sol:156`<br>`EtnaStakingVectors.t.sol:224` |
| STAKE-4.2-6a | At missReleaseLimit the bond releases its seat, after any penalty of the same call: no exit, no further deduction, count discarded | `EtnaStaking.sol:559-572`<br>`EtnaStaking.sol:518` | `EtnaStakingOnBlockStart.t.sol:246`<br>`EtnaStakingOnBlockStart.t.sol:377`<br>`EtnaStakingInvariant.t.sol:133` |
| STAKE-4.2-7 | Every successful call records its height. A full store records 128 seats and total stake after penalties and releases | `EtnaStaking.sol:349-350`<br>`EtnaStaking.sol:595-612` | `EtnaStakingOnBlockStart.t.sol:457`<br>`EtnaStakingOnBlockStart.t.sol:499`<br>`EtnaStakingInvariant.t.sol:155` |
| STAKE-4.2-7a | Full store at generation start and multiples of 128, retried at the first successful call | `EtnaStaking.sol:74`<br>`EtnaStaking.sol:341-344`<br>`EtnaStaking.sol:596` | `EtnaStakingOnBlockStart.t.sol:479`<br>`EtnaStakingInvariant.t.sol:155`<br>`EtnaStakingVectors.t.sol:224` |
| STAKE-4.2-8 | Work bounded by n_max seats; the worst case fits the call's 40,000,000 frame gas | `EtnaStaking.sol:533-543`<br>`EtnaStaking.sol:557-573`<br>`EtnaStaking.sol:599-610` | `EtnaStakingGas.t.sol:124`<br>`EtnaStakingGas.t.sol:178`<br>`EtnaStakingOnBlockStart.t.sol:570` |
| COMM-4.3-3a | Usable: minTotalStake not 2^256-1, snapshotHeight equal to H, a valid set, total stake >= minTotalStake of H's anchor | `EtnaStaking.sol:349`<br>`EtnaStaking.sol:611`<br>`EtnaInbox.sol:363-367` | `EtnaStakingOnBlockStart.t.sol:499`<br>`EtnaStakingOnBlockStart.t.sol:457`<br>`EtnaStakingVectors.t.sol:144` |
| COMM-4.3-7 | Member power is the record's floor(effStake / vp_unit), used as stored | `EtnaStaking.sol:608` | `EtnaStakingOnBlockStart.t.sol:219`<br>`EtnaStakingVectors.t.sol:144` |
| COMM-4.3-8 | Valid set: 1 to 128 members, power >= 1, exact total (no 64-bit wrap) <= MAX, unused record bits zero; otherwise not usable | `EtnaStaking.sol:152`<br>`EtnaStaking.sol:608` | `EtnaStakingOnBlockStart.t.sol:522`<br>`EtnaStakingConstructor.t.sol:50`<br>`EtnaStakingInvariant.t.sol:144` |
| PARAM-11-7 | vp_unit, n_max: L2 staking immutables; n_max at most 128, vp_unit at least 867,361,738 | `EtnaStaking.sol:151-152` | `EtnaStakingConstructor.t.sol:37`<br>`EtnaStakingConstructor.t.sol:50` |
| PARAM-11-7a | missLimit: 1 to missReleaseLimit, above the consecutive misses of an honest validator, refusals and late precommits included | `EtnaStaking.sol:153-157`<br>`EtnaStaking.sol:560` | `EtnaStakingConstructor.t.sol:60`<br>`EtnaStakingOnBlockStart.t.sol:102` |
| ENC-A-10c | missBitmap bit order: seat s is bit s, (missBitmap >> s) & 1 | `EtnaStaking.sol:346`<br>`EtnaStaking.sol:533-543` | `EtnaStakingVectors.t.sol:247`<br>`EtnaStakingOnBlockStart.t.sol:399` |
| ENC-A-10d | onBlockStart calldata: selector 0xea987592 and two ABI words, 68 bytes | `EtnaStaking.sol:338` | `EtnaStakingVectors.t.sol:247`<br>`AuditStakingSequences.t.sol:139` |
| STOR-B-20 | Staking contract on L2 uses ERC-7201 namespace taiko.etna.staking with base slot T | `EtnaStaking.sol:77-78`<br>`EtnaStaking.sol:422-426` | `EtnaStakingVectors.t.sol:144`<br>`AuditStakingSequences.t.sol:139` |
| STOR-B-21 | Nodes and guests read only T, T+1, the key-to-seat mapping at T+2 and the 128 seat records, apart from the proxy's implementation slot at S | `EtnaStaking.sol:38-58`<br>`EtnaStaking.sol:349`<br>`EtnaStaking.sol:496`<br>`EtnaStaking.sol:607-611` | `EtnaStakingVectors.t.sol:144`<br>`EtnaStakingOnBlockStart.t.sol:499`<br>`AuditStakingModel.t.sol:92` |
| STOR-B-21a | Seat records: both words zero is an empty seat; nonzero unused bits make the candidate unusable | `EtnaStaking.sol:599-603` | `EtnaStakingInvariant.t.sol:144`<br>`EtnaStakingOnBlockStart.t.sol:443` |
| STOR-B-21b | Only onBlockStart writes T, T+1 and the records; the key-to-seat mapping is live, 0 without a seat | `EtnaStaking.sol:349-350`<br>`EtnaStaking.sol:496`<br>`EtnaStaking.sol:517` | `EtnaStakingLayout.t.sol:11`<br>`EtnaStakingInvariant.t.sol:85` |

### 5.6 Topic 6: Slashing and forfeiture

| Rule | What it binds | Code | Tests |
| --- | --- | --- | --- |
| STAKE-4.1-31 | slashDoubleSign(generation, voteA, voteB) is permissionless; vote tuple, nil hashes empty, present hash 32 bytes; fixed domain | `EtnaStaking.sol:261-272`<br>`LibCometVote.sol:59-68`<br>`LibCometVote.sol:73-91` | `EtnaStakingSlash.t.sol:57`<br>`EtnaStakingSlash.t.sol:98`<br>`EtnaStakingSlash.t.sol:546` |
| STAKE-4.1-32 | Double-sign evidence predicate; generation at most the one onBlockStart stored | `EtnaStaking.sol:273-279` | `EtnaStakingSlash.t.sol:276`<br>`EtnaStakingSlash.t.sol:295`<br>`EtnaStakingSlash.t.sol:336`<br>`AuditStakingSequences.t.sol:89` |
| STAKE-4.1-33 | Both recovered signers must be one key; the lifetime key mapping gives the bond, or the call reverts | `EtnaStaking.sol:628-648`<br>`EtnaStaking.sol:654-665` | `EtnaStakingSlash.t.sol:367`<br>`EtnaStakingSlash.t.sol:409`<br>`EtnaStakingSlash.t.sol:423`<br>`EtnaStakingSlash.t.sol:443` |
| STAKE-4.1-34 | Slash admission, principal zeroing, exitHeight, seat release, bounty and sink | `EtnaStaking.sol:282-295`<br>`EtnaStaking.sol:616-618` | `EtnaStakingSlash.t.sol:57`<br>`EtnaStakingSlash.t.sol:85`<br>`EtnaStakingSlash.t.sol:485` |
| STAKE-4.1-35 | Membership or a seat is not proven; lower-height re-sign is not double | `EtnaStaking.sol:628-648` | `EtnaStakingSlash.t.sol:123`<br>`EtnaStakingSlash.t.sol:320` |
| STAKE-4.1-37 | L1 chain id and Inbox proxy address are immutables used to recompute chain_id | `EtnaStaking.sol:104-107`<br>`EtnaStaking.sol:146-150`<br>`EtnaStaking.sol:639-645` | `EtnaStakingConstructor.t.sol:14`<br>`EtnaStakingConstructor.t.sol:131` |
| CONS-3.1-4 | chain_id and chainDomain construction, exactly 48 ASCII bytes, recomputed by all | `LibCometVote.sol:36-55` | `EtnaStakingVectors.t.sol:317`<br>`AuditStakingSequences.t.sol:164` |
| CONS-3.1-5 | Domain separation by generation and deployment; same height is not a double sign | `LibCometVote.sol:36-55`<br>`EtnaStaking.sol:279` | `EtnaStakingSlash.t.sol:320`<br>`EtnaStakingSlash.t.sol:367` |
| FORF-4.4-1 | forfeit is callable only by the staking contract's owner, the DAO's L2 execution address | `EtnaStaking.sol:305` | `EtnaStakingForfeit.t.sol:44` |
| FORF-4.4-4 | Five execution checks for forfeit; balance = effStake | `EtnaStaking.sol:305-313` | `EtnaStakingForfeit.t.sol:44`<br>`EtnaStakingForfeit.t.sol:57`<br>`EtnaStakingForfeit.t.sol:226` |
| FORF-4.4-5 | Exits stay punishable until withdrawal; neither a seat nor membership is needed | `EtnaStaking.sol:309-313` | `EtnaStakingForfeit.t.sol:109`<br>`EtnaStakingForfeit.t.sol:139` |
| FORF-4.4-6 | validUntil is an absolute Unix timestamp compared with the L2 block.timestamp | `EtnaStaking.sol:311` | `EtnaStakingForfeit.t.sol:57` |
| FORF-4.4-7 | Penalty = ceil(balance\*forfeitBps/10000) deducted from effStake, 0 < bps <= 10000 | `EtnaStaking.sol:160`<br>`EtnaStaking.sol:315-316` | `EtnaStakingConstructor.t.sol:111`<br>`EtnaStakingForfeit.t.sol:76`<br>`EtnaStakingVectors.t.sol:359` |
| FORF-4.4-9 | The whole penalty goes to slashSink, with no bounty | `EtnaStaking.sol:322` | `EtnaStakingForfeit.t.sol:76`<br>`EtnaStakingVectors.t.sol:359` |
| FORF-4.4-10 | Post-authorization top-ups are included; no history | `EtnaStaking.sol:312` | `EtnaStakingForfeit.t.sol:161` |
| FORF-4.4-11 | Same transaction sets the flag and exitHeight; the seat is released | `EtnaStaking.sol:317-320` | `EtnaStakingForfeit.t.sol:76` |
| FORF-4.4-12 | Lifetime bondId flag starts false; only a recovery that discards its block removes it | `EtnaStaking.sol:310`<br>`EtnaStaking.sol:317` | `EtnaStakingForfeit.t.sol:226`<br>`EtnaStakingInvariant.t.sol:190` |
| FORF-4.4-14 | Remaining principal follows withdrawal; an earlier exitHeight stands | `EtnaStaking.sol:316`<br>`EtnaStaking.sol:616-618` | `EtnaStakingForfeit.t.sol:139`<br>`EtnaStakingForfeit.t.sol:171` |
| FORF-4.4-15 | Double-sign may empty the bond; forfeit then fails on zero | `EtnaStaking.sol:313` | `EtnaStakingForfeit.t.sol:353`<br>`EtnaStakingForfeit.t.sol:372` |
| FORF-4.4-19 | Atomic ordering, reentrancy rejection and event fields | `EtnaStaking.sol:306`<br>`EtnaStaking.sol:315-322` | `EtnaStakingForfeit.t.sol:266`<br>`EtnaStakingForfeit.t.sol:389`<br>`EtnaStakingVectors.t.sol:408` |
| SYNC-9.1-7 | Anyone may submit same-round conflicting votes to slashDoubleSign in an L2 transaction | `EtnaStaking.sol:261-296` | `EtnaStakingSlash.t.sol:57`<br>`EtnaStakingSlash.t.sol:75`<br>`EtnaStakingSlash.t.sol:79` |
| SYNC-9.1-10 | Different BlockIDs across rounds are not automatically double signing | `EtnaStaking.sol:274` | `EtnaStakingSlash.t.sol:295` |
| RECOV-8.1-11 | recover neither executes nor cancels a forfeiture authorization; a discarded forfeiture can run again | `EtnaInbox.sol:285-311`<br>`EtnaStaking.sol:308-313` | `EtnaInboxRecover.t.sol:183`<br>`EtnaStakingForfeit.t.sol:183` |
| RECOV-8.3-15 | Recovery nonce is independent of the 4.4 bondId forfeiture flag | `EtnaInbox.sol:138`<br>`EtnaStaking.sol:55` | `EtnaInboxRecover.t.sol:183`<br>`EtnaStakingForfeit.t.sol:183` |
| ENC-A-45 | cv: numeric fields in [] omitted when zero, hash fields only when empty; len is a uvarint prefix | `LibCometVote.sol:98-210` | `EtnaStakingVectors.t.sol:297`<br>`EtnaStakingSlash.t.sol:98`<br>`LibCometVote.t.sol:39`<br>`AuditStakingSequences.t.sol:164` |
| ENC-A-46 | signer: ecrecover over keccak256(voteSignBytes); 65-byte R\|\|S\|\|V | `EtnaStaking.sol:654-665`<br>`LibEtnaKeys.sol:81-113` | `EtnaStakingVectors.t.sol:297`<br>`EtnaStakingSlash.t.sol:459` |

### 5.7 Topic 7: Anchorless SignalService

Rules:

| Rule | What it binds | Code | Tests |
| --- | --- | --- | --- |
| MODEL-1-3 | Pause does not affect land | `EtnaInbox.sol:262-282`<br>`SignalService.sol:178-184` | `AuditInboxModel.t.sol:43`<br>`AuditSignalService.t.sol:91`<br>`EtnaInboxSwitch.t.sol:331` |
| COMP-2-7 | SignalService: stores the L2 stateRoot by height for the bridge, including Unzen roots at or below S | `EtnaInbox.sol:600-604`<br>`EtnaSignalService.sol:60-67` | `EtnaInboxLand.t.sol:118`<br>`SignalService.t.sol:286`<br>`SignalService.t.sol:307` |
| CONS-3.2-6 | parentBeaconBlockRoot: anchor L1 stateRoot written into EIP-4788 | `EtnaSignalService.sol:82-90`<br>`EtnaSignalService.sol:112-116` | `SignalService.t.sol:358`<br>`AuditSignalService.t.sol:50` |
| LAND-6.1-9 | Atomic update: checkpoint, slot 257, SignalService | `EtnaInbox.sol:592-604` | `EtnaInboxLand.t.sol:102`<br>`EtnaInboxLand.t.sol:118` |
| PROOF-6.2-7 | Withdrawals use land's SignalService checkpoint directly | `EtnaInbox.sol:600-604`<br>`SignalService.sol:305-312` | `EtnaInboxLand.t.sol:118`<br>`SignalService.t.sol:227`<br>`AuditRealUnzenSwitch.t.sol:95` |
| RECOV-8-25 | Contain losses: pause SignalService, Bridge, QuotaManager limits | `SignalService.sol:117-147`<br>`SignalService.sol:201` | `SignalService.t.sol:454`<br>`SignalService.t.sol:462`<br>`SignalService.t.sol:411` |
| RECOV-8-27a | Derived authorizations: RETRIABLE messages need a fresh proof; no received-signal cache; no value taken, no fee repaid; stay paused | `EtnaSignalService.sol:44-57`<br>`EtnaSignalService.sol:94-106` | `SignalService.t.sol:385`<br>`SignalService.t.sol:358` |
| START-10-5 | Step 4: SignalService, Inbox initialization with fallbackKeys and minTotalStake, recovery state, new-network start | `EtnaInbox.sol:210-223`<br>`EtnaInbox.sol:253-259`<br>`EtnaSignalService.sol:23-32` | `EtnaInboxGenesis.t.sol:141`<br>`EtnaInboxSwitch.t.sol:22`<br>`EtnaInboxSwitch.t.sol:293`<br>`EtnaInboxSwitch.t.sol:301`<br>`EtnaInboxSwitch.t.sol:315`<br>`SignalService.t.sol:334` |

ANCHORLESS.md statements (37), cited by section and first words. Statements that repeat an earlier one are not listed twice.

| # | ANCHORLESS.md | Code | Tests |
| --- | --- | --- | --- |
| S1 | §3 "There is no new system call into the" | `EtnaSignalService.sol:60-67` | `AuditSignalService.t.sol:50` |
| S2 | §4 "L1 and L2 use the same EtnaSignalService" | `EtnaSignalService.sol:12-32` | `SignalService.t.sol:286` |
| S3 | §4 "Each stores only the counterpart chain’s state" | `EtnaSignalService.sol:60-67` | `SignalService.t.sol:307` |
| S4 | §4 "Both expose `getStateRoot(uint64)` with the same lookup" | `EtnaSignalService.sol:37-39`<br>`EtnaSignalService.sol:82-90` | `SignalService.t.sol:325`<br>`SignalService.t.sol:358` |
| S5 | §4 "The `SignalService` resolves every root itself: from" | `EtnaSignalService.sol:82-90` | `SignalService.t.sol:325`<br>`AuditSignalService.t.sol:50` |
| S6 | §4 "One immutable flag, `usesBeaconRoots`, turns on" | `EtnaSignalService.sol:16`<br>`EtnaSignalService.sol:60-67` | `SignalService.t.sol:334` |
| S7 | §4 "It reads the boundary from the block" | `EtnaSignalService.sol:62-63` | `AuditSignalService.t.sol:50` |
| S8 | §4 "They are fixed at implementation deployment, with" | `EtnaSignalService.sol:16`<br>`SignalService.sol:37-43`<br>`EtnaSignalService.sol:23-32` | `SignalService.t.sol:411` |
| S9 | §4 "With `usesBeaconRoots` false, as on L1" | `EtnaSignalService.sol:61`<br>`EtnaSignalService.sol:86` | `SignalService.t.sol:325`<br>`AuditSignalService.t.sol:81` |
| S10 | §4 "With it true, as on L2, the" | `EtnaSignalService.sol:61-64` | `AuditSignalService.t.sol:50` |
| S11 | §4 "Every `SignalService` has one syncer and reads" | `SignalService.sol:178-179` | `AuditSignalService.t.sol:91` |
| S12 | §4 "A failed read rejects as well, so" | `EtnaSignalService.sol:63`<br>`EtnaSignalService.sol:112-116` | `SignalService.t.sol:334` |
| S13 | §4 "`if (_checkpoint.stateRoot == 0) revert SS_INVALID_CHECKPOINT();`" | `SignalService.sol:180` | `SignalService.t.sol:307` |
| S14 | §4 "A checkpoint answers first. On L2 either" | `EtnaSignalService.sol:83-88` | `SignalService.t.sol:334` |
| S15 | §4 "Its whole calldata is the 32-byte timestamp" | `EtnaSignalService.sol:113` | `SignalService.t.sol:358` |
| S16 | §4 "**Proof format**: the existing single-hop `HopProof`" | `SignalService.sol:296-297` | `SignalService.t.sol:169` |
| S17 | §4 "`rootHash` must equal the resolved root, and" | `SignalService.sol:305-312` | `SignalService.t.sol:210`<br>`AuditRealUnzenSwitch.t.sol:95` |
| S18 | §4 "No caller-supplied L1 number, hash or root" | `SignalService.sol:305-308` | `SignalService.t.sol:210` |
| S19 | §4 "**No new checkpoints from the fork on**" | `EtnaSignalService.sol:61-64` | `SignalService.t.sol:334`<br>`AuditSignalService.t.sol:50` |
| S20 | §4 "The checkpoints it saved before the fork" | `EtnaSignalService.sol:83-85` | `AuditSignalService.t.sol:50` |
| S21 | §4 "**Root resolution**: `_verifySignalReceived` uses `_getStateRoot`" | `SignalService.sol:305-312` | `SignalService.t.sol:358` |
| S22 | §4 "The `uint48` bound belongs only to the" | `EtnaSignalService.sol:83-88` | `SignalService.t.sol:358` |
| S23 | §4 "An id with no checkpoint and no" | `EtnaSignalService.sol:89` | `SignalService.t.sol:195`<br>`SignalService.t.sol:358` |
| S24 | §4 "**No received-signal cache**: the `SignalService` checks" | `EtnaSignalService.sol:44-57` | `SignalService.t.sol:385` |
| S25 | §4 "It rejects an empty proof with `SS_EMPTY_PROOF`" | `EtnaSignalService.sol:104` | `SignalService.t.sol:385` |
| S26 | §4 "`proveSignalReceived` verifies exactly like `verifySignalReceived` and" | `EtnaSignalService.sol:44-57` | `SignalService.t.sol:385` |
| S27 | §4 "**Checkpoint authorization**: the shared implementation accepts" | `SignalService.sol:178-184` | `SignalService.t.sol:307`<br>`AuditSignalService.t.sol:91` |
| S28 | §4 "**Storage**: the shared `SignalService` keeps checkpoints" | `SignalService.sol:68-76`<br>`EtnaSignalService.sol:66` | `SignalService.t.sol:286` |
| S29 | §4 "L1 keeps `VERSION = 1` so Unzen roots" | `SignalService.sol:52` | `SignalService.t.sol:286`<br>`AuditRealUnzenSwitch.t.sol:95` |
| S30 | §4 "The record retains its old block-hash word" | `EtnaSignalService.sol:66` | `SignalService.t.sol:286` |
| S31 | §4 "The three-field checkpoint ABI is preserved" | `EtnaSignalService.sol:70-79` | `SignalService.t.sol:286`<br>`SignalService.t.sol:307` |
| S32 | §4 "`CheckpointSaved` still emits the caller-supplied hash" | `SignalService.sol:183` | `SignalService.t.sol:307` |
| S33 | §8 "`SignalService.saveCheckpoint` and its authorized syncer stay" | `EtnaInbox.sol:253-259`<br>`EtnaInbox.sol:600-604` | `EtnaInboxSwitch.t.sol:293`<br>`EtnaInboxSwitch.t.sol:301`<br>`AuditRealUnzenSwitch.t.sol:95` |
| S34 | §8 "**Storage namespace**: The shared `SignalService` uses" | `SignalService.sol:73-74` | `SignalService.t.sol:93`<br>`SignalService.t.sol:101` |
| S35 | §10 "**Proof checks**: `rootHash` must equal the" | `SignalService.sol:301-312` | `SignalService.t.sol:182`<br>`SignalService.t.sol:210` |
| S36 | §10 "The signal slot hashes the source chain" | `SignalService.sol:164-175` | `SignalService.t.sol:35`<br>`SignalService.t.sol:358` |
| S37 | §10 "A missing or overwritten entry reverts, and" | `EtnaSignalService.sol:89`<br>`EtnaSignalService.sol:112-116` | `AuditSignalService.t.sol:50`<br>`SignalService.t.sol:334` |

### 5.8 Checks beyond single rules

**Storage.** `forge inspect` output, the `*_Layout.sol` files and Appendix B agree. EtnaInbox: slot 251 generation, 252 config hash, 253/254 last checkpoint, 255 fallback keys hash, 256 minTotalStake, 257 landings, 258 generation records, 259 recovery nonce, 260 rules schedule, 261 fallback key list, then a gap of 39 words (`EtnaInbox.sol:117-146`). EtnaStaking uses only the ERC-7201 namespace `taiko.etna.staking`; the base slot was recomputed, and T, T+1, T+2 and the 128 records sit where Appendix B puts them (`EtnaStaking.sol:38-58`, `EtnaStaking.sol:77-78`). EtnaSignalService adds no storage (`EtnaSignalService.sol:12-16`).

**Encodings.** Equal to Appendix A and to the committed vectors, which a rerun of their generator reproduces byte for byte: config hash, statement hash (15 words, 480 bytes), cut leaf and cut hash, fallback keys hash, chain domain and chain id, registration digest, `onBlockStart` selector `0xea987592` with 68 bytes of calldata, `land` selector `0x8c825a70`, event topics and indexed fields. The vote sign bytes match stock CometBFT v0.40.1 on 400 random votes, including negative seconds, empty and all-zero hashes and values at the integer limits. Negative nanos, which stock CometBFT does not sign, are covered by `LibCometVote.t.sol:39`.

**Access, ETH, pause and lifecycle.** No function of EtnaInbox or EtnaStaking carries `whenNotPaused` or `whenPaused`. Every function except the inherited `upgradeToAndCall` is nonpayable, and there is no `receive` or `fallback`.

| Function | Caller | Pause | Before initialization | Before the start write or first block-start call |
| --- | --- | --- | --- | --- |
| EtnaInbox `init` | anyone, once; run in the proxy's deployment | none | is it | - |
| `activate` | owner, once | none | is it | writes the start itself on a new network |
| `setEtnaGenesis` | `genesisSetter`, once | none | `NotInitialized` | is it |
| `saveCheckpoint` | the Unzen Inbox | none | forwards | forwards; closed afterwards |
| `land` | anyone | none | reverts: no record at p | reverts: `InvalidRange` or `MissingParentLanding` |
| `recover` | owner | none | `StartNotWritten` | `StartNotWritten` |
| `scheduleRules`, `scheduleStop` | owner | none | `NotInitialized` | allowed, with the implementation's `maxAnchorAge` |
| `setFallbackKeys`, `setMinTotalStake` | owner | none | `NotInitialized` | allowed |
| `invalidateRecoveryNonce` | owner | none | `NotInitialized` | allowed |
| EtnaStaking `init` | anyone, once; run in the proxy's deployment | none | is it | - |
| `register`, `topUp`, `requestExit`, `withdraw` | anyone; bond owner for the last three (an empty exited bond: anyone) | none | see the note below | allowed |
| `slashDoubleSign` | anyone | none | no bond | allowed for generation 0 (see B-01) |
| `forfeit`, `setMinStake` | owner | none | owner is zero | allowed |
| `setKeyAllowed` | `registrar` | none | allowed | allowed |
| `onBlockStart` | system caller | none | stores an empty snapshot | is it |
| EtnaSignalService `sendSignal` | anyone | none | allowed | - |
| EtnaSignalService `saveCheckpoint` | the syncer | none | allowed | on L2 closed from the first Etna block |
| EtnaSignalService `proveSignalReceived`, `verifySignalReceived` | anyone | blocked | allowed | - |
| Inherited `upgradeTo`, `upgradeToAndCall`, `pause`, `unpause`, ownership calls (all three) | owner; the pending owner accepts; on the SignalService the pauser may also pause | none | owner is zero | allowed |

Note: an uninitialized staking proxy would accept `register` with `minStake` 0. START-10-1 rules this state out: the proxy is deployed and initialized in one transaction, or written initialized in the genesis (`EtnaGenesis.t.sol:15`).

**Initialization and upgrade.** Implementations are locked by `_disableInitializers` (`EssentialContract.sol:141-143`). `activate` is `reinitializer(2)` and `onlyOwner` (`EtnaInbox.sol:202`), so it runs once and only through the proxy. It computes the config hash from immutables (`EtnaInbox.sol:206-210`). After an upgrade with a new `maxAnchorAge`, the running generation keeps the value in its record (`EtnaInbox.sol:690-693`).

**External calls.** `land` calls the verifier by staticcall before any write, then the SignalService last (`EtnaInbox.sol:262-282`, `EtnaInbox.sol:600-604`); a revert in either undoes the landing. `land`, `recover` and `invalidateRecoveryNonce` share one lock. Every staking function that moves tokens writes its state first and holds the lock. A failing sink transfer reverts the whole `onBlockStart`, which is a recorded choice and leaves the next call to retry. The EIP-2935 and EIP-4788 reads check success, a 32-byte length and a nonzero value (`EtnaInbox.sol:612-625`, `EtnaSignalService.sol:112-116`).

**Arithmetic and bounds.** Heights are below 2^48 (`EtnaInbox.sol:450`), generation and nonce use checked arithmetic, miss penalties and forfeitures round up, the bounty rounds down, power is `SafeCast.toUint64(effStake / vpUnit)` (`EtnaStaking.sol:608`). Loops are bounded by 128 seats, 128 fallback keys, 6 blobs and 8,044 blocks. Worst measured `onBlockStart`: 7,769,731 gas of a 40,000,000 frame, under Osaka rules.

**Sequences across contracts.** Each of these was run in a test or a model:

- forwarder before and after `activate`, start write, forwarder closed, first landing (`AuditRealUnzenSwitch.t.sol:95`);
- landing against `recover` and the nonce; schedule and cancel against the generation (`AuditInboxModel.t.sol:43`);
- register, top-up, exit and withdrawal around multiples of 128 and the first block of a generation, skipped block-start calls, a `minStake` raise, miss penalties against exit (`AuditStakingModel.t.sol:92`);
- double-sign slash, forfeiture and withdrawal in every order, evidence of an earlier generation (`AuditStakingSequences.t.sol:104`);
- who may save a checkpoint, and when that closes, on L1 and L2 (`AuditSignalService.t.sol:50`, `AuditSignalService.t.sol:91`).

## 6. Track A findings

None. No contract issue was confirmed.

## 7. Track B questions

### B-01: Which generation may double-sign evidence name before `onBlockStart` has stored any generation?

- Kind: gap
- Text: STAKE-4.1-32: "The generation must not exceed the generation that `onBlockStart` last stored (STAKE-4.2-4)." START-10-1: "on a switching network they can register before the fork."
- Scenario:
  1. On a switching network `EtnaStaking` is deployed before `ETNA_FORK_TIME`, as START-10-1 requires.
  2. A staker registers bond 0. No Etna block exists, so `onBlockStart` has never run and no generation has been stored.
  3. Anyone calls `slashDoubleSign(0, a, b)` with two conflicting votes that the bond's key signed under this deployment's generation-0 chain id.
  4. The same state exists after the fork for as long as every block-start call of generation 0 has failed (LIMIT-12-29).
- Why it matters: the bound refers to a value that does not exist in this state. "No generation is admissible" and "generation 0 is admissible" are both possible readings, and they decide whether a staker's whole principal can be slashed before the chain starts. LIMIT-12-29 describes the matching state after a recovery and says evidence from the new generation is rejected until the call first succeeds there; generation 0 behaves the other way round. The practical exposure is small: the chain id binds the Inbox proxy, both chain ids and the generation, so only a key that really signed conflicting votes is affected.
- Code today: `lastGeneration` reads 0 when nothing was stored, so `require(_generation <= $.lastGeneration, FutureGeneration())` passes for generation 0 (`contracts/layer2/etna/EtnaStaking.sol:279`) and the bond is slashed; generation 1 and above revert. Shown by `test_audit_evidenceBeforeFirstBlockStart` (`poc/AuditStakingSequences.t.sol:89`). The repository's own test covers only generation 1 and 2^48 - 1 in this state (`test/layer2/etna/EtnaStakingSlash.t.sol:336`).
- Would close it: a statement in STAKE-4.1-32 of what the bound is before the first stored generation, and a vector for that state (32.a to 32.g have none).
- Existing question: none
- Raised by: claude-opus-5-6 (dantaik)

### B-02: What does pausing `EtnaStaking`, or `EtnaInbox` beyond `land`, mean?

- Kind: gap
- Text: MODEL-1-3: "Pause does not affect `land`." Contracts README, "Choices the spec leaves open": "`setFallbackKeys` and `setMinTotalStake` require initialization, ignore pause and are nonpayable." No rule and no recorded choice names a pause of `EtnaStaking`, or its effect on `recover`, the schedule calls or the start write.
- Scenario:
  1. The owner calls `pause()` on `EtnaStaking`, for example during an incident. The call succeeds, `paused()` returns true and `Paused` is emitted.
  2. A staker withdraws, a reporter slashes a bond, and the next block-start call takes penalties and releases seats, all as if nothing had happened.
  3. The same holds on `EtnaInbox` for `recover`, `scheduleRules`, `scheduleStop`, `setEtnaGenesis` and `saveCheckpoint`.
- Why it matters: both contracts expose a pause switch, a state getter and an event that suggest an emergency stop, and it stops nothing. An operator who relies on it during an incident is misled, and a monitoring tool that reads `paused()` reports a state without effect. RECOV-8-25 names only the SignalService, the Bridge and QuotaManager limits as means of containment, which fits the code but does not say what the two inherited switches are for.
- Code today: `pause()` and `unpause()` are inherited and restricted to the owner (`contracts/shared/common/EssentialContract.sol:150-165`, `contracts/shared/common/EssentialContract.sol:209`); no function in `contracts/layer1/etna/impl/EtnaInbox.sol` or `contracts/layer2/etna/EtnaStaking.sol` uses `whenNotPaused`. Tests assert the behaviour for parts of both contracts: `test/layer2/etna/EtnaStakingRegister.t.sol:183`, `test/layer1/etna/EtnaInboxFallbackKeys.t.sol:44`, `test/layer1/etna/EtnaInboxSwitch.t.sol:331`.
- Would close it: a rule or a recorded choice that states, for each of the two contracts, whether pause has any effect.
- Existing question: Q1-1 covers part of it. It asks which pause MODEL-1-3 means and which entry points are exempt; it does not mention `EtnaStaking`.
- Raised by: claude-opus-5-6 (dantaik)

### B-03: The INDEX row of PARAM-11-12 allows `forfeitBps` 0, which SPEC.md forbids

- Kind: asset-mismatch
- Text: `docs/etna/rules/INDEX.md:592`: "forfeitBps: 0 to 10000; proceeds to slashSink; no extra delay". PARAM-11-12 (`docs/etna/SPEC.md:643`): "Fixed responsibility-forfeiture rate, 0 < forfeitBps ≤ 10000". FORF-4.4-7 (`docs/etna/SPEC.md:225`): "The deployment fixes `0 < forfeitBps <= 10000`." Vector 12.b (`docs/etna/rules/vectors/11.md:225`) rejects 0.
- Scenario: a deployer or tool author takes the range from the INDEX row and configures `forfeitBps = 0`, to launch without forfeiture. Construction reverts with `InvalidConfig`.
- Why it matters: the index is the entry point to the rules, and this title states a wrong lower bound. SPEC.md governs, so the contract is not affected.
- Code today: the constructor requires `forfeitBps != 0 && forfeitBps <= 10000` (`contracts/layer2/etna/EtnaStaking.sol:160`), tested by `test/layer2/etna/EtnaStakingConstructor.t.sol:111`. The code follows SPEC.md.
- Would close it: an INDEX title with the same bounds as the rule text.
- Existing question: none
- Raised by: claude-opus-5-6 (dantaik)

## 8. Investigated and dismissed

- `upgradeToAndCall` is payable although LAND-6.1-1a makes every other entry point reject ETH: OpenZeppelin always delegatecalls into the new implementation, whose functions are all nonpayable and which has no `receive` or `fallback`; `test_audit_upgradeToAndCallCannotDepositEther`.
- `LibCometVote.checkRanges` rejects height 0, heights from 2^63 and rounds from 2^31, while ENC-A-45 says no range check applies: that sentence is about the timestamp's seconds and nanos, which the code accepts unchecked (`contracts/layer2/etna/libs/LibCometVote.sol:59-68`).
- The staking constructor checks only that `withdrawalDelay` is nonzero, not STAKE-4.1-28a's lower bound: the bound needs U and the evidence window, which the contract does not hold; START-10-13 and PARAM-11-11 put it on the deployment. The genesis generator checks it (`test/genesis/generate/etna.ts:173-178`); on a switching network it is a check of the deployment.
- A failing penalty transfer reverts the whole `onBlockStart`: recorded choice in the contracts README, and LIMIT-12-29 covers a failing call.
- `land` before the start write: p = S reverts with `InvalidRange`, p = 0 with `MissingParentLanding`; `test_audit_fullSwitchWithRealUnzenInbox`.
- A wrong `_s` in `setEtnaGenesis` halts Etna for good: LAND-6.1-8a makes the multisig supply the height, and only a height with a stored checkpoint is accepted (`contracts/layer1/etna/impl/EtnaInbox.sol:243-248`).
- Unbacked stake that makes the power cast revert, an offline member that takes its seat back with a 1-wei top-up, and all 128 seats held: accepted in LIMIT-12 items 11, 28, 29 and 36.
- ANCHORLESS.md section 4 shows the closed-store check before the zero-root check and the code does the reverse: both cases revert, only the error differs.
- `withdraw` with the staking contract as recipient: the bond owner's own loss, with no effect on others.
- Initial state written by the genesis builder and the devnet script: slots, owner and `minStake` match the contracts; `test/layer2/core/EtnaGenesis.t.sol:15`, `test/layer1/etna/DeployEtnaDevnet.t.sol:39`.
- A pending ruleset kept through `recover` while `maxAnchorAge` changes: RECOV-8-47a keeps it, and every anchor of the new generation is at or after R, so all readers see one schedule.
- A paused L2 TAIKO token blocking withdrawals or slashes: its pause does not cover transfers; `test_audit_pausedTokenBlocksNothing`.
- An L2 checkpoint height that equals an EIP-4788 timestamp: L1 heights and Unix times do not overlap in practice, and both sources hold authenticated L1 roots (`contracts/shared/signal/EtnaSignalService.sol:82-90`).
- A landing or recovery replayed in another generation: the statement holds the generation and the recovery nonce only increases (`contracts/layer1/etna/impl/EtnaInbox.sol:569`, `contracts/layer1/etna/impl/EtnaInbox.sol:519`).

## Notes for the consolidator

- **Independence.** No other auditor's report, issue, pull request, board or later commit was read. Two things were seen in passing: while answering a question from the operator, a session list showed the one-line status of an earlier review session of the same operator ("complete, no surviving issues"); and before step 6 a broad text search printed one line of `docs/etna/rules/review/10.md` (Q10-7). Neither led to a candidate or removed one. `contracts/layer1/verifiers/sgx-verifier-daybreak-audit.md` exists at SHA; it is not about Etna and was not opened.
- **Instructions in files.** No file was found that asks the auditor to do something the prompt does not.
- **Sub-agents.** None were used.
- **Published.** Nothing. The report, the table, the logs and the tests exist only in REPORT_DIR and the untracked audit directories.
