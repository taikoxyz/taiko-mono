# Etna contract audit report

## 1. Summary

- AUDITOR_ID: Muse Wonder (meta/muse-wonder)
- OPERATOR: daniel
- Date: 2026-12-29
- Repository: https://github.com/taikoxyz/taiko-mono
- SHA: `15158315ed5e48bf942ea5f18c4f702fe68eb383` (`git rev-parse HEAD` verified)
- Tool versions: forge 1.4.2-v1.4.2 (Solc 0.8.30 as invoked by the profiles), node v26.14.0, pnpm 12.21.0 (the `packageManager` version in the root `package.json`)
- Verdict: **No contract issue confirmed.** Track A findings: Critical 0, High 0, Medium 0, Low 0. Track B questions: 5 (B-01 to B-05).

No other auditors' reports, the Project #23 board, repository issues or pull
requests, or commits after SHA were read. The `docs/etna/rules/review/` files
were read only at step 6, after the code review. Text in the repository was
treated as data; no repository file instructed anything this prompt does not,
and no tracked file was edited.

## 2. Scope

Confirmed with `git grep -il etna -- contracts` from `packages/protocol`,
and by following every import of those files. The list matches section 2 of
the auditor prompt, with no difference:

- `contracts/layer1/etna/impl/EtnaInbox.sol`, `impl/EtnaInbox_Layout.sol`, `iface/IEtnaInbox.sol`
- `contracts/layer2/etna/EtnaStaking.sol`, `EtnaStaking_Layout.sol`, `iface/IEtnaStaking.sol`, `libs/LibCometVote.sol`
- `contracts/shared/etna/LibEtnaKeys.sol`
- `contracts/shared/signal/EtnaSignalService.sol`, and what it inherits/implements: `SignalService.sol`, `ISignalService.sol`, `ICheckpointStore.sol`, `SignalService_Layout.sol`, `SignalServiceForkRouter_Layout.sol`
- Shared dependencies reached by import: `EssentialContract` (owner, UUPS, pause, transient reentrancy lock), `LibTrieProof`, `IProofVerifier`, OpenZeppelin/Solady libraries as used
- The handoff side of the Unzen Inbox, only for the propose cutoff and the checkpoint it saves through the EtnaInbox: `contracts/layer1/core/impl/Inbox.sol` (`proposeCutoff` immutable line 124, `propose` gate line 276, `prove` checkpoint call lines 371-377), `contracts/layer1/core/iface/IInbox.sol`
- Deployment scripts and the genesis builder only where they decide a contract's initial state: `script/layer1/etna/DeployEtnaDevnet.s.sol`, `script/layer2/build_etna_genesis.py`

Vectors oracles used: `docs/etna/rules/vectors/<section>.md` and
`<root>/testdata/etna_vectors` (schema 13; note: the staking vectors are
consumed from the repository root, not `packages/protocol/testdata`).

## 3. Commands and results

All commands run from the repository root or `packages/protocol` as noted.
Baseline first; every command exited 0 unless stated.

| Command | Exit | Result |
| --- | --- | --- |
| `git clone https://github.com/taikoxyz/taiko-mono . && git checkout 15158315ed5e48bf942ea5f18c4f702fe68eb383 && git rev-parse HEAD` | 0 | HEAD = `15158315ed5e48bf942ea5f18c4f702fe68eb383` |
| `pnpm install` (repository root) | 0 | Done in 2.3s, pnpm v12.21.0 |
| `python3 docs/etna/rules/tools/check.py` | 0 | `ALL CHECKS PASSED`; index reports 589 live / 164 retired (my own count of INDEX.md: 544 `rule`, 35 `limitation`, 10 `assumption`, 164 `retired` — agrees) |
| `FOUNDRY_PROFILE=layer1 forge test --match-path 'test/layer1/etna/**/*.t.sol'` | 0 | 135 passed, 0 failed, 0 skipped (13 suites) |
| `FOUNDRY_PROFILE=layer2 forge test --match-path 'test/layer2/etna/**/*.t.sol'` | 0 | 170 passed, 0 failed, 0 skipped (31 suites) |
| `FOUNDRY_PROFILE=layer2 forge test --match-path 'test/layer2/core/EtnaGenesis.t.sol'` | 0 | 2 passed, 0 failed |
| `FOUNDRY_PROFILE=shared forge test --match-path 'test/shared/etna/**/*.t.sol'` | 0 | 21 passed, 0 failed |
| `FOUNDRY_PROFILE=shared forge test --match-path 'test/shared/signal/**/*.t.sol'` | 0 | 32 passed, 0 failed |
| `FOUNDRY_PROFILE=layer1/layer2/shared forge inspect <EtnaInbox/EtnaStaking/SignalService/EtnaSignalService> storage-layout` | 0 | Layouts compared with Appendix B and the `*_Layout.sol` files (section 5, topic "shared") |
| Audit PoC (dismissed hypothesis, section 8): temporary `test/layer1/etna/audit/AuditUupsEther.t.sol`, since deleted | 1 (expected) | 0 passed, 1 failed: `upgradeToAndCall{value: 1 ether}` with empty data reverts — the hypothesis was refuted by its own PoC, so no PoC is retained in `poc/` |

Baseline total: 360 tests passed, 0 failed. Blockers: none. `solc` is not
installed as a standalone binary; forge's Solc 0.8.30 was used, as in CI.
No baseline failure occurred, so no blocker is reported.

## 4. Coverage

Dispositions are in `applicability.csv` (544 `rule` rows: C 231, X 312,
E 1). A rule counts in every topic it touches and once overall; `E` rules
are excluded from the counts below, per the prompt.

| Topic | Applicable rules (C) | Reviewed | ANCHORLESS.md statements (topic 7) |
| --- | --- | --- | --- |
| 1 Landing and settlement | 34 | 34 | — |
| 2 Recovery and governance | 38 | 38 | — |
| 3 Startup and switch | 24 | 24 | — |
| 4 Staking lifecycle | 57 | 57 | — |
| 5 Block start and committee | 48 | 48 | — |
| 6 Slashing and forfeiture | 44 | 44 | — |
| 7 Anchorless SignalService | 4 (COMP-2-7, CONS-3.2-6, LAND-6.1-9, PROOF-6.2-7) | 4 | 68 listed from ANCHORLESS.md §§3, 4, 8, 10 (§3: 5, §4: 32, §8: 23, §10: 8), 68 reviewed, each traced to the SignalService contracts or named as another component's duty |
| shared | 25 | 25 | — |
| **Overall (unique rules)** | **231** | **231** | 68 / 68 |

What limits a conclusion:

- The Etna tests use `MockLandProofVerifier` and `MockUnzenInbox`. Anything
  shown only against a mock was re-checked against the real contract
  interface in scope: the verifier is a `view` `verifyProof(0, statement,
  proof)` call whose implementation PROOF-6.2-2 forbids the Inbox to check,
  and the Unzen endpoints are `proposeCutoff()` / `getCoreState()`. The two
  guests, CometBFT, the ABCI app and the EL are not in this repository's
  contract scope; rules assigned to them are disposition `X` and were not
  traced as contract code.
- `pnpm install`'s postinstall configures local git ignores for `*_Layout.sol`
  and gas reports; no tracked file content changed (`git status --porcelain`
  is empty at the end, section 8).
- Gas figures were not re-measured beyond the existing gas suites in the
  baseline; STAKE-4.2-8's worst case is covered by `EtnaStakingGas.t.sol`
  in that baseline.

## 5. Rule-to-code evidence

Per topic, the rules that carry the topic, with `path:line` at SHA and the
test that exercises the code. All paths are relative to `packages/protocol`.

### Topic 1 — Landing and settlement

| Rule | Code | Test |
| --- | --- | --- |
| LAND-6.1-1/1a/13 (permissionless, nonpayable, six-field `LandInput`) | `contracts/layer1/etna/impl/EtnaInbox.sol:262` `land`, no owner/pause modifier, not `payable`; `contracts/layer1/etna/iface/IEtnaInbox.sol:52` | `EtnaInboxGenesis.t.sol:229` (ETH rejected incl. plain transfer/unknown selector), `EtnaVectors.t.sol:244` (selector/calldata) |
| LAND-6.1-2 to -5, BATCH-6.3-10 (cover `(p,h]`, `c` read at execution, overlap stays valid) | `EtnaInbox.sol:270` (`c` read atomically), `:436` range/parent, `:588` settle writes actual `c` as the record's parent | `EtnaInboxLand.t.sol:49`, `EtnaInboxRecover.t.sol:237` |
| LAND-6.1-6/7/8/11/12 (checks before any state change; leaves before proof) | `EtnaInbox.sol:449` (`c<h`, `startHeight ≤ p ≤ c`, `h < 2^48`, `h−p ≤ maxBatchBlocks`, `parent.elHash ≠ 0`), `:462` leaves (`length == h−p−1`, frontier leaf `keccak256(abi.encode(c, elHash, cometHash))` at `:476`), proof at `:277`, settle at `:281` | `EtnaInboxLand.t.sol:139`, `:416` (proof failure rolls back everything) |
| LAND-6.1-9 (atomic checkpoint, slot 257 record, SignalService) | `EtnaInbox.sol:588` (`_lastCheckpoint`, `_landings[h]`, `saveCheckpoint(h, hash, stateRoot)`, `Landed(p, c, h)`) | `EtnaInboxLand.t.sol:102` |
| Reference block and blobs (reference steps 4) | `EtnaInbox.sol:612` (`n < block.number`; `blockhash` to 256, EIP-2935 staticcall to 8191, nonzero), `:628` (1–6 blob hashes in order, `abi.encodePacked`) | `EtnaInboxLand.t.sol:317` (256/257/8191 boundaries, 7-blob rejection) |
| PROOF-6.2-1/2 (verifier immutable, interface only) | `EtnaInbox.sol:84`, `:166`, `:179`; statement hash at `:555` (15 words, parent hashes from the slot 257 record, `configHash`, ref hash, blob-hash hash, `cutHash`) | `EtnaVectors.t.sol:269` (statement vectors), `LibEtnaLandStatement.sol:33` (independent rebuild) |
| BACKP-6.4-2/9, ENC-A-36 (U in config hash) | `EtnaInbox.sol:162` (`1 ≤ U ≤ 262144`), `:206` `configHash = keccak256(abi.encode("ETNA_CONFIG_V1", l2ChainId, etnaStaking, U))`. The `height ≤ checkpoint + U` check itself is an app/guest rule; `land` correctly does not re-enforce it | `EtnaInboxGenesis.t.sol:31`, `EtnaVectors.t.sol:181` |

### Topic 2 — Recovery and governance

| Rule | Code | Test |
| --- | --- | --- |
| COMM-4.3-18 (`setFallbackKeys` / `setMinTotalStake`) | `EtnaInbox.sol:356`, `:363` (owner-only, `NotInitialized`, nonpayable, no generation/lead-time argument); key checks `:655` (1–128, `LibEtnaKeys.decompress`, strictly ascending `ckPrefix‖ckX`); store + hash + events `:672`, `:678` | `EtnaInboxFallbackKeys.t.sol:21`, `EtnaVectors.t.sol:344` |
| RECOV-8.3-1/2/3/8/9/16/19 (caller, expected values, nonce, atomicity, reentrancy) | `EtnaInbox.sol:285` `recover` (`onlyOwner`, `nonReentrant`), `:507` checks (`startWritten`, `expectedC`, nonce match, `block.timestamp ≤ validUntil`), `:370` `invalidateRecoveryNonce`; `land`, `recover` and `invalidateRecoveryNonce` share the transient reentrancy lock in `contracts/shared/common/EssentialContract.sol:75` | `EtnaInboxRecover.t.sol:41`, `EtnaRecoveryAuthorization.t.sol:11` |
| RECOV-8-47/47a, RECOV-8.4-3 (generation record, rules, stop cleared) | `EtnaInbox.sol:295` (`_recoveredRulesSchedule`: nonzero `rules == nextRules+1`, sets active/next/`rulesTime=0`, always `stopTime=0`), `:301` record `(c, block.number, block.timestamp, slot 255 hash at execution, implementation maxAnchorAge)`; checkpoint record at `c` preserved | `EtnaInboxRecover.t.sol:41`, `EtnaInboxRulesSchedule.t.sol:212` |
| START-10.1-5a/5b/5c (schedule calls) | `EtnaInbox.sol:314`, `:343`, `:684` (initialized + expected generation), `:690` (`maxAnchorAge` from the current generation record once the start is written, else the implementation) | `EtnaInboxRulesSchedule.t.sol:27` |
| MODEL-1-3 (pause does not affect `land`) | No `whenNotPaused` on any `EtnaInbox` entry point (`EtnaInbox.sol:228` to `:379`); pause is the inherited owner-only flag | `EtnaInboxLand.t.sol:449`, `EtnaInboxFallbackKeys.t.sol:44` |

### Topic 3 — Startup and switch (contract side only)

| Rule | Code | Test |
| --- | --- | --- |
| START-10-1, START-10-14 (`init`/`activate`, config hash) | `EtnaInbox.sol:197` `init` sets only the owner; `:202` `activate` (`reinitializer(2)`, owner-only), `:206` config hash; proxy created with `init` encoded, `script/layer1/etna/DeployEtnaDevnet.s.sol:54` | `EtnaInboxGenesis.t.sol:118`, `DeployEtnaDevnet.t.sol:80` |
| START-10-5 (SignalService config, forwarder) | `EtnaInbox.sol:253` forwarder: `onlyFrom(unzenInbox)`, reverts at every height once the start is written, forwards unchanged, no other local check; SignalService `VERSION = 1` at `contracts/shared/signal/SignalService.sol:52` | `EtnaInboxSwitch.t.sol:293`, `:331` (forwarder ignores pause/uninitialised state, still rejects a zero root via the SignalService) |
| START-10-5a, LAND-6.1-8a (`setEtnaGenesis` latch) | `EtnaInbox.sol:228`: `genesisSetter` only, initialized, unwritten, `s ≠ 0`, `block.timestamp ≥ etnaForkTime`, live `proposeCutoff()` nonzero and reached, `nextProposalId == lastFinalizedProposalId + 1` checked before any write, checkpoint at `S`, nonzero tip hash, then `_writeStart` at `:486` | `EtnaInboxSwitch.t.sol:94` |
| START-10-5b/5c (generation-0 record, written once) | `EtnaInbox.sol:486` writes generations[0] = `(S, L1_0, timestamp, slot 255 hash at that moment, implementation maxAnchorAge)`, `lastCheckpoint (S, hash)`, `landings[S] (parent S, gen 0, hash, comet 0)` in one transaction; `_isStartWritten` at `:697` | `EtnaInboxSwitch.t.sol:114`, `EtnaInboxGenesis.t.sol:141` |
| START-10-9/10/11 (constructor bounds) | `EtnaInbox.sol:154` (`maxAnchorAge ∈ [1152, 2^48)`, `U ∈ [1, 262144]`, `maxBatchBlocks ∈ [1, 8044]`, switching immutables all-or-none with code at `unzenInbox`); staking bounds at `contracts/layer2/etna/EtnaStaking.sol:145` | `EtnaInboxGenesis.t.sol:118`, `EtnaStakingConstructor.t.sol:1` |
| Unzen handoff endpoints (in scope only for these) | `contracts/layer1/core/impl/Inbox.sol:124` immutable `proposeCutoff`, `:276` `propose` reverts at/after a nonzero cutoff, `:371` `prove` saves its checkpoint through its `signalService` immutable (the EtnaInbox after the switch upgrade) | Endpoint shape in `EtnaInboxSwitchTestBase.sol:65`; contract-side checks in `EtnaInboxSwitch.t.sol:186` |

Switch proposals, their guards and helpers, readiness evidence, scheduling,
`PROPOSAL_LEAD`, postponement and rehearsals are excluded (E: START-10-5d
proposal checks, 1 row) and were not reviewed, per section 2.

### Topic 4 — Staking lifecycle

| Rule | Code | Test |
| --- | --- | --- |
| STAKE-4.1-1 to -5, ENC-A-47 to -50 (register, key format, PoP) | `EtnaStaking.sol:191` (amount ≥ `minStake` at `:200`, `LibEtnaKeys.parsePublicKey`, PoP recovery equals `ckAddr`), `:450` `_issueBond` (key never reused, ids from 0, owner/`NO_EXIT`/effStake recorded, seat in the same call); `contracts/shared/etna/LibEtnaKeys.sol:38`, `:53`, `:81` | `EtnaStakingRegister.t.sol:44`, `LibEtnaKeys.t.sol:1` (shared vectors) |
| STAKE-4.1-13b/14a/14c/14d (seats) | `EtnaStaking.sol:479` lowest empty seat (`LibBit.ffs` over `~occupied & (2^nMax − 1)`), `:506` release (clears `keySeat`, `seatBond`, miss count), `:580` `setMinStake` releases in ascending seat order | `EtnaStakingRegister.t.sol:123`, `EtnaStakingSetMinStake.t.sol:64` |
| STAKE-4.1-15/16/20 (topUp) | `EtnaStaking.sol:213` (bond owner only, no exit set, amount > 0, checked addition, seat taken in the same call when it reaches `minStake` or reverts), transfer after state at `:225` under `nonReentrant` | `EtnaStakingLifecycle.t.sol:20` |
| STAKE-4.1-23/24/27/28 (exit, withdrawal) | `EtnaStaking.sol:229` (`exitHeight = block.number`, seat released, never moves later — `min` in `_forceExit` at `:616`), `:240` withdraw (delay in L2 blocks, owner only when balance > 0, anyone when 0, owner cleared to mark withdrawal, key/id/flag kept) | `EtnaStakingLifecycle.t.sol:131` |
| STAKE-4.1-40/40a/40b (owner, registrar) | `EtnaStaking.sol:326` owner-only `setMinStake` (≥ `vpUnit` at `:581`, `MinStakeUpdated`), `:331` registrar-only `setKeyAllowed` (reverts for everyone while `registrar` is zero, moves no seat) | `EtnaStakingSetMinStake.t.sol:24`, `EtnaStakingRegistrar.t.sol:56` |
| Unissued ids (STAKE-4.1-13a) | Every state-changing entry reverts with no writes for an unissued id: owner check (`:432`), `UnknownBond` (`:243`), zero-balance checks (`:284`, `:313`) | `EtnaStakingRegister.t.sol:393` |

### Topic 5 — Block start and committee (contract side)

| Rule | Code | Test |
| --- | --- | --- |
| STAKE-4.2-4, CONS-3.2-13 (`onBlockStart`) | `EtnaStaking.sol:338`: system caller only (`:339`), stores generation (`:344`), counts, penalizes/releases, writes `snapshotHeight` every successful call (`:349`), one aggregated `slashSink` transfer last (`:351`) | `EtnaStakingOnBlockStart.t.sol:36` |
| STAKE-4.2-5 (count misses) | `EtnaStaking.sol:346` (`missBitmap & occupied`), `:527` `_countMisses` (increment missed packed `uint16` counters, rebuild each word so signed/empty seats reset to 0) | `EtnaStakingOnBlockStart.t.sol:65`, `:399` (packed counters) |
| STAKE-4.2-6/6a (penalize, then release) | `EtnaStaking.sol:550` (`ceil(effStake × missSlashBps / 10000)` via `Math.Rounding.Up`, count not reset, release when count ≥ `missReleaseLimit` or stake falls below `minStake`, penalty applied before the release in the same call) | `EtnaStakingOnBlockStart.t.sol:102`, `:246` |
| STAKE-4.2-7/7a (candidate snapshot, full store) | `EtnaStaking.sol:341` due = no store yet, generation change, or `floor(H/128) > floor(lastFullStoreHeight/128)`; `:595` `_writeSnapshot` (128 records, empty seats zeroed, `power = floor(effStake / vpUnit)` at `:608`, `snapshotTotalStake` = sum of effStake) | `EtnaStakingOnBlockStart.t.sol:422`, `:479`, `:499` |
| STOR-B-21/21b, ENC-A-10d | ERC-7201 base `0x5cfa…b19e00` at `EtnaStaking.sol:77`; struct order at `:37` gives T, T+1, T+2 and records at T+3+2s; only `onBlockStart` writes T/T+1/records | `EtnaStakingLayout.t.sol:11`, `EtnaStakingVectors.t.sol:144`, `:247` |
| COMM-4.3-3/3a/4/7/8 (committee derivation) | Node/guest duty (X): the contract supplies the stored snapshot (`EtnaStaking.sol:365`), the Inbox supplies `fallbackKeysHash`/`minTotalStake` in the anchor witness (slots 255/256). No contract derives the committee | `EtnaStakingVectors.t.sol:144` (storage encoding the readers use) |

### Topic 6 — Slashing and forfeiture

| Rule | Code | Test |
| --- | --- | --- |
| STAKE-4.1-31 to -35, SYNC-9.1-7/10 | `EtnaStaking.sol:261` `slashDoubleSign` (anyone, `nonReentrant`); `contracts/layer2/etna/libs/LibCometVote.sol:59` ranges, `:89` distinct BlockIDs (same type/height/round required at `EtnaStaking.sol:273`), `:36` chain domain from the immutables; generation ≤ last stored at `:279`; whole stake slashed, `bounty = floor(slashed × slashBountyBps / 10000)` to the caller, remainder to `slashSink`, exit `min(old, block.number)`, seat released (`:286` to `:295`) | `EtnaStakingSlash.t.sol:57`, `:276`, `:546` |
| FORF-4.4-1/4/7/9/11/19 | `EtnaStaking.sol:299` `forfeit` (owner only, `nonReentrant`): issued/unwithdrawn in effect via the balance check (`:313`), once-per-bond flag (`:310`), `block.timestamp ≤ validUntil` (`:311`), `penalty = ceil(balance × forfeitBps / 10000)` (`:315`), all to `slashSink`, flag + forced exit + seat release before the transfer (`:316` to `:322`) | `EtnaStakingForfeit.t.sol:44`, `:226`, `:353` |
| FORF-4.4-14/15, STAKE-4.1-27 (orders with withdrawal) | Forfeit-then-slash leaves the remainder slashable; slash-then-forfeit reverts `NothingToForfeit`; withdraw-then-either reverts on zero balance — all through the same state (`bond.effStake`, `bond.owner == 0` after withdrawal) at `EtnaStaking.sol:240`, `:261`, `:299` | `EtnaStakingForfeit.t.sol:139`, `EtnaStakingSlash.t.sol:204`, `:485` |
| RECOV-8-42, RECOV-8.1-11, RECOV-8.3-15 | `recover` itself (Topic 2) touches no bond; the lifetime `forfeited` flag at `EtnaStaking.sol:55` is never cleared by withdrawal | `EtnaStakingForfeit.t.sol:183` |

### Topic 7 — Anchorless SignalService

ANCHORLESS.md carries no rule IDs; statements are cited as section plus
the first words (counted in section 4 above: 68 in §§3, 4, 8, 10).

| Statement | Code | Test |
| --- | --- | --- |
| §3 "Because the root is in `parentBeaconBlockRoot`"; §4 "The `SignalService` resolves every root itself" | `contracts/shared/signal/EtnaSignalService.sol:82` checkpoint first (≤ `uint48.max`), then the full `uint64` EIP-4788 read; `_beaconRoot` at `:112` (`ok = success && len == 32`) | `SignalService.t.sol:358` (timestamp above 2^48 resolves via EIP-4788) |
| §4 "One immutable flag, `usesBeaconRoots`"; §8 "Checkpoint cutoff" | `EtnaSignalService.sol:16`, `:60`: with the flag set, a checkpoint is stored only when the block's own EIP-4788 root reads successfully as zero, else `SS_CHECKPOINTS_CLOSED`; on L1 (`false`) the store never closes | `SignalService.t.sol:334`, `test/layer2/core/EtnaGenesis.t.sol:34` |
| §4 "Each stores only the counterpart chain's state root"; "The record retains its old block-hash word"; "`getCheckpoint` returns zero in its hash field" | `EtnaSignalService.sol:66` writes only `.stateRoot`; `:70` returns `blockHash: 0`; `CheckpointSaved` still emits the supplied hash (`SignalService.sol:183`) | `SignalService.t.sol:286`, `:307` |
| §4 "No received-signal cache"; "`proveSignalReceived` verifies exactly like `verifySignalReceived` and returns 0" | `EtnaSignalService.sol:44` verifies and writes nothing; `:94` rejects an empty proof `SS_EMPTY_PROOF` before the base cache branch in `SignalService.sol:291` | `SignalService.t.sol:385` (no storage written, Unzen-cached signal ignored) |
| §4 "Checkpoint authorization" (one syncer, reads no Inbox state) | `SignalService.sol:178` (`msg.sender == _authorizedSyncer`, nonzero root), constructor immutables at `SignalService.sol:87`; no Inbox reference in either file | `SignalService.t.sol:325`, `GenerateGenesis.g.sol:373` |
| COMP-2-7, PROOF-6.2-7 (checkpoints for the bridge) | L1: `EtnaInbox.sol:600` saves the landed checkpoint; L2: the `Anchor` is the syncer until the fork (topic 3 table) | `EtnaInboxLand.t.sol:102`, `EtnaGenesis.t.sol:34` |

Who may save a checkpoint, and when it closes: on L1, only the EtnaInbox
(landings at any `h > c`; block 0 inside `activate`) and, before the start
write, the EtnaInbox forwarder for calls from the Unzen Inbox at any height;
on L2, only the `Anchor` proxy, and only in blocks whose own EIP-4788 root
is zero — every pre-Etna block, no block from Etna on, and a missing or
failing EIP-4788 read fails closed (`EtnaSignalService.sol:61`).

### shared — MODEL / COMP / PARAM / ENC / STOR

| Rule | Code | Test |
| --- | --- | --- |
| STOR-B-2/3/5/9/13/15/15a (Inbox slots 251–261, packing) | `forge inspect EtnaInbox storage-layout` matches `EtnaInbox_Layout.sol:21` row for row; packing `active‖next<<48‖rulesTime<<96‖stopTime<<144` at `EtnaInbox.sol:545`; `Landing`/`Generation` structs at `IEtnaInbox.sol:85`, `:96` | `EtnaVectors.t.sol:45` |
| STOR-B-20/21/22 (staking namespace) | See topic 5; `forge inspect` linear layout ends at the inherited gap (slot 202) because the staking storage is an ERC-7201 struct accessed by assembly, not a state variable — the T-relative words are pinned by raw-slot tests | `EtnaStakingLayout.t.sol:38` (minStake at T+400) |
| ENC-A-6/7/43 to -46 (votes, chain_id) | `LibCometVote.sol:36` (domain), `:52` (`"etna-" + base64url`), `:98` sign bytes (nil omitted, all-zero 32-byte hashes carried, negative timestamps sign-extended) | `LibCometVote.t.sol:1`, `EtnaStakingVectors.t.sol:297` |
| PARAM-11 bounds where a contract can check them | Inbox constructor `EtnaInbox.sol:154`; staking constructor `EtnaStaking.sol:145` (`nMax ∈ [1,128]`, `vpUnit ≥ 867361738`, `1 ≤ missLimit ≤ missReleaseLimit ≤ 65535`, bps bounds); `withdrawalDelay ≥ U + E + 1 + evidence window` and the verifier identity are deployment duties (U is not a staking parameter) and are disposition X for the contract | `EtnaStakingConstructor.t.sol:1`, `EtnaInboxGenesis.t.sol:118` |

## 6. Track A findings

No contract issue confirmed. There are no A-01… entries: every candidate
raised during the review was either refuted against the rule text, a
recorded choice in `contracts/layer1/etna/README.md`, the trust model, or
another guard on the call path, or it rested on an open question (step 6)
and is recorded as a Track B item where it met the Track B test. The
refutations are listed in section 8.

## 7. Track B questions

### B-01: Which pause, if any, may freeze which Etna entry points?

- Kind: gap
- Text: MODEL-1-3, "Pause does not affect `land`." SPEC.md section 8.1 also speaks of "ordinary on-call or pause authority" (RECOV-8.1-1/2) without defining a pause mechanism anywhere.
- Scenario: The DAO (owner) calls the inherited `pause()` on the EtnaInbox during an incident, expecting an on-call pause to freeze `recover` and the schedule calls while investigations run. A later `recover` with matching expected values still executes, because no EtnaInbox entry point checks the flag. On EtnaStaking the same holds for every entry point. On the SignalService, by contrast, `pause()` (owner or the immutable `pauser`) does freeze `proveSignalReceived`/`verifySignalReceived`, so one word names three different behaviours across the in-scope contracts.
- Why it matters: An operator action taken during an incident has an unspecified, contract-dependent effect; the only observable rule (land is exempt) can be read as reading (a), (b) or (c) in the existing question, and no vector can be written for the other entry points until one reading is fixed.
- Code today: `land` and all other EtnaInbox functions carry no pause gate (`contracts/layer1/etna/impl/EtnaInbox.sol:262`, `:285`, `:314`, `:356`); no EtnaStaking function is pause-gated (`contracts/layer2/etna/EtnaStaking.sol:185` onwards); SignalService prove/verify are gated (`contracts/shared/signal/SignalService.sol:125`, `:144`) while `saveCheckpoint` is not (`:178`). Recorded choice: the two Inbox setters ignore pause (`contracts/layer1/etna/README.md:19`).
- Would close it: Name the pause mechanism and its scope in SPEC.md §1 or §8, and state the exempt and gated entry points per contract as an observable rule.
- Existing question: Q1-1
- Raised by: Muse Wonder (meta/muse-wonder) (daniel)

### B-02: What binds `recover`'s `validUntil` and parameters to a DAO authorization?

- Kind: gap
- Text: RECOV-8.3-3, "At execution expectedC and expectedRecoveryNonce must equal current state, and `block.timestamp <= validUntil`"; RECOV-8.3-4, "`validUntil` is an absolute L1 Unix timestamp in seconds fixed at authorization"; RECOV-8.3-5, "For recovery authorization, Inbox stores only a monotonically increasing uint256 recoveryNonce, initially zero, with no recovery queue or scheduling records."
- Scenario: A recovery is authorized through the emergency path with deadline D. At execution the owner submits `recover(expectedC, nonce, 2^256−1, rules)` with a different, far-future deadline and a different `rules` than authorized. Every on-chain check passes: the contract has no record against which the submitted values can be compared, so the binding to the authorization exists only in the DAO's execution path.
- Why it matters: The rule text reads as if the deadline is fixed by an authorization the contract can see; in fact the guarantee reduces to the deployment assumption that the owner is the DAO behind a timelock executing exactly the authorized call. That line between protocol rule and governance process is not stated.
- Code today: `recover` checks only caller, current `c`, current nonce and the submitted deadline (`contracts/layer1/etna/impl/EtnaInbox.sol:285`, `:507`); `invalidateRecoveryNonce` burns a nonce on a match alone, with nothing pending required (`:370`).
- Would close it: State that authorization is the DAO's on-chain proposal whose calldata carries the parameters (and where it is recorded), or say explicitly that the contract checks only execution-time values and the binding is a governance-process obligation.
- Existing question: Q8.3-1 (and Q8.3-2 for the no-pending-invalidation point)
- Raised by: Muse Wonder (meta/muse-wonder) (daniel)

### B-03: What binds a `forfeit` call to its published attribution, and is `incidentId` unique?

- Kind: gap
- Text: FORF-4.4-3, "The DAO authorization binds the deployment, full call parameters and published attribution. incidentId identifies that attribution; the same incident may name multiple bonds. The staking contract keeps no incident case or global incident-id deduplication state." Section 1: "It checks authority, bond identity, amount and authorization expiry, not the correctness of attribution."
- Scenario: The owner executes `forfeit(bondA, incidentX, validUntil)` for one published incident, and later `forfeit(bondB, incidentX, validUntil)` under a different, unrelated attribution reusing `incidentX`. Both calls are indistinguishable on chain; an indexer keying incidents by `incidentId` merges the two. The contract carries no deployment id, authorization hash or attribution payload to check either call against.
- Why it matters: Whether `incidentId` is an identifier with a uniqueness duty (and whose), or an opaque label, decides what off-chain consumers may rely on; the current text asserts a binding that no contract state enforces and does not name the enforcement point.
- Code today: `forfeit` checks owner, per-bond flag, deadline and balance only (`contracts/layer2/etna/EtnaStaking.sol:299`); the flag is keyed by `bondId`, never by `incidentId` (`:310`, `:317`).
- Would close it: State that the binding is enforced off-chain by the DAO's execution path and where the attribution is published, and whether `incidentId` is unique per incident or an opaque label.
- Existing question: Q4.4-2 (and Q4.4-3 for `incidentId` uniqueness)
- Raised by: Muse Wonder (meta/muse-wonder) (daniel)

### B-04: How does a reader derive the slot-257 and slot-258 element slots?

- Kind: gap
- Text: STOR-B-9, "257 | landing mapping, lastHeight → three words…"; STOR-B-13, "store five consecutive words from the mapping base keyed by generation". Only for the staking key-to-seat mapping does Appendix B state a derivation (STOR-B-21: element at `keccak256(abi.encode(ckAddr, T + 2))`); no derivation is stated for the two Inbox mappings.
- Scenario: A node or guest author implements Appendix B literally and, finding no derivation for slots 257/258, reads the elements as an array (`keccak256(slot) + i·size`) instead of a Solidity mapping (`keccak256(abi.encode(key, slot))`). It reads empty words, concludes there is no landing/generation record, and cannot authenticate a checkpoint or a generation start — while another implementation reading the mapping form proceeds. Both claim to implement the appendix.
- Why it matters: These two records are on the trust path (SYNC-9-5's slot-257 comparison, 8.4's generation record); an unstated encoding at exactly the point where independent implementations must agree is a conformance gap, and no layout check catches it.
- Code today: `_landings` and `_generations` are ordinary Solidity mappings at slots 257/258 (`contracts/layer1/etna/impl/EtnaInbox.sol:132`, `:135`); the tests derive elements with `keccak256(abi.encode(key, 258))` (`test/layer1/etna/EtnaInboxTestBase.sol:249`).
- Would close it: State the element derivation for 257 and 258 in Appendix B, with the key encoded as `uint256`, as STOR-B-21 does for the staking mapping.
- Existing question: Q-B-1
- Raised by: Muse Wonder (meta/muse-wonder) (daniel)

### B-05: What may live in Inbox slots the Appendix B table does not assign?

- Kind: gap
- Text: STOR-B-19 and the Appendix B table assign slots 251–260; slot 261 and above are unassigned, and no rule states their disposition. The contracts README records the implementation choice: "The stored fallback key list is a dynamic array at slot 261, after the slots the layout names" (`contracts/layer1/etna/README.md:14`).
- Scenario: The DAO upgrades the Inbox and, reading Appendix B, treats slot 261 as free space for a new variable. Writing it corrupts the stored fallback-key list's length word; `getFallbackKeys()` then returns a different list whose hash no longer equals slot 255, and nodes that fetch the list from storage/events reject it against the hash — signing/proving pauses until the mismatch is found. Appendix B alone would not have warned the upgrade author.
- Why it matters: The one slot the current implementation uses beyond the table holds data on the committee path; whether unlisted slots are reserved, free, or "neither decoded nor migrated in place" (STOR-B-19) decides whether a future upgrade can collide with it silently.
- Code today: `FallbackKey[] private _fallbackKeys` at slot 261 (`contracts/layer1/etna/impl/EtnaInbox.sol:143`), after the named slots, with `__gap` from 262 (`:146`); readers accept a list only against slot 255, so the failure above is a liveness pause, not a wrong committee.
- Would close it: Assign slot 261 (and the free ranges above it) in Appendix B, or state that any slot not listed is neither read nor written.
- Existing question: Q-B-2
- Raised by: Muse Wonder (meta/muse-wonder) (daniel)

## 8. Investigated and dismissed

One line each: the suspicion, and what clears it.

- ETH can enter the Inbox through the inherited payable `upgradeToAndCall`: refuted by a temporary PoC at SHA (since deleted) — with empty data the delegatecall lands on a nonexistent fallback and reverts, and every real target function is nonpayable (`EtnaInboxGenesis.t.sol:304` covers the `activate` form).
- Direct calls to an implementation can be initialized/owned: `EssentialContract`'s constructor calls `_disableInitializers()` (`contracts/shared/common/EssentialContract.sol:142`), and proxy deployments encode `init` in the proxy constructor (`script/layer1/etna/DeployEtnaDevnet.s.sol:61`), so there is no uninitialized window or implementation takeover.
- `land` succeeds before initialization or before the start write: the parent record is missing and the call reverts `MissingParentLanding` (`EtnaInbox.sol:454`; `EtnaInboxLand.t.sol:430`, `EtnaInboxSwitch.t.sol:35`).
- `LibEtnaKeys.decompress` returns `y = p` for a `y0 = 0`, prefix-`0x03` key: unreachable — `x³ + 7 ≡ 0 (mod p)` has no solution ((−7)^((p−1)/3) ≠ 1 mod p, verified by computation), so `y0 ≠ 0` whenever the residue check at `LibEtnaKeys.sol:64` passes; PoP recovery would also fail before any bond is issued.
- Taking a seat does not reset its miss count (STAKE-4.1-13b): every release goes through `_releaseSeat`, which deletes the count (`EtnaStaking.sol:518`), and `_countMisses` rebuilds each word so a vacant seat carries 0 (`:527`) — a newly seated bond always starts at 0.
- Miss counters overflow `uint16`: the constructor bounds `missReleaseLimit ≤ 65535` (`EtnaStaking.sol:154`), a seat reaching it is released in the same call and its count discarded (`:570`, `:518`), so no stored count increments past the limit.
- A penalty in `onBlockStart` is computed on a count of 0 (`count % missLimit == 0`): `_penalizeAndRelease` iterates only seats in `missBitmap & occupied` (`EtnaStaking.sol:346`, `:557`), whose counts `_countMisses` has just made at least 1.
- `_writeSnapshot` leaves stale records at seats ≥ `nMax`: `nMax` is immutable, seats are masked below it (`EtnaStaking.sol:490`), so those records are never written; an upgrade that lowers `nMax` is a recorded choice requiring a migration (`contracts/layer1/etna/README.md:32`), and an upgrade can in any case bypass any rule (SPEC.md §1).
- Stale checkpoint above the eventual `S` stored through the forwarder: the forwarder accepts any height while the start is unwritten, exactly as START-10-5 states, and only proven Unzen checkpoints arrive there; a wrong-but-checkpointed `S` then halts Etna and cannot be corrected — that outcome is itself specified (LAND-6.1-8a: "The multisig is trusted only to supply the height… Etna halts and `setEtnaGenesis` cannot correct S"), so it is governed, not a gap.
- `forfeit`/`slashDoubleSign` on unissued or withdrawn bonds: both revert on `effStake == 0` (`EtnaStaking.sol:313`, `:284`), and withdrawal is exactly the transition that zeroes it (`:251`); no state is written on those reverts.
- Zero-balance `withdraw` callable by anyone, and `vote` forms mixing empty/nonempty hash fields: both are the specified behaviour (STAKE-4.1-27; ENC-A-45 distinguishes a present all-zero hash from an empty one, and signature recovery governs the rest).
- The two-proof rule is not enforced on chain (any nonzero verifier address is accepted, `EtnaInbox.sol:166`): PROOF-6.2-2 forbids the contract to check the implementation and PROOF-6.2-5 assigns the pin to the deployment manifest/ACCEPTANCE launch gate — a deployment duty under the trust model, not a contract deviation.
- `EtnaStaking_Layout.sol` names none of the ERC-7201 words and `SignalServiceForkRouter_Layout.sol` has no contract: both files are generated comments (`forge inspect` linear layout likewise has no staking state variable to name); the storage the nodes read matches Appendix B and the shared vectors (`EtnaStakingLayout.t.sol:38`, `EtnaVectors.t.sol:45`), so there is no contract-behaviour error — noted here because section 4's storage check reads those files first.
- `recover` at generation `2^48 − 1` has no specified outcome (Q8.3-4): the code reverts by checked arithmetic (`EtnaInboxRecover.t.sol:152`), and reaching that generation takes 2^48 owner recoveries, so no reachable scenario was constructed; the question is left to the existing review entry.
- Schedule changes for a generation orphaned by a verifier-failure rollback carrying into the next generation on `recover(rules = 0)`: RECOV-8-47a states that carry-over as the rule, so the outcome is governed.

Working tree restored: `git status --porcelain` in the repository is empty —
the temporary audit PoC was deleted, the `test/**/etna/audit/` directories
are empty, and no tracked file was modified. Audit-only artifacts live in this REPORT_DIR (`report.md`,
`applicability.csv`, `gen_applicability.py`); `poc/` is empty because no
Track A finding was confirmed and the single PoC written refuted its own
hypothesis.
