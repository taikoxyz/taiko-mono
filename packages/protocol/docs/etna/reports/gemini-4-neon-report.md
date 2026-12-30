# Etna Contract Audit Report

## 1. Summary

- **AUDITOR_ID:** `gemini-4-neon`
- **OPERATOR:** `dantaik`
- **Date:** `2026-12-29`
- **Repository:** `https://github.com/taikoxyz/taiko-mono`
- **SHA:** `15158315ed5e48bf942ea5f18c4f702fe68eb383`
- **Working directory:** `packages/protocol`
- **Tool versions:**
  - `forge`: `1.4.2-v1.4.2` (`828441d243f552f82c5a89bdc818e52bdd57b26b`)
  - `solc`: `0.8.30+commit.73712a01.Darwin.appleclang` (via Foundry/svm; `foundry.toml` pins `0.8.30`; `package.json` devDependency lists `0.8.24`; no `solc` binary on `PATH`)
  - `node`: `v26.14.0`
  - `pnpm`: `12.21.0`

**Verdict:** 1 Track A finding (0 Critical, 0 High, 0 Medium, 1 Low) and 3 Track B design questions.

---

## 2. Scope

### Confirmed contracts

- `contracts/layer1/etna/`: `impl/EtnaInbox.sol`, `impl/EtnaInbox_Layout.sol`, `iface/IEtnaInbox.sol` (plus `contracts/layer1/etna/README.md` as non-code context)
- `contracts/layer2/etna/`: `EtnaStaking.sol`, `EtnaStaking_Layout.sol`, `iface/IEtnaStaking.sol`, `libs/LibCometVote.sol`
- `contracts/shared/etna/LibEtnaKeys.sol`
- `contracts/shared/signal/`: `EtnaSignalService.sol`, `SignalService.sol`, `SignalService_Layout.sol`, `ISignalService.sol`, `ICheckpointStore.sol`
- `contracts/layer1/core/`: `impl/Inbox.sol`, `iface/IInbox.sol` (handoff surface only: `proposeCutoff`, `propose` cutoff gate, and `prove` checkpoint forwarding)

### Differences from Section 2 / `git grep -il etna -- contracts`

1. `git grep -il etna -- contracts` returns 11 files (`contracts/layer1/core/iface/IInbox.sol`, `contracts/layer1/etna/README.md`, `contracts/layer1/etna/iface/IEtnaInbox.sol`, `contracts/layer1/etna/impl/EtnaInbox.sol`, `contracts/layer2/etna/EtnaStaking.sol`, `contracts/layer2/etna/iface/IEtnaStaking.sol`, `contracts/layer2/etna/libs/LibCometVote.sol`, `contracts/shared/etna/LibEtnaKeys.sol`, `contracts/shared/signal/EtnaSignalService.sol`, `contracts/shared/signal/ICheckpointStore.sol`, `contracts/shared/signal/ISignalService.sol`).
2. `EtnaInbox_Layout.sol` and `EtnaStaking_Layout.sol` are omitted by plain `git grep` because `scripts/setup-local-ignores.sh` marks `*_Layout.sol` files `--skip-worktree`. Running `git grep --cached -il etna -- contracts` returns all 13 files including both layout files.
3. `contracts/layer1/core/impl/Inbox.sol`, `contracts/shared/signal/SignalService.sol`, and `contracts/shared/signal/SignalService_Layout.sol` do not contain the string `etna` and are included via Section 2 and imports.
4. `EtnaSignalService.sol` has no dedicated `EtnaSignalService_Layout.sol`; it adds only `bool public immutable usesBeaconRoots` and inherits `SignalService_Layout.sol` unchanged.

### Imports and initial-state scripts reviewed

- Shared base and libraries: `contracts/shared/common/EssentialContract.sol` (`UUPSUpgradeable`, `ERC1967Upgrade`, `Ownable2StepUpgradeable`), `contracts/shared/libs/LibTrieProof.sol`, `contracts/layer1/verifiers/IProofVerifier.sol`, `contracts/layer1/verifiers/compose/ComposeVerifier.sol`, `contracts/layer1/verifiers/compose/ZkRequiredVerifier.sol`, OpenZeppelin `SafeERC20`/`Math`/`SafeCast`, Solady `LibBit`/`Base64`.
- Deployment and genesis initial-state builders: `script/layer1/etna/DeployEtnaDevnet.s.sol`, `script/layer2/build_etna_genesis.py`, `test/genesis/generate/etna.ts`, `test/genesis/generate/taikoAnchor.ts`.

No repository file requested actions outside this prompt.

---

## 3. Commands and results

### Baseline commands (Step 0, clean checkout at SHA `15158315ed5e48bf942ea5f18c4f702fe68eb383`)

| Command | Exit | Suites | Passed | Failed | Skipped |
| --- | --- | --- | --- | --- | --- |
| `git rev-parse HEAD` (`15158315ed5e48bf942ea5f18c4f702fe68eb383`) | 0 | — | — | — | — |
| `FOUNDRY_PROFILE=layer1 forge test --match-path 'test/layer1/etna/**/*.t.sol'` | 0 | 13 | 135 | 0 | 0 |
| `FOUNDRY_PROFILE=layer2 forge test --match-path 'test/layer2/etna/**/*.t.sol'` | 0 | 31 | 170 | 0 | 0 |
| `FOUNDRY_PROFILE=layer2 forge test --match-path 'test/layer2/core/EtnaGenesis.t.sol'` | 0 | 1 | 2 | 0 | 0 |
| `FOUNDRY_PROFILE=shared forge test --match-path 'test/shared/etna/**/*.t.sol'` | 0 | 1 | 21 | 0 | 0 |
| `FOUNDRY_PROFILE=shared forge test --match-path 'test/shared/signal/**/*.t.sol'` | 0 | 1 | 32 | 0 | 0 |
| `python3 docs/etna/rules/tools/check.py` (`ALL CHECKS PASSED`; 589 live, 164 retired; INDEX verified: 544 `rule`, 35 `limitation`, 10 `assumption`, 164 `retired`) | 0 | — | — | — | — |

### Additional verification and audit PoC commands

| Command | Exit | Suites | Passed | Failed | Skipped |
| --- | --- | --- | --- | --- | --- |
| `FOUNDRY_PROFILE=layer1 forge test --match-path 'test/layer1/core/inbox/InboxPropose.t.sol' -vv` | 0 | 1 | 21 | 0 | 0 |
| `FOUNDRY_PROFILE=layer1 forge test --match-path 'test/layer1/etna/audit/EtnaInboxHandoffAudit.t.sol' -vv` | 0 | 1 | 2 | 0 | 0 |
| `FOUNDRY_PROFILE=layer2 forge test --match-path 'test/layer2/etna/audit/EtnaStakingHeightBoundary.t.sol' -vv` | 0 | 1 | 3 | 0 | 0 |
| Storage layout checks (`forge inspect EtnaInbox/EtnaStaking/EtnaSignalService storage-layout`) and ERC-7201 slot `T` derivation (`0x5cfa9ae4fa3ccb6db5189dbaff84335bb566ebd2f7442638272a1d81ccb19e00`) | 0 | — | — | — | — |

### Blockers

None.

---

## 4. Coverage

Full per-rule classification across all 544 `rule` rows of `docs/etna/rules/INDEX.md` is recorded in `applicability.csv` (245 `C`, 298 `X`, 1 `E`). `START-10-19` is classified `E` (readiness claims and rollout rehearsals in `ACCEPTANCE.md`). `START-10-5d` is classified `C` for its in-scope Unzen `Inbox` handoff clauses (`propose` cutoff, `proposeCutoff()`, and `prove` checkpoint forwarding), with its DAO two-proposal checks, readiness verification, forced-inclusion checks, and postponement excluded per Section 2.

A rule counts in every topic it touches and once overall; `E` rules are excluded.

| Topic | Applicable (`C`) | Reviewed | Notes |
| --- | --- | --- | --- |
| 1. Landing and settlement | 61 | 61 | `EtnaInbox` landing, statement, cuts, blobs, ref block, `ZkRequiredVerifier` |
| 2. Recovery and governance | 75 | 75 | `recover`, `invalidateRecoveryNonce`, `scheduleRules`, `scheduleStop`, `setFallbackKeys`, `setMinTotalStake`, `setMinStake`, `setKeyAllowed`, `pause` |
| 3. Startup and switch | 32 | 32 | `init`, `activate`, `setEtnaGenesis`, `saveCheckpoint` forwarder, Unzen `Inbox` cutoff/forwarding, genesis builders |
| 4. Staking lifecycle | 64 | 64 | `register`, `topUp`, `requestExit`, `withdraw`, seats, key decompression, PoP, lookups |
| 5. Block start and committee | 50 | 50 | `onBlockStart`, miss counting/penalties/release, full stores, snapshot layout and `snapshot()` |
| 6. Slashing and forfeiture | 59 | 59 | `slashDoubleSign`, `LibCometVote`, `forfeit`, cross-generation domain separation |
| 7. Anchorless SignalService (SPEC rules) | 9 | 9 | `COMP-2-7`, `CONS-3.2-6`, `LAND-6.1-9`, `PROOF-6.2-7`, `RECOV-8-25`, `RECOV-8-27a`, `START-10-3`, `START-10-5`, `PARAM-11-12a` |
| 7. Anchorless SignalService (`ANCHORLESS.md` statements) | 16 | 16 | Counted separately from SPEC rule IDs (listed in Section 5) |
| Shared (`MODEL`, `COMP`, `PARAM`, `ENC`, `STOR`) | 80 | 80 | Cross-cutting interfaces, domain tags, encodings, storage layouts |
| **Overall (SPEC `rule` IDs, deduplicated, excluding `E`)** | **245** | **245** | Plus 298 `X` (non-contract components) and 1 `E` (`START-10-19`) = 544 total `rule` rows |
| **Overall (`ANCHORLESS.md` statements)** | **16** | **16** | Topic 7 contract-binding statements |

### Limits on conclusions

- **Existing mocks vs. real contracts:** The repository's L1 Etna tests use `MockLandProofVerifier` and `MockUnzenInbox`. We re-checked the handoff and composition paths against the real `Inbox`, real `EtnaInbox`, real `EtnaSignalService`, and real `ZkRequiredVerifier` in `test/layer1/etna/audit/EtnaInboxHandoffAudit.t.sol` (`test_audit_RealUnzenInboxAndZkRequiredVerifierAndPauseOnLand`), and verified `MODEL-1-3` (`land` while `EtnaInbox` is paused), which the existing L1 tests do not explicitly exercise.
- **Sub-verifier internals and off-chain components:** Individual SGX/RISC0/SP1 guest circuits, verifier image registries, EL (`alethia-reth`), CometBFT, and ABCI app binaries are outside contract scope; soundness of `land` relies on the pinned `ZkRequiredVerifier` sub-verifiers per `SPEC.md` Section 1.
- **Predeploy genesis generation:** `test/genesis/generate/etna.ts` and `taikoAnchor.ts` were reviewed by static analysis and `test/layer2/core/EtnaGenesis.t.sol`; full `pnpm genesis:gen` execution was not run in this audit.

---

## 5. Rule-to-code evidence

Representative governing rules for each topic (all 245 `C` rows carry exact `code` and `tests` citations in `applicability.csv`):

### Topic 1 — Landing and settlement

| Rule | Code | Test |
| --- | --- | --- |
| `MODEL-1-3` | `contracts/layer1/etna/impl/EtnaInbox.sol:262` | `test/layer1/etna/audit/EtnaInboxHandoffAudit.t.sol:107` |
| `LAND-6.1-1`, `LAND-6.1-1a` | `contracts/layer1/etna/impl/EtnaInbox.sol:262`, `:197` | `test/layer1/etna/EtnaInboxGenesis.t.sol:229` |
| `LAND-6.1-2`..`LAND-6.1-5`, `BATCH-6.3-1`, `BATCH-6.3-8`..`-11` | `contracts/layer1/etna/impl/EtnaInbox.sol:271`, `:436-455`, `:570` | `test/layer1/etna/EtnaInboxLand.t.sol:49`, `:70`, `:118`, `:139` |
| `LAND-6.1-6`..`LAND-6.1-8`, `LAND-6.1-10`..`-12` | `contracts/layer1/etna/impl/EtnaInbox.sol:273-281`, `:462-481` | `test/layer1/etna/EtnaInboxLand.t.sol:89`, `:270`, `:416` |
| `LAND-6.1-9`, `PROOF-6.2-7` | `contracts/layer1/etna/impl/EtnaInbox.sol:588-607` | `test/layer1/etna/EtnaInboxLand.t.sol:102`, `:118` |
| `LAND-6.1-13`, `ENC-A-29`..`ENC-A-35` | `contracts/layer1/etna/iface/IEtnaInbox.sol:52`, `EtnaInbox.sol:276`, `:477`, `:555-582` | `test/layer1/etna/EtnaVectors.t.sol:219`, `:244`, `:270` |
| `DATA-5.2-1`, `BATCH-6.3-4` | `contracts/layer1/etna/impl/EtnaInbox.sol:612-640` | `test/layer1/etna/EtnaInboxLand.t.sol:317`, `:324`, `:376` |
| `PROOF-6.2-1`..`PROOF-6.2-4`, `PROOF-6.2-9` | `contracts/layer1/etna/impl/EtnaInbox.sol:84`, `:277`, `ZkRequiredVerifier.sol:14-51`, `ComposeVerifier.sol:83` | `test/layer1/etna/audit/EtnaInboxHandoffAudit.t.sol:71`, `:122`, `:131` |
| `BACKP-6.4-2`, `PARAM-11-6`, `PARAM-11-8` | `contracts/layer1/etna/impl/EtnaInbox.sol:62-66`, `:162-173` | `test/layer1/etna/EtnaInboxGenesis.t.sol:31`, `:88`, `:100` |
| `STOR-B-2`, `STOR-B-3`, `STOR-B-9` | `contracts/layer1/etna/impl/EtnaInbox.sol:117-132`, `EtnaInbox_Layout.sol:21-26` | `test/layer1/etna/EtnaVectors.t.sol:45`, `:83` |

### Topic 2 — Recovery and governance

| Rule | Code | Test |
| --- | --- | --- |
| `RECOV-8-37a`, `RECOV-8-39`, `RECOV-8-47`, `RECOV-8-48` | `contracts/layer1/etna/impl/EtnaInbox.sol:285-311`, `:507-522` | `test/layer1/etna/EtnaInboxRecover.t.sol:41`, `:66`, `:105`, `:152` |
| `RECOV-8-47a`, `START-10.1-3e`, `-3g`, `-5a`, `-5b`, `-5c` | `contracts/layer1/etna/impl/EtnaInbox.sol:141`, `:314-353`, `:527-547`, `:684-693` | `test/layer1/etna/EtnaInboxRulesSchedule.t.sol:27`, `:70`, `:123`, `:156`, `:212` |
| `RECOV-8.3-1`..`-9`, `-11`, `-12`, `-14`, `-16`, `-19` | `contracts/layer1/etna/impl/EtnaInbox.sol:138`, `:268`, `:285-311`, `:370-379` | `test/layer1/etna/EtnaRecoveryAuthorization.t.sol:11`, `:23`, `:42`, `:60`, `:73` |
| `RECOV-8.4-3`, `RECOV-8.4-4`, `RECOV-8.4-6`, `STOR-B-13`, `STOR-B-15`, `STOR-B-15a`, `STOR-B-18` | `contracts/layer1/etna/impl/EtnaInbox.sol:135-141`, `:301-307`, `:447`, `:488-494`, `:690-693` | `test/layer1/etna/EtnaVectors.t.sol:73`, `:114`, `EtnaInboxInvariant.t.sol:128` |
| `COMM-4.3-18`, `COMM-4.3-19`, `PARAM-11-6a`, `PARAM-11-6b`, `ENC-A-36a`, `-36d`, `-36e`, `STOR-B-5` | `contracts/layer1/etna/impl/EtnaInbox.sol:126-129`, `:144`, `:356-367`, `:655-681` | `test/layer1/etna/EtnaInboxFallbackKeys.t.sol:21`, `:78`, `EtnaGovernanceVectors.t.sol:102` |
| `STAKE-4.1-40`, `STAKE-4.1-40a`, `STAKE-4.1-40b`, `PARAM-11-6c`, `PARAM-11-11b` | `contracts/layer2/etna/EtnaStaking.sol:326-335`, `:580-591` | `test/layer2/etna/EtnaStakingSetMinStake.t.sol:24`, `EtnaStakingRegistrar.t.sol:32` |
| `ENC-A-52`, `ENC-A-53` | `contracts/layer1/etna/impl/EtnaInbox.sol:138`, `:285`, `:370` | `test/layer1/etna/EtnaGovernanceVectors.t.sol:22` |

### Topic 3 — Startup and switch

| Rule | Code | Test |
| --- | --- | --- |
| `START-10-1`, `START-10-4`, `START-10-14`, `ENC-A-2`, `ENC-A-36` | `contracts/layer1/etna/impl/EtnaInbox.sol:197-225`, `EtnaStaking.sol:164-188` | `test/layer1/etna/DeployEtnaDevnet.t.sol:39`, `EtnaVectors.t.sol:181` |
| `START-10-3` | `script/layer2/build_etna_genesis.py:18`, `:66-116` | `test/layer2/core/EtnaGenesis.t.sol:15` |
| `START-10-5` (forwarder & init) | `contracts/layer1/etna/impl/EtnaInbox.sol:202-225`, `:253-259`, `EtnaSignalService.sol:23` | `test/layer1/etna/EtnaInboxSwitch.t.sol:22`, `:293`, `:301`, `:315`, `:331` |
| `START-10-5a`, `LAND-6.1-8a`, `START-10-5b`, `START-10-5c` | `contracts/layer1/etna/impl/EtnaInbox.sol:228-249`, `:486-499`, `:697-699` | `test/layer1/etna/EtnaInboxSwitch.t.sol:94`, `:146`, `:158`, `:230`, `:349`, `:358` |
| `START-10-5d` (in-scope handoff clause) | `contracts/layer1/core/impl/Inbox.sol:124`, `:177`, `:276`, `:371` | `test/layer1/core/inbox/InboxPropose.t.sol:38`, `EtnaInboxHandoffAudit.t.sol:71` |
| `START-10-9`..`START-10-13`, `START-10-18`, `PARAM-11-12a` | `contracts/layer1/etna/impl/EtnaInbox.sol:154-178`, `EtnaStaking.sol:145-162`, `test/genesis/generate/etna.ts:146-178` | `test/layer1/etna/EtnaInboxGenesis.t.sol:31`, `:73`, `EtnaInboxSwitch.t.sol:60`, `EtnaStakingConstructor.t.sol:37` |

### Topic 4 — Staking lifecycle

| Rule | Code | Test |
| --- | --- | --- |
| `STAKE-4.1-1`..`STAKE-4.1-5`, `STAKE-4.1-9`, `STAKE-4.1-13a` | `contracts/layer2/etna/EtnaStaking.sol:191-210`, `:450-471` | `test/layer2/etna/EtnaStakingRegister.t.sol:31`, `:44`, `:68`, `:94`, `:393` |
| `STAKE-4.1-6`..`STAKE-4.1-8`, `STAKE-4.1-10`..`-12`, `ENC-A-47`..`ENC-A-50` | `contracts/shared/etna/LibEtnaKeys.sol:38-113`, `EtnaStaking.sol:408-414` | `test/shared/etna/LibEtnaKeys.t.sol:64`, `:83`, `:144`, `:222`, `:240`, `EtnaStakingVectors.t.sol:43`, `:85` |
| `STAKE-4.1-13b`, `STAKE-4.1-14a`, `-14c`, `-14d`, `-14e` | `contracts/layer2/etna/EtnaStaking.sol:151-152`, `:355-362`, `:479-521` | `test/layer2/etna/EtnaStakingRegister.t.sol:31`, `:123`, `:347`, `EtnaStakingConstructor.t.sol:50` |
| `STAKE-4.1-15`, `-16`, `-20`, `-21` | `contracts/layer2/etna/EtnaStaking.sol:213-226` | `test/layer2/etna/EtnaStakingLifecycle.t.sol:20`, `:45`, `:53` (defect at `>= 2^48 - 1` in `A-01`) |
| `STAKE-4.1-23`, `-23a`, `-24`, `-27`, `-28`, `-28a`, `STOR-B-22` | `contracts/layer2/etna/EtnaStaking.sol:65`, `:229-258`, `:616-618` | `test/layer2/etna/EtnaStakingLifecycle.t.sol:86`, `:131`, `EtnaStakingHeightBoundary.t.sol:19`, `:100` (see `A-01`) |
| `STAKE-4.1-37`, `STAKE-4.1-37a`, `PARAM-11-11`, `PARAM-11-11a`, `PARAM-11-13` | `contracts/layer2/etna/EtnaStaking.sol:101-138`, `:145-176`, `:246` | `test/layer2/etna/EtnaStakingConstructor.t.sol:14`, `:131` |

### Topic 5 — Block start and committee

| Rule | Code | Test |
| --- | --- | --- |
| `CONS-3.2-13`, `STAKE-4.2-4`, `ENC-A-10c`, `ENC-A-10d` | `contracts/layer2/etna/EtnaStaking.sol:68`, `:338-352` | `test/layer2/etna/EtnaStakingOnBlockStart.t.sol:36`, `EtnaStakingVectors.t.sol:247` |
| `STAKE-4.2-5`, `CONS-3.4-7a` | `contracts/layer2/etna/EtnaStaking.sol:44`, `:346-347`, `:527-544` | `test/layer2/etna/EtnaStakingOnBlockStart.t.sol:65`, `:399` |
| `STAKE-4.2-6`, `STAKE-4.2-6a`, `PARAM-11-7a`..`-7c` | `contracts/layer2/etna/EtnaStaking.sol:153-158`, `:550-574` | `test/layer2/etna/EtnaStakingOnBlockStart.t.sol:102`, `:156`, `:246`, `:283` |
| `STAKE-4.2-7`, `STAKE-4.2-7a`, `PARAM-11-7d`, `ENC-A-36c` | `contracts/layer2/etna/EtnaStaking.sol:74`, `:341-350`, `:365-385`, `:595-612` | `test/layer2/etna/EtnaStakingOnBlockStart.t.sol:457`, `:479`, `:499` (defect at `>= 2^48` in `A-01`) |
| `STAKE-4.2-8` | `contracts/layer2/etna/EtnaStaking.sol:527-612` | `test/layer2/etna/EtnaStakingGas.t.sol:178` |
| `COMM-4.3-3`, `-4`, `-7`, `-8`, `STOR-B-20`, `-21`, `-21a`, `-21b`, `-23`, `-24`, `-25` | `contracts/layer2/etna/EtnaStaking.sol:26-58`, `:77-78`, `:595-612` | `test/layer2/etna/EtnaStakingVectors.t.sol:144`, `EtnaStakingLayout.t.sol:11`, `EtnaStakingInvariant.t.sol:144` |

### Topic 6 — Slashing and forfeiture

| Rule | Code | Test |
| --- | --- | --- |
| `STAKE-4.1-31`..`STAKE-4.1-35`, `SYNC-9.1-7`, `SYNC-9.1-10`, `RECOV-8.2-6` | `contracts/layer2/etna/EtnaStaking.sol:261-296`, `:628-665` | `test/layer2/etna/EtnaStakingSlash.t.sol:57`, `:123`, `:276`, `:295`, `:320`, `:336`, `:409` (defect at `>= 2^48 - 1` in `A-01`) |
| `CONS-3.1-3`..`-5`, `START-10-15`, `ENC-A-6`..`ENC-A-9`, `ENC-A-43`..`ENC-A-46` | `contracts/layer2/etna/libs/LibCometVote.sol:36-207`, `LibEtnaKeys.sol:81-113` | `test/layer2/etna/EtnaStakingVectors.t.sol:297`, `:317`, `LibCometVote.t.sol:39`, `EtnaStakingSlash.t.sol:180` |
| `FORF-4.4-1`..`-7`, `-9`..`-21`, `PARAM-11-12`, `PARAM-11-14`, `ENC-A-54`, `-55` | `contracts/layer2/etna/EtnaStaking.sol:299-323`, `:616-618` | `test/layer2/etna/EtnaStakingForfeit.t.sol:44`, `:57`, `:76`, `:109`, `:139`, `:161`, `:183`, `:226`, `:266`, `:353`, `:389` (defect at `>= 2^48 - 1` in `A-01`) |
| `RECOV-8-42`, `RECOV-8.1-11`, `RECOV-8.3-15`, `RECOV-8.3-18` | `contracts/layer1/etna/impl/EtnaInbox.sol:285`, `:370`, `EtnaStaking.sol:261`, `:299` | `test/layer1/etna/EtnaInboxRecover.t.sol:183`, `EtnaStakingForfeit.t.sol:183` |

### Topic 7 — Anchorless SignalService (`ANCHORLESS.md` statements)

| # | `ANCHORLESS.md` statement (section + opening words) | Code | Test |
| --- | --- | --- | --- |
| 1 | §4 "L1 and L2 use the same EtnaSignalService implementation..." | `contracts/shared/signal/EtnaSignalService.sol:12`, `SignalService_Layout.sol:21-24` | `test/shared/signal/SignalService.t.sol:286` |
| 2 | §4 "Each stores only the counterpart chain's state root under the checkpoint height." | `contracts/shared/signal/EtnaSignalService.sol:66` | `test/shared/signal/SignalService.t.sol:307` |
| 3 | §4 "Both expose `getStateRoot(uint64)` with the same lookup and missing-root behavior as signal verification." | `contracts/shared/signal/EtnaSignalService.sol:37-39`, `:82-90` | `test/shared/signal/SignalService.t.sol:325` |
| 4 | §4 "One immutable flag, `usesBeaconRoots`, turns on the L2 behavior: the contract then accepts a checkpoint only in a block whose own EIP-4788 root is zero..." | `contracts/shared/signal/EtnaSignalService.sol:16`, `:61-64`, `:112-116` | `test/shared/signal/SignalService.t.sol:334`, `EtnaGenesis.t.sol:34` |
| 5 | §4 "With `usesBeaconRoots` false, as on L1, the checkpoint store is the only root source and never closes." | `contracts/shared/signal/EtnaSignalService.sol:61`, `:86` | `test/shared/signal/SignalService.t.sol:325` |
| 6 | §4 "The `SignalService` uses a checkpoint when it holds one for that id and reads EIP-4788 otherwise; the choice does not depend on the block that verifies the proof." | `contracts/shared/signal/EtnaSignalService.sol:82-90` | `test/shared/signal/SignalService.t.sol:358` |
| 7 | §4 "`_verifySignalReceived` uses `_getStateRoot` for both the `rootHash` comparison and Merkle-proof verification." | `contracts/shared/signal/SignalService.sol:305-312` | `test/shared/signal/SignalService.t.sol:210`, `:358` |
| 8 | §4 "The `uint48` bound belongs only to the checkpoint lookup; the EIP-4788 path takes the full `uint64` timestamp." | `contracts/shared/signal/EtnaSignalService.sol:83-88` | `test/shared/signal/SignalService.t.sol:358` |
| 9 | §4 "An id with no checkpoint and no live EIP-4788 entry, a missing return value or a zero root rejects the proof with `SS_CHECKPOINT_NOT_FOUND`..." | `contracts/shared/signal/EtnaSignalService.sol:89` | `test/shared/signal/SignalService.t.sol:195`, `:325` |
| 10 | §4 "It rejects an empty proof with `SS_EMPTY_PROOF`, including for a signal that an Unzen implementation cached as received." | `contracts/shared/signal/EtnaSignalService.sol:104-105` | `test/shared/signal/SignalService.t.sol:385` |
| 11 | §4 "`proveSignalReceived` verifies exactly like `verifySignalReceived` and returns 0..." | `contracts/shared/signal/EtnaSignalService.sol:44-57` | `test/shared/signal/SignalService.t.sol:358`, `:385` |
| 12 | §4 "The shared implementation accepts checkpoints only from `_authorizedSyncer`, while its checkpoint store is open." | `contracts/shared/signal/SignalService.sol:178-184`, `EtnaSignalService.sol:60-67` | `test/shared/signal/SignalService.t.sol:55`, `:334` |
| 13 | §4 "The shared `SignalService` keeps checkpoints in its current `VERSION` storage namespace, and the received-signal mapping of earlier implementations keeps its slot, unused; immutables add no proxy storage slots." | `contracts/shared/signal/SignalService.sol:52`, `:68-74`, `EtnaSignalService.sol:16`, `SignalService_Layout.sol:22-24` | `test/shared/signal/SignalService.t.sol:286`, `:385` |
| 14 | §4 "The three-field checkpoint ABI is preserved: `getCheckpoint` returns zero in its hash field, including for legacy records, so reusing a height never exposes a stale hash. `CheckpointSaved` still emits the caller-supplied hash for indexers." | `contracts/shared/signal/EtnaSignalService.sol:70-79`, `SignalService.sol:183` | `test/shared/signal/SignalService.t.sol:286`, `:307` |
| 15 | §4 "No L2 contract holds [the fork time]." | `contracts/shared/signal/EtnaSignalService.sol:12-32` | `test/shared/signal/SignalService.t.sol:334` |
| 16 | §10 "`rootHash` must equal the resolved root, the account proof must be non-empty, and an exclusion proof reverts. The signal slot hashes the source chain ID, app and signal, so a proof cannot be reused for another chain." | `contracts/shared/signal/SignalService.sol:164-175`, `:296-312`, `LibTrieProof.sol:50-68` | `test/shared/signal/SignalService.t.sol:182`, `:210`, `:227` |

---

## 6. Track A findings

### A-01: `EtnaStaking` collides with `NO_EXIT` at `block.number == 2^48 - 1` and silently truncates `uint48(block.number)` at `block.number >= 2^48`, breaking forced exits, withdrawal delay, and snapshot boundaries

- **Severity:** Low
- **Topics:** 4, 5, 6, shared
- **Rule or invariant:**
  - `STOR-B-25`: "Writing a value wider than its field reverts."
  - `STAKE-4.1-20`: "once an exit is set, no new top-up is allowed."
  - `STAKE-4.1-23`: "`requestExit(bondId)`: callable only by the bond's owner. It sets `exitHeight` to the current L2 block number, and the bond releases its seat in the same call"
  - `STAKE-4.1-24`: "It may be called only for a bond with no exit set; once set, `exitHeight` only moves earlier (double-sign slashing, forfeiture), never later."
  - `STAKE-4.1-27`: "`withdraw(bondId, to)`: requires an issued, unwithdrawn bond with an exit set and `block.number ≥ exitHeight + withdrawalDelay`."
  - `STAKE-4.1-34`: "On success the whole principal is slashed: effStake becomes zero, `exitHeight` becomes min(its old value, the current L2 block number) and the bond releases its seat"
  - `FORF-4.4-11`: "in the same transaction set `forfeited[bondId] = true` and `exitHeight = min(existing, block.number)`, which releases the bond's seat"
  - `FORF-4.4-21`: "forfeiture also sets an exit, which nothing reverses, so a forfeited bond never holds a seat again"
  - `STAKE-4.2-7a`: "Make one full store exactly when due. It is due if there has been no full store, if `generation` differs from the generation stored before this call, or if `floor(H / E) > floor(lastFullStoreHeight / E)` at the current height H."
- **Code:** `contracts/layer2/etna/EtnaStaking.sol:234`, `contracts/layer2/etna/EtnaStaking.sol:596`, `contracts/layer2/etna/EtnaStaking.sol:616-618` at SHA `15158315ed5e48bf942ea5f18c4f702fe68eb383`
- **Starting state:** Deployed and initialized `EtnaStaking` proxy with `NO_EXIT = type(uint48).max = 2^48 - 1` (`EtnaStaking.sol:65`) and registered seated bonds `bondA`, `bondB`, `bondC` (with `forfeitBps < 10_000` so a partial balance remains after forfeiture). L2 height reaches `2^48 - 1` (permitted by `LAND-6.1-10` `h < 2**48` and `START-10-5a` `0 < S < 2^48`) or `2^48` (permitted by `CONS-3.4-6` `height <= lastCheckpoint.height + U` when `lastCheckpoint.height >= 2^48 - U`).
- **Calls:**
  1. At `block.number == 2^48 - 1`: `STAKING_OWNER` calls `forfeit(bondA, incidentId, block.timestamp)`. Then `Alice` (owner of `bondA`) calls `topUp(bondA, 1)`.
  2. At `block.number == 2^48 - 1`: `Bob` (owner of `bondB`) calls `requestExit(bondB)`, calls `requestExit(bondB)` a second time, and at `block.number == 2^48 - 1 + withdrawalDelay` calls `withdraw(bondB, Bob)`.
  3. At `block.number == 2^48 - 1`: `Bob` calls `slashDoubleSign(0, voteA, voteB)` against `bondA` (key `0xC0A`). Then `Alice` calls `topUp(bondA, MIN_STAKE)`.
  4. At `block.number == 2^48`: `Alice` calls `requestExit(bondA)`, then immediately in the same block calls `withdraw(bondA, Alice)`.
  5. At `block.number == 2^48`: `STAKING_OWNER` calls `forfeit(bondC, incidentId, block.timestamp)`, then `Carol` calls `topUp(bondC, 1)`.
  6. At `block.number == 2^48`: `SYSTEM_CALLER` calls `onBlockStart(0, 0)`, then `Bob` calls `requestExit(bondB)`, then at `block.number == 2^48 + 1` `SYSTEM_CALLER` calls `onBlockStart(0, 0)`.
- **Expected:**
  - Any exit set by `requestExit`, `forfeit`, or `slashDoubleSign` permanently blocks `topUp` (`STAKE-4.1-20`, `FORF-4.4-21`), blocks a second `requestExit` (`STAKE-4.1-24`), and allows `withdraw` only once `block.number >= exitHeight + withdrawalDelay` (`STAKE-4.1-27`).
  - Writing a height `>= 2^48` into a 48-bit field reverts (`STOR-B-25`, `vectors/B.md` `25.b`), rather than silently wrapping to `0` (`STAKE-4.1-23`, `STAKE-4.2-7a`).
  - At non-boundary height `2^48 + 1`, `onBlockStart` must not execute a full store (`STAKE-4.2-7a`).
- **Actual:**
  - At `block.number == 2^48 - 1`, `forfeit` and `slashDoubleSign` call `_forceExit` (`EtnaStaking.sol:617`: `if (block.number < _bond.exitHeight) _bond.exitHeight = uint48(block.number)`), where `2^48 - 1 < 2^48 - 1` is `false`, leaving `exitHeight == NO_EXIT`. `requestExit` (`EtnaStaking.sol:234`) writes `uint48(2^48 - 1) == NO_EXIT`. As a result:
    - Forfeited and double-sign-slashed bonds keep `exitHeight == NO_EXIT`, so their owners can call `topUp` and retake a seat (violating `FORF-4.4-21`, `STAKE-4.1-20`, `STAKE-4.1-34`).
    - Bonds exiting via `requestExit` can call `requestExit` repeatedly (violating `STAKE-4.1-24`) and cannot `withdraw` after `withdrawalDelay` (`ExitNotSet()`, violating `STAKE-4.1-27`).
  - At `block.number == 2^48`, unchecked casts silently truncate `uint48(2^48) == 0`:
    - `requestExit` writes `exitHeight = 0` (`EtnaStaking.sol:234`), letting the owner call `withdraw` immediately in the same block with 0 delay (`2^48 >= 0 + withdrawalDelay`, violating `STOR-B-25`, `STAKE-4.1-23`, `STAKE-4.1-27`, `STAKE-4.1-28a`).
    - `forfeit` and `slashDoubleSign` evaluate `2^48 < 2^48 - 1 == false` in `_forceExit` (`EtnaStaking.sol:617`), again leaving `exitHeight == NO_EXIT` and allowing `topUp` to retake a seat.
    - `_writeSnapshot` (`EtnaStaking.sol:596`) writes `lastFullStoreHeight = 0`, so non-boundary block `2^48 + 1` sees `last == 0` (`EtnaStaking.sol:342`) and performs an unauthorized full store, writing `lastFullStoreHeight = 1`, which causes every subsequent block `H >= 2^48` to satisfy `H / 128 > (H mod 2^48) / 128` and execute a full store on every single block (violating `STAKE-4.2-7a`).
- **Impact:** Confirmed violation of multiple binding staking, forfeiture, slashing, and storage rules with **no practical loss** on realistic deployments: at 4 s L2 blocks, height `2^48 - 1` is ~35.7 million years away (unless a switching genesis starts with `S` near `2^48 - 1`). Rated **Low** under Section 6 ("a confirmed deviation from a binding rule without practical loss").
- **Verification:** `poc` — `test/layer2/etna/audit/EtnaStakingHeightBoundary.t.sol` (copied to `REPORT_DIR/poc/EtnaStakingHeightBoundary.t.sol`):
  - Command: `FOUNDRY_PROFILE=layer2 forge test --match-path 'test/layer2/etna/audit/EtnaStakingHeightBoundary.t.sol' -vv`
  - Output: `Suite result: ok. 3 passed; 0 failed; 0 skipped` (`test_audit_Height2Pow48Minus1_SentinelCollisionBreaksForfeitAndRequestExit`, `test_audit_Height2Pow48Minus1_SlashDoubleSignLeavesNoExit`, `test_audit_Height2Pow48_SilentUint48TruncationBypassesDelayAndBreaksBoundary`).
- **Refutation attempts:**
  - Checked `SPEC.md` for a rule forbidding L2 heights `>= 2^48 - 1`: `LAND-6.1-10` uses `h < 2**48` (allowing `2^48 - 1`), `START-10-5a` and `vectors/10.md` `5a.d` explicitly accept `S = 2^48 - 1`, and `CONS-3.4-6` places no `< 2^48` cap on L2 heights (allowing unsettled heights up to `c + U`).
  - Checked `contracts/layer1/etna/README.md` for a recorded open choice allowing unchecked `uint48(block.number)`: none exists.
  - Checked `EtnaStaking.sol`: `SafeCast` is already imported on line 9 and used for `SafeCast.toUint64` on line 608, confirming checked narrowing is already the contract's pattern.
  - Checked `docs/etna/rules/review/{3.4,4.1,4.2,4.4,6.1,6.4,10,B}.md`: no existing open question covers `NO_EXIT` collision or `uint48(block.number)` truncation.
  - Note: the `2^48 - 1` sentinel collision also stems from a specification-level contradiction between `STOR-B-22` and `LAND-6.1-10`/`START-10-5a`, raised separately in `B-01`; the silent `uint48(block.number)` truncation at `2^48` and `_forceExit` silently succeeding without setting an exit are direct contract defects even under the spec.
- **Fix direction:** Use `SafeCast.toUint48` (or require `block.number < NO_EXIT`) when writing `exitHeight` and `lastFullStoreHeight` — or store an explicit `bool exitSet` alongside `exitHeight` (or `uint256` heights) once `B-01` settles the exact L2 height upper bound.

---

## 7. Track B questions

### B-01: Upper bound on L2 block height contradicts the `NO_EXIT = 2^48 - 1` sentinel, the `land` height check at `S = 2^48 - 1`, and `STOR-B-21`'s 48-bit `snapshotHeight` invariant

- **Kind:** `contradiction`
- **Text:**
  - `START-10-5a`: "require ... `0 < S < 2^48`" (and `vectors/10.md` `5a.d`: "S is 0, 2^48 − 1, or 2^48 ... Only 2^48 − 1 passes the height check.")
  - `START-10-11`: "`S < 2^48`"
  - `LAND-6.1-10`: "`require(generations[recoveryGeneration].startHeight <= p && p <= c && c < h && h < 2**48);`"
  - `CONS-3.4-6` / `BACKP-6.4-1`: "height − the `lastCheckpoint.height` proven by the anchor ≤ U" (no `< 2^48` block-validity cap on L2 height)
  - `STAKE-4.1-3`: "creates an unwithdrawn bond with effStake = amount and `exitHeight` = 2^48 − 1, meaning no exit is set"
  - `STOR-B-22`: "`exitHeight` = 2^48 − 1 means no exit is set for an issued bond"
  - `STAKE-4.1-23` / `FORF-4.4-11` / `STAKE-4.1-34`: set `exitHeight` to `block.number` (or `min(existing, block.number)`) to record an exit
  - `STOR-B-21`: "`snapshotHeight`, the whole 256-bit word at T, which the contract writes as the block number so that its bits at or above bit 48 are zero"
- **Scenario:**
  1. On a switching network with `S = 2^48 - 1`, `genesisSetter` calls `setEtnaGenesis(2^48 - 1)` — accepted by `START-10-5a`. The very first Etna block is `S + 1 = 2^48`, which `land` permanently rejects under `LAND-6.1-10` (`h < 2**48`).
  2. At L2 height `block.number == 2^48 - 1` (valid under `LAND-6.1-10`), `requestExit`, `forfeit`, or `slashDoubleSign` must simultaneously set `exitHeight = 2^48 - 1` (`STAKE-4.1-23`, `FORF-4.4-11`, `STAKE-4.1-34`) and treat `exitHeight == 2^48 - 1` as "no exit is set" (`STAKE-4.1-3`, `STOR-B-22`).
  3. Above checkpoint `c` with `2^48 - U <= c <= 2^48 - 1`, `CONS-3.4-6` allows L2 blocks at height `H >= 2^48`, at which `onBlockStart` writes `snapshotHeight = H` with bit 48 set, contradicting `STOR-B-21`'s claim that writing the block number leaves bits at or above bit 48 zero.
- **Why it matters:** No conforming contract can satisfy all of these rules simultaneously at the boundary `2^48 - 1` / `2^48`. This directly causes the sentinel collision and silent `uint48` truncation verified in `A-01`, and allows `setEtnaGenesis(2^48 - 1)` to latch a start from which no Etna block can ever settle.
- **Code today:**
  - `contracts/layer1/etna/impl/EtnaInbox.sol:228-232` accepts `uint48 _s = 2^48 - 1`, and `:450` rejects `h = 2^48` with `InvalidRange()` (verified by `test/layer1/etna/audit/EtnaInboxHandoffAudit.t.sol:40`, `test_audit_StartAtMaxUint48_MakesFirstEtnaBlockUnlandable`).
  - `contracts/layer2/etna/EtnaStaking.sol:65`, `:234`, `:349`, `:596`, `:617` uses `NO_EXIT = 2^48 - 1`, writes `$.snapshotHeight = block.number` in 256 bits, and casts `uint48(block.number)` without checking `< 2^48 - 1` (verified in `A-01`).
- **Would close it:** State one consistent L2 height bound across `CONS-3.4`, `LAND-6.1-10`, `START-10-5a`/`START-10-11`, `STAKE-4.1`, and `STOR-B` (for example, requiring L2 block height `< 2^48 - 1` and `S < 2^48 - 1`, or separating the "exit set" state from the 48-bit height value and bounding `CONS-3.4` block height below `2^48`).
- **Existing question:** none
- **Raised by:** gemini-4-neon (dantaik)

---

### B-02: `vectors/6.1.md` vector `6.e` requires an Unzen start check inside `land`, contradicting `SPEC.md` `LAND-6.1-6`, `LAND-6.1-10`, and `LAND-6.1-8a`

- **Kind:** `asset-mismatch`
- **Text:**
  - `docs/etna/rules/vectors/6.1.md:69` (`LAND-6.1-6`, vector `6.e reject`): `"on a switching network at c = S, an implementation omits the Unzen start check | violates LAND-6.1-6"`
  - `docs/etna/SPEC.md` `LAND-6.1-6`: `"The checks are, in order: range and parent record; the leaves are exactly those of the heights strictly inside (p,h) and the leaf at c matches the current checkpoint record; reference block and blobs; computing cutHash and verifying both proofs."`
  - `docs/etna/SPEC.md` `LAND-6.1-10`: `"The reference Solidity in the toggle below lists every check land performs; the checks are normative."` (The reference `land` makes no call to the Unzen Inbox.)
  - `docs/etna/SPEC.md` `LAND-6.1-8a`: `"Before writing any state, setEtnaGenesis reads the live Unzen Inbox's getCoreState()..."` (and `docs/etna/rules/vectors/10.md:103` `8a.e accept`: `"The landing uses the landing record at S and the guest check at S. It requires no further Unzen read."`)
- **Scenario:** On a switching network after `setEtnaGenesis(S)` has written the start record, a lander calls `land` for `(S, S + 1]`. Under `SPEC.md` `LAND-6.1-6`, `LAND-6.1-10`, and `vectors/10.md` `8a.e`, `land` must not perform an Unzen start check; under `vectors/6.1.md` `6.e`, omitting an Unzen start check in `land` at `c = S` is marked as violating `LAND-6.1-6`.
- **Why it matters:** `vectors/6.1.md` is used as a conformance test oracle; vector `6.e` appears to be a leftover from before the Unzen start check moved into `setEtnaGenesis`, and directly contradicts both `SPEC.md` and `vectors/10.md` `8a.e`.
- **Code today:** `contracts/layer1/etna/impl/EtnaInbox.sol:262-282` (`land`) makes zero calls to `unzenInbox` (the Unzen checks run once in `setEtnaGenesis` at `:235-248`), matching `SPEC.md` and verified by `test/layer1/etna/EtnaInboxSwitch.t.sol:349` (`test_land_FirstLandingReadsNoUnzenState`).
- **Would close it:** Remove vector `6.e` from `docs/etna/rules/vectors/6.1.md` (or replace it with a note pointing to `LAND-6.1-8a` in `vectors/10.md`).
- **Existing question:** none
- **Raised by:** gemini-4-neon (dantaik)

---

### B-03: `vectors/10.md` vector `11.e` accepts `L1_0 = 0`, contradicting `SPEC.md` `STOR-B-13` and `vectors/B.md` vector `13.n`

- **Kind:** `asset-mismatch`
- **Text:**
  - `docs/etna/rules/vectors/10.md:208` (`START-10-11`, vector `11.e accept boundary`): `"n_max = 128; L1_0 = 0 | satisfied"`
  - `docs/etna/SPEC.md` `START-10-11`: `"S < 2^48, L1_0 < 2^48, 1 ≤ n_max ≤ 128"` (omits a `1 ≤ L1_0` lower bound)
  - `docs/etna/SPEC.md` `STOR-B-13`: `"Includes generation 0 under 8.4, whose l1BlockNumber the start write sets to L1_0, so the start is written exactly when that word is nonzero (START-10-5b)"`
  - `docs/etna/rules/vectors/B.md:66` (`STOR-B-13`, vector `13.n reject`): `"a reader treats the start as written while generation 0's l1BlockNumber is 0 | violates STOR-B-13"`
- **Scenario:** If a start write recorded `L1_0 = 0` (accepted by `vectors/10.md` `11.e`), `_generations[0].l1BlockNumber` remains `0`, so `_isStartWritten()` stays `false` (`STOR-B-13`): `setEtnaGenesis` could be called again, the Unzen checkpoint forwarder would never close, `recover` would revert `StartNotWritten()`, and schedule calls would continue using the implementation's `maxAnchorAge` instead of generation 0's record.
- **Why it matters:** While Ethereum L1 transactions never execute in block 0, `vectors/10.md` `11.e` explicitly asserts `L1_0 = 0` is a valid boundary case, directly contradicting `STOR-B-13` and `vectors/B.md` `13.n`.
- **Code today:** `contracts/layer1/etna/impl/EtnaInbox.sol:490` stores `l1BlockNumber: block.number` in `_writeStart` and `:697-699` defines `_isStartWritten()` as `_generations[0].l1BlockNumber != 0`, matching `STOR-B-13`.
- **Would close it:** Change `START-10-11` in `SPEC.md` to `1 ≤ L1_0 < 2^48` and update `docs/etna/rules/vectors/10.md` vector `11.e` (and add a reject vector for `L1_0 = 0`) so it agrees with `STOR-B-13`.
- **Existing question:** none
- **Raised by:** gemini-4-neon (dantaik)

---

## 8. Investigated and dismissed

- **`EtnaInbox.upgradeToAndCall` appears `payable` in ABI vs. `LAND-6.1-1a`:** `UUPSUpgradeable.upgradeToAndCall` (`node_modules/@openzeppelin/contracts/proxy/utils/UUPSUpgradeable.sol:83`) passes `forceCall = true` to `_upgradeToAndCall`, which always `delegatecall`s the new implementation with `msg.value` intact; because `EtnaInbox` has no `payable` function, `receive`, or `fallback`, any ETH call to an `EtnaInbox` implementation reverts (verified in `test/layer1/etna/EtnaInboxGenesis.t.sol:245`, `:309`), and upgrading to a different payable contract is outside rules per `SPEC.md` Section 1 ("an upgrade can bypass any rule in this spec").
- **`EtnaInbox.pause()` and `EtnaStaking.pause()` inherited from `EssentialContract` do not block entry points:** Intentional per `MODEL-1-3` ("Pause does not affect `land`") and `contracts/layer1/etna/README.md:19`; neither contract uses `whenNotPaused`, whereas `SignalService` uses `whenNotPaused` only on `verifySignalReceived`/`proveSignalReceived` (not `saveCheckpoint`) per `RECOV-8-25` and `MODEL-1-3`.
- **`EtnaStaking` constructor checks `withdrawalDelay != 0` instead of `>= U + 129 + evidenceWindow`:** `EtnaStaking` does not hold `U` or the evidence window as immutables; `SPEC.md` `STAKE-4.1-28a` / `START-10-13` state it as a deployment constraint, and `test/genesis/generate/etna.ts:173-178` enforces `withdrawalDelay >= unsettledLimit + 129 + evidenceWindowBlocks`.
- **`EtnaStaking._writeSnapshot` loops `seat < nMax` rather than `< 128` (`STOR-B-21a`):** Under fixed `nMax`, seats `>= nMax` are never written and remain zero; `contracts/layer1/etna/README.md:32-33` explicitly documents that an upgrade lowering `nMax` requires a migration for seats and records outside the new range.
- **`EtnaStaking.onBlockStart` does not emit `SeatReleased` when releasing seats for misses:** Intentional per `CONS-3.2-13` ("any log it emits enters neither a receipt nor the block's logsBloom, so its missed-signature penalties and the seats it releases are not observable as events") and `RECOV-8-20`.
- **`EtnaStaking.register` if proxy is deployed without `init` (`minStake == 0`):** `START-10-1` mandates atomic single-transaction CREATE2 deploy+init on switching networks and direct genesis storage initialization (`minStake >= vpUnit` at `T + 400`, `_initialized = 1`) on new networks (`test/genesis/generate/etna.ts:342-345`).
- **`EtnaStaking._countMisses` `uint16` increment overflow at `missReleaseLimit == 65,535`:** Cannot overflow because `_penalizeAndRelease` (`EtnaStaking.sol:570`) releases any seat reaching `count >= missReleaseLimit` and deletes `$.missCounts[seat]` (`:518`), keeping every occupied seat's count `<= 65,534` before the next increment.
- **`LibEtnaKeys.decompress` when `a == 0` (`y0 == 0` -> `P - y0 == P`):** Mathematically impossible on secp256k1 because `-7` is a cubic non-residue modulo `P`, so `x^3 + 7 mod P != 0` for all `x < P`, hence `y0` is always in `[1, P - 1]`.
- **`EtnaSignalService.saveCheckpoint` checks `stateRoot == 0` (`SignalService.sol:180`) before `SS_CHECKPOINTS_CLOSED` (`EtnaSignalService.sol:63`):** Reverses the illustrative order in `ANCHORLESS.md` §4, but both checks revert without state change and error precedence is not normative.
- **`test/genesis/generate/taikoAnchor.ts:670-672` omits `_initialized: 255` on new-network L2 `SignalServiceImpl`:** Pre-existing Unzen genesis-generator pattern; direct `init` on the implementation cannot affect the proxy because `upgradeTo`/`upgradeToAndCall` require `onlyProxy` (`UUPSUpgradeable.sol:32`) and `EtnaSignalService` has no `delegatecall` or `selfdestruct`.
- **`EtnaInbox.scheduleRules` allowing `_rules == nextRules + 1` while `block.timestamp < rulesTime` (skipping a pending ruleset number):** Explicitly specified by `START-10.1-5a` and `docs/etna/rules/vectors/10.1.md:118` (`5a.e accept`, replacing a pending ruleset without reusing cancelled numbers).
- **`EtnaInbox.land` before `activate` or `setEtnaGenesis`:** Reverts cleanly with `MissingParentLanding()` (`EtnaInbox.sol:454`) because `_landings[0].elHash == 0` until `_writeStart` executes.
- **L2 `EtnaSignalService._getStateRoot` checkpoint-vs-timestamp `blockId` namespace overlap:** L1 checkpoint heights (~2.5×10^7) and Unix timestamps (~1.8×10^9) are separated by >600 years, and `ANCHORLESS.md` §4 explicitly specifies checkpoint-first resolution ("A checkpoint answers first. On L2 either source authenticates an L1 state root.").
