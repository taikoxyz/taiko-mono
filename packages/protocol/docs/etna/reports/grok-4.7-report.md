# Etna contract audit

## 1. Summary

- AUDITOR_ID: grok-4.7
- OPERATOR: dantaik
- Date: 2026-12-29
- SHA: `15158315ed5e48bf942ea5f18c4f702fe68eb383`
- Tools: forge 1.4.2-v1.4.2 (`828441d243f552f82c5a89bdc818e52bdd57b26b`); solc 0.8.30 (Foundry, `foundry.toml`); node v26.14.0; pnpm 12.21.0 (the `packageManager` pin); python 3.15.3

No contract issue confirmed. Track A: 0. Track B: 1.

## 2. Scope

Confirmed with `git grep -il etna -- contracts` from `packages/protocol`, then every import of those files.

`git grep` listed:

- `contracts/layer1/etna/README.md`
- `contracts/layer1/etna/iface/IEtnaInbox.sol`
- `contracts/layer1/etna/impl/EtnaInbox.sol`
- `contracts/layer1/etna/impl/EtnaInbox_Layout.sol`
- `contracts/layer2/etna/EtnaStaking.sol`
- `contracts/layer2/etna/EtnaStaking_Layout.sol`
- `contracts/layer2/etna/iface/IEtnaStaking.sol`
- `contracts/layer2/etna/libs/LibCometVote.sol`
- `contracts/shared/etna/LibEtnaKeys.sol`
- `contracts/shared/signal/EtnaSignalService.sol`
- `contracts/shared/signal/ICheckpointStore.sol`
- `contracts/shared/signal/ISignalService.sol`
- `contracts/layer1/core/iface/IInbox.sol`

Followed by import, and reviewed only as far as they decide Etna behaviour:

- `contracts/shared/signal/SignalService.sol`, `SignalService_Layout.sol`, `SignalServiceForkRouter_Layout.sol`
- `contracts/shared/libs/LibTrieProof.sol`, only as used by signal verification
- `contracts/shared/common/EssentialContract.sol`, for initializer disable, the shared reentrancy lock, pause, and upgrade authorization
- `contracts/layer1/core/impl/Inbox.sol`, only `propose` cutoff and the checkpoint `prove` saves through the EtnaInbox
- `contracts/layer1/verifiers/IProofVerifier.sol`, the `verifyProof` surface `land` calls

Difference from the prompt's list: `git grep` does not name `SignalService.sol`, its layout files, or `Inbox.sol`, because those files do not contain the string `etna`. They are in scope by import, as the prompt requires. No other Etna contract file was found.

`script/layer1/etna/DeployEtnaDevnet.s.sol` and `script/layer2/build_etna_genesis.py` (via `test/genesis/generate/etna.ts`) were read only for initial state. The genesis builder writes `minStake` at T+400, the slot `EtnaStakingLayout.t.sol` pins, and rejects a `withdrawalDelay` below U + 129 + the evidence window. That bound is not a runtime check in `EtnaStaking`; the contract has no evidence-window input.

Repository text was treated as data. `docs/etna/AGENTS.md` asks agents who edit the specification to run `check.py` before committing and not to hand-edit rule IDs. This audit does not edit the specification. `check.py` was run as the prompt requires, and it passed.

Switch-proposal execution, postponement, `PROPOSAL_LEAD`, START-10-5d's proposal checks, and rollout rehearsals were not reviewed, as section 2 of the prompt excludes them. What the contracts enforce after that point was reviewed: initialization, activation, the start write, checkpoint forwarding, and the first landing.

## 3. Commands and results

Checkout: a local clone of `https://github.com/taikoxyz/taiko-mono` (the commit was already in a local mirror), remote set back to that URL, then `git checkout 15158315ed5e48bf942ea5f18c4f702fe68eb383`. `git rev-parse HEAD` printed the SHA. No commits after the SHA were read.

`pnpm install` at the repository root, using pnpm 12.21.0. Exit 0.

Baseline, from `packages/protocol`. Full log: `baseline.log` in this directory.

| Command | Exit | Result |
| --- | --- | --- |
| `FOUNDRY_PROFILE=layer1 forge test --match-path 'test/layer1/etna/**/*.t.sol'` | 0 | 135 passed, 0 failed, 0 skipped (13 suites) |
| `FOUNDRY_PROFILE=layer2 forge test --match-path 'test/layer2/etna/**/*.t.sol'` | 0 | 170 passed, 0 failed, 0 skipped (31 suites) |
| `FOUNDRY_PROFILE=layer2 forge test --match-path 'test/layer2/core/EtnaGenesis.t.sol'` | 0 | 2 passed, 0 failed |
| `FOUNDRY_PROFILE=shared forge test --match-path 'test/shared/etna/**/*.t.sol'` | 0 | 21 passed, 0 failed |
| `FOUNDRY_PROFILE=shared forge test --match-path 'test/shared/signal/**/*.t.sol'` | 0 | 32 passed, 0 failed |
| `python3 docs/etna/rules/tools/check.py` | 0 | `ALL CHECKS PASSED` |

`check.py` reports 589 live and 164 retired. The index holds 544 `rule`, 35 `limitation`, 10 `assumption`, and 164 `retired` rows (544 + 35 + 10 = 589). The checkout matches the prompt.

Solc 0.8.30 was the compiler Foundry invoked (`Compiling 231 files with Solc 0.8.30` on the layer1 run). One compiler warning, not a failure: `EtnaSignalService.proveSignalReceived` is not marked `view`. It writes nothing, which is what ANCHORLESS.md requires. Not a defect.

No blockers. No tracked file was rewritten. `git status --porcelain` is empty.

## 4. Coverage

`E` rules are excluded. A `C` rule is counted in every topic it touches and once overall. Every `C` rule below was traced in the contracts at this SHA. `reviewed` in `applicability.csv` is `y` for every rule row: `C` rows were traced, `X` rows were read far enough to name the other component, `E` rows are the exclusions in section 2 of the prompt.

| Topic | Applicable rules (C) | Reviewed |
| --- | ---: | ---: |
| 1 Landing and settlement | 46 | 46 |
| 2 Recovery and governance | 45 | 45 |
| 3 Startup and switch | 13 | 13 |
| 4 Staking lifecycle | 55 | 55 |
| 5 Block start and committee | 25 | 25 |
| 6 Slashing and forfeiture | 49 | 49 |
| 7 Anchorless SignalService | 5 | 5 |
| shared | 66 | 66 |
| **Overall (unique C)** | **221** | **221** |

Topic 7, ANCHORLESS.md statements that bind the SignalService contracts (not rule IDs): 31 identified, 31 reviewed. Listed in section 5.

What limits a conclusion:

- Guest obligations in PROOF-6.2 beyond the statement `land` builds, and node validity rules, are `X`. A sound verifier is assumed, as SPEC.md section 1 assumes it. This audit does not re-prove the guests.
- `test/layer1/etna` lands through `MockLandProofVerifier`, and the switch tests use `MockUnzenInbox`. Those mocks were not treated as the Unzen Inbox or the production verifier. The real `EtnaInbox` was compared with the LAND-6.1-10 reference and with START-10-5a / LAND-6.1-8a. The real `EtnaSignalService` was compared with ANCHORLESS.md section 4. `Inbox.prove`'s checkpoint call was read in the real Unzen Inbox.
- Vector rows were not replayed by hand one by one. The rule text was the oracle. The Foundry suites that encode the shared vectors passed.
- Verifier-failure rollback (RECOV-8-24 through RECOV-8-36) is a future Inbox upgrade. No function at this SHA implements it. That is what the spec says: the rollback ships with the upgrade. It is not reported as a missing function.
- `withdrawalDelay >= U + E + 1 + evidence window` cannot be checked inside `EtnaStaking`: the evidence window is not a contract input. The genesis builder checks it. A switching-network deployment relies on the DAO to pass the same bound into the constructor, which only rejects zero.

## 5. Rule-to-code evidence

Paths are relative to `packages/protocol`. Lines are at SHA.

### Topic 1 — Landing and settlement

Carrying rules: LAND-6.1-1 through LAND-6.1-13, LAND-6.1-8a (also topic 3), BATCH-6.3-1, BATCH-6.3-9, BATCH-6.3-10, BATCH-6.3-11, DATA-5.2-1, PROOF-6.2-1, PROOF-6.2-2, ENC-A-29, ENC-A-30, ENC-A-35, COST-C-5.

`land` is permissionless, nonpayable, and `nonReentrant`, and it has no `whenNotPaused` (MODEL-1-3). `EtnaInbox.sol:262-282`.

Checks, all before any write, leaves before `verifyProof` (LAND-6.1-6, LAND-6.1-11, LAND-6.1-12):

- `c < h`, generation start `<= p <= c`, `h < 2^48`, `h - p <= maxBatchBlocks`, parent `elHash != 0`. `EtnaInbox.sol:436-455`.
- `leaves.length == h - p - 1`, and if `c > p` the leaf at `c` is `keccak256(abi.encode(c, elHash, cometHash))`. `EtnaInbox.sol:462-481`. Matches ENC-A-29 and ENC-A-33.
- Reference hash from `blockhash` for age `<= 256`, else EIP-2935 for age `<= 8191`, never zero. `EtnaInbox.sol:612-625`.
- 1 to 6 blobs, hashed with `keccak256(abi.encodePacked(...))`. `EtnaInbox.sol:628-640`. DATA-5.2-1.
- Statement is 15 static words under `TAIKO_ETNA_LAND_V1`, parent hashes taken at `p`, config hash from slot 252. `EtnaInbox.sol:555-582`. ENC-A-35.
- `verifyProof(0, statement, proof)` only. The contract does not inspect the verifier. `EtnaInbox.sol:277-279`. PROOF-6.2-1, PROOF-6.2-2. The verifier address is an immutable. `EtnaInbox.sol:84`.

Settlement writes checkpoint `(h, lastBlockHash)`, slot 257 with parent `c` (not `p`), generation, both hashes, then `SignalService.saveCheckpoint`, then `Landed(p, c, h)`. `EtnaInbox.sol:588-607`. LAND-6.1-9, STOR-B-9. `msg.sender` is not paid. COST-C-5.

U is an immutable in `[1, 262144]`, committed in the config hash, not overridable at runtime. `EtnaInbox.sol:162-165`, `EtnaInbox.sol:206-208`. BACKP-6.4-2, BACKP-6.4-9, ENC-A-36.

Tests: `test/layer1/etna/EtnaInboxLand.t.sol:49`, `test/layer1/etna/EtnaVectors.t.sol:37`, `test/layer1/etna/EtnaInboxRecover.t.sol:215` (landing after recovery must start at the generation start, and may overlap from that start).

### Topic 2 — Recovery and governance

Carrying rules: RECOV-8.3-1 through RECOV-8.3-19, RECOV-8-42, RECOV-8-47, RECOV-8-47a, RECOV-8-48, RECOV-8.4-3, RECOV-8.4-4, START-10.1-5a, START-10.1-5b, START-10.1-5c, COMM-4.3-18, STOR-B-15, STOR-B-15a.

`recover` is `onlyOwner` and `nonReentrant`, requires the start write, matches `c` and the nonce, and accepts `validUntil` inclusive. `EtnaInbox.sol:285-311`, `EtnaInbox.sol:507-522`. It increments the nonce, writes the five-word generation record from the live fallback-key hash and the implementation `maxAnchorAge`, and does not call out. `EtnaInbox.sol:299-307`. RECOV-8-47, RECOV-8.4-3. A record is written once: a later `setFallbackKeys` does not rewrite it. `EtnaInbox.sol:356-360` against `EtnaInbox.sol:691-693`. RECOV-8.4-4.

A nonzero `rules` must be `nextRules + 1` and becomes active immediately; `rules == 0` keeps the pending schedule; `stopTime` is cleared. `EtnaInbox.sol:527-540`. RECOV-8-47a. `recover` does not slash or forfeit. RECOV-8-42, RECOV-8.1-11.

`invalidateRecoveryNonce` is owner-only, requires initialization, matches the nonce, and increments it. `EtnaInbox.sol:370-379`. RECOV-8.3-9. It shares the reentrancy lock with `land` and `recover`. `EssentialContract.sol:75-80`. RECOV-8.3-19.

`scheduleRules` and `scheduleStop` match START-10.1-5a and START-10.1-5b, including the lock `earliest < rulesTime` / `stopTime`, promotion when due, `nextRules` or `nextRules + 1`, and cancel by `time == 0` or `rulesTime == 2^48 - 1`. `EtnaInbox.sol:313-353`. Lead time is the current generation's recorded `maxAnchorAge` after the start write, else the implementation value. `EtnaInbox.sol:689-693`. START-10.1-5c.

`setFallbackKeys` checks 1 to 128 decompressed keys in strictly ascending `ckPrefix ‖ ckX` order, replaces the array, and hashes `keccak256(abi.encode(ETNA_FALLBACK_KEYS_V1, keys))`. `EtnaInbox.sol:655-681`. COMM-4.3-18, ENC-A-36a. `setMinTotalStake` stores any `uint256`. `EtnaInbox.sol:363-367`. Both require initialization, are owner-only, ignore pause, and are nonpayable. That pause behaviour is a recorded choice in `contracts/layer1/etna/README.md`.

Slot 260 packing matches the event word: `activeRules | nextRules << 48 | rulesTime << 96 | stopTime << 144`. `EtnaInbox.sol:543-546`. STOR-B-15a, STOR-B-23.

Tests: `test/layer1/etna/EtnaInboxRecover.t.sol:41`, `test/layer1/etna/EtnaRecoveryAuthorization.t.sol:11`, `test/layer1/etna/EtnaInboxRulesSchedule.t.sol:27`, `test/layer1/etna/EtnaInboxFallbackKeys.t.sol:21`.

### Topic 3 — Startup and switch

Carrying rules: START-10-5, START-10-5a, START-10-5b, START-10-5c, LAND-6.1-8a, START-10-14, PARAM-11-12a. START-10-5d is `E`.

`init` sets only the owner. `activate` is `reinitializer(2)` and `onlyOwner`. `EtnaInbox.sol:197-225`. Config hash is `keccak256(abi.encode(ETNA_CONFIG_V1, l2ChainId, etnaStaking, U))`. `EtnaInbox.sol:206-210`. ENC-A-36, START-10-14.

New network (`unzenInbox == 0`): the same transaction writes generation 0 at height 0 and saves the block-0 checkpoint. Switching network: genesis hashes must be zero, and the start write is `setEtnaGenesis`. `EtnaInbox.sol:215-224`, `EtnaInbox.sol:644-651`.

`setEtnaGenesis` matches the reference in SPEC.md and LAND-6.1-8a: only `genesisSetter`, initialized, start unwritten, `S != 0`, `timestamp >= etnaForkTime`, cutoff nonzero and reached, `nextProposalId == lastFinalizedProposalId + 1`, checkpoint at `S` exists, tip hash nonzero, hash taken from that tip, state root left in the checkpoint. `EtnaInbox.sol:228-249`. The constructor sets `genesisSetter` only together with a nonzero Unzen Inbox and fork time. `EtnaInbox.sol:155-161`. PARAM-11-12a.

The start write is generation 0's five words, `lastCheckpoint = (S, hash)`, and the slot 257 record with parent `S`, generation 0, Comet hash 0. `EtnaInbox.sol:486-499`. START-10-5b. The start is "written" exactly when generation 0's `l1BlockNumber` is nonzero. `EtnaInbox.sol:697-699`.

Forwarding: `onlyFrom(unzenInbox)`, any height while the start is unwritten, revert after, checkpoint passed through unchanged. `EtnaInbox.sol:253-259`. START-10-5. Unzen `propose` reverts when `timestamp >= proposeCutoff` if the cutoff is nonzero. `Inbox.sol:275-276`. Unzen `prove` saves the end block, state root, and transition hash through `_signalService`, which the switch points at the EtnaInbox. `Inbox.sol:371-376`. The save is before proof verification in source order; a later revert rolls it back with the transaction.

Tests: `test/layer1/etna/EtnaInboxGenesis.t.sol:31`, `test/layer1/etna/EtnaInboxSwitch.t.sol:22`. The switch suite uses `MockUnzenInbox`; the cutoff and checkpoint call were also read in `Inbox.sol`.

### Topic 4 — Staking lifecycle

Carrying rules: STAKE-4.1-1 through STAKE-4.1-30, STAKE-4.1-37, STAKE-4.1-37a, STAKE-4.1-40, STAKE-4.1-40a, STAKE-4.1-40b, ENC-A-47 through ENC-A-50, PARAM-11-6c, PARAM-11-7, PARAM-11-11b.

`register` requires `amount >= minStake`, a 33-byte compressed key, and a PoP over the EIP-712 `Register(address owner)` digest bound to this chain and this contract. `EtnaStaking.sol:191-210`, `EtnaStaking.sol:408-414`, `LibEtnaKeys.sol:38-92`. Bond ids count from 0. The key mapping stores `bondId + 1` and is never cleared. `EtnaStaking.sol:450-471`. STAKE-4.1-4, STAKE-4.1-13a. The new bond takes the lowest empty seat in the same call, or the call reverts and pulls no tokens. `EtnaStaking.sol:479-499`. STAKE-4.1-14a. While `registrar` is nonzero, an unallowed key cannot take a seat. `EtnaStaking.sol:488`. STAKE-4.1-40b.

`topUp` is owner-only, rejects an exit and a zero amount, adds to `effStake` (overflow reverts), and seats a seatless bond that reaches `minStake`. `EtnaStaking.sol:213-226`. STAKE-4.1-15, STAKE-4.1-16.

`requestExit` sets `exitHeight` to `block.number` and releases the seat. `EtnaStaking.sol:229-237`. STAKE-4.1-23. `withdraw` pays the owner when `balance > 0` after `exitHeight + withdrawalDelay` blocks, and lets anyone clear a zero balance. `EtnaStaking.sol:240-258`. STAKE-4.1-27. Withdrawal clears owner and `effStake` and keeps the key registration. STAKE-4.1-28.

`setMinStake` is owner-only, requires `value >= vpUnit`, and releases seats below the new value in ascending seat order without setting an exit. `EtnaStaking.sol:576-591`. STAKE-4.1-40a. A lower value gives no bond a seat. `setKeyAllowed` is registrar-only and moves no seat. `EtnaStaking.sol:331-335`.

Decompress rejects a bad prefix, `X >= p`, a failed modexp, and a Y that does not square back to `X^3 + 7`. `LibEtnaKeys.sol:53-67`. ENC-A-48. Signatures require `V in {0,1}`, `0 < R < n`, `0 < S <= n/2`. `LibEtnaKeys.sol:99-113`.

Constructor bounds match PARAM-11-7, PARAM-11-11, and START-10-12: `nMax` in `[1, 128]`, `vpUnit >= 867361738`, miss limits, `slashBountyBps < 10000`, `forfeitBps` in `(0, 10000]`, nonzero token, inbox, slash sink, L1 chain id, and withdrawal delay. `EtnaStaking.sol:145-176`.

Tests: `test/layer2/etna/EtnaStakingRegister.t.sol:31`, `test/layer2/etna/EtnaStakingConstructor.t.sol:14`, `test/shared/etna/LibEtnaKeys.t.sol:53`, `test/layer2/etna/EtnaStakingSetMinStake.t.sol` (raise releases, a lower value seats nobody).

### Topic 5 — Block start and committee

Carrying rules: STAKE-4.2-4, STAKE-4.2-5, STAKE-4.2-6, STAKE-4.2-6a, STAKE-4.2-7, STAKE-4.2-7a, STAKE-4.2-8, CONS-3.2-13, ENC-A-10d, STOR-B-21, STOR-B-21b, PARAM-11-7d.

Only `0xfffffffffffffffffffffffffffffffffffffffe` may call `onBlockStart`. `EtnaStaking.sol:338-339`. STAKE-4.2-4. Selector `onBlockStart(uint48,uint128)` is `0xea987592`, checked with `cast sig`. ENC-A-10d.

Order: store generation, count misses, penalize and release, write `snapshotHeight`, full store if due, then one transfer of the summed penalties. `EtnaStaking.sol:338-352`. A failing transfer reverts the call. That is a recorded choice in the contracts README, and it matches "any failure reverts" for the call. A revert leaves the previous snapshot, so COMM-4.3-3a hands the block to the fallback set. That outcome is specified, not a defect.

Miss counts: occupied seats with bit 1 increment; every other seat in the rebuilt word goes to 0, which is the reset for a 0 bit. Empty seats are already 0 because release deletes the count. Bits outside `occupied` are masked off, so bits at or above `nMax` change nothing. `EtnaStaking.sol:346`, `EtnaStaking.sol:526-544`. STAKE-4.2-5.

Penalty is `ceil(effStake * missSlashBps / 10000)` when the count is a positive multiple of `missLimit` (a missed seat's count is at least 1 after the increment). Release follows in the same seat if the count is at least `missReleaseLimit` or the stake falls below `minStake`. No exit is set. `EtnaStaking.sol:550-574`. STAKE-4.2-6, STAKE-4.2-6a.

Full store is due on the first call, on a generation change, or when `floor(H / 128)` advances. `EtnaStaking.sol:341-343`, `EtnaStaking.sol:595-612`. STAKE-4.2-7a, PARAM-11-7d. Records are two words: `ckX`, then `ckPrefix` in the low 8 bits and `power` in the next 64. Empty seats, including every seat at or above `nMax`, are deleted. STOR-B-21, STOR-B-21a.

ERC-7201 base T is `0x5cfa9ae4fa3ccb6db5189dbaff84335bb566ebd2f7442638272a1d81ccb19e00`. `EtnaStaking.sol:77-78`. That is `cast index-erc7201 taiko.etna.staking` and the formula in `rules/vectors/B.md` (hash of `taiko.etna.staking`, not `erc7201:taiko.etna.staking`). Key-to-seat is `keccak256(abi.encode(ckAddr, T + 2))`, `holdsSeat` in the low 8 bits and `seat` in the next 8. `SeatRef` at `EtnaStaking.sol:25-29`. STOR-B-21, STOR-B-23.

Only `onBlockStart` writes T, T+1, and the snapshot records. Transactions do not. Pinned by `test/layer2/etna/EtnaStakingLayout.t.sol:11`. STOR-B-21b.

Tests: `test/layer2/etna/EtnaStakingOnBlockStart.t.sol:36` (including ceil penalty at `test_onBlockStart_PenalizesAtMissLimitWithCeil`), `test/layer2/etna/EtnaStakingLayout.t.sol:11`, `test/layer2/etna/EtnaStakingVectors.t.sol`.

### Topic 6 — Slashing and forfeiture

Carrying rules: STAKE-4.1-31 through STAKE-4.1-35, FORF-4.4-1 through FORF-4.4-21, SYNC-9.1-7, SYNC-9.1-10, RECOV-8-42, RECOV-8.1-11, RECOV-8.3-15, COMM-4.3-8c, ENC-A-43 through ENC-A-46.

`slashDoubleSign` is permissionless. Both votes must be type 1 or 2, same height and round, different block ids, generation `<= lastGeneration`. `EtnaStaking.sol:261-296`, `LibCometVote.sol:59-68`. STAKE-4.1-32, SYNC-9.1-10. Chain id is recomputed from the staking contract's L1 chain id, this chain, the Inbox immutable, and the supplied generation. `EtnaStaking.sol:628-648`, `LibCometVote.sol:36-55`. CONS-3.1-4, STAKE-4.1-33. Committee membership is not required. STAKE-4.1-35, COMM-4.3-8c.

On success the whole `effStake` is taken, exit moves no later than this block, the seat is released, the caller receives `floor(slashed * slashBountyBps / 10000)`, and the rest goes to `slashSink`. State is updated before the transfers. `EtnaStaking.sol:283-295`. STAKE-4.1-34. A second slash finds a zero balance and reverts.

Sign bytes are the length-prefixed canonical vote: type, little-endian height and round, block id omitted for nil, timestamp always present, chain id always present, zero numeric fields omitted, a present 32-byte hash kept even if it is all zeros. `LibCometVote.sol:98-207`. ENC-A-43, ENC-A-44, ENC-A-45. `ecrecover` uses `V + 27` and low-s. ENC-A-46.

`forfeit` is owner-only. One flag per bond, `validUntil` against L2 `block.timestamp`, `ceil` penalty, flag and exit set before the transfer, seat released, no bounty. `EtnaStaking.sol:299-323`. FORF-4.4-4, FORF-4.4-7, FORF-4.4-11, FORF-4.4-19. A zero balance or a second forfeit reverts, so a prior full slash blocks forfeiture without blocking withdrawal of a zero balance. FORF-4.4-15. The flag is independent of the Inbox recovery nonce. RECOV-8.3-15.

Tests: `test/layer2/etna/EtnaStakingSlash.t.sol:57`, `test/layer2/etna/EtnaStakingForfeit.t.sol:44`, `test/layer2/etna/LibCometVote.t.sol:39`.

### Topic 7 — Anchorless SignalService

Carrying rules: COMP-2-7, CONS-3.2-6, LAND-6.1-9, PROOF-6.2-7, START-10-5 (the L1 forwarder and the L2 cutoff).

`saveCheckpoint` accepts only `_authorizedSyncer`, rejects a zero state root, then `_storeCheckpoint`. `SignalService.sol:178-184`. On L2 (`usesBeaconRoots`), a failed EIP-4788 read or a nonzero root reverts `SS_CHECKPOINTS_CLOSED`. `EtnaSignalService.sol:60-67`. A zero root is the pre-Etna case the prose describes. On L1 the beacon check is skipped, so the store never closes. ANCHORLESS.md section 4, "With `usesBeaconRoots` false".

The write stores only `stateRoot` and leaves the block-hash word. `getCheckpoint` returns `blockHash: 0` whenever the state root is nonzero, including a legacy record. `EtnaSignalService.sol:70-79`. `CheckpointSaved` still emits the caller-supplied hash. `SignalService.sol:183`.

`_getStateRoot` reads a checkpoint when `blockId <= uint48.max`, then EIP-4788 if that root is zero and `usesBeaconRoots` is set, and reverts `SS_CHECKPOINT_NOT_FOUND` if both are zero. `EtnaSignalService.sol:82-90`. A checkpoint answers first. CONS-3.2-6 is the header field the EL writes; the contract reads that contract at `0x000F3df6D732807Ef1319fB7B8bB8522d0Beac02`.

Empty proofs revert `SS_EMPTY_PROOF` before the base cache can answer. `EtnaSignalService.sol:94-106`. `proveSignalReceived` verifies and returns 0, under `whenNotPaused`, and writes no cache. `EtnaSignalService.sol:44-57`. `verifySignalReceived` keeps `whenNotPaused`. PROOF-6.2-7: a withdrawal proof is checked against the checkpoint `land` saved; there is no extra root in the Inbox.

VERSION stays 1. `SignalService.sol:52`. L1 Unzen roots in that namespace stay readable. The fork-router gap and the Pacaya slots are unchanged. `SignalService_Layout.sol`.

Tests: `test/shared/signal/SignalService.t.sol:307` (`test_saveCheckpoint_EtnaStoresOnlyRootAndEmitsSuppliedHash`), `:334` (L2 writes only on a successful zero beacon read), `:358` (full `uint64` timestamp, no cache), `:385` (empty proof and a stale cache rejected), `:454` (pause blocks prove and verify).

ANCHORLESS.md statements that bind these contracts, cited as section plus the opening words. All 31 were checked against the code above.

1. Section 3, "There is no new system call into the `SignalService`".
2. Section 4, "L1 and L2 use the same".
3. Section 4, "Each stores only the counterpart".
4. Section 4, "Both expose `getStateRoot(uint64)`".
5. Section 4, "The `SignalService` resolves every root itself".
6. Section 4, "One immutable flag, `usesBeaconRoots`".
7. Section 4, "the contract then accepts a checkpoint only in a block whose own EIP-4788 root is zero".
8. Section 4, "It reads the boundary from the block".
9. Section 4 table, "`_authorizedSyncer`" / EtnaInbox on L1.
10. Section 4 table, "`usesBeaconRoots`" false on L1 and true on L2.
11. Section 4, "With `usesBeaconRoots` false".
12. Section 4, "With it true, as on L2, the store closes".
13. Section 4, "A failed read rejects as well".
14. Section 4, "stores only the counterpart chain's state root" together with the nonzero-root reject in `SignalService.saveCheckpoint`.
15. Section 4, "The record retains its old block-hash word".
16. Section 4, "A nonzero stateRoot marks an existing record".
17. Section 4, "`getCheckpoint` returns zero in its hash field".
18. Section 4, "`CheckpointSaved` still emits the caller-supplied hash".
19. Section 4, "It rejects an empty proof".
20. Section 4, "`proveSignalReceived` verifies exactly like".
21. Section 4, "writes nothing when it accepts one".
22. Section 4, "the shared implementation accepts checkpoints only from `_authorizedSyncer`".
23. Section 4, "L1 keeps `VERSION = 1`".
24. Section 4, "The `uint48` bound belongs only to the checkpoint lookup".
25. Section 4, "A checkpoint answers first".
26. Section 4, "An id with no checkpoint and no live EIP-4788 entry".
27. Section 4, "Its `blockId` is the remote block number".
28. Section 4, "`rootHash` must equal the resolved root".
29. Section 4, "No received-signal cache".
30. Section 8, "the L2 `SignalService` rejects every `saveCheckpoint` in an Etna block".
31. Section 8, "The checkpoints the upgraded L2 `SignalService` saved before the fork stay".

Section 10 repeats 13, 28, and 30. Those repeats are not a second count.

### Shared — storage, encodings, access

Appendix B slots 251-260 match `EtnaInbox_Layout.sol:21-30`. Generation records are five words from the Solidity mapping base. Landing records are three. Rules schedule and the checkpoint height/hash occupy the slots the anchor witness reads (251, 253, 254, 255, 256, 260). STOR-B-2, STOR-B-3, STOR-B-5, STOR-B-9, STOR-B-13, STOR-B-15, STOR-B-15a.

Fallback keys are a dynamic array at slot 261, which Appendix B calls "other Inbox storage" and does not number. The contracts README records slot 261. Nodes are told not to read it as storage. Not a defect.

Every external Inbox function is nonpayable, and there is no `receive` or `fallback`. LAND-6.1-1a. Test: `test_inbox_rejectsEther` in `EtnaInboxGenesis.t.sol`. Direct calls to the implementation revert because `EssentialContract`'s constructor disables initializers. `EssentialContract.sol:141-143`. Test: `test_activate_RevertWhen_ImplementationIsCalledDirectly`.

`_authorizeUpgrade` is `onlyOwner`. `EssentialContract.sol:207`. An upgrade the DAO performs is inside the trust model. MODEL-1-1's upgrade sentence.

## 6. Track A findings

None. No contract issue confirmed.

## 7. Track B questions

### B-01: Appendix B never states the slot formula for the Inbox landing and generation mappings

- Kind: gap
- Text: STOR-B-9, "257 | landing mapping, lastHeight → three words". STOR-B-13, "258 | Fixed generation mapping" and "store five consecutive words from the mapping base keyed by generation". STOR-B-21, by contrast, states the staking formula: "the key-to-seat mapping at T + 2, whose element for a `ckAddr` is at `keccak256(abi.encode(ckAddr, T + 2))`".
- Scenario: A node holds a finalized landing at height 6 and must read its slot 257 record (SYNC-9-5). It treats "mapping" as an array and reads `keccak256(257) + 6 * 3`. The Inbox wrote the record at `keccak256(abi.encode(uint256(6), uint256(257)))`, the Solidity mapping slot. The node sees a zero `elHash`, treats the parent as missing, and will not trust a chain whose record is present. The other reading, using the staking formula with the height as a bare address-width key, also misses the slot.
- Why it matters: Nodes and guests must read these records for trust, recovery, and proofs (STOR-B-16, RECOV-8.4-3, PROOF-6.2-46). Two layouts that both fit the words "mapping" and "five consecutive words from the mapping base" do not see the same record. A wrong layout fails closed rather than accepting a forged checkpoint, so this is not a theft path. It is still a contract state the rule names and does not locate.
- Code today: `EtnaInbox` stores `_landings` and `_generations` as Solidity mappings at slots 257 and 258. `EtnaInbox.sol:132-135`, `EtnaInbox_Layout.sol:26-27`. A write at height `h` occupies three words from `keccak256(abi.encode(h, 257))`. The shared vectors in `testdata/etna_vectors/generate.py` (`mapping_slots`, `cast index`) use that formula. Those vectors are not normative. SPEC.md governs, and it does not state the formula.
- Would close it: State the element base as `keccak256(abi.encode(uint256(key), uint256(slot)))` and the value width, as STOR-B-21 does for the key-to-seat mapping.
- Existing question: Q-B-1
- Raised by: grok-4.7 (dantaik)

## 8. Investigated and dismissed

- `setEtnaGenesis` does not check that `S` is the Unzen tip height. LAND-6.1-8a: "The multisig is trusted only to supply the height of the finalized hash." A wrong `S` halts Etna. Not a finding under the trust model.
- `land` does not reject a zero `lastBlockHash`. The LAND-6.1-10 reference does not either. The statement binds the hash, and a sound verifier is an assumption of section 1. A zero `lastStateRoot` reverts in `SignalService.saveCheckpoint` (`SS_INVALID_CHECKPOINT`).
- `EtnaSignalService._storeCheckpoint` overwrites `stateRoot` for an existing height. After the start write, `land` only saves `h > c`, and forwarding is closed. Before the start write, only the Unzen Inbox can forward, and a later revert in `prove` rolls the save back. No unprivileged caller can replace a checkpoint.
- L2 checkpoint-versus-timestamp collision: a stored checkpoint answers before EIP-4788 (ANCHORLESS.md section 4, "A checkpoint answers first"). Pre-Etna checkpoint heights are L1 block numbers. Etna proof ids on L2 are timestamps. The preference is specified.
- `onBlockStart` trusts `missBitmap` and does not require a monotonic generation. STAKE-4.2-4 says the EL passes both from `extraData`. CONS-3.4-7a and CONS-3.4-4 are node checks. A revert selects the fallback set, which CONS-3.2-13 specifies.
- Miss-count rebuild zeros seats that did not miss. STAKE-4.2-5 requires that reset. A count of 0 is not penalized: only occupied seats that missed are visited, and their count was just incremented.
- Taking a seat does not write `missCounts[seat] = 0`. Release already deletes it (`EtnaStaking.sol:518`), and an unused seat is zero. The observable state matches STAKE-4.1-13b.
- Anyone may `withdraw` a zero balance. STAKE-4.1-27 says so.
- `slashDoubleSign` does not prove committee membership. STAKE-4.1-35 says membership need not be proven.
- `forfeit` rounds up, and a 1-unit bond can lose its whole balance at a small `forfeitBps`. FORF-4.4-7 specifies `ceil`. The same rounding is specified for miss penalties (STAKE-4.2-6).
- Pause does not wrap `land`, `recover`, `scheduleRules`, `setFallbackKeys`, or staking calls. MODEL-1-3 says pause does not affect `land`. Containment is pausing `SignalService` and the Bridge (RECOV-8-25); `verifySignalReceived` and `proveSignalReceived` are `whenNotPaused`. The contracts README records that the two Inbox setters ignore pause. No rule requires the other calls to stop when the Inbox is paused.
- `EtnaStaking` ERC-7201 constant versus the annotation `@custom:storage-location erc7201:taiko.etna.staking`. Hashing `erc7201:taiko.etna.staking` yields a different slot (`0xead4…4200`). The code, `cast index-erc7201 taiko.etna.staking`, `rules/vectors/B.md` row 20.a, and the genesis builder all hash `taiko.etna.staking` and agree on `0x5cfa…9e00`. Readers who follow the shared vector hit the slots the contract writes.
- `proveSignalReceived` is not `view`. It writes nothing and returns 0, as ANCHORLESS.md section 4 requires. The compiler warning is not a behavioural deviation.
- Direct initialization of an implementation. `EssentialContract`'s constructor calls `_disableInitializers`. The genesis tests reject a direct `init` and `activate`.
- `maxAnchorAge` of 1152 is accepted by the constructor. PARAM-11-5 calls that check a sanity floor and says a value without the 64-block addition is still valid.
- Generation-record `l1BlockNumber` is a full `uint256`, not a truncated `uint48`. STOR-B-13 requires a `uint256` word. L1 block numbers are far below 2^48 in any case.
- Fee-on-transfer tokens and a reverting `slashSink`. `token` and `slashSink` are immutables set at deployment to the bridged TAIKO token and a sink the DAO chooses (STAKE-4.1-37a). A failing penalty transfer reverts `onBlockStart` and selects the fallback set, which is the specified response to a failed call.
- Inbox `saveCheckpoint` has no `nonReentrant`. The only caller is the Unzen Inbox, whose `prove` already holds its own lock, and the callee is the SignalService, which does not call back into the Inbox. `land` and `recover` share one lock. RECOV-8.3-19.
- Verifier-failure rollback is absent. RECOV-8-26 says it ships with the Inbox upgrade that replaces the verifier. The slots it names (253/254 and 259) exist and are not reused.
