# Etna contract audit report

## 1. Summary

- AUDITOR_ID: `claude-fable-5-2`
- OPERATOR: `dantaik`
- Date: 2026-12-28 (UTC)
- REPO: https://github.com/taikoxyz/taiko-mono
- SHA: `15158315ed5e48bf942ea5f18c4f702fe68eb383`
- Tool versions: forge 1.4.2 and cast 1.4.2 (commit `828441d243f552f82c5a89bdc818e52bdd57b26b`, built 2025-10-18; the version `packages/protocol/.tool-versions` pins); solc 0.8.30 with EVM version `osaka` (`foundry.toml`); node v22.24.0; pnpm 12.21.0 (the `packageManager` field); Python 3.13.18; git 2.43.0.

**Verdict:** No contract issue confirmed. Track A findings: 0 Critical, 0 High, 0 Medium, 0 Low. Track B questions: 3.

The verdict rests on a line-by-line trace of all 237 applicable rules and 41 ANCHORLESS.md statements against the code at SHA (sections 4 and 5), on the repository's own tests, and on three tests of my own in `REPORT_DIR/poc/`. What limits it is listed at the end of section 4; the most important limit is that the 40,000,000-gas bound of the block-start call (STAKE-4.2-8) could be measured only under the Osaka gas schedule.

## 2. Scope

Contracts reviewed at SHA, all relative to `packages/protocol`:

| File | Reviewed |
| --- | --- |
| `contracts/layer1/etna/impl/EtnaInbox.sol` | in full, line by line |
| `contracts/layer1/etna/iface/IEtnaInbox.sol` | in full (structs, events, ABI) |
| `contracts/layer1/etna/impl/EtnaInbox_Layout.sol` | against `forge inspect EtnaInbox storage-layout` and Appendix B |
| `contracts/layer2/etna/EtnaStaking.sol` | in full, line by line |
| `contracts/layer2/etna/iface/IEtnaStaking.sol` | in full |
| `contracts/layer2/etna/EtnaStaking_Layout.sol` | against `forge inspect EtnaStaking storage-layout`; the ERC-7201 struct against Appendix B |
| `contracts/layer2/etna/libs/LibCometVote.sol` | in full |
| `contracts/shared/etna/LibEtnaKeys.sol` | in full |
| `contracts/shared/signal/EtnaSignalService.sol` | in full |
| `contracts/shared/signal/SignalService.sol`, `ISignalService.sol`, `ICheckpointStore.sol`, `SignalService_Layout.sol` | in full, as the base of `EtnaSignalService` |
| `contracts/layer1/core/impl/Inbox.sol`, `contracts/layer1/core/iface/IInbox.sol` | handoff side only: the `proposeCutoff` immutable (`Inbox.sol:124,177`), the cutoff check in `propose` (`:276`), the checkpoint `prove` saves (`:371-377`) with its range rule (`:795-819`), `getCoreState` and `IInbox.CoreState` |

Differences from section 2 of the prompt:

1. `git grep -il etna -- contracts`, run right after checkout, lists 13 files: twelve of the files above and `contracts/layer1/etna/README.md`, which is source 5 and not a contract. `SignalService.sol`, `SignalService_Layout.sol` and `Inbox.sol` do not contain the word; they are in scope through the prompt's list and through imports, and were reviewed.
2. After `pnpm install` the same command lists 11 files. The repository's root `postinstall` script (`scripts/setup-local-ignores.sh`) sets git's skip-worktree bit on every `*_Layout.sol` file, and `git grep` then skips them. `git grep --cached -il etna -- contracts` still lists the 13.
3. `contracts/shared/signal/` holds no layout file for `EtnaSignalService`. It holds `SignalService_Layout.sol`, which `SignalService.sol` imports, and `SignalServiceForkRouter_Layout.sol`, which no in-scope file imports and which I did not review. I compared `forge inspect EtnaSignalService storage-layout` with ANCHORLESS.md section 4 instead.
4. Imports followed and read for how the Etna contracts use them, not audited in themselves: `contracts/shared/common/EssentialContract.sol`, `contracts/layer1/verifiers/IProofVerifier.sol`, `contracts/shared/libs/LibTrieProof.sol`, OpenZeppelin 4.9.6 (`UUPSUpgradeable`, `Ownable2StepUpgradeable`, `IERC20`, `SafeERC20`, `Math`, `SafeCast`) and solady 0.1.26 (`LibBit`, `Base64`). I also read `contracts/layer1/verifiers/compose/ComposeVerifier.sol` and `ZkRequiredVerifier.sol` to see what a real `verifyProof` requires.
5. Initial state: `script/layer1/etna/DeployEtnaDevnet.s.sol`, `script/layer2/build_etna_genesis.py`, and `test/genesis/generate/etna.ts`, which produces the predeploys the builder installs (it writes the staking proxy's `_initialized`, owner and `minStake`, and patches the implementation's immutables).
6. Out of scope as the prompt says: the two switch proposals, their guards and helpers, readiness evidence, scheduling, `PROPOSAL_LEAD`, postponement, the proposal checks in START-10-5d and rollout rehearsals. Rules that bind nodes, the EL, the CometBFT application, guests, provers, operators or the DAO's process have disposition `X` in `applicability.csv`.

## 3. Commands and results

All commands ran from `packages/protocol` unless a path says otherwise. The baseline ran before any audit file existed.

### Baseline

| # | Command | Exit | Passed | Failed |
| --- | --- | --- | --- | --- |
| 1 | `git init taiko-mono && cd taiko-mono && git remote add origin https://github.com/taikoxyz/taiko-mono && git fetch --depth 1 origin 15158315ed5e48bf942ea5f18c4f702fe68eb383 && git checkout --detach FETCH_HEAD` | 0 | | |
| 2 | `git rev-parse HEAD` (prints `15158315ed5e48bf942ea5f18c4f702fe68eb383`) | 0 | | |
| 3 | `pnpm install` at the repository root, pnpm 12.21.0 | 0 | | |
| 4 | `FOUNDRY_PROFILE=layer1 forge test --match-path 'test/layer1/etna/**/*.t.sol'` | 0 | 135 (13 suites) | 0 |
| 5 | `FOUNDRY_PROFILE=layer2 forge test --match-path 'test/layer2/etna/**/*.t.sol'` | 0 | 170 (31 suites) | 0 |
| 6 | `FOUNDRY_PROFILE=layer2 forge test --match-path 'test/layer2/core/EtnaGenesis.t.sol'` | 0 | 2 | 0 |
| 7 | `FOUNDRY_PROFILE=shared forge test --match-path 'test/shared/etna/**/*.t.sol'` | 0 | 21 | 0 |
| 8 | `FOUNDRY_PROFILE=shared forge test --match-path 'test/shared/signal/**/*.t.sol'` | 0 | 32 | 0 |
| 9 | `python3 docs/etna/rules/tools/check.py` (prints `ALL CHECKS PASSED`: markers 589; index 589 live, 164 retired; assets; links and tables; the purity check is skipped without `--base`) | 0 | | |

My count of INDEX.md agrees with the prompt: 544 `rule`, 35 `limitation`, 10 `assumption`, 164 `retired`.

### Further commands

| # | Command | Exit | Result |
| --- | --- | --- | --- |
| 10 | `git grep -il etna -- contracts` (before step 3); `git grep --cached -il etna -- contracts` (after it) | 0 | 13 files each; see section 2 |
| 11 | `FOUNDRY_PROFILE=layer1 forge inspect EtnaInbox storage-layout` | 0 | slots 251 to 261 and `__gap[39]` from 262, as Appendix B and `EtnaInbox_Layout.sol` give them |
| 12 | `FOUNDRY_PROFILE=layer2 forge inspect EtnaStaking storage-layout` | 0 | only the inherited slots 0 to 250; the staking state is in the ERC-7201 namespace |
| 13 | `FOUNDRY_PROFILE=shared forge inspect EtnaSignalService storage-layout` | 0 | slots 251 and 252 retired, 253 `_receivedSignals`, 254 `_checkpoints`, then `__gap[46]`: no slot added to `SignalService` |
| 14 | `cast index-erc7201 taiko.etna.staking` | 0 | `0x5cfa9ae4fa3ccb6db5189dbaff84335bb566ebd2f7442638272a1d81ccb19e00`, equal to `EtnaStaking.sol:77-78` and STOR-B-21 |
| 15 | `cast sig 'onBlockStart(uint48,uint128)'`; `cast sig 'land((uint256,uint256,bytes32,bytes32,bytes32,uint256),bytes32[],bytes)'`; `cast sig 'recover(uint256,uint256,uint256,uint48)'` | 0 | `0xea987592` (ENC-A-10d), `0x8c825a70`, `0x59251317` |
| 16 | `cast keccak` of `FallbackKeysUpdated(bytes32,(uint8,bytes32)[])`, `MinTotalStakeUpdated(uint256)`, `KeyAllowedSet(address,bool)`, `MinStakeUpdated(uint256)` | 0 | `0xad67b35e…f88c`, `0xfd570c3c…25a1`, `0xb00349a2…e671`, `0x47ab46f2…39ef`, the topics Appendix A prints |
| 17 | `FOUNDRY_PROFILE=layer1 forge test --match-path 'test/layer1/etna/audit/*.t.sol'` | 0 | 3 passed, 0 failed (`EtnaHandoffRealUnzen.t.sol` 1, `EtnaInboxDirtyCalldata.t.sol` 2) |
| 18 | `FOUNDRY_PROFILE=layer2 FOUNDRY_BLOCK_GAS_LIMIT=100000000000 forge test --match-path 'test/layer2/etna/audit/*.t.sol'` | 0 | 1 passed, 0 failed (`EtnaStakingModelDiff.t.sol`, 201 fuzz runs, 41 s) |
| 19 | the same with `FOUNDRY_FUZZ_RUNS=2000` | 0 | 1 passed, 0 failed (2,001 fuzz runs, 468 s) |
| 20 | `FOUNDRY_PROFILE=layer2 FOUNDRY_HARDFORK=amsterdam forge test --match-path 'test/layer2/etna/EtnaStakingGas.t.sol'` | 0 | 23 passed, 0 failed, but not under Amsterdam rules: see the first limit in section 4 |
| 21 | `git status --porcelain` at the repository root, at the end | 0 | only `?? packages/protocol/test/layer1/etna/audit/` and `?? packages/protocol/test/layer2/etna/audit/` |
| 22 | `git hash-object` of each of the 29 skip-worktree files compared with its index entry, at the end | 0 | no file differs |

Command 18 needs the `FOUNDRY_BLOCK_GAS_LIMIT` override because one fuzz run of that test makes 91 staking operations, compares the contract with the model after each, and uses about 135,000,000 gas, more than the profile's 80,000,000 block gas limit. The override is an environment variable; no tracked file changed.

The three test files of commands 17 to 19 are in `REPORT_DIR/poc/` under their repository paths: `poc/test/layer1/etna/audit/EtnaHandoffRealUnzen.t.sol`, `poc/test/layer1/etna/audit/EtnaInboxDirtyCalldata.t.sol` and `poc/test/layer2/etna/audit/EtnaStakingModelDiff.t.sol`. To run them, copy `poc/test` over `packages/protocol/test` at SHA. All three pass: they are evidence for sections 4 and 5, not proofs of a finding.

### Blockers

None. Every baseline command exited 0.

### Deviations and side effects

- **Checkout.** I fetched exactly the commit at SHA (`git fetch --depth 1`) instead of cloning the whole history, so the checkout holds no commit after SHA. `git rev-parse HEAD` printed SHA.
- **Tools.** The container had no Foundry. I installed the release that `.tool-versions` pins (1.4.2) from the foundry-rs release page, and pnpm 12.21.0 with `npm install --prefix <scratch dir> pnpm@12.21.0`.
- **`pnpm install` changed git state.** Its root `postinstall` script set the skip-worktree bit on 29 tracked files (`gas-reports/`, `layout/` and every `*_Layout.sol`, among them `EtnaInbox_Layout.sol` and `EtnaStaking_Layout.sol`), and lefthook installed a pre-commit hook in `.git/hooks`. `git status` does not report changes to skip-worktree files, so I compared all 29 with the index by hash after the install and again at the end (command 22). None differs.
- **Tracked gas snapshots.** The repository's gas tests rewrite `snapshots/*.json`, which are tracked, on every run. After all runs their content equals the committed content (`git status --porcelain` is clean for them), so nothing had to be restored and the gas figures I quote are the committed ones.
- **Ignored files.** The builds wrote `out/` and `cache/`, and `test/layer2/core/EtnaGenesis.t.sol` wrote two `deployments/etna-test-*-genesis.json` files. All are ignored by the repository's `.gitignore`; I left them.
- **No tracked file was edited and no `git checkout -- <path>` was needed.** The only files I added are the three test files under `test/layer1/etna/audit/` and `test/layer2/etna/audit/`, copied to `REPORT_DIR/poc/`.
- **Repository text.** No file asked for an action outside this prompt that I then took. Two things are worth naming. `docs/etna/AGENTS.md` and `docs/etna/rules/README.md` tell contributors to record open questions in `docs/etna/rules/review/<section>.md` with a `Raised by:` line; the prompt forbids edits to tracked files and asks for the questions in this report, so I recorded them only here (section 7). The repository's install hooks ran as part of `pnpm install`, which the prompt asks for; their effects are described above.
- **Independence.** I did not read other auditors' reports, Project #23, the repository's issues or pull requests, or any commit after SHA. I read `docs/etna/rules/review/*.md` only at step 6, after the review and after the Track B items were drafted.
- **Network.** No transaction was submitted anywhere. All execution was local `forge`.

## 4. Coverage

A rule counts in every topic it touches and once in the overall row. All 544 `rule` rows of INDEX.md have a disposition in `applicability.csv`: 237 `C`, 307 `X`, 0 `E`.

| Topic | Applicable rules (`C`) | Reviewed rules | ANCHORLESS.md statements | Reviewed statements |
| --- | --- | --- | --- | --- |
| 1 Landing and settlement | 53 | 53 | | |
| 2 Recovery and governance | 57 | 57 | | |
| 3 Startup and switch | 28 | 28 | | |
| 4 Staking lifecycle | 54 | 54 | | |
| 5 Block start and committee | 34 | 34 | | |
| 6 Slashing and forfeiture | 60 | 60 | | |
| 7 Anchorless SignalService | 7 | 7 | 41 | 41 |
| shared | 20 | 20 | | |
| **Overall** | **237** | **237** | **41** | **41** |

No rule has disposition `E`. The excluded material of section 2 of the prompt sits in one rule, START-10-5d, which also has a clause that binds a contract in scope (the Unzen Inbox's cutoff, `proposeCutoff()` and `prove` saving through the Etna Inbox). That rule is `C` for the clause, and its note in `applicability.csv` names the excluded part. Rules about the DAO's process outside the switch proposals are `X`.

The 41 ANCHORLESS.md statements are listed one by one in section 5, topic 7.

"Reviewed" means that I traced the code that implements the rule or clause, checked the rule's accept and reject vectors against that code where the rule has vectors, and located a test that exercises it.

### What limits a conclusion

1. **Gas bound of the block-start call (STAKE-4.2-8, CONS-3.2-13).** SPEC.md applies Amsterdam rules and EIP-8037 to Etna blocks (CONS-3.1-11, CONS-3.1-16) and says of the call that "Execution and state charges share this gas." The pinned Foundry runs the Osaka schedule only. Under Osaka the repository's worst case (`test/layer2/etna/EtnaStakingGas.t.sol:124`: 128 occupied seats, every bit set, every bond penalized, first full store) costs 7,769,731 gas of the 40,000,000 frame. That test relaxes its own bound from 8,000,000 to 33,000,000 when the environment variable `FOUNDRY_HARDFORK` is `amsterdam` (`EtnaStakingGas.t.sol:63-65`); with the pinned forge the variable changes only that threshold and not the EVM rules (command 20), so I could not reproduce an Amsterdam measurement. The worst case creates about 270 storage slots (256 record words, 8 miss-count words, the snapshot total and the slash sink's balance among them), so the bound holds as long as creating one slot costs less than roughly 140,000 gas under the L2's EIP-8037 parameters. I did not verify that parameter. STAKE-4.2-8 is marked reviewed on the Osaka evidence and the code's bounded loops (`EtnaStaking.sol:533-543`, `:557-573`, `:599-610`).
2. **Real proof verifiers.** `land` was reviewed against the `IProofVerifier` interface. The repository's tests use `MockLandProofVerifier`, and my handoff test uses a verifier that accepts every proof. I read `ComposeVerifier.sol` and `ZkRequiredVerifier.sol` (exactly two sub-proofs, at least one of them ZK) but did not exercise SGX, RISC0 or SP1 verifiers, and the guests' side of each PROOF rule is `X`.
3. **The L2 SignalService before Etna.** ANCHORLESS.md section 8 says the L2 `SignalService` deployed before Etna "uses flat mappings". That implementation is not in the repository at SHA, so I checked the upgrade's storage behaviour on L2 only from the new implementation's side. On L1 the predecessor is `SignalService.sol` at SHA, and the repository test `test/shared/signal/SignalService.t.sol:286` covers the upgrade of its records.
4. **`withdrawalDelay` on a switching network.** STAKE-4.1-28a, START-10-13 and PARAM-11-11 require `withdrawalDelay ≥ U + E + 1 +` the evidence window. The staking constructor requires only a nonzero value (`EtnaStaking.sol:161`); it holds neither U nor the window, and the rule text places the requirement on the deployment. For a new network the genesis generator enforces it (`test/genesis/generate/etna.ts:173-178`). For a switching network it rests on the readiness verification of START-10-5d, which the prompt excludes.
5. **Other components.** The closing of the L2 checkpoint store depends on the execution layer writing a zero EIP-4788 root in every block before Etna and a nonzero root in every Etna block (CONS-3.2-6, ANCHORLESS.md sections 2 and 7). `onBlockStart`'s arguments, the 40,000,000-gas frame and the failure rule of CONS-3.2-13 are the EL's. I took these as the specification states them.
6. **Shared vectors.** The repository's vector tests (`test/layer1/etna/EtnaVectors.t.sol`, `EtnaGovernanceVectors.t.sol`, `test/layer2/etna/EtnaStakingVectors.t.sol`, `test/shared/etna/LibEtnaKeys.t.sol`) read `<root>/testdata/etna_vectors/vectors.json` and pass. I compared `LibCometVote` with Appendix A field by field, but I did not regenerate the vote sign bytes with CometBFT in this run, so byte equality with stock CometBFT rests on that file.
7. **The model test is evidence, not proof.** `EtnaStakingModelDiff.t.sol` compares the staking contract with a model written from SPEC.md 4.1, 4.2 and 4.4 over 2,001 random call sequences; each sequence has 91 operations, with `nMax` drawn from {1, 5, 16, 17, 64, 128}, `missLimit` from 1 to 4, `missReleaseLimit` up to 6 above it, the miss and forfeiture rates from {1, 100, 1000, 5000, 10000} basis points and `withdrawalDelay` from 1 to 6 blocks.

## 5. Rule-to-code evidence

How to read this section. Each topic starts with the code that carries it and what I checked beyond single rules, then lists the rules whose first topic it is. A rule that touches several topics has its row under its first topic and is named at the end of the others. Paths are relative to `packages/protocol`; `path:a,b` means lines a and b of that file at SHA, and a bare `:n` refers to the file named last before it. A test reference is the line of the test function. The same data, one row per `rule` of INDEX.md, is in `applicability.csv`. The "Subject" column is the INDEX title, shortened; it is a label, and I reviewed each rule against its text in SPEC.md.

### Topic 1: Landing and settlement

Code: `land` at `contracts/layer1/etna/impl/EtnaInbox.sol:262-282`, with `_checkRangeAndParent` (`:436-455`), `_checkLeaves` (`:462-481`), `_hashLandStatement` (`:555-582`), `_readL1ReferenceBlockHash` (`:612-625`), `_hashBlobHashes` (`:628-640`) and `_settle` (`:588-607`).

- I compared `land` with the reference listing that LAND-6.1-10 makes normative, check by check. Range: `c < h` (`:449`), `startHeight ≤ p ≤ c` and `h < 2^48` (`:450`), `h − p ≤ maxBatchBlocks` (`:451`). Parent record: `elHash ≠ 0` (`:453-454`). Leaves: count `h − p − 1` (`:472`) and, when `c > p`, the leaf at c against `keccak256(abi.encode(c, elHash, cometHash))` of c's record (`:474-479`). Reference block: in the past, `blockhash` up to 256 blocks back and EIP-2935 up to 8,191, never zero (`:613-624`). Blobs: 1 to 6, hashed in index order (`:629-639`). Cut hash over the packed leaves (`:276`). The 15-word statement in the order of Appendix A, with the config hash eighth (`:565-581`). `verifyProof(0, statement, proof)` (`:277-279`). The code makes every listed check and no other.
- All checks precede the first state change (`:592`), and the leaf checks precede proof verification (LAND-6.1-11, LAND-6.1-12). The record written at h has parent c, never p (`:593-598`).
- `land` has no pause modifier (MODEL-1-3), no access control and no `payable`. It shares the transient reentrancy lock with `recover` and `invalidateRecoveryNonce` (`:268`, `:293`, `:373`; RECOV-8.3-19). `IProofVerifier.verifyProof` is `view`, so the verifier is called with STATICCALL and cannot re-enter with a state change.
- Before the start is written, `c = 0` forces `p = 0` and `_landings[0]` is empty, so `land` reverts with `MissingParentLanding` (`:454`).
- A proof made for another generation, Inbox, L1 chain or configuration does not verify, because the statement takes the generation, `address(this)`, `block.chainid` and slot 252 from the contract and not from the caller (`:567-573`).
- A callee that reverts: a `saveCheckpoint` revert (zero state root, `SignalService.sol:180`) reverts the landing as a whole. A callee that returns unexpected data: the EIP-2935 read requires success and exactly 32 bytes (`EtnaInbox.sol:621`).
- Against real contracts: `test/layer1/etna/audit/EtnaHandoffRealUnzen.t.sol:33` lands from `p = S` after a real Unzen `prove` and a real `EtnaSignalService`; the proof verifier in that test accepts everything (section 4, limit 2).

| Rule | Subject (INDEX title, a label and not rule text) | Code | Test | Clause or note |
| --- | --- | --- | --- | --- |
| MODEL-1-3 | Pause does not affect land | `contracts/layer1/etna/impl/EtnaInbox.sol:262`; `contracts/shared/signal/SignalService.sol:178`; `contracts/shared/signal/EtnaSignalService.sol:60` | `test/layer1/etna/EtnaInboxFallbackKeys.t.sol:44`; `test/layer1/etna/EtnaInboxSwitch.t.sol:331`; `test/shared/signal/SignalService.t.sol:454` | land, the forwarder and SignalService.saveCheckpoint carry no pause guard; only proof verification is pause-gated |
| COMP-2-5 | EtnaInbox manages genesis, fallback keys, threshold, settlement, rule schedules… | `contracts/layer1/etna/impl/EtnaInbox.sol:202,262,285,314,343,356,363` | `test/layer1/etna/EtnaInboxGenesis.t.sol:141`; `test/layer1/etna/EtnaInboxLand.t.sol:118`; `test/layer1/etna/EtnaInboxRecover.t.sol:41` | role row; each function is traced under its own rule |
| DATA-5.2-1 | Each batch uses 1-6 blobs | `contracts/layer1/etna/impl/EtnaInbox.sol:47,628,633` | `test/layer1/etna/EtnaInboxLand.t.sol:376` | clause: land accepts 1 to 6 blob hashes |
| LAND-6.1-1 | land is permissionless and nonpayable | `contracts/layer1/etna/impl/EtnaInbox.sol:262` | `test/layer1/etna/EtnaInboxLand.t.sol:118`; `test/layer1/etna/EtnaInboxGenesis.t.sol:229` |  |
| LAND-6.1-1a | Every other Inbox entry point rejects ETH | `contracts/layer1/etna/impl/EtnaInbox.sol:197,202,228,253,285,314,343,356,363,370` | `test/layer1/etna/EtnaInboxGenesis.t.sol:229,304`; `test/layer1/etna/EtnaInboxFallbackKeys.t.sol:53` | upgradeToAndCall is payable in OpenZeppelin 4.9.6 but its forced delegatecall into a nonpayable implementation reverts with value |
| LAND-6.1-2 | Proofs and blobs cover all of (p,h], parent p to terminal h | `contracts/layer1/etna/impl/EtnaInbox.sol:570,574,579` | `test/layer1/etna/EtnaInboxLand.t.sol:389`; `test/layer1/etna/EtnaVectors.t.sol:270` | clause: the statement binds p, h and every blob hash; coverage itself is proven by the guests |
| LAND-6.1-3 | c is read atomically at execution; only suffix (c,h] settles | `contracts/layer1/etna/impl/EtnaInbox.sol:271,592,594` | `test/layer1/etna/EtnaInboxLand.t.sol:70` |  |
| LAND-6.1-4 | Concurrent landing that advances c does not invalidate the transaction | `contracts/layer1/etna/impl/EtnaInbox.sol:450` | `test/layer1/etna/EtnaInboxLand.t.sol:70` |  |
| LAND-6.1-5 | A landing may end at any height above c; land carries the leaf of every height… | `contracts/layer1/etna/impl/EtnaInbox.sol:449,450,472` | `test/layer1/etna/EtnaInboxLand.t.sol:49,89` |  |
| LAND-6.1-6 | Check list: range/parent, leaves, reference/blobs, proofs | `contracts/layer1/etna/impl/EtnaInbox.sol:273,274,276,277,281` | `test/layer1/etna/EtnaInboxLand.t.sol:118,416` |  |
| LAND-6.1-7 | Leaves are exactly those of the heights strictly inside (p,h) | `contracts/layer1/etna/impl/EtnaInbox.sol:472` | `test/layer1/etna/EtnaInboxLand.t.sol:89` |  |
| LAND-6.1-8 | The leaf at c matches the current checkpoint record | `contracts/layer1/etna/impl/EtnaInbox.sol:474,477` | `test/layer1/etna/EtnaInboxLand.t.sol:270,289` |  |
| LAND-6.1-9 | Atomic update: checkpoint, slot 257, SignalService | `contracts/layer1/etna/impl/EtnaInbox.sol:588,592,593,600` | `test/layer1/etna/EtnaInboxLand.t.sol:118,102` |  |
| LAND-6.1-10 | Reference Solidity lists every check; the checks are normative | `contracts/layer1/etna/impl/EtnaInbox.sol:262,436,462,612,628` | `test/layer1/etna/EtnaInboxLand.t.sol:118`; `test/layer1/etna/invariants/EtnaInboxInvariant.t.sol:102` |  |
| LAND-6.1-11 | All checks precede any state change | `contracts/layer1/etna/impl/EtnaInbox.sol:273,277,281` | `test/layer1/etna/EtnaInboxLand.t.sol:416,102` |  |
| LAND-6.1-12 | The leaf checks precede proof verification | `contracts/layer1/etna/impl/EtnaInbox.sol:274,277` | `test/layer1/etna/EtnaInboxLand.t.sol:270,289` |  |
| LAND-6.1-13 | Interface: land signature, LandInput's six fields, cutLeaf/cutHash | `contracts/layer1/etna/iface/IEtnaInbox.sol:52,170`; `contracts/layer1/etna/impl/EtnaInbox.sol:276,477` | `test/layer1/etna/EtnaVectors.t.sol:244,219` |  |
| PROOF-6.2-1 | The verifier is an Inbox immutable | `contracts/layer1/etna/impl/EtnaInbox.sol:84,179` | `test/layer1/etna/EtnaInboxGenesis.t.sol:49`; `test/layer1/etna/EtnaInboxLand.t.sol:472` |  |
| PROOF-6.2-2 | land only calls verifyProof and does not check the implementation | `contracts/layer1/etna/impl/EtnaInbox.sol:277` | `test/layer1/etna/EtnaInboxLand.t.sol:472` |  |
| PROOF-6.2-7 | Withdrawals use land's SignalService checkpoint directly | `contracts/layer1/etna/impl/EtnaInbox.sol:600`; `contracts/shared/signal/EtnaSignalService.sol:82`; `contracts/shared/signal/SignalService.sol:305` | `test/layer1/etna/EtnaInboxLand.t.sol:118`; `test/shared/signal/SignalService.t.sol:325` |  |
| PROOF-6.2-8 | parentHeight, parentHash and parentCometHash come from parent p | `contracts/layer1/etna/impl/EtnaInbox.sol:570,571,572` | `test/layer1/etna/EtnaVectors.t.sol:304` |  |
| PROOF-6.2-9 | Both sub-proofs authenticate the same statement, including cutHash | `contracts/layer1/etna/impl/EtnaInbox.sol:277`; `contracts/layer1/verifiers/compose/ComposeVerifier.sol:83` | `test/layer1/etna/EtnaInboxLand.t.sol:416` | clause: land hands one statement hash to the verifier, which passes it to each sub-verifier; what a sub-proof authenticates is the guests' |
| PROOF-6.2-10 | The proof stays valid when p is not the latest checkpoint at execution | `contracts/layer1/etna/impl/EtnaInbox.sol:450` | `test/layer1/etna/EtnaInboxLand.t.sol:70` |  |
| PROOF-6.2-38 | The statement's blobHashes hash is computed from the same list | `contracts/layer1/etna/impl/EtnaInbox.sol:628,639` | `test/layer1/etna/EtnaInboxLand.t.sol:389` | clause: the contract hashes the transaction's own blob hash list |
| PROOF-6.2-46 | Parent p is authenticated by its slot 257 record, not verified on its own | `contracts/layer1/etna/impl/EtnaInbox.sol:453,454` | `test/layer1/etna/EtnaInboxLand.t.sol:259` | clause: land requires p's written slot 257 record |
| BATCH-6.3-1 | A batch may end at any height | `contracts/layer1/etna/impl/EtnaInbox.sol:449,450` | `test/layer1/etna/EtnaInboxLand.t.sol:49` |  |
| BATCH-6.3-4 | l1ReferenceBlockNumber may be any recent L1 block | `contracts/layer1/etna/impl/EtnaInbox.sol:612,615,618` | `test/layer1/etna/EtnaInboxLand.t.sol:317,324,335` |  |
| BATCH-6.3-8 | Prove from an authenticated, retained historical checkpoint p | `contracts/layer1/etna/impl/EtnaInbox.sol:453,454` | `test/layer1/etna/EtnaInboxLand.t.sol:259` | clause: p needs a written record |
| BATCH-6.3-9 | p cannot precede the generation start; the proof cannot span generations | `contracts/layer1/etna/impl/EtnaInbox.sol:447,450,569` | `test/layer1/etna/EtnaInboxLand.t.sol:151`; `test/layer1/etna/EtnaInboxRecover.t.sol:215` |  |
| BATCH-6.3-10 | Concurrent landing: the transaction stays valid whenever p <= c < h | `contracts/layer1/etna/impl/EtnaInbox.sol:450,474` | `test/layer1/etna/EtnaInboxLand.t.sol:70` |  |
| BATCH-6.3-11 | If c >= h the target is already settled and work can be cancelled | `contracts/layer1/etna/impl/EtnaInbox.sol:449` | `test/layer1/etna/EtnaInboxLand.t.sol:139` |  |
| BATCH-6.3-12a | Expiry, a ruleset the job's images lack, or a generation transition can invalid… | `contracts/layer1/etna/impl/EtnaInbox.sol:618,624,569` | `test/layer1/etna/EtnaInboxLand.t.sol:335`; `test/layer1/etna/EtnaInboxRecover.t.sol:215` | clauses: reference expiry and the generation bound into the statement |
| BATCH-6.3-14 | Copying cannot change proven content; no landing reward; submitter irrelevant | `contracts/layer1/etna/impl/EtnaInbox.sol:262` | `test/layer1/etna/EtnaInboxLand.t.sol:118` | clause: land binds no submitter and pays nothing |
| BACKP-6.4-2 | U is a config-hash parameter: 1 <= U <= 262,144 | `contracts/layer1/etna/impl/EtnaInbox.sol:162,206` | `test/layer1/etna/EtnaInboxGenesis.t.sol:31,39`; `test/layer1/etna/EtnaVectors.t.sol:181` |  |
| BACKP-6.4-9 | U is fixed at deployment, not overridable by local node configuration | `contracts/layer1/etna/impl/EtnaInbox.sol:107,202` | `test/layer1/etna/EtnaInboxGenesis.t.sol:258` | clause: U is an immutable hashed into a config hash written once |
| BACKP-6.4-10 | Anchor-based accounting never undercounts unsettled blocks | `contracts/layer1/etna/impl/EtnaInbox.sol:449,592` | `test/layer1/etna/invariants/EtnaInboxInvariant.t.sol:79` | clause: checkpoints only advance |
| START-10-18 | Pin maxBatchBlocks at least 1 | `contracts/layer1/etna/impl/EtnaInbox.sol:170` | `test/layer1/etna/EtnaInboxGenesis.t.sol:88` |  |
| PARAM-11-6 | maxBatchBlocks at least 1 and calldata-bounded | `contracts/layer1/etna/impl/EtnaInbox.sol:95,170,84` | `test/layer1/etna/EtnaInboxGenesis.t.sol:88,100`; `test/layer1/etna/EtnaInboxLand.t.sol:227` |  |
| PARAM-11-8 | U: 1 at most U at most 262,144; target 151,200 | `contracts/layer1/etna/impl/EtnaInbox.sol:107,162` | `test/layer1/etna/EtnaInboxGenesis.t.sol:31,39` |  |
| ENC-A-29 | cutLeaf(x) binds height and the EL and Comet hashes in three words | `contracts/layer1/etna/impl/EtnaInbox.sol:477` | `test/layer1/etna/EtnaVectors.t.sol:219`; `test/layer1/etna/EtnaInboxLand.t.sol:270` |  |
| ENC-A-30 | cutHash: keccak256 of the packed cut leaves, with no tag, generation, p or h | `contracts/layer1/etna/impl/EtnaInbox.sol:276` | `test/layer1/etna/EtnaVectors.t.sol:219` |  |
| ENC-A-31 | cutHash leaves: every height strictly between p and h, in height order | `contracts/layer1/etna/impl/EtnaInbox.sol:472,276` | `test/layer1/etna/EtnaInboxLand.t.sol:89`; `test/layer1/etna/EtnaVectors.t.sol:219` |  |
| ENC-A-32 | cutHash: empty leaf list hashed as keccak256("") when h = p + 1 | `contracts/layer1/etna/impl/EtnaInbox.sol:276` | `test/layer1/etna/EtnaInboxLand.t.sol:49` |  |
| ENC-A-33 | land: exact leaf count h-p-1, c >= h rejected | `contracts/layer1/etna/impl/EtnaInbox.sol:449,472` | `test/layer1/etna/EtnaInboxLand.t.sol:89,139` |  |
| ENC-A-34 | land overlap: leaves[c-p-1] equals cutLeaf(c) from slot 257 | `contracts/layer1/etna/impl/EtnaInbox.sol:474,477` | `test/layer1/etna/EtnaInboxLand.t.sol:270,289` |  |
| ENC-A-35 | statement: keccak256(abi.encode(...)) over the landing inputs, 15 static words,… | `contracts/layer1/etna/impl/EtnaInbox.sol:24,555,581` | `test/layer1/etna/EtnaVectors.t.sol:270,304` |  |

Also counted in this topic, with their evidence under the topic named in brackets: COMP-2-7 (7), RECOV-8.3-7 (2), RECOV-8.3-12 (2), RECOV-8.3-19 (2), ENC-A-3 (shared), STOR-B-3 (shared), STOR-B-9 (shared).

### Topic 2: Recovery and governance

Code: `recover` (`EtnaInbox.sol:285-311`) with `_checkRecoveryState` (`:507-522`) and `_recoveredRulesSchedule` (`:527-540`); `invalidateRecoveryNonce` (`:370-379`); `scheduleRules` (`:314-340`), `scheduleStop` (`:343-353`), `_checkScheduleCall` (`:684-687`), `_scheduleMaxAnchorAge` (`:690-693`), `_setRulesSchedule` (`:543-547`); `setFallbackKeys` (`:356-360`) with `_checkFallbackKeys` (`:655-669`) and `_storeFallbackKeys` (`:672-681`); `setMinTotalStake` (`:363-367`).

- `recover` validates everything before the first write (RECOV-8-39, RECOV-8.3-16): start written, `expectedC` equal to c, nonce equal, `block.timestamp ≤ validUntil` (`:516-520`), and a nonzero `rules` equal to `nextRules + 1` (`:534`). It then writes generation + 1 (the uint48 addition at `:521` is checked, so it reverts at 2^48 − 1), nonce + 1, the five-word generation record with slot 255's hash and the implementation's `maxAnchorAge` (`:299-307`), clears `stopTime` and emits the new slot-260 word (`:539`, `:545`). c's landing record is not touched (RECOV-8-48).
- The recovery nonce only ever increases by one: the two writes are `:300` and `:377`. The generation is written only at `:299`.
- A landing between authorization and execution changes c, so the authorized `recover` reverts with `CheckpointMismatch` (`:518`); a `recover` changes the generation, so a landing proof made for the old generation no longer verifies.
- `scheduleRules` and `scheduleStop` follow START-10.1-5a, -5b and -5c word for word: owner only, initialized (`:685`), `expectedGeneration` equal to slot 251 (`:686`), `maxAnchorAge` from the current generation's record or, while the start is unwritten, from the implementation (`:691-692`), sums in uint256, and the 48-bit fields enforced by the ABI decoder (own test `test/layer1/etna/audit/EtnaInboxDirtyCalldata.t.sol:40`).
- `setFallbackKeys` accepts 1 to 128 keys, each decompressed, in strictly ascending `(ckPrefix, ckX)` order (`EtnaInbox.sol:657-667`), replaces the stored list and emits the hash with the list (`:673-680`). A `uint8` prefix word with high bits set is rejected by the decoder (own test `EtnaInboxDirtyCalldata.t.sol:13`).
- Pause: none of these functions has a pause modifier. The contracts README records that `setFallbackKeys` and `setMinTotalStake` ignore pause.

| Rule | Subject (INDEX title, a label and not rule text) | Code | Test | Clause or note |
| --- | --- | --- | --- | --- |
| COMM-4.3-18 | Inbox fallback keys and minTotalStake: owner-only setters, key checks, events,… | `contracts/layer1/etna/impl/EtnaInbox.sol:356,363,655,672,402,211,212` | `test/layer1/etna/EtnaInboxFallbackKeys.t.sol:21,32`; `test/layer1/etna/EtnaVectors.t.sol:344,394`; `test/layer1/etna/EtnaGovernanceVectors.t.sol:138`; `test/layer1/etna/invariants/EtnaInboxInvariant.t.sol:156` |  |
| RECOV-8-37a | recover takes expected checkpoint, recovery nonce, deadline and rules | `contracts/layer1/etna/impl/EtnaInbox.sol:285` | `test/layer1/etna/EtnaGovernanceVectors.t.sol:22` |  |
| RECOV-8-39 | Validate all recovery conditions before applying the transition in the same tra… | `contracts/layer1/etna/impl/EtnaInbox.sol:295,297,299` | `test/layer1/etna/EtnaRecoveryAuthorization.t.sol:23`; `test/layer1/etna/EtnaInboxRecover.t.sol:124` |  |
| RECOV-8-47 | Increment generation (uint48), write the generation record with slot 255 and ma… | `contracts/layer1/etna/impl/EtnaInbox.sol:521,299,301,305,306,309` | `test/layer1/etna/EtnaInboxRecover.t.sol:41,152`; `test/layer1/etna/EtnaInboxFallbackKeys.t.sol:78`; `test/layer1/etna/EtnaInboxRulesSchedule.t.sol:177` |  |
| RECOV-8-47a | Recover clears the stop; a nonzero rules equal to nextRules + 1 takes effect at… | `contracts/layer1/etna/impl/EtnaInbox.sol:527,534,539,310` | `test/layer1/etna/EtnaInboxRulesSchedule.t.sol:212,218,223` |  |
| RECOV-8-48 | Preserve checkpoint c's landing record | `contracts/layer1/etna/impl/EtnaInbox.sol:285` | `test/layer1/etna/EtnaInboxRecover.t.sol:66` | recover writes no landing record |
| RECOV-8.1-1 | Only the DAO authorizes recovery | `contracts/layer1/etna/impl/EtnaInbox.sol:292` | `test/layer1/etna/EtnaInboxRecover.t.sol:105` | clause: recover is owner-only |
| RECOV-8.1-3 | recover has no time threshold; shortest stall is the DAO path delay | `contracts/layer1/etna/impl/EtnaInbox.sol:507` | `test/layer1/etna/EtnaRecoveryAuthorization.t.sol:11` | clause: recover has no time threshold |
| RECOV-8.1-4 | expectedC fixed at authorization; a later landing makes it unexecutable | `contracts/layer1/etna/impl/EtnaInbox.sol:517,518` | `test/layer1/etna/EtnaInboxRecover.t.sol:124` | clause: expectedC must equal c at execution |
| RECOV-8.3-1 | Caller: only the Inbox owner (the DAO) may call recover | `contracts/layer1/etna/impl/EtnaInbox.sol:292` | `test/layer1/etna/EtnaInboxRecover.t.sol:105` |  |
| RECOV-8.3-2 | recover and invalidateRecoveryNonce need initialization; recover also needs the… | `contracts/layer1/etna/impl/EtnaInbox.sol:516,375` | `test/layer1/etna/EtnaInboxRecover.t.sol:164`; `test/layer1/etna/EtnaRecoveryAuthorization.t.sol:85`; `test/layer1/etna/EtnaInboxSwitch.t.sol:22` |  |
| RECOV-8.3-3 | At execution: expected c and recovery nonce must match, which fixes the generat… | `contracts/layer1/etna/impl/EtnaInbox.sol:517,518,519,520` | `test/layer1/etna/EtnaRecoveryAuthorization.t.sol:11,33`; `test/layer1/etna/EtnaInboxRecover.t.sol:124` |  |
| RECOV-8.3-4 | validUntil is an absolute L1 Unix timestamp fixed at authorization | `contracts/layer1/etna/impl/EtnaInbox.sol:520` | `test/layer1/etna/EtnaRecoveryAuthorization.t.sol:11` |  |
| RECOV-8.3-5 | Inbox stores only a monotonic uint256 recoveryNonce; no queue | `contracts/layer1/etna/impl/EtnaInbox.sol:138,300` | `test/layer1/etna/EtnaRecoveryAuthorization.t.sol:11`; `test/layer1/etna/EtnaVectors.t.sol:45` |  |
| RECOV-8.3-6 | Inbox does not distinguish DAO authorization paths | `contracts/layer1/etna/impl/EtnaInbox.sol:285` | `test/layer1/etna/EtnaInboxRecover.t.sol:41` |  |
| RECOV-8.3-7 | Authorization or queueing does not freeze landing | `contracts/layer1/etna/impl/EtnaInbox.sol:262` | `test/layer1/etna/EtnaInboxRecover.t.sol:124` |  |
| RECOV-8.3-8 | Replay: increment recoveryNonce on successful recover | `contracts/layer1/etna/impl/EtnaInbox.sol:300` | `test/layer1/etna/EtnaRecoveryAuthorization.t.sol:11` |  |
| RECOV-8.3-9 | Only owner may invalidate; match and increment voids authorizations | `contracts/layer1/etna/impl/EtnaInbox.sol:370,376,377` | `test/layer1/etna/EtnaRecoveryAuthorization.t.sol:42` |  |
| RECOV-8.3-11 | No path may restore an older nonce or wrap it | `contracts/layer1/etna/impl/EtnaInbox.sol:300,377` | `test/layer1/etna/EtnaRecoveryAuthorization.t.sol:60` |  |
| RECOV-8.3-12 | Landing changes c; recovery changes generation; it never decreases | `contracts/layer1/etna/impl/EtnaInbox.sol:299,521,592` | `test/layer1/etna/invariants/EtnaInboxInvariant.t.sol:79`; `test/layer1/etna/EtnaInboxRecover.t.sol:41` |  |
| RECOV-8.3-14 | Every retry passes all checks; changed parameters need fresh auth | `contracts/layer1/etna/impl/EtnaInbox.sol:507` | `test/layer1/etna/EtnaRecoveryAuthorization.t.sol:23` |  |
| RECOV-8.3-16 | Atomicity: all effects in one call; failure reverts everything | `contracts/layer1/etna/impl/EtnaInbox.sol:285` | `test/layer1/etna/EtnaRecoveryAuthorization.t.sol:23,60` |  |
| RECOV-8.3-18 | Atomicity does not restrict L2 exits, slashing or 4.4 forfeiture | `contracts/layer1/etna/impl/EtnaInbox.sol:285` | `test/layer1/etna/EtnaInboxRecover.t.sol:183` |  |
| RECOV-8.3-19 | Reject cross-function reentrancy during recovery | `contracts/layer1/etna/impl/EtnaInbox.sol:268,293,373` | `test/layer1/etna/EtnaInboxLand.t.sol:449`; `test/layer1/etna/EtnaRecoveryAuthorization.t.sol:73` |  |
| RECOV-8.4-3 | Slot 258 stores (c, R.number, R.timestamp, fallbackKeysHash, maxAnchorAge) per… | `contracts/layer1/etna/impl/EtnaInbox.sol:301,488,690` | `test/layer1/etna/EtnaInboxRecover.t.sol:41`; `test/layer1/etna/EtnaInboxSwitch.t.sol:146,158`; `test/layer1/etna/EtnaInboxRulesSchedule.t.sol:156`; `test/layer1/etna/EtnaVectors.t.sol:114` |  |
| RECOV-8.4-4 | Each generation record is written once, never overwritten or deleted | `contracts/layer1/etna/impl/EtnaInbox.sol:301,231` | `test/layer1/etna/invariants/EtnaInboxInvariant.t.sol:128` |  |
| START-10-16a | Wrong deployment-core parameters need a new Inbox/genesis; others a structural… | `contracts/layer1/etna/impl/EtnaInbox.sol:306,493` | `test/layer1/etna/EtnaInboxRulesSchedule.t.sol:177`; `test/layer1/etna/EtnaInboxSwitch.t.sol:158` | clause: a new implementation's maxAnchorAge reaches blocks only through the next generation record; the migration choices bind the DAO |
| START-10.1-3e | Slot 260 holds activeRules, nextRules, rulesTime, stopTime; 0 is ruleset 0, not… | `contracts/layer1/etna/impl/EtnaInbox.sol:141`; `contracts/layer1/etna/iface/IEtnaInbox.sol:73` | `test/layer1/etna/EtnaInboxGenesis.t.sol:141`; `test/layer1/etna/EtnaVectors.t.sol:73` |  |
| START-10.1-3g | Only the Inbox owner writes the schedule; nodes and guests enforce it; manifest… | `contracts/layer1/etna/impl/EtnaInbox.sol:320,343,292` | `test/layer1/etna/EtnaInboxRulesSchedule.t.sol:106` | clause: only the owner writes slot 260; enforcement per block is the nodes' and guests' |
| START-10.1-5a | scheduleRules: promote, change only until maxAnchorAge before rulesTime, rules… | `contracts/layer1/etna/impl/EtnaInbox.sol:314,326,329,331,335` | `test/layer1/etna/EtnaInboxRulesSchedule.t.sol:27,33,44,55,61` |  |
| START-10.1-5b | scheduleStop(expectedGeneration, time): change only until maxAnchorAge before s… | `contracts/layer1/etna/impl/EtnaInbox.sol:343,348,349` | `test/layer1/etna/EtnaInboxRulesSchedule.t.sol:70,83,90,97` | contract clauses; the proposal preview binds governance tooling |
| START-10.1-5c | Schedule calls: initialized, matching generation, maxAnchorAge from the generat… | `contracts/layer1/etna/impl/EtnaInbox.sol:684,690,543` | `test/layer1/etna/EtnaInboxRulesSchedule.t.sol:106,123,136,144,156`; `test/layer1/etna/EtnaInboxSwitch.t.sol:169` |  |
| PARAM-11-5 | maxAnchorAge: Inbox immutable, at least 1152 s and above the finality delay, si… | `contracts/layer1/etna/impl/EtnaInbox.sol:110,174,306,493` | `test/layer1/etna/EtnaInboxGenesis.t.sol:73`; `test/layer1/etna/EtnaInboxRulesSchedule.t.sol:156` | clauses: immutable, at least 1152 s, fixed per generation; sizing above the finality delay binds the deployment |
| PARAM-11-6a | fallbackKeys: 1 to 128 distinct compressed keys, strictly ascending; Inbox stor… | `contracts/layer1/etna/impl/EtnaInbox.sol:655,657,663` | `test/layer1/etna/EtnaVectors.t.sol:344,394` |  |
| PARAM-11-6b | minTotalStake: any uint256 in Inbox storage changed only by the DAO; at 2^256-1… | `contracts/layer1/etna/impl/EtnaInbox.sol:363` | `test/layer1/etna/EtnaGovernanceVectors.t.sol:138`; `test/layer1/etna/EtnaInboxFallbackKeys.t.sol:21` |  |
| PARAM-11-14 | Authorization deadlines are Unix seconds: recover against L1, forfeit against L… | `contracts/layer1/etna/impl/EtnaInbox.sol:520`; `contracts/layer2/etna/EtnaStaking.sol:311` | `test/layer1/etna/EtnaRecoveryAuthorization.t.sol:11`; `test/layer2/etna/EtnaStakingForfeit.t.sol:57` |  |
| ENC-A-36a | FallbackKey and fallbackKeysHash: ETNA_FALLBACK_KEYS_V1 hash of 1 to 128 strict… | `contracts/layer1/etna/impl/EtnaInbox.sol:678,655` | `test/layer1/etna/EtnaVectors.t.sol:344,394` |  |
| ENC-A-36d | FallbackKeysUpdated event: indexed fallbackKeysHash, the stored keys as data; e… | `contracts/layer1/etna/iface/IEtnaInbox.sol:121`; `contracts/layer1/etna/impl/EtnaInbox.sol:680` | `test/layer1/etna/EtnaGovernanceVectors.t.sol:102`; `test/layer1/etna/EtnaVectors.t.sol:344` |  |
| ENC-A-36e | MinTotalStakeUpdated event: the value as data; emitted by setMinTotalStake and… | `contracts/layer1/etna/iface/IEtnaInbox.sol:125`; `contracts/layer1/etna/impl/EtnaInbox.sol:213,366` | `test/layer1/etna/EtnaGovernanceVectors.t.sol:102,138` |  |
| ENC-A-52 | invalidateRecoveryNonce is Inbox-owner only and emits RecoveryNonceInvalidated(… | `contracts/layer1/etna/impl/EtnaInbox.sol:370`; `contracts/layer1/etna/iface/IEtnaInbox.sol:141` | `test/layer1/etna/EtnaRecoveryAuthorization.t.sol:42`; `test/layer1/etna/EtnaGovernanceVectors.t.sol:102` |  |
| ENC-A-53 | recoveryNonce and recover's validUntil types | `contracts/layer1/etna/impl/EtnaInbox.sol:138,288` | `test/layer1/etna/EtnaGovernanceVectors.t.sol:22`; `test/layer1/etna/EtnaRecoveryAuthorization.t.sol:11` |  |

Also counted in this topic, with their evidence under the topic named in brackets: MODEL-1-3 (1), COMP-2-5 (1), LAND-6.1-1a (1), BATCH-6.3-9 (1), BATCH-6.3-12a (1), RECOV-8-42 (6), RECOV-8.1-11 (6), RECOV-8.3-15 (6), START-10-5 (3), START-10-9 (3), ENC-A-9 (6), STOR-B-5 (shared), STOR-B-13 (shared), STOR-B-15 (shared), STOR-B-15a (shared), STOR-B-18 (shared).

### Topic 3: Startup and switch

Code: the constructor (`EtnaInbox.sol:154-189`), `init` (`:197-199`), `activate` (`:202-225`), `setEtnaGenesis` (`:228-249`), the checkpoint forwarder `saveCheckpoint` (`:253-259`), `_writeStart` (`:486-499`), `_isStartWritten` (`:697-699`); on the Unzen side `proposeCutoff` (`contracts/layer1/core/impl/Inbox.sol:124,177`), the cutoff in `propose` (`:276`) and the checkpoint `prove` saves through its `_signalService` (`:371-377`).

- Constructor: the Unzen Inbox, `ETNA_FORK_TIME` and the genesis setter are all zero or all nonzero, and a nonzero Unzen Inbox has code (`EtnaInbox.sol:155-161`); `1 ≤ U ≤ 262,144` (`:162-165`); `1 ≤ maxBatchBlocks ≤ 8,044` (`:170-173`, a recorded README choice); `1152 ≤ maxAnchorAge < 2^48` (`:174-177`).
- `init` sets only the owner. `activate` is owner-only and runs once (`reinitializer(2)`, `:202`); it checks the genesis inputs against the network kind (`:644-650`), checks and stores the fallback keys, writes the config hash from the immutables (`:206-210`) and `minTotalStake`, and on a new network writes the start at height 0 and saves the block-0 checkpoint (`:215-224`).
- `setEtnaGenesis` matches the reference listing under START-10-5d line by line: caller (`:229`), initialized and start unwritten (`:230-231`), `S ≠ 0` (`:232`; `S < 2^48` by the parameter type), fork time reached (`:233`), `proposeCutoff() ≠ 0` and reached (`:235-236`), `nextProposalId == lastFinalizedProposalId + 1` (`:238-242`), a checkpoint at S (`:246`), a nonzero finalized hash (`:247`), then the single start write (`:248`). The checkpoint read reverts when S has none (`EtnaSignalService.sol:77`).
- The start write stores generation 0's record, `lastCheckpoint = (S, hash)` and S's landing record with Comet hash 0 in one call (`EtnaInbox.sol:488-497`); the start is written exactly when generation 0's `l1BlockNumber` is nonzero (`:698`). Nothing else writes generation 0's record, so it is written once (RECOV-8.4-4, START-10-5c).
- The forwarder accepts only the Unzen Inbox (`:255`), any height while the start is unwritten, and nothing after it (`:257`); it passes the checkpoint unchanged (`:258`). On a new network the Unzen Inbox is the zero address, so no caller passes.
- Unzen side: `prove` saves a checkpoint on every call and must advance finalization by at least one proposal (`Inbox.sol:812`, `:371-377`), so the proof that finalizes the tip leaves a checkpoint at the tip's height for the start write to find.
- Against real contracts: `test/layer1/etna/audit/EtnaHandoffRealUnzen.t.sol:33` uses the real Unzen `Inbox`, the real `EtnaSignalService` and the real `EtnaInbox`. It shows that a legacy checkpoint stays readable after the upgrade with hash 0, that the Unzen Inbox can no longer write the SignalService directly, that a real `prove` forwards its checkpoint through the Etna Inbox, that `propose` reverts at the cutoff, that `setEtnaGenesis` reverts while a proposal is unfinalized, for another caller and for a height without a checkpoint, that the start record is (S, the tip hash, generation 0, Comet hash 0, `L1_0`), that forwarding is closed afterwards at S − 1, S and S + 1, that the first `land` from `p = S` settles, and that the Unzen checkpoint at S is kept.

| Rule | Subject (INDEX title, a label and not rule text) | Code | Test | Clause or note |
| --- | --- | --- | --- | --- |
| LAND-6.1-8a | Start takes the closed Unzen tip hash and needs a checkpoint at the multisig-su… | `contracts/layer1/etna/impl/EtnaInbox.sol:238,239,246,247,248` | `test/layer1/etna/EtnaInboxSwitch.t.sol:94,247,263,280`; `test/layer1/etna/audit/EtnaHandoffRealUnzen.t.sol:33` |  |
| START-10-1 | Step 1: Inbox proxy, then EtnaStaking with it fixed, in the L2 genesis or deplo… | `contracts/layer1/etna/impl/EtnaInbox.sol:197,202`; `contracts/layer2/etna/EtnaStaking.sol:104,107,185` | `test/layer1/etna/EtnaInboxGenesis.t.sol:208,118`; `test/layer2/etna/EtnaStakingConstructor.t.sol:161` | clauses: only the owner initializes the Inbox; the staking contract fixes the L1 chain id and Inbox as immutables and init sets owner and minStake |
| START-10-4 | Step 3: the Etna start S; block 0 on a new network, the last Unzen block otherw… | `contracts/layer1/etna/impl/EtnaInbox.sol:215,216,248` | `test/layer1/etna/EtnaInboxGenesis.t.sol:141`; `test/layer1/etna/EtnaInboxSwitch.t.sol:94` | clause: S = 0 with the supplied genesis hash on a new network, the multisig's S with the Unzen tip hash otherwise |
| START-10-5 | Step 4: SignalService, Inbox initialization with fallbackKeys and minTotalStake… | `contracts/layer1/etna/impl/EtnaInbox.sol:202,253,257`; `contracts/shared/signal/EtnaSignalService.sol:60,82`; `contracts/shared/signal/SignalService.sol:178` | `test/layer1/etna/EtnaInboxGenesis.t.sol:141,282`; `test/layer1/etna/EtnaInboxSwitch.t.sol:22,293,301,315`; `test/shared/signal/SignalService.t.sol:334,358`; `test/layer1/etna/audit/EtnaHandoffRealUnzen.t.sol:33` |  |
| START-10-5a | Designated multisig writes the switching start once after fork time and proposa… | `contracts/layer1/etna/impl/EtnaInbox.sol:228,229,230,231,232,233,235,236` | `test/layer1/etna/EtnaInboxSwitch.t.sol:94,127,186,192,207,216,230`; `test/layer1/etna/audit/EtnaHandoffRealUnzen.t.sol:33` |  |
| START-10-5b | Start write: generation-0 record with S, L1_0, slot 255's fallbackKeysHash and… | `contracts/layer1/etna/impl/EtnaInbox.sol:486,488,495,496` | `test/layer1/etna/EtnaInboxSwitch.t.sol:94,146,158`; `test/layer1/etna/EtnaInboxGenesis.t.sol:141` |  |
| START-10-5c | Switching start write preserves the proven checkpoint and fixes S | `contracts/layer1/etna/impl/EtnaInbox.sol:231,246` | `test/layer1/etna/EtnaInboxSwitch.t.sol:216,358`; `test/layer1/etna/audit/EtnaHandoffRealUnzen.t.sol:33` |  |
| START-10-5d | Switching: register parent-anchor guests before root-only writes; verify L2 and… | `contracts/layer1/core/impl/Inbox.sol:124,177,276,371`; `contracts/layer1/core/iface/IInbox.sol:225` | `test/layer1/core/inbox/InboxPropose.t.sol:37`; `test/layer1/etna/audit/EtnaHandoffRealUnzen.t.sol:33` | clause reviewed: the Unzen Inbox's propose cutoff, proposeCutoff() and prove saving through the Etna Inbox. The proposal guards, readiness evidence and postponement in this rule are excluded by section 2 of the prompt |
| START-10-9 | maxAnchorAge at least 1152 s and below 2^48, checked when the Inbox implementat… | `contracts/layer1/etna/impl/EtnaInbox.sol:174` | `test/layer1/etna/EtnaInboxGenesis.t.sol:73` |  |
| START-10-10 | 1 at most U at most 262,144; target U=151,200 | `contracts/layer1/etna/impl/EtnaInbox.sol:162` | `test/layer1/etna/EtnaInboxGenesis.t.sol:31,39` |  |
| START-10-11 | S and L1_0 below 2^48; 1 at most n_max at most 128 | `contracts/layer1/etna/impl/EtnaInbox.sol:228,232`; `contracts/layer2/etna/EtnaStaking.sol:151` | `test/layer1/etna/EtnaInboxSwitch.t.sol:230`; `test/layer2/etna/EtnaStakingConstructor.t.sol:37` | S < 2^48 by the uint48 argument; n_max by the constructor; L1_0 is block.number, stored unchecked in a full word |
| START-10-14 | Inbox initialization writes the config hash over l2ChainId, the staking address… | `contracts/layer1/etna/impl/EtnaInbox.sol:206,210` | `test/layer1/etna/EtnaVectors.t.sol:181`; `test/layer1/etna/EtnaInboxGenesis.t.sol:141` |  |
| PARAM-11-12a | Unzen Inbox, ETNA_FORK_TIME, built-in L2 SignalService and EtnaStaking implemen… | `contracts/layer1/etna/impl/EtnaInbox.sol:98,101,155` | `test/layer1/etna/EtnaInboxSwitch.t.sol:60` | clause: both immutables are zero or nonzero together and the Unzen Inbox must hold code; what clients build in is theirs |
| ENC-A-36 | configHash: 4-word, 128-byte ETNA_CONFIG_V1 preimage of l2ChainId, staking and U | `contracts/layer1/etna/impl/EtnaInbox.sol:206` | `test/layer1/etna/EtnaVectors.t.sol:181` |  |

Also counted in this topic, with their evidence under the topic named in brackets: COMP-2-5 (1), COMP-2-7 (7), LAND-6.1-1a (1), BACKP-6.4-2 (1), BACKP-6.4-9 (1), RECOV-8.4-3 (2), START-10-16a (2), START-10-18 (1), PARAM-11-5 (2), PARAM-11-8 (1), ENC-A-2 (shared), STOR-B-2 (shared), STOR-B-9 (shared), STOR-B-13 (shared).

### Topic 4: Staking lifecycle

Code: `register` (`contracts/layer2/etna/EtnaStaking.sol:191-210`) with `_issueBond` (`:450-471`) and `_takeSeat` (`:479-499`); `topUp` (`:213-226`); `requestExit` (`:229-237`); `withdraw` (`:240-258`); `setMinStake` (`:326-328`) with `_setMinStake` (`:580-591`); `setKeyAllowed` (`:331-335`); `_releaseSeat` (`:506-521`); the lookups (`:355-414`); key and signature handling in `contracts/shared/etna/LibEtnaKeys.sol:38-113`.

- Registration: amount at least `minStake` (`EtnaStaking.sol:200`); a 33-byte key with prefix 2 or 3, X below p, on the curve, Y parity from the prefix (`LibEtnaKeys.sol:43-66`); `ckAddr` from the two coordinates (`:73-75`); a 65-byte PoP with V in {0, 1}, `0 < r < n`, `0 < s ≤ n/2` that recovers to `ckAddr` over the EIP-712 digest of `msg.sender` (`EtnaStaking.sol:203-206`, `:408-414`; `LibEtnaKeys.sol:99-113`). A key is used once, ever (`EtnaStaking.sol:460-462`); nothing clears `keyBond`.
- Seats: the lowest empty seat among `nMax` (`:489-492`), only for an allowed key while `registrar` is nonzero (`:488`), revert when none is empty (`:491`). A release clears the occupancy bit, the seat's bond, the key-to-seat word and the miss count (`:515-520`), so an empty seat always has count zero and a bond that takes a seat starts from zero (STAKE-4.1-13b).
- The invariant "a seated bond is issued, unwithdrawn, has no exit and has `effStake ≥ minStake`" holds after every call: `requestExit`, `slashDoubleSign` and `forfeit` release the seat in the call that sets the exit; `setMinStake` releases every seat below the new value in ascending order (`:584-590`); the block-start call releases a bond that a penalty leaves below `minStake` (`:570-571`).
- `withdraw` needs an issued, unwithdrawn bond (`:243`), an exit (`:245`) and `block.number ≥ exitHeight + withdrawalDelay` (`:246`); only the owner while the balance is positive (`:248`); it clears the owner and the balance before the transfer (`:250-256`).
- Every state-changing call with an unissued id reverts: `topUp` and `requestExit` on the owner check (`:441`), `withdraw` on `UnknownBond` (`:243`), `forfeit` on `NothingToForfeit` (`:313`).
- Token calls come last in each function, every state-changing entry point except `init` and `setKeyAllowed` (which make no external call) holds the reentrancy lock, and all transfers use `SafeERC20`.
- Model check: `test/layer2/etna/audit/EtnaStakingModelDiff.t.sol:53` runs 2,001 random sequences against a model written from the rule text. After every operation it compares the bond the call touched, its key-to-seat word and every seat and miss count; after every block-start call it compares all bonds, the snapshot words and records and the token balances of the staking contract and the slash sink; after a slash it compares the reporter's bounty. It found no difference.

| Rule | Subject (INDEX title, a label and not rule text) | Code | Test | Clause or note |
| --- | --- | --- | --- | --- |
| COMP-2-6 | EtnaStaking (L2): stake, seats, exits, slashing, missed-signature penalties and… | `contracts/layer2/etna/EtnaStaking.sol:191,213,229,240,261,299,338` | `test/layer2/etna/EtnaStakingRegister.t.sol:31`; `test/layer2/etna/EtnaStakingOnBlockStart.t.sol:102`; `test/layer2/etna/audit/EtnaStakingModelDiff.t.sol:53` | role row; each function is traced under its own rule |
| CONS-3.1-3 | Consensus key format: secp256k1eth, keccak256, 65-byte low-s signature, address… | `contracts/shared/etna/LibEtnaKeys.sol:81,99,73`; `contracts/layer2/etna/EtnaStaking.sol:608` | `test/shared/etna/LibEtnaKeys.t.sol:240,256,279`; `test/layer2/etna/EtnaStakingSlash.t.sol:459` | clauses: 65-byte R/S/V with V in {0,1} and low s, address from the uncompressed key, power floor(effStake / vp_unit) |
| STAKE-4.1-1 | EtnaStaking is an L2 contract at the built-in proxy address holding L2 TAIKO; r… | `contracts/layer2/etna/EtnaStaking.sol:191,200,488,101` | `test/layer2/etna/EtnaStakingRegister.t.sol:78,31`; `test/layer2/etna/EtnaStakingRegistrar.t.sol:108,122` |  |
| STAKE-4.1-2 | Registration records msg.sender as owner and takes a seat immediately. Candidat… | `contracts/layer2/etna/EtnaStaking.sol:464,469,595` | `test/layer2/etna/EtnaStakingRegister.t.sol:44,31`; `test/layer2/etna/EtnaStakingOnBlockStart.t.sol:457` |  |
| STAKE-4.1-3 | Fresh unwithdrawn bond with effStake = amount; exitHeight starts at 2^48-1 | `contracts/layer2/etna/EtnaStaking.sol:463,466,468` | `test/layer2/etna/EtnaStakingRegister.t.sol:44,393` |  |
| STAKE-4.1-4 | Lifetime key registration maps to a bond id with a presence flag, including bon… | `contracts/layer2/etna/EtnaStaking.sol:460,462,355` | `test/layer2/etna/EtnaStakingRegister.t.sol:94`; `test/layer2/etna/invariants/EtnaStakingInvariant.t.sol:205` |  |
| STAKE-4.1-5 | Staking contract stores only ckPrefix and ckX; ckY is derived | `contracts/layer2/etna/EtnaStaking.sol:465,467,670` | `test/layer2/etna/EtnaStakingRegister.t.sol:44`; `test/layer2/etna/EtnaStakingVectors.t.sol:144` |  |
| STAKE-4.1-6 | publicKey is exactly 33 canonical SEC1 compressed bytes | `contracts/shared/etna/LibEtnaKeys.sol:38,43,55` | `test/shared/etna/LibEtnaKeys.t.sol:64,98`; `test/layer2/etna/EtnaStakingRegister.t.sol:318` | clause on the contract; the tooling sentence binds registration tools |
| STAKE-4.1-7 | Textual, uncompressed, hybrid and trailing keys are rejected | `contracts/shared/etna/LibEtnaKeys.sol:43,55` | `test/shared/etna/LibEtnaKeys.t.sol:83`; `test/layer2/etna/EtnaStakingRegister.t.sol:318` |  |
| STAKE-4.1-8 | Decompression, point, parity and recompression checks | `contracts/shared/etna/LibEtnaKeys.sol:53,55,58,64,66` | `test/shared/etna/LibEtnaKeys.t.sol:144,152,158,170,182` |  |
| STAKE-4.1-9 | Registration failure creates no bond and consumes no key | `contracts/layer2/etna/EtnaStaking.sol:191`; `contracts/shared/etna/LibEtnaKeys.sol:119` | `test/layer2/etna/EtnaStakingRegister.t.sol:78,318,393` |  |
| STAKE-4.1-10 | ckAddr hashes decoded coordinates, not the compressed key | `contracts/shared/etna/LibEtnaKeys.sol:73`; `contracts/layer2/etna/EtnaStaking.sol:202` | `test/shared/etna/LibEtnaKeys.t.sol:222` |  |
| STAKE-4.1-11 | popSig format and recovery to ckAddr | `contracts/shared/etna/LibEtnaKeys.sol:81,99,104,110`; `contracts/layer2/etna/EtnaStaking.sol:203` | `test/shared/etna/LibEtnaKeys.t.sol:240,256,265,269,275,279,286`; `test/layer2/etna/EtnaStakingVectors.t.sol:113` |  |
| STAKE-4.1-12 | Registration digest binds L2 chain id, staking contract and sender | `contracts/layer2/etna/EtnaStaking.sol:408,204` | `test/layer2/etna/EtnaStakingVectors.t.sol:43,85,113` |  |
| STAKE-4.1-13a | Issued nonreused bond ids, unissued-id rejection and bondForKey | `contracts/layer2/etna/EtnaStaking.sol:461,441,243,313,355` | `test/layer2/etna/EtnaStakingRegister.t.sol:68,393,347` |  |
| STAKE-4.1-13b | n_max seats, at most 128; taken at registration or by a top-up, released when a… | `contracts/layer2/etna/EtnaStaking.sol:479,506,222,236,570,587,151` | `test/layer2/etna/EtnaStakingRegister.t.sol:31,164`; `test/layer2/etna/EtnaStakingOnBlockStart.t.sol:246,319`; `test/layer2/etna/EtnaStakingSetMinStake.t.sol:24,114`; `test/layer2/etna/EtnaStakingRegistrar.t.sol:86`; `test/layer2/etna/invariants/EtnaStakingInvariant.t.sol:67` |  |
| STAKE-4.1-14a | Admission takes the lowest empty seat in call order, whatever the stake; every… | `contracts/layer2/etna/EtnaStaking.sol:488,490,491,492` | `test/layer2/etna/EtnaStakingRegister.t.sol:31,123,241,278`; `test/layer2/etna/EtnaStakingRegistrar.t.sol:108` |  |
| STAKE-4.1-14c | A penalty below minStake, a count at missReleaseLimit or a setMinStake raise re… | `contracts/layer2/etna/EtnaStaking.sol:570,571,587,222` | `test/layer2/etna/EtnaStakingOnBlockStart.t.sol:156,246,319`; `test/layer2/etna/EtnaStakingSetMinStake.t.sol:64`; `test/layer2/etna/EtnaStakingRegistrar.t.sol:131` |  |
| STAKE-4.1-14d | bondAt's holdsSeat and seat, bondInSeat and the key-to-seat mapping are live; (… | `contracts/layer2/etna/EtnaStaking.sol:388,360,355,496,517` | `test/layer2/etna/EtnaStakingRegister.t.sol:347,377`; `test/layer2/etna/invariants/EtnaStakingInvariant.t.sol:85`; `test/layer2/etna/audit/EtnaStakingModelDiff.t.sol:383` |  |
| STAKE-4.1-14e | Power = floor(effStake / vp_unit); vp_unit >= 867,361,738; initialization, gene… | `contracts/layer2/etna/EtnaStaking.sol:608,152,581` | `test/layer2/etna/EtnaStakingConstructor.t.sol:50,194`; `test/layer2/etna/EtnaStakingSetMinStake.t.sol:161`; `test/layer2/etna/EtnaStakingOnBlockStart.t.sol:219` |  |
| STAKE-4.1-15 | topUp is owner-only; issued, unwithdrawn, no exit, amount > 0 | `contracts/layer2/etna/EtnaStaking.sol:213,215,216,217` | `test/layer2/etna/EtnaStakingLifecycle.t.sol:53,20` |  |
| STAKE-4.1-16 | topUp adds to effStake at once and rejects overflow; a seatless bond it leaves… | `contracts/layer2/etna/EtnaStaking.sol:219,220,222,225` | `test/layer2/etna/EtnaStakingLifecycle.t.sol:20,45`; `test/layer2/etna/EtnaStakingRegister.t.sol:278`; `test/layer2/etna/EtnaStakingRegistrar.t.sol:131`; `test/layer2/etna/EtnaStakingSetMinStake.t.sol:114` |  |
| STAKE-4.1-20 | After exit, no top-ups; a top-up leaves only by withdrawal | `contracts/layer2/etna/EtnaStaking.sol:216,247` | `test/layer2/etna/EtnaStakingLifecycle.t.sol:53,131` |  |
| STAKE-4.1-21 | All principal backs the key, including evidence, penalties and forfeiture | `contracts/layer2/etna/EtnaStaking.sol:283,312,563` | `test/layer2/etna/EtnaStakingForfeit.t.sol:161,353`; `test/layer2/etna/EtnaStakingOnBlockStart.t.sol:102` |  |
| STAKE-4.1-23 | requestExit is owner-only; exitHeight is the current L2 block and the seat is r… | `contracts/layer2/etna/EtnaStaking.sol:229,231,234,236` | `test/layer2/etna/EtnaStakingLifecycle.t.sol:86` |  |
| STAKE-4.1-23a | An exiting member keeps signing when selected through the next boundary plus on… | `contracts/layer2/etna/EtnaStaking.sol:236,595` | `test/layer2/etna/EtnaStakingOnBlockStart.t.sol:457`; `test/layer2/etna/EtnaStakingLifecycle.t.sol:86` | clause: an exit changes the live seat at once and the stored snapshot only at the next full store; signing duty and tooling bind validators and tools |
| STAKE-4.1-24 | requestExit needs no exit set; exitHeight only moves earlier | `contracts/layer2/etna/EtnaStaking.sol:232,616` | `test/layer2/etna/EtnaStakingLifecycle.t.sol:53`; `test/layer2/etna/EtnaStakingForfeit.t.sol:139`; `test/layer2/etna/invariants/EtnaStakingInvariant.t.sol:180` |  |
| STAKE-4.1-27 | withdraw needs block.number >= exitHeight + withdrawalDelay; the two balance br… | `contracts/layer2/etna/EtnaStaking.sol:240,243,245,246,248,256` | `test/layer2/etna/EtnaStakingLifecycle.t.sol:131,163`; `test/layer2/etna/EtnaStakingSlash.t.sol:204,234` |  |
| STAKE-4.1-28 | Withdrawal zeros funds and clears the owner, which marks it withdrawn; keeps is… | `contracts/layer2/etna/EtnaStaking.sol:250,251` | `test/layer2/etna/EtnaStakingLifecycle.t.sol:131`; `test/layer2/etna/invariants/EtnaStakingInvariant.t.sol:190,205` |  |
| STAKE-4.1-28a | withdrawalDelay counts L2 blocks and is at least U + E + 1 + the evidence windo… | `contracts/layer2/etna/EtnaStaking.sol:246,161`; `test/genesis/generate/etna.ts:173` | `test/layer2/etna/EtnaStakingLifecycle.t.sol:131`; `test/layer2/etna/EtnaStakingConstructor.t.sol:122` | clause on the contract: the delay counts L2 blocks from exitHeight. The bound U + E + 1 + window is a deployment value: the constructor checks only nonzero; the genesis generator checks the bound |
| STAKE-4.1-30 | Owner is immutable; keys cannot rotate in place | `contracts/layer2/etna/EtnaStaking.sol:464,460` | `test/layer2/etna/EtnaStakingRegister.t.sol:94`; `test/layer2/etna/EtnaStakingLifecycle.t.sol:131` | clause: no call changes a bond's owner or key; the custody advice binds operators |
| STAKE-4.1-37a | Staking token: immutable token, the bridged L2 TAIKO token; stake moves only in… | `contracts/layer2/etna/EtnaStaking.sol:101,209,225,256,294,295,322,351` | `test/layer2/etna/EtnaStakingConstructor.t.sol:14`; `test/layer2/etna/invariants/EtnaStakingInvariant.t.sol:51` |  |
| STAKE-4.1-40 | Upgradeable proxy owned by the DAO's L2 execution address; the owner alone upgr… | `contracts/layer2/etna/EtnaStaking.sol:305,326,332`; `contracts/shared/common/EssentialContract.sol:207` | `test/layer2/etna/EtnaStakingForfeit.t.sol:44`; `test/layer2/etna/EtnaStakingSetMinStake.t.sol:174`; `test/layer2/etna/EtnaStakingRegistrar.t.sol:74` |  |
| STAKE-4.1-40a | Owner-only setMinStake releases seats below the minimum. Serialize updates and… | `contracts/layer2/etna/EtnaStaking.sol:326,580,581,582,583,584,587,185` | `test/layer2/etna/EtnaStakingSetMinStake.t.sol:24,87,114,161,174,190,205,234`; `test/layer2/etna/EtnaStakingConstructor.t.sol:172` | contract clauses reviewed; the serialization, simulation and outstanding-authorization duties bind the DAO |
| STAKE-4.1-40b | Immutable registrar; while nonzero, a bond takes a seat only if setKeyAllowed a… | `contracts/layer2/etna/EtnaStaking.sol:137,331,332,333,488,403` | `test/layer2/etna/EtnaStakingRegistrar.t.sol:32,40,56,74,86,108,131,165,207` |  |
| FORF-4.4-14 | Remaining principal follows withdrawal; an earlier exitHeight stands | `contracts/layer2/etna/EtnaStaking.sol:316,616,240` | `test/layer2/etna/EtnaStakingForfeit.t.sol:139,171` |  |
| START-10-12 | vp_unit at least 867,361,738; initial minStake at least vp_unit, checked at sta… | `contracts/layer2/etna/EtnaStaking.sol:152,581,185`; `test/genesis/generate/etna.ts:147,152` | `test/layer2/etna/EtnaStakingConstructor.t.sol:50,183,194` |  |
| START-10-13 | missLimit 1 to missReleaseLimit, at most 65,535; missSlashBps above 0 and at mo… | `contracts/layer2/etna/EtnaStaking.sol:153,158,161`; `test/genesis/generate/etna.ts:157,173` | `test/layer2/etna/EtnaStakingConstructor.t.sol:60,89,122` | miss parameters checked by the constructor; the withdrawalDelay bound only by the genesis generator (the contract holds neither U nor the evidence window) |
| PARAM-11-6c | minStake: L2 staking storage changed only by the DAO, at least vp_unit; a raise… | `contracts/layer2/etna/EtnaStaking.sol:580,581`; `test/genesis/generate/etna.ts:152` | `test/layer2/etna/EtnaStakingSetMinStake.t.sol:24,161`; `test/layer2/etna/EtnaStakingConstructor.t.sol:183` |  |
| PARAM-11-7 | vp_unit, n_max: L2 staking immutables; n_max at most 128, vp_unit at least 867,… | `contracts/layer2/etna/EtnaStaking.sol:110,113,151,152` | `test/layer2/etna/EtnaStakingConstructor.t.sol:37,50` |  |
| PARAM-11-11 | L2 staking immutables: withdrawalDelay at least U + E + 1 + the evidence window… | `contracts/layer2/etna/EtnaStaking.sol:125,128,131,104,107,147,159,161` | `test/layer2/etna/EtnaStakingConstructor.t.sol:100,122,131` | slashBountyBps, slashSink and the deployment values are checked; the withdrawalDelay bound is not (see STAKE-4.1-28a) |
| PARAM-11-11a | token: the bridged L2 TAIKO token; the stake parameters assume L1 backing and t… | `contracts/layer2/etna/EtnaStaking.sol:101` | `test/layer2/etna/EtnaStakingConstructor.t.sol:14` |  |
| PARAM-11-11b | registrar: zero means no allowlist; otherwise the only caller of setKeyAllowed;… | `contracts/layer2/etna/EtnaStaking.sol:137,332` | `test/layer2/etna/EtnaStakingRegistrar.t.sol:40,74` |  |
| PARAM-11-13 | withdrawalDelay counts L2 blocks: it follows the L2 block time and stops during… | `contracts/layer2/etna/EtnaStaking.sol:246` | `test/layer2/etna/EtnaStakingLifecycle.t.sol:131` | clause: the delay counts L2 blocks; re-evaluation binds the deployment |
| ENC-A-47 | publicKey: exactly 33 raw bytes, ckPrefix (0x02/0x03) // uint256_be(ckX) | `contracts/shared/etna/LibEtnaKeys.sol:38,43` | `test/shared/etna/LibEtnaKeys.t.sol:64,83` |  |
| ENC-A-48 | publicKey decode: reject noncanonical input, do not reduce coordinates | `contracts/shared/etna/LibEtnaKeys.sol:53,55,64` | `test/shared/etna/LibEtnaKeys.t.sol:152,158` |  |
| ENC-A-49 | ckAddr: keccak256(uint256_be(ckX) // uint256_be(ckY))[12:] | `contracts/shared/etna/LibEtnaKeys.sol:73` | `test/shared/etna/LibEtnaKeys.t.sol:222` |  |
| ENC-A-49a | registerDigest: EIP-712 Register(address owner) under the EtnaStaking domain an… | `contracts/layer2/etna/EtnaStaking.sol:86,94,408` | `test/layer2/etna/EtnaStakingVectors.t.sol:43` |  |
| ENC-A-50 | popSig: exactly 65 bytes R // S // V; V in {0,1}, 0 < R < n, 0 < S <= n/2 | `contracts/shared/etna/LibEtnaKeys.sol:99,104,110` | `test/shared/etna/LibEtnaKeys.t.sol:240,256,265,275,286` |  |
| ENC-A-54 | Staking contract topUp, forfeit, setMinStake and setKeyAllowed interfaces; forf… | `contracts/layer2/etna/iface/IEtnaStaking.sol:200,231,240,249`; `contracts/layer2/etna/EtnaStaking.sol:311` | `test/layer2/etna/EtnaStakingVectors.t.sol:408`; `test/layer2/etna/EtnaStakingForfeit.t.sol:57` |  |
| ENC-A-55 | Staking lookup ABI, events and MinStakeUpdated; owner-only setMinStake, registr… | `contracts/layer2/etna/EtnaStaking.sol:305,326,332,355,360,365,388,403`; `contracts/layer2/etna/iface/IEtnaStaking.sol:117,138,163,169,174` | `test/layer2/etna/EtnaStakingVectors.t.sol:408,570`; `test/layer2/etna/EtnaStakingRegister.t.sol:347`; `test/layer2/etna/EtnaStakingSetMinStake.t.sol:24` |  |

Also counted in this topic, with their evidence under the topic named in brackets: START-10-1 (3), START-10-11 (3), STOR-B-22 (shared).

### Topic 5: Block start and committee

Code: `onBlockStart` (`EtnaStaking.sol:338-352`), `_countMisses` (`:527-544`), `_penalizeAndRelease` (`:550-574`), `_writeSnapshot` (`:595-612`), `snapshot()` (`:365-385`); on L1 the values the committee rules read: slot 255 and the fallback key list (`EtnaInbox.sol:672-681`), slot 256 (`:363-367`) and the generation record's fourth word (`:305`, `:492`).

- Caller: only `0xff…fe` (`EtnaStaking.sol:68`, `:339`). Calldata: selector `0xea987592` and two words (ENC-A-10d).
- Order (STAKE-4.2-4 to -7a): decide whether a full store is due from the generation stored before the call (`:341-343`), store the generation (`:344`), count (`:346-347`), penalize and release (`:348`), write `snapshotHeight` (`:349`), make the full store when due (`:350`), then one transfer of the summed penalties (`:351`; a recorded README choice).
- Counting: only occupied seats, +1 for a set bit and reset for a clear bit; bits of empty seats and bits at or above `nMax` change nothing (`:346`, `:533-543`). The uint16 addition at `:538` cannot overflow, because after every call no occupied seat's count exceeds `missReleaseLimit − 1 ≤ 65,534` (`:570-571`).
- Penalty: `ceil(effStake × missSlashBps / 10000)` at every positive multiple of `missLimit` (`:560`, `:565`); release at `missReleaseLimit` or when the bond falls below `minStake`, penalty first (`:570-571`).
- Full store: due on the first store, on a generation change and when `floor(H / 128)` grows (`:342-343`); it writes `lastFullStoreHeight`, every record below `nMax` (zero for an empty seat) with power `floor(effStake / vpUnit)`, and the exact total (`:596-611`). Records at or above `nMax` are never written.
- Bounded work: three loops over at most 8 words, 128 seats and `nMax` seats. Measured under Osaka: 7,769,731 gas in the repository's worst case, 5,364,633 and 5,347,657 when every seat is released, 1,782,471 for an unchanged boundary block and 32,154 for an ordinary block (the committed `snapshots/EtnaStakingOnBlockStart*.json`, reproduced by my runs). See section 4, limit 1, for Amsterdam.

| Rule | Subject (INDEX title, a label and not rule text) | Code | Test | Clause or note |
| --- | --- | --- | --- | --- |
| CONS-3.2-13 | onBlockStart after the 4788/2935 writes, one shared 40M frame outside both bloc… | `contracts/layer2/etna/EtnaStaking.sol:68,338,339,349,338` | `test/layer2/etna/EtnaStakingOnBlockStart.t.sol:36,570`; `test/layer2/etna/EtnaStakingLayout.t.sol:11`; `test/layer2/etna/EtnaStakingGas.t.sol:124` | clauses binding the contract: system caller address, calldata of ENC-A-10d, snapshotHeight written only by a successful block-start call, state unchanged on failure; the EL owns the rest |
| STAKE-4.2-4 | onBlockStart: system caller only; stores generation; three steps in order | `contracts/layer2/etna/EtnaStaking.sol:338,339,344` | `test/layer2/etna/EtnaStakingOnBlockStart.t.sol:36,47`; `test/layer2/etna/EtnaStakingVectors.t.sol:224` |  |
| STAKE-4.2-5 | Bit 1 adds a miss to an occupied seat, bit 0 resets it; bits come from the pare… | `contracts/layer2/etna/EtnaStaking.sol:346,527,536,538,541` | `test/layer2/etna/EtnaStakingOnBlockStart.t.sol:65,399,583,591`; `test/layer2/etna/audit/EtnaStakingModelDiff.t.sol:125` | clause on the contract; which bits a block sets is 3.4's rule for nodes and guests |
| STAKE-4.2-6 | At each positive multiple of missLimit, deduct ceil(effStake × missSlashBps / 1… | `contracts/layer2/etna/EtnaStaking.sol:550,560,565,568,570,351,153,158` | `test/layer2/etna/EtnaStakingOnBlockStart.t.sol:102,156,283`; `test/layer2/etna/EtnaStakingConstructor.t.sol:60,89`; `test/layer2/etna/audit/EtnaStakingModelDiff.t.sol:109` |  |
| STAKE-4.2-6a | At missReleaseLimit the bond releases its seat, after any penalty of the same c… | `contracts/layer2/etna/EtnaStaking.sol:561,570,571,518` | `test/layer2/etna/EtnaStakingOnBlockStart.t.sol:246,319,377`; `test/layer2/etna/invariants/EtnaStakingInvariant.t.sol:133` |  |
| STAKE-4.2-7 | Every successful call records its height. A full store records 128 seats and to… | `contracts/layer2/etna/EtnaStaking.sol:349,350,595,601,607,611,365` | `test/layer2/etna/EtnaStakingOnBlockStart.t.sol:443,457,499`; `test/layer2/etna/EtnaStakingLayout.t.sol:11`; `test/layer2/etna/invariants/EtnaStakingInvariant.t.sol:155,144` |  |
| STAKE-4.2-7a | Full store at generation start and multiples of 128, retried at the first succe… | `contracts/layer2/etna/EtnaStaking.sol:341,342,343,596,74` | `test/layer2/etna/EtnaStakingOnBlockStart.t.sol:479,422`; `test/layer2/etna/audit/EtnaStakingModelDiff.t.sol:120` |  |
| STAKE-4.2-8 | Work bounded by n_max seats; the worst case fits the call's 40,000,000 frame gas | `contracts/layer2/etna/EtnaStaking.sol:527,550,595` | `test/layer2/etna/EtnaStakingGas.t.sol:124,153,178`; `test/layer2/etna/EtnaStakingOnBlockStart.t.sol:570` | measured under the Osaka gas schedule of the repository's Foundry profile; not re-measured under Amsterdam (EIP-8037) |
| COMM-4.3-7 | Member power is the record's floor(effStake / vp_unit), used as stored | `contracts/layer2/etna/EtnaStaking.sol:608` | `test/layer2/etna/EtnaStakingOnBlockStart.t.sol:219`; `test/layer2/etna/EtnaStakingVectors.t.sol:144` | clause: the contract stores floor(effStake / vp_unit); readers use it as stored |
| FORF-4.4-13 | A forfeiture reaches the signers two blocks after the next full store | `contracts/layer2/etna/EtnaStaking.sol:320,595` | `test/layer2/etna/EtnaStakingForfeit.t.sol:282` |  |
| RECOV-8-59 | Operations above c are void. A successful reset clears misses but does not prev… | `contracts/layer2/etna/EtnaStaking.sol:342,346,527` | `test/layer2/etna/EtnaStakingOnBlockStart.t.sol:47`; `test/layer2/etna/audit/EtnaStakingModelDiff.t.sol:120` | clauses on the contract: the first successful call of a generation makes a full store and a zero bitmap resets every count; discarding the suffix is node behaviour |
| PARAM-11-7a | missLimit: 1 to missReleaseLimit, above the consecutive misses of an honest val… | `contracts/layer2/etna/EtnaStaking.sol:116,153` | `test/layer2/etna/EtnaStakingConstructor.t.sol:60` | bounds checked; the sizing guidance binds the deployment |
| PARAM-11-7b | missSlashBps: above 0 and at most 10000; paid once per missLimit until the seat… | `contracts/layer2/etna/EtnaStaking.sol:119,158` | `test/layer2/etna/EtnaStakingConstructor.t.sol:89` |  |
| PARAM-11-7c | missReleaseLimit ranges from missLimit to 65,535. A penalty can release the sea… | `contracts/layer2/etna/EtnaStaking.sol:122,153` | `test/layer2/etna/EtnaStakingConstructor.t.sol:60` |  |
| PARAM-11-7d | E = 128 L2 blocks between regular snapshot boundaries | `contracts/layer2/etna/EtnaStaking.sol:74,343` | `test/layer2/etna/EtnaStakingOnBlockStart.t.sol:479` |  |
| ENC-A-10c | missBitmap bit order: seat s is bit s, (missBitmap >> s) & 1 | `contracts/layer2/etna/EtnaStaking.sol:346,536` | `test/layer2/etna/EtnaStakingOnBlockStart.t.sol:399`; `test/layer2/etna/EtnaStakingVectors.t.sol:247` |  |
| ENC-A-10d | onBlockStart calldata: selector 0xea987592 and two ABI words, 68 bytes | `contracts/layer2/etna/EtnaStaking.sol:338`; `contracts/layer2/etna/iface/IEtnaStaking.sol:257` | `test/layer2/etna/EtnaStakingVectors.t.sol:247,408` |  |
| ENC-A-36c | SeatMember: snapshot()'s entries, the occupied seats in ascending seat order | `contracts/layer2/etna/iface/IEtnaStaking.sol:68`; `contracts/layer2/etna/EtnaStaking.sol:365` | `test/layer2/etna/EtnaStakingVectors.t.sol:570`; `test/layer2/etna/EtnaStakingOnBlockStart.t.sol:499` |  |

Also counted in this topic, with their evidence under the topic named in brackets: COMP-2-6 (4), STAKE-4.1-2 (4), STAKE-4.1-13b (4), STAKE-4.1-14c (4), STAKE-4.1-14d (4), STAKE-4.1-14e (4), STAKE-4.1-23a (4), STAKE-4.1-28a (4), STAKE-4.1-40a (4), START-10-13 (4), PARAM-11-7 (4), ENC-A-55 (4), STOR-B-20 (shared), STOR-B-21 (shared), STOR-B-21a (shared), STOR-B-21b (shared).

### Topic 6: Slashing and forfeiture

Code: `slashDoubleSign` (`EtnaStaking.sol:261-296`), `_doubleSigner` (`:628-648`), `_voteSigner` (`:654-665`), `_forceExit` (`:616-618`); `contracts/layer2/etna/libs/LibCometVote.sol` (`chainDomain` `:36-47`, `chainId` `:52-55`, `checkRanges` `:59-68`, `sameBlockId` `:81-91`, `signBytes` `:98-121`); `forfeit` (`EtnaStaking.sol:299-323`).

- Evidence predicate: same type (1 or 2), height and round, different block ids (`:273-277`); generation at most the one `onBlockStart` last stored (`:279`); both signatures recover to the same nonzero address under the chain id built from the immutable L1 chain id, `block.chainid`, the immutable Inbox and the generation (`:638-646`); the lifetime key lookup names the bond and the call reverts for an unused key (`:642-645`). The caller supplies no chain id, Inbox, key or bond id.
- Sign bytes: I compared `signBytes` with ENC-A-43 to -45 field by field: uvarint length prefix; type as varint; height and round as 8 little-endian bytes; the block id omitted for a nil vote and otherwise carrying the part set header even when it is empty; the timestamp always written, seconds and nanos as 64-bit two's-complement varints (`LibCometVote.sol:106-120`, `:146-167`); a present 32-byte zero hash is kept (`:174-176`). `checkRanges` also rejects a height of 0 or at least 2^63 and a round of at least 2^31, which no rule states (question B-02).
- Slash: the whole principal (`EtnaStaking.sol:283-286`), exit at `min(old, block.number)` (`:617`), seat released (`:292`), bounty `floor(slashed × slashBountyBps / 10000)` to the caller and the rest to the sink (`:288`, `:294-295`). A withdrawn or already-slashed bond has balance 0 and reverts with `NothingToSlash` (`:284`).
- Forfeiture: owner only, once per bond id for life (`:310`, `:317`), `block.timestamp ≤ validUntil` (`:311`), a positive balance (`:313`), `ceil(balance × forfeitBps / 10000)` to the sink (`:315`, `:322`), forced exit and seat release (`:318-320`). The flag is independent of the Inbox's recovery nonce (RECOV-8.3-15).
- Orders: slash then forfeit reverts on the zero balance; forfeit then slash takes the remainder; either before `withdraw` leaves the exit at the earlier height; after `withdraw` both revert and the bond id, key registration and forfeiture flag stay (`:250-251`). The model test exercises these orders at random.
- `recover` on L1 touches no bond (RECOV-8-42); evidence from an earlier generation stays admissible because the chain id is rebuilt per generation (`:638-640`).

| Rule | Subject (INDEX title, a label and not rule text) | Code | Test | Clause or note |
| --- | --- | --- | --- | --- |
| CONS-3.1-4 | chain_id and chainDomain construction, exactly 48 ASCII bytes, recomputed by all | `contracts/layer2/etna/libs/LibCometVote.sol:36,52` | `test/layer2/etna/EtnaStakingVectors.t.sol:317` | clause: the staking contract recomputes chain_id (48 bytes) from the full domain |
| CONS-3.1-5 | Domain separation by generation and deployment; same height is not a double sign | `contracts/layer2/etna/EtnaStaking.sol:638,641,644` | `test/layer2/etna/EtnaStakingSlash.t.sol:320,367` | clause: both votes must recover under one generation's chain_id of this deployment |
| CONS-3.1-10 | Empty block evidence; pending-evidence store cleared at every start; double-sig… | `contracts/layer2/etna/EtnaStaking.sol:261,338` | `test/layer2/etna/EtnaStakingSlash.t.sol:57`; `test/layer2/etna/EtnaStakingOnBlockStart.t.sol:102` | clause: double-sign slashing only through slashDoubleSign; onBlockStart slashes no double sign |
| STAKE-4.1-31 | slashDoubleSign(generation, voteA, voteB) is permissionless; vote tuple, nil ha… | `contracts/layer2/etna/EtnaStaking.sol:261`; `contracts/layer2/etna/iface/IEtnaStaking.sol:46`; `contracts/layer2/etna/libs/LibCometVote.sol:59` | `test/layer2/etna/EtnaStakingSlash.t.sol:57,98,546`; `test/layer2/etna/EtnaStakingVectors.t.sol:408` |  |
| STAKE-4.1-32 | Double-sign evidence predicate; generation at most the one onBlockStart stored | `contracts/layer2/etna/EtnaStaking.sol:273,279`; `contracts/layer2/etna/libs/LibCometVote.sol:81` | `test/layer2/etna/EtnaStakingSlash.t.sol:276,295,336`; `test/layer2/etna/EtnaStakingVectors.t.sol:297` |  |
| STAKE-4.1-33 | Both recovered signers must be one key; the lifetime key mapping gives the bond… | `contracts/layer2/etna/EtnaStaking.sol:628,638,641,644,654` | `test/layer2/etna/EtnaStakingSlash.t.sol:367,409,423,443` |  |
| STAKE-4.1-34 | Slash admission, principal zeroing, exitHeight, seat release, bounty and sink | `contracts/layer2/etna/EtnaStaking.sol:283,284,286,287,288,292,294,295` | `test/layer2/etna/EtnaStakingSlash.t.sol:57,85,89,93,485`; `test/layer2/etna/audit/EtnaStakingModelDiff.t.sol:309` |  |
| STAKE-4.1-35 | Membership or a seat is not proven; lower-height re-sign is not double | `contracts/layer2/etna/EtnaStaking.sol:281,638` | `test/layer2/etna/EtnaStakingSlash.t.sol:123,150,320` |  |
| STAKE-4.1-37 | L1 chain id and Inbox proxy address are immutables used to recompute chain_id | `contracts/layer2/etna/EtnaStaking.sol:104,107,639` | `test/layer2/etna/EtnaStakingConstructor.t.sol:14`; `test/layer2/etna/EtnaStakingSlash.t.sol:367` |  |
| COMM-4.3-8c | Fallback keys are not staked; a double sign is slashable only through a bond wi… | `contracts/layer2/etna/EtnaStaking.sol:642,644` | `test/layer2/etna/EtnaStakingSlash.t.sol:423` | clause: a key with no bond cannot be slashed; a bonded key can |
| FORF-4.4-1 | forfeit is callable only by the staking contract's owner, the DAO's L2 executio… | `contracts/layer2/etna/EtnaStaking.sol:299,305` | `test/layer2/etna/EtnaStakingForfeit.t.sol:44` |  |
| FORF-4.4-2 | Forfeiture targets a permanently issued bond id verified against L2 state at a… | `contracts/layer2/etna/EtnaStaking.sol:309` | `test/layer2/etna/EtnaStakingForfeit.t.sol:226` | clause: the target is the permanently issued bond id; the DAO's verification duty is the DAO's |
| FORF-4.4-3 | Authorization binds deployment/parameters; incident identity | `contracts/layer2/etna/EtnaStaking.sol:299,319` | `test/layer2/etna/EtnaStakingForfeit.t.sol:183` | clause: the contract keeps no incident state; authorization binding is the DAO's |
| FORF-4.4-4 | Five execution checks for forfeit; balance = effStake | `contracts/layer2/etna/EtnaStaking.sol:310,311,312,313` | `test/layer2/etna/EtnaStakingForfeit.t.sol:226,57` |  |
| FORF-4.4-5 | Exits stay punishable until withdrawal; neither a seat nor membership is needed | `contracts/layer2/etna/EtnaStaking.sol:309,318` | `test/layer2/etna/EtnaStakingForfeit.t.sol:109,139` |  |
| FORF-4.4-6 | validUntil is an absolute Unix timestamp compared with the L2 block.timestamp | `contracts/layer2/etna/EtnaStaking.sol:311` | `test/layer2/etna/EtnaStakingForfeit.t.sol:57` |  |
| FORF-4.4-7 | Penalty = ceil(balance*forfeitBps/10000) deducted from effStake, 0 < bps <= 100… | `contracts/layer2/etna/EtnaStaking.sol:315,316,160` | `test/layer2/etna/EtnaStakingForfeit.t.sol:76`; `test/layer2/etna/EtnaStakingVectors.t.sol:359`; `test/layer2/etna/EtnaStakingConstructor.t.sol:111` |  |
| FORF-4.4-9 | The whole penalty goes to slashSink, with no bounty | `contracts/layer2/etna/EtnaStaking.sol:322` | `test/layer2/etna/EtnaStakingForfeit.t.sol:76`; `test/layer2/etna/EtnaStakingVectors.t.sol:359` |  |
| FORF-4.4-10 | Post-authorization top-ups are included; no history | `contracts/layer2/etna/EtnaStaking.sol:312` | `test/layer2/etna/EtnaStakingForfeit.t.sol:161` |  |
| FORF-4.4-11 | Same transaction sets the flag and exitHeight; the seat is released | `contracts/layer2/etna/EtnaStaking.sol:317,318,320` | `test/layer2/etna/EtnaStakingForfeit.t.sol:76,139` |  |
| FORF-4.4-12 | Lifetime bondId flag starts false; only a recovery that discards its block remo… | `contracts/layer2/etna/EtnaStaking.sol:310,317,250` | `test/layer2/etna/EtnaStakingForfeit.t.sol:226`; `test/layer2/etna/invariants/EtnaStakingInvariant.t.sol:190` | clause on the contract; recovery discarding the block is node behaviour |
| FORF-4.4-15 | Double-sign may empty the bond; forfeit then fails on zero | `contracts/layer2/etna/EtnaStaking.sol:313,283` | `test/layer2/etna/EtnaStakingForfeit.t.sol:353,372,226` |  |
| FORF-4.4-16 | No nonce, revocation, queue, hold or extra delay; a never-reused bond id binds… | `contracts/layer2/etna/EtnaStaking.sol:299,310` | `test/layer2/etna/EtnaStakingForfeit.t.sol:226,310` |  |
| FORF-4.4-17 | Unexecuted authorization survives DAO change; expiry reverts | `contracts/layer2/etna/EtnaStaking.sol:311` | `test/layer2/etna/EtnaStakingForfeit.t.sol:57,183` |  |
| FORF-4.4-18 | Landing, generation change and recover do not invalidate | `contracts/layer2/etna/EtnaStaking.sol:299` | `test/layer2/etna/EtnaStakingForfeit.t.sol:183` | the staking contract reads no landing, generation or recovery state in forfeit |
| FORF-4.4-19 | Atomic ordering, reentrancy rejection and event fields | `contracts/layer2/etna/EtnaStaking.sol:306,316,317,318,319,320,322` | `test/layer2/etna/EtnaStakingForfeit.t.sol:266,389,76` |  |
| FORF-4.4-20 | Forfeit before withdrawal and after a planned recovery. Include pending release… | `contracts/layer2/etna/EtnaStaking.sol:313,299` | `test/layer2/etna/EtnaStakingForfeit.t.sol:201` | clauses: a withdrawn bond has no balance to take; single-bond API. Ordering, batch checks and rechecks bind the DAO |
| FORF-4.4-21 | A forfeited bond never holds a seat again; recovery discards forfeitures in the… | `contracts/layer2/etna/EtnaStaking.sol:318,216` | `test/layer2/etna/EtnaStakingForfeit.t.sol:76`; `test/layer2/etna/EtnaStakingLifecycle.t.sol:53` | clause: the exit forfeiture sets is never reversed, so no top-up can seat the bond again; recovery discarding it is node behaviour |
| RECOV-8-42 | recover slashes, forfeits and exits no bond; forfeiture and double-sign evidenc… | `contracts/layer1/etna/impl/EtnaInbox.sol:285` | `test/layer1/etna/EtnaInboxRecover.t.sol:183` | recover makes no external call and the staking contract reads no Inbox state |
| RECOV-8.1-11 | recover neither executes nor cancels a forfeiture authorization; a discarded fo… | `contracts/layer1/etna/impl/EtnaInbox.sol:285` | `test/layer1/etna/EtnaInboxRecover.t.sol:183` | recover touches no forfeiture state; that state lives only on L2 |
| RECOV-8.3-15 | Recovery nonce is independent of the 4.4 bondId forfeiture flag | `contracts/layer1/etna/impl/EtnaInbox.sol:138`; `contracts/layer2/etna/EtnaStaking.sol:55` | `test/layer1/etna/EtnaRecoveryAuthorization.t.sol:42`; `test/layer2/etna/EtnaStakingForfeit.t.sol:226` | the nonce is Inbox storage on L1 and the flag staking storage on L2; neither contract reads the other |
| SYNC-9.1-7 | Anyone may submit same-round conflicting votes to slashDoubleSign in an L2 tran… | `contracts/layer2/etna/EtnaStaking.sol:261` | `test/layer2/etna/EtnaStakingSlash.t.sol:57,75` |  |
| SYNC-9.1-8 | Retention and submission are independent of the local pool's age limits and tra… | `contracts/layer2/etna/EtnaStaking.sol:283,284` | `test/layer2/etna/EtnaStakingSlash.t.sol:485,123` | clause: evidence is accepted until the bond is withdrawn; retention binds nodes and reporters |
| SYNC-9.1-10 | Different BlockIDs across rounds are not automatically double signing | `contracts/layer2/etna/EtnaStaking.sol:274` | `test/layer2/etna/EtnaStakingSlash.t.sol:295` |  |
| START-10-15 | Appendix A's chain_id is exactly 48 ASCII bytes | `contracts/layer2/etna/libs/LibCometVote.sol:52` | `test/layer2/etna/EtnaStakingVectors.t.sol:317` | clause: the staking contract's chain_id is 5 + 43 bytes |
| PARAM-11-12 | forfeitBps: 0 to 10000; proceeds to slashSink; no extra delay | `contracts/layer2/etna/EtnaStaking.sol:134,160,322` | `test/layer2/etna/EtnaStakingConstructor.t.sol:111`; `test/layer2/etna/EtnaStakingForfeit.t.sol:76` |  |
| ENC-A-6 | chainDomain: keccak256 over V1 tag, L1/L2 chain ids, inbox, generation | `contracts/layer2/etna/libs/LibCometVote.sol:36,46` | `test/layer2/etna/EtnaStakingVectors.t.sol:317` |  |
| ENC-A-7 | chain_id: "etna-" plus unpadded base64url of chainDomain, 48 bytes | `contracts/layer2/etna/libs/LibCometVote.sol:52` | `test/layer2/etna/EtnaStakingVectors.t.sol:317` |  |
| ENC-A-8 | chain_id: RFC 4648 section 5 alphabet, canonical zero pad bits, no padding | `contracts/layer2/etna/libs/LibCometVote.sol:54` | `test/layer2/etna/EtnaStakingVectors.t.sol:317` |  |
| ENC-A-9 | inbox is the EtnaInbox proxy; generation starts at 0, never wraps or decreases | `contracts/layer2/etna/EtnaStaking.sol:107,639`; `contracts/layer1/etna/impl/EtnaInbox.sol:521` | `test/layer2/etna/EtnaStakingConstructor.t.sol:14`; `test/layer1/etna/EtnaInboxRecover.t.sol:152` |  |
| ENC-A-43 | voteSignBytes: uvarint(len(cv)) // cv, as CometBFT VoteSignBytes | `contracts/layer2/etna/libs/LibCometVote.sol:120` | `test/layer2/etna/EtnaStakingVectors.t.sol:297` |  |
| ENC-A-44 | cv: Protobuf fields for type, height, round, blockId, timestamp, chainId | `contracts/layer2/etna/libs/LibCometVote.sol:106,130` | `test/layer2/etna/EtnaStakingVectors.t.sol:297`; `test/layer2/etna/EtnaStakingSlash.t.sol:180` |  |
| ENC-A-45 | cv: numeric fields in [] omitted when zero, hash fields only when empty; len is… | `contracts/layer2/etna/libs/LibCometVote.sol:146,153,161,174,182` | `test/layer2/etna/EtnaStakingVectors.t.sol:297`; `test/layer2/etna/LibCometVote.t.sol:39`; `test/layer2/etna/EtnaStakingSlash.t.sol:98` |  |
| ENC-A-46 | signer: ecrecover over keccak256(voteSignBytes); 65-byte R//S//V | `contracts/shared/etna/LibEtnaKeys.sol:81,110`; `contracts/layer2/etna/EtnaStaking.sol:654` | `test/layer2/etna/EtnaStakingSlash.t.sol:459,180` |  |

Also counted in this topic, with their evidence under the topic named in brackets: COMP-2-6 (4), CONS-3.1-3 (4), STAKE-4.1-21 (4), STAKE-4.1-24 (4), STAKE-4.1-37a (4), STAKE-4.1-40 (4), STAKE-4.2-4 (5), STAKE-4.2-6 (5), FORF-4.4-13 (5), FORF-4.4-14 (4), RECOV-8-59 (5), RECOV-8.3-18 (2), PARAM-11-11 (4), PARAM-11-14 (2), ENC-A-54 (4), ENC-A-55 (4).

### Topic 7: Anchorless SignalService

Code: `contracts/shared/signal/EtnaSignalService.sol` (119 lines) over `contracts/shared/signal/SignalService.sol`: `saveCheckpoint` (`SignalService.sol:178-184`), `_storeCheckpoint` (`EtnaSignalService.sol:60-67`), `_getCheckpoint` (`:70-79`), `_getStateRoot` (`:82-90`), `getStateRoot` (`:37-39`), `proveSignalReceived` (`:44-57`), `_verifySignalReceived` (`:94-106` and `SignalService.sol:277-313`), `_beaconRoot` (`EtnaSignalService.sol:112-116`).

- Who may save a checkpoint, and when that closes. L1: only the immutable syncer, the Etna Inbox (`SignalService.sol:179`), which saves at activation of a new network (`EtnaInbox.sol:217`), for a landing (`:600`) and, before the start is written, for the Unzen Inbox (`:258`); the store never closes. L2: only the `Anchor`, and only in a block whose own EIP-4788 root reads as exactly one zero word; a failed read, a short return and a nonzero root all revert with `SS_CHECKPOINTS_CLOSED` (`EtnaSignalService.sol:61-64`).
- Root resolution: a checkpoint first, for ids up to 2^48 − 1; on L2 otherwise EIP-4788 with the full uint64 id; a zero or failed result reverts with `SS_CHECKPOINT_NOT_FOUND` (`:83-89`). On L2 both sources hold L1 state roots, so the order does not change what a proof can show.
- No cache: an empty proof reverts before the base contract can consult `_receivedSignals` (`:104`); `proveSignalReceived` verifies and returns 0 without a write (`:44-57`).
- Storage: only the state-root word of a record is written (`:66`); `getCheckpoint` returns hash 0 and reverts for a zero root (`:76-78`); `CheckpointSaved` carries the supplied hash (`SignalService.sol:183`). `forge inspect` shows no slot added to the base layout.
- Pause: `verifySignalReceived` and `proveSignalReceived` are gated (`SignalService.sol:144`, `EtnaSignalService.sol:52`); `saveCheckpoint`, `getCheckpoint` and `getStateRoot` are not, so a paused SignalService still accepts the checkpoint of a landing (MODEL-1-3).
- The repository test `test/layer2/core/EtnaGenesis.t.sol:34` runs the cutoff against the published EIP-4788 bytecode installed from the built genesis.

| Rule | Subject (INDEX title, a label and not rule text) | Code | Test | Clause or note |
| --- | --- | --- | --- | --- |
| COMP-2-7 | SignalService: stores the L2 stateRoot by height for the bridge, including Unze… | `contracts/shared/signal/SignalService.sol:178`; `contracts/shared/signal/EtnaSignalService.sol:60,70`; `contracts/layer1/etna/impl/EtnaInbox.sol:253,600` | `test/shared/signal/SignalService.t.sol:307,325`; `test/layer1/etna/audit/EtnaHandoffRealUnzen.t.sol:33` | L1 store written only by the Inbox: activate, land and the pre-start forwarder |
| CONS-3.2-6 | parentBeaconBlockRoot: anchor L1 stateRoot written into EIP-4788 | `contracts/shared/signal/EtnaSignalService.sol:82,112` | `test/shared/signal/SignalService.t.sol:358`; `test/layer2/core/EtnaGenesis.t.sol:34` | clause: an L2 contract verifies L1 storage proofs against the EIP-4788 root keyed by the L2 timestamp |
| RECOV-8-27a | Derived authorizations: RETRIABLE messages need a fresh proof; no received-sign… | `contracts/shared/signal/EtnaSignalService.sol:94,104,44` | `test/shared/signal/SignalService.t.sol:385,164` | clause: no received-signal cache and an empty proof is rejected; the rollback itself is a future upgrade |

Also counted in this topic, with their evidence under the topic named in brackets: MODEL-1-3 (1), LAND-6.1-9 (1), PROOF-6.2-7 (1), START-10-5 (3).

ANCHORLESS.md statements that bind the SignalService contracts (41, all reviewed). "§" is the section of ANCHORLESS.md; the quoted words are the start of the sentence. `SS` is `contracts/shared/signal/SignalService.sol`, `ESS` is `contracts/shared/signal/EtnaSignalService.sol`, `EI` is `contracts/layer1/etna/impl/EtnaInbox.sol`, `T` is `test/shared/signal/SignalService.t.sol`, `G` is `test/layer2/core/EtnaGenesis.t.sol`, `H` is `test/layer1/etna/audit/EtnaHandoffRealUnzen.t.sol`.

| # | Statement | Code | Test |
| --- | --- | --- | --- |
| 1 | §3 "Because the root is in `parentBeaconBlockRoot`" (the contract at `0x000F3df6…Beac02`, keyed by the L2 block timestamp) | `ESS:13,62,87,113` | `T:358`; `G:15,34` |
| 2 | §3 "There is no new system call into the `SignalService`" | `ESS:44-57`; `SS:108,178` (no system-caller entry point exists) | by inspection |
| 3 | §4 "L1 and L2 use the same EtnaSignalService implementation and storage layout." | `ESS:12-32` | `T:286,325,334` |
| 4 | §4 "Each stores only the counterpart chain's state root under the checkpoint height." | `ESS:66` | `T:307` |
| 5 | §4 "Both expose `getStateRoot(uint64)` with the same lookup and missing-root behavior as signal verification." | `ESS:37-39,82-90`; `SS:305` | `T:325,358` |
| 6 | §4 "The `SignalService` resolves every root itself" | `ESS:82-90` | `T:325,334,358` |
| 7 | §4 "One immutable flag, `usesBeaconRoots`, turns on the L2 behavior" | `ESS:16,31,61-64` | `T:334` |
| 8 | §4 "It reads the boundary from the block, so no contract holds the fork time"; §4 "Fork time: no L2 contract holds it." | `ESS:23-32,62` (no time is stored or passed in) | `T:334`; `G:34` |
| 9 | §4 the table of immutables and "These are all of the immutables the `SignalService` declares itself"; "They are fixed at implementation deployment, with no setter." | `SS:37,40,43,87-94`; `ESS:16,23-32` | `T:411,435` |
| 10 | §4 "With `usesBeaconRoots` false, as on L1, the checkpoint store is the only root source and never closes." | `ESS:61,86` | `T:325,307` |
| 11 | §4 "With it true, as on L2, the store closes by itself at the first Etna block" | `ESS:61-64` | `T:334`; `G:34` |
| 12 | §4 "Every `SignalService` has one syncer and reads no Inbox state" | `SS:37,179` (no call to an Inbox in either file) | `T:55,307` |
| 13 | §4 listing "A failed read rejects as well, so a missing EIP-4788 contract fails closed." | `ESS:62-63,113-115` | `T:334`; `G:34` |
| 14 | §4 "Proof format: the existing single-hop `HopProof`." | `SS:296-297` | `T:169` |
| 15 | §4 "The `SignalService` uses a checkpoint when it holds one for that id and reads EIP-4788 otherwise" | `ESS:83-88` | `T:334,358` |
| 16 | §4 "`rootHash` must equal the resolved root, and the account and storage proofs are checked against the counterpart `SignalService`." | `SS:305-312` | `T:210,246` |
| 17 | §4 "No caller-supplied L1 number, hash or root is trusted." | `SS:305-308` | `T:210,358` |
| 18 | §4 "No new checkpoints from the fork on: the L2 `SignalService` saves none in an Etna block." | `ESS:61-64` | `T:334`; `G:34` |
| 19 | §4 "The checkpoints it saved before the fork stay usable in proofs" | `ESS:83-85` | `T:334` |
| 20 | §4 "Root resolution: `_verifySignalReceived` uses `_getStateRoot` for both the `rootHash` comparison and Merkle-proof verification." | `SS:305-312` | `T:246,358` |
| 21 | §4 "The `uint48` bound belongs only to the checkpoint lookup; the EIP-4788 path takes the full `uint64` timestamp." | `ESS:83-88` | `T:358,325` |
| 22 | §4 "An id with no checkpoint and no live EIP-4788 entry, a missing return value or a zero root rejects the proof with `SS_CHECKPOINT_NOT_FOUND`" | `ESS:89,113-115` | `T:358,195` |
| 23 | §4 "No received-signal cache: the `SignalService` checks every proof against a root it resolves and writes nothing when it accepts one." | `ESS:44-57` | `T:385` |
| 24 | §4 "It rejects an empty proof with `SS_EMPTY_PROOF`, including for a signal that an Unzen implementation cached as received." | `ESS:104` | `T:385,164` |
| 25 | §4 "`proveSignalReceived` verifies exactly like `verifySignalReceived` and returns 0" | `ESS:44-57` | `T:385,358` |
| 26 | §4 "Checkpoint authorization: the shared implementation accepts checkpoints only from `_authorizedSyncer`, while its checkpoint store is open." | `SS:179`; `ESS:61-64` | `T:307,334` |
| 27 | §4 "Storage: the shared `SignalService` keeps checkpoints in its current `VERSION` storage namespace, and the received-signal mapping of earlier implementations keeps its slot, unused; immutables add no proxy storage slots." | `SS:52,68-74`; `ESS:66,76,84`; command 13 | `T:286,385` |
| 28 | §4 "L1 keeps `VERSION = 1` so Unzen roots stay readable." | `SS:52` | `T:286`; `H:33` |
| 29 | §4 "The record retains its old block-hash word and writes only the following stateRoot word."; "A nonzero stateRoot marks an existing record." | `ESS:66,76-77` | `T:286,307` |
| 30 | §4 "The three-field checkpoint ABI is preserved: `getCheckpoint` returns zero in its hash field, including for legacy records" | `ESS:70-79` | `T:286,307`; `H:33` |
| 31 | §4 "`CheckpointSaved` still emits the caller-supplied hash for indexers." | `SS:183` | `T:307` |
| 32 | §8 "Checkpoint cutoff: the L2 `SignalService` rejects every `saveCheckpoint` in an Etna block" | `ESS:61-64` | `T:334`; `G:34` |
| 33 | §8 "Checkpoints: the checkpoints the upgraded L2 `SignalService` saved before the fork stay in storage and usable in proofs; from the fork on it saves none." | `ESS:61-67,83-85` | `T:334` |
| 34 | §8 "`SignalService.saveCheckpoint` and its authorized syncer stay for L1, where the EtnaInbox saves L2 → L1 checkpoints above the Etna start and forwards the Unzen Inbox's checkpoints only before the Etna start is written" | `SS:178-184`; `EI:600-604,253-259` | `H:33`; `test/layer1/etna/EtnaInboxSwitch.t.sol:293,301,315` |
| 35 | §8 "Storage namespace: The shared `SignalService` uses the `VERSION` storage namespace" (the flat-mapping predecessor on L2 is not in the repository; section 4, limit 3) | `ESS:66,76,84` | `T:286` |
| 36 | §8, upgrade order step 3, "In every block before Etna the new implementation accepts the `Anchor`'s checkpoints and resolves roots from them as before" | `ESS:60-67,82-85` | `T:334` |
| 37 | §8, step 6, "Every later L2 `SignalService` implementation keeps the checkpoint cutoff and the EIP-4788 root path." (the implementation at SHA has both) | `ESS:61-64,86-88` | `T:334,358` |
| 38 | §10 "Proof checks: `rootHash` must equal the resolved root, the account proof must be non-empty, and an exclusion proof reverts." | `SS:301-312` | `T:182,210,246` |
| 39 | §10 "The signal slot hashes the source chain ID, app and signal, so a proof cannot be reused for another chain." | `SS:164-175,290` | `T:246` |
| 40 | §10 "Fork boundary: the L2 `SignalService` closes its checkpoint store in every block whose own EIP-4788 root is nonzero"; §10 "A missing or overwritten entry reverts, and a missing EIP-4788 contract fails closed." | `ESS:61-64,86-89` | `T:334,358`; `G:34` |
| 41 | §10 "Storage reset: … no Etna `SignalService` reads a cached signal on either chain" | `ESS:104-105` | `T:385` |

### Shared: storage, encodings, access, upgrades and sequences

**Storage (Appendix B).**

- Inbox: `forge inspect EtnaInbox storage-layout` and `EtnaInbox_Layout.sol` agree with Appendix B: 251 `_recoveryGeneration` (uint48), 252 `_configHash`, 253 and 254 `_lastCheckpoint` (height, hash), 255 `_fallbackKeysHash`, 256 `_minTotalStake`, 257 `_landings`, 258 `_generations`, 259 `_recoveryNonce`, 260 `_rulesSchedule`, 261 the fallback key array (a recorded README choice), `__gap[39]` from 262 (`EtnaInbox.sol:116-146`).
- Packing: a landing record's first word is `parentHeight` in bits 0 to 47 and `generation` in bits 48 to 95, followed by the EL hash and the Comet hash (`IEtnaInbox.sol:85-93`); a generation record is five words, the fifth holding `maxAnchorAge` in its low 48 bits (`:96-106`); slot 260 packs four uint48 fields from bit 0 (`:73-82`), and the emitted word is built the same way (`EtnaInbox.sol:545-546`). The repository's vector tests assert these words against `testdata/etna_vectors/vectors.json`.
- Staking: the namespace base equals `erc7201("taiko.etna.staking")` (command 14). From the struct at `EtnaStaking.sol:38-58`: T `snapshotHeight`, T + 1 `snapshotTotalStake`, T + 2 the key-to-seat mapping (`holdsSeat` in bits 0 to 7, `seat` in bits 8 to 15), T + 3 + 2s the record of seat s (`ckX`, then `ckPrefix` in bits 0 to 7 and `power` in bits 8 to 71), T + 259 the key-to-bond lookup, T + 260 bonds, T + 261 the bond count, T + 262 to T + 389 the seat table, T + 390 to T + 397 the miss counts, T + 398 occupancy (128 bits), last generation (48) and last full store height (48), T + 399 the forfeiture flags, T + 400 `minStake`, T + 401 the allowlist. T to T + 258 are the words nodes and guests read (STOR-B-21); the rest is the README's recorded layout.
- SignalService: slots 251 and 252 retired, 253 `_receivedSignals` (unused by Etna), 254 `_checkpoints` under `VERSION`, `__gap[46]` (`SignalService.sol:61-76`).

**Encodings (Appendix A).** Config hash: `keccak256(abi.encode("ETNA_CONFIG_V1", l2ChainId, etnaStaking, U))` (`EtnaInbox.sol:206-208`). Fallback key hash: `keccak256(abi.encode("ETNA_FALLBACK_KEYS_V1", keys))` (`:678`). Cut leaf and cut hash (`:477`, `:276`). Statement (`:565-581`). Chain domain and chain id: `keccak256(abi.encode(tag, l1ChainId, l2ChainId, inbox, generation))` and `"etna-"` plus unpadded base64url, 48 bytes (`LibCometVote.sol:46`, `:53-54`). Register digest: EIP-712 with name `EtnaStaking`, version `1`, the chain id and the proxy (`EtnaStaking.sol:408-414`). `onBlockStart` calldata and the four event topics: commands 15 and 16.

**Access, ETH and pause, for every external function.** No in-scope contract has a `payable` function, `receive` or `fallback` of its own. A bare line number in the first column is a line of the named contract's own file.

| Contract and function | Caller | Before initialization or activation | Pause |
| --- | --- | --- | --- |
| `EtnaInbox.init` (`:197`) | anyone, once; reverts on the implementation (`EssentialContract.sol:142`) | sets the owner | none |
| `EtnaInbox.activate` (`:202`) | owner, once | reverts before `init` (no owner) | none |
| `EtnaInbox.setEtnaGenesis` (`:228`) | `genesisSetter` | `NotInitialized` before `activate` | none |
| `EtnaInbox.saveCheckpoint` (`:253`) | the Unzen Inbox | open until the start is written, also before `init` and `activate` (START-10-5: "reverts for no other reason") | none |
| `EtnaInbox.land` (`:262`) | anyone | `MissingParentLanding` until the start is written | none (MODEL-1-3) |
| `EtnaInbox.recover` (`:285`) | owner | `StartNotWritten` until the start is written | none |
| `EtnaInbox.scheduleRules`, `scheduleStop` (`:314`, `:343`) | owner | `NotInitialized` before `activate`; allowed between `activate` and the start write | none |
| `EtnaInbox.setFallbackKeys`, `setMinTotalStake`, `invalidateRecoveryNonce` (`:356`, `:363`, `:370`) | owner | `NotInitialized` before `activate` | none |
| `EtnaStaking.init` (`:185`) | anyone, once; reverts on the implementation | sets the owner and `minStake ≥ vpUnit` | none |
| `EtnaStaking.register`, `topUp`, `requestExit` (`:191`, `:213`, `:229`) | anyone; the bond owner for the last two | on a proxy that was never initialized `minStake` is 0; the genesis generator and `init` prevent that state | none |
| `EtnaStaking.withdraw` (`:240`) | the owner while the balance is positive, anyone at balance 0 | | none |
| `EtnaStaking.slashDoubleSign` (`:261`) | anyone | `FutureGeneration` for a generation above the stored one | none |
| `EtnaStaking.forfeit`, `setMinStake` (`:299`, `:326`) | owner | | none |
| `EtnaStaking.setKeyAllowed` (`:331`) | `registrar`; nobody while it is zero | | none |
| `EtnaStaking.onBlockStart` (`:338`) | `0xff…fe` | | none |
| `SignalService.saveCheckpoint` (`SignalService.sol:178`) | the immutable syncer | | none |
| `verifySignalReceived`, `proveSignalReceived` (`SignalService.sol:135`, `EtnaSignalService.sol:44`) | anyone | | revert while paused |
| `sendSignal`, `getCheckpoint`, `getStateRoot` | anyone | | none |
| inherited `pause`, `unpause` (`EssentialContract.sol:150,159`) | owner; for the SignalService also its `pauser` (`SignalService.sol:201`) | | |
| inherited `upgradeTo`, `upgradeToAndCall`, `transferOwnership`, `acceptOwnership`, `renounceOwnership` | owner (the pending owner for `acceptOwnership`) | | none |

`upgradeToAndCall` is `payable` in OpenZeppelin 4.9.6, and it always delegatecalls the new implementation, which has no payable function other than `upgradeToAndCall` itself and no fallback, so a call with value reverts (LAND-6.1-1a; `test/layer1/etna/EtnaInboxGenesis.t.sol:229,304`).

**Initialization and upgrade.** All three implementations disable initializers in the constructor (`EssentialContract.sol:141-143`), so `init` and `activate` revert on an implementation (`EtnaInboxGenesis.t.sol:132,253`) and run once on a proxy (`:126,258`). The config hash is computed from the immutables and is not an input (`EtnaInbox.sol:206-210`). A staking implementation called directly works on its own storage and cannot reach the proxy's.

**External calls.** Token: `safeTransferFrom` and `safeTransfer`, after the state changes, under the reentrancy lock. Slash sink: receives plain ERC-20 transfers; a failing transfer reverts the call, which for `onBlockStart` is the failure CONS-3.2-13 defines. Proof verifier: STATICCALL. SignalService: called by the Inbox after its own writes, inside the lock; a revert undoes the whole call. Unzen Inbox views: read before any write in `setEtnaGenesis`; a revert or a short return reverts the call.

**Arithmetic and bounds.** Heights below 2^48 (`EtnaInbox.sol:450`); the uint48 casts at `:487`, `:589` and `:594` follow that check or the parameter type; schedule sums in uint256 (`:324`, `:346`); basis-point products through 512-bit `Math.mulDiv`, rounding up for penalties and forfeitures and down for the bounty (`EtnaStaking.sol:288`, `:315`, `:565`); voting power through `SafeCast.toUint64` (`:608`), with `vpUnit ≥ 867,361,738` (`:152`); loops bounded by `nMax ≤ 128`, by 8 counter words, by 128 fallback keys and by `maxBatchBlocks ≤ 8,044` leaves.

**Sequences across contracts and topics.** Where each sequence of the prompt's list was checked:

- Forwarder, start write and first landing: topic 3, and `test/layer1/etna/audit/EtnaHandoffRealUnzen.t.sol:33` with the real Unzen Inbox and SignalService.
- `land` against `recover` and the recovery nonce: topic 2. A landing changes c and voids an authorized `recover` (`EtnaInbox.sol:518`); `recover` changes the generation and voids a pending landing proof (`:569`); the three functions share one reentrancy lock.
- Schedule and cancel against the generation: both schedule calls compare `expectedGeneration` with slot 251 before anything else (`:686`), so a call authorized for one generation reverts after a `recover`.
- Registration, top-up, exit and withdrawal around a snapshot boundary and the first block of a generation: the model test moves the block number across multiples of 128 and raises the generation at random (`test/layer2/etna/audit/EtnaStakingModelDiff.t.sol:60-62`) and compares the snapshot records after every block-start call.
- A `minStake` raise against seats, miss penalties against exit, and double-sign slashing, forfeiture and withdrawal in every order: topics 4, 5 and 6, and the model test.
- Evidence across generations: topic 6 (`EtnaStaking.sol:279`, `:638-640`).
- Who may save a checkpoint on L1 and on L2, and when that closes: topic 7.

| Rule | Subject (INDEX title, a label and not rule text) | Code | Test | Clause or note |
| --- | --- | --- | --- | --- |
| ENC-A-1 | APP_VERSION=1, versioned domain tags V1, envelope/payload prefix 0x06 | `contracts/layer1/etna/impl/EtnaInbox.sol:50,53,69`; `contracts/layer2/etna/libs/LibCometVote.sol:18` | `test/layer1/etna/EtnaVectors.t.sol:440` | clause: every domain tag the contracts use is a V1 tag |
| ENC-A-2 | Config is four words (128 bytes) | `contracts/layer1/etna/impl/EtnaInbox.sol:206` | `test/layer1/etna/EtnaVectors.t.sol:181` |  |
| ENC-A-3 | Slot 257 holds three words | `contracts/layer1/etna/iface/IEtnaInbox.sol:85` | `test/layer1/etna/EtnaVectors.t.sol:83` |  |
| ENC-A-5 | Protocol hashes: abi.encode; right-zero-padded bytes32 tags; two excepted lists | `contracts/layer1/etna/impl/EtnaInbox.sol:206,276,581,639,678`; `contracts/layer2/etna/libs/LibCometVote.sol:46` | `test/layer1/etna/EtnaVectors.t.sol:440,219` |  |
| STOR-B-2 | Slots 251/252: recoveryGeneration and configHash, nonzero exactly when the Inbo… | `contracts/layer1/etna/impl/EtnaInbox.sol:117,120,210` | `test/layer1/etna/EtnaVectors.t.sol:45`; `test/layer1/etna/EtnaInboxGenesis.t.sol:141` |  |
| STOR-B-3 | Slots 253/254: lastCheckpoint height and hash | `contracts/layer1/etna/impl/EtnaInbox.sol:123` | `test/layer1/etna/EtnaVectors.t.sol:45` |  |
| STOR-B-5 | Slots 255/256: fallbackKeysHash and minTotalStake, in every anchor witness; the… | `contracts/layer1/etna/impl/EtnaInbox.sol:126,129,144` | `test/layer1/etna/EtnaVectors.t.sol:45`; `test/layer1/etna/invariants/EtnaInboxInvariant.t.sol:156` |  |
| STOR-B-9 | Slot 257: landing record, three words per height, start record and retention | `contracts/layer1/etna/impl/EtnaInbox.sol:132,496,593`; `contracts/layer1/etna/iface/IEtnaInbox.sol:85` | `test/layer1/etna/EtnaVectors.t.sol:83`; `test/layer1/etna/invariants/EtnaInboxInvariant.t.sol:102` |  |
| STOR-B-13 | Slot 258: generation record, five words: start height, L1 block, L1 time, fallb… | `contracts/layer1/etna/impl/EtnaInbox.sol:135,301,488,697`; `contracts/layer1/etna/iface/IEtnaInbox.sol:96` | `test/layer1/etna/EtnaVectors.t.sol:114`; `test/layer1/etna/invariants/EtnaInboxInvariant.t.sol:128` |  |
| STOR-B-15 | Slot 259: recoveryNonce starts at 0, monotone, not in anchor witnesses | `contracts/layer1/etna/impl/EtnaInbox.sol:138,300,377` | `test/layer1/etna/EtnaVectors.t.sol:45`; `test/layer1/etna/EtnaRecoveryAuthorization.t.sol:60` |  |
| STOR-B-15a | Slot 260: the rules schedule, zero at initialization, owner-written, in every a… | `contracts/layer1/etna/impl/EtnaInbox.sol:141,543,310,339,352` | `test/layer1/etna/EtnaVectors.t.sol:73`; `test/layer1/etna/EtnaInboxRulesSchedule.t.sol:27` |  |
| STOR-B-18 | For recovery, Inbox stores only the nonce: no queue or scheduling; slot 260 is… | `contracts/layer1/etna/impl/EtnaInbox.sol:138` | `test/layer1/etna/EtnaVectors.t.sol:45` | the Inbox declares no other recovery storage (forge inspect) |
| STOR-B-20 | Staking contract on L2 uses ERC-7201 namespace taiko.etna.staking with base slo… | `contracts/layer2/etna/EtnaStaking.sol:37,77,422` | `test/layer2/etna/EtnaStakingVectors.t.sol:144` |  |
| STOR-B-21 | Nodes and guests read only T, T+1, the key-to-seat mapping at T+2 and the 128 s… | `contracts/layer2/etna/EtnaStaking.sol:38,40,42,44,46` | `test/layer2/etna/EtnaStakingVectors.t.sol:144`; `test/layer2/etna/EtnaStakingLayout.t.sol:11` |  |
| STOR-B-21a | Seat records: both words zero is an empty seat; nonzero unused bits make the ca… | `contracts/layer2/etna/EtnaStaking.sol:599,601` | `test/layer2/etna/invariants/EtnaStakingInvariant.t.sol:144`; `test/layer2/etna/EtnaStakingOnBlockStart.t.sol:443` |  |
| STOR-B-21b | Only onBlockStart writes T, T+1 and the records; the key-to-seat mapping is liv… | `contracts/layer2/etna/EtnaStaking.sol:349,596,611,496,517` | `test/layer2/etna/EtnaStakingLayout.t.sol:11`; `test/layer2/etna/invariants/EtnaStakingInvariant.t.sol:85` |  |
| STOR-B-22 | exitHeight = 2^48 - 1 means no exit is set | `contracts/layer2/etna/EtnaStaking.sol:65,466` | `test/layer2/etna/EtnaStakingRegister.t.sol:44,393` |  |
| STOR-B-23 | Packed fields laid out in listed order from the least-significant bit (Inbox wo… | `contracts/layer1/etna/iface/IEtnaInbox.sol:73,85,96`; `contracts/layer2/etna/EtnaStaking.sol:26,31` | `test/layer1/etna/EtnaVectors.t.sol:73`; `test/layer2/etna/EtnaStakingVectors.t.sol:144` |  |
| STOR-B-24 | ckPrefix, holdsSeat and seat 8 bits, power 64 bits, other packed fields 48 bits… | `contracts/layer1/etna/iface/IEtnaInbox.sol:73,85,96`; `contracts/layer2/etna/EtnaStaking.sol:26,31` | `test/layer1/etna/EtnaVectors.t.sol:73`; `test/layer2/etna/EtnaStakingVectors.t.sol:144` |  |
| STOR-B-25 | Writing a value wider than its packed field reverts | `contracts/layer1/etna/impl/EtnaInbox.sol:314,450,521,174`; `contracts/layer2/etna/EtnaStaking.sol:608` | `test/layer1/etna/EtnaInboxLand.t.sol:166`; `test/layer1/etna/EtnaInboxRulesSchedule.t.sol:61`; `test/layer2/etna/EtnaStakingOnBlockStart.t.sol:522`; `test/layer1/etna/EtnaInboxRecover.t.sol:152` |  |

## 6. Track A findings

None. No contract issue confirmed.

Every candidate I raised during the review was either cleared by the rule's full text, a recorded choice in the contracts README, the trust model or another guard on the call path (section 8), or turned out to be a question about the specification and is in section 7.

## 7. Track B questions

### B-01: Does `land` owe an "Unzen start check" at c = S, as vector 6.e of LAND-6.1-6 says, or none, as SPEC.md's check list and vectors 10.c and 8a.e say?

- Kind: asset-mismatch
- Text:
  - `docs/etna/rules/vectors/6.1.md:69`, vector 6.e (reject): "on a switching network at c = S, an implementation omits the Unzen start check", expected "violates LAND-6.1-6".
  - SPEC.md LAND-6.1-6 to LAND-6.1-8 (`SPEC.md:285`): "The checks are, in order: range and parent record; the leaves are exactly those of the heights strictly inside (p,h) and the leaf at c matches the current checkpoint record; reference block and blobs; computing cutHash and verifying both proofs."
  - SPEC.md LAND-6.1-10 (`SPEC.md:287`): "The reference Solidity in the toggle below lists every check land performs; the checks are normative." The listing reads no Unzen state.
  - SPEC.md LAND-6.1-8a (`SPEC.md:555`): "Before writing any state, `setEtnaGenesis` reads the live Unzen Inbox's `getCoreState()` and requires `nextProposalId == lastFinalizedProposalId + 1`". The Unzen checks belong to the start write.
  - `docs/etna/rules/vectors/6.1.md:110`, vector 10.c (reject): "the implementation performs a check that the toggle does not list", expected "violates LAND-6.1-10 (\"lists every check land performs\")".
  - `docs/etna/rules/vectors/10.md:103`, vector 8a.e (accept): "After the start has been written, perform the ordinary first landing from S with valid Etna proofs.", expected "The landing uses the landing record at S and the guest check at S. It requires no further Unzen read."
- Scenario: a switching network. The designated multisig has called `setEtnaGenesis(S)`, so the start is written and `lastCheckpoint.height = S`. A lander calls `land` with `parentHeight = S` and valid proofs. Tested against vector 6.e, the implementation must make an Unzen check in this call. Tested against vectors 10.c and 8a.e, it must make none. No implementation passes all three.
- Why it matters: the vectors are the test oracles of the conformance work. A suite built from them fails the contract at SHA on 6.e, or fails an implementation that adds an Unzen read to `land` on 10.c and 8a.e.
- Code today: `land` reads no Unzen state (`contracts/layer1/etna/impl/EtnaInbox.sol:262-282` with its helpers at `:436-481` and `:555-640`). The only Unzen reads are in `setEtnaGenesis` (`:235-247`). The repository test `test/layer1/etna/EtnaInboxSwitch.t.sol:349` (`test_land_FirstLandingReadsNoUnzenState`) asserts it, and `test/layer1/etna/audit/EtnaHandoffRealUnzen.t.sol:33` lands from S against the real Unzen Inbox.
- Would close it: remove vector 6.e, or reword it to name a check that SPEC.md states and the component that makes it (the guest's check at S is PROOF-6.2-46a, `SPEC.md:399`, and is not a check of `land`); or state in SPEC.md 6.1 which Unzen check `land` makes.
- Existing question: none
- Raised by: claude-fable-5-2 (dantaik)

### B-02: Is double-sign evidence whose votes have height 0, a height of 2^63 or more, or a round of 2^31 or more slashable or rejected?

- Kind: gap
- Text:
  - STAKE-4.1-31 (`SPEC.md:162`): "Each vote gives its type, height, round, block id (hash and part set header; both hashes empty and total zero for nil; each hash is empty or exactly 32 bytes, including all-zero bytes), timestamp (the vote's own int64 seconds and int32 nanoseconds, so that a vote timestamped before 1970 is covered; appendix A) and 65-byte signature."
  - STAKE-4.1-32 (`SPEC.md:167`): "Both votes have the same type, prevote (1) or precommit (2), and the same height and round, with different block ids."
  - ENC-A-44 (`SPEC.md:879-887`): "`cv = [0x08 varint type] || [0x11 int64_le(height)] || [0x19 int64_le(round)]`", continuing with the block id, timestamp and chain id fields.
  - ENC-A-45 (`SPEC.md:889-895`): "numeric fields in [ ] are omitted when zero" and "every int64 and int32 value is encoded this way, with no range check, including timestamps that stock CometBFT itself would not sign: only the key holder can have signed them". The second sentence stands in the comment on `seconds` and `nanos`.
  - No rule states a range for a vote's height or round. No vector of STAKE-4.1-31, STAKE-4.1-32, ENC-A-44 or ENC-A-45 uses a zero or negative height or a negative round (`docs/etna/rules/vectors/4.1.md:343-367`, `docs/etna/rules/vectors/A.md:530-556`).
- Scenario: `onBlockStart` has stored generation g. The holder of a registered key signs two precommits under generation g's chain id with the same round and height 0 and different block ids. (The same question arises for the height pattern 2^63, a negative int64, and the round pattern 2^31, a negative int32.) Anyone calls `slashDoubleSign(g, voteA, voteB)` with them.
- Why it matters: the rules list what makes evidence valid and say nothing about these values, so an implementation that slashes here and one that reverts both satisfy every stated rule and vector, and they differ in whether a bond loses its whole principal. Appendix A defines how a zero height or round is encoded (omitted) and states the absence of a range check only for the timestamp. As far as I know, stock CometBFT v0.40.1 neither produces nor accepts a vote with a height below 1 or a negative round; I did not run it in this audit.
- Code today: `slashDoubleSign` first calls `LibCometVote.checkRanges` on both votes (`contracts/layer2/etna/EtnaStaking.sol:271-272`), which reverts with `InvalidVote` when `height == 0`, `height >= 2^63` or `round >= 2^31` (`contracts/layer2/etna/libs/LibCometVote.sol:59-68`). The interface documents the two ranges (`contracts/layer2/etna/iface/IEtnaStaking.sol:49-52`), and the repository test `test/layer2/etna/EtnaStakingSlash.t.sol:506` (`test_slashDoubleSign_RevertWhen_VoteOutOfRange`) asserts the reverts. "Choices the spec leaves open" in `contracts/layer1/etna/README.md` does not record this choice.
- Would close it: a sentence in STAKE-4.1-31, STAKE-4.1-32 or ENC-A-45 that says whether a vote with a height below 1 or a negative round is rejected or slashable, with vectors at the boundaries (height 0, 1 and 2^63 − 1; round 2^31 − 1 and 2^31).
- Existing question: none
- Raised by: claude-fable-5-2 (dantaik)

### B-03: Does the INDEX title of PARAM-11-12, "forfeitBps: 0 to 10000", include 0, which SPEC.md excludes?

- Kind: asset-mismatch
- Text:
  - `docs/etna/rules/INDEX.md:592`, the row of PARAM-11-12: "forfeitBps: 0 to 10000; proceeds to slashSink; no extra delay".
  - SPEC.md PARAM-11-12 (`SPEC.md:643`): "Fixed responsibility-forfeiture rate, 0 < forfeitBps ≤ 10000; all proceeds to slashSink, no extra delay".
  - SPEC.md FORF-4.4-7 (`SPEC.md:225`): "The deployment fixes `0 < forfeitBps <= 10000`." Its INDEX row (`INDEX.md:173`) reads "0 < bps <= 10000", and vector 12.b of PARAM-11-12 (`docs/etna/rules/vectors/11.md:225`) rejects "forfeitBps = 0 or 10001".
- Scenario: a deployment constructs `EtnaStaking` with `forfeitBps = 0`. Read against the INDEX row of PARAM-11-12 the value lies inside "0 to 10000". Read against SPEC.md, FORF-4.4-7's row and vector 12.b it lies outside the range.
- Why it matters: the INDEX row is the one-line statement of the rule from which applicability and coverage tables are built. A deployment check sized from it would admit a rate at which `forfeit` deducts nothing. The mismatch is confined to the title; the rule text and the vector agree with each other and with the code.
- Code today: the constructor rejects 0 and every value above 10,000 (`contracts/layer2/etna/EtnaStaking.sol:160`); the repository test `test/layer2/etna/EtnaStakingConstructor.t.sol:111` (`test_constructor_RevertWhen_ForfeitBpsOutOfRange`) asserts both.
- Would close it: an INDEX title that carries SPEC.md's range, "0 < forfeitBps ≤ 10000".
- Existing question: none
- Raised by: claude-fable-5-2 (dantaik)

## 8. Investigated and dismissed

Each line gives the suspicion, then what clears it.

1. `upgradeToAndCall` is `payable` in OpenZeppelin 4.9.6, against LAND-6.1-1a ("Every other Inbox entry point rejects ETH too"): it always delegatecalls the new implementation, which has no fallback and no payable function other than `upgradeToAndCall` itself, so a call with value reverts; `test/layer1/etna/EtnaInboxGenesis.t.sol:229,304`.
2. The staking constructor accepts any nonzero `withdrawalDelay` (`EtnaStaking.sol:161`), against STAKE-4.1-28a, START-10-13 and PARAM-11-11: the rule says "deployment requires", the contract holds neither U nor the evidence window, and the genesis generator enforces the bound (`test/genesis/generate/etna.ts:173-178`). Kept as coverage limit 4.
3. START-10-11's `L1_0 < 2^48` is not checked on chain: the record stores `block.number` in a full word (`EtnaInbox.sol:490`) and no L1 block number reaches 2^48.
4. `saveCheckpoint` checks a zero state root before the closed store (`SignalService.sol:180`, `EtnaSignalService.sol:61-64`), the opposite order of the listing in ANCHORLESS.md section 4: both paths revert, only the error selector differs when both conditions hold, and the listing is a code fence, not a cited sentence.
5. `getStateRoot` and `getCheckpoint` ignore pause: ANCHORLESS.md section 4 gives `getStateRoot` "the same lookup and missing-root behavior as signal verification" and says nothing of pause; RECOV-8-35 accepts that contracts read checkpoints directly; open question Q1-1 already asks which pause MODEL-1-3 means.
6. `saveCheckpoint` ignores pause, so a paused SignalService still stores a landing's checkpoint: this is what MODEL-1-3 ("Pause does not affect `land`") needs, since `land` saves its checkpoint in the same call (`EtnaInbox.sol:600`).
7. The staking implementation can be called directly, for example `register` with `minStake` 0: it works on the implementation's own storage and cannot reach the proxy's; `init` is disabled there (`EssentialContract.sol:142`).
8. A proxy that was never initialized would accept zero-stake registrations: `init` sets `minStake ≥ vpUnit` (`EtnaStaking.sol:185-188`, `:581`), the genesis generator writes `_initialized`, the owner and `minStake` for a predeploy, and a switching deployment is verified under START-10-5d (excluded scope).
9. An Inbox upgrade can change the immutables U, the staking address or the L2 chain id while slot 252 keeps the old hash: `land` and the nodes use slot 252 (`EtnaInbox.sol:573`), and START-10.1-2a and START-10-16a make such a change a new-Inbox migration or a structural upgrade by the DAO.
10. `onBlockStart` stores a generation lower than the stored one if it is given one (`EtnaStaking.sol:344`): STAKE-4.2-4 says "It stores `generation`", only the system caller can call it, and a valid chain never lowers the generation (RECOV-8.3-12).
11. `scheduleRules` promotes on L1 time while a block's ruleset depends on its L2 timestamp: a block's timestamp is never earlier than its anchor's, so every block anchored at or after the call already used `nextRules`; SPEC.md 10.1's toggle "why maxAnchorAge is the deadline" states this.
12. `scheduleRules` accepts `nextRules + 1` while a change is still pending, which skips a ruleset number (`EtnaInbox.sol:331-334`): START-10.1-5a allows "`nextRules` or `nextRules + 1`" in both branches, and 10.1 says of the number only that it "never decreases along the chain".
13. A stop that has come within `maxAnchorAge` can never be cancelled by `scheduleStop` (`EtnaInbox.sol:348`): START-10.1-5b states it, and `recover` clears the stop (RECOV-8-47a, `:539`).
14. Vote sign bytes could collide with the EIP-712 registration digest or with an Ethereum transaction hash: the sign bytes start with a length varint followed by `0x08 0x01` or `0x08 0x02` and end with the 48-byte chain id, and the registration digest is the hash of a `0x1901` preimage; a collision needs a keccak256 collision.
15. An unbacked or inflated token could make `SafeCast.toUint64` revert in a full store (`EtnaStaking.sol:608`): it needs a bond above 2^64 × `vpUnit`, about 1.6 × 10^28 base units at the minimum `vpUnit`, which is outside the token assumption of STAKE-4.1-37a; the result is a failed block-start call, which CONS-3.2-13 defines.
16. The reference block window is off by one: `blockhash` serves ages 1 to 256 and EIP-2935 serves ages up to 8,191, which is what `EtnaInbox.sol:613-618` allows.
17. ABI words wider than their type (a `uint8` prefix, a `uint48` time) could store dirty bits: the decoder reverts; own test `test/layer1/etna/audit/EtnaInboxDirtyCalldata.t.sol:13,40`.
18. Unzen's `prove` could finalize the tip without a checkpoint at S, leaving the start write without one: `prove` saves a checkpoint on every call and must advance finalization (`contracts/layer1/core/impl/Inbox.sol:371-377`, `:812`); shown with the real contract in `EtnaHandoffRealUnzen.t.sol:33`.
19. Two L2 blocks with one timestamp would share an EIP-4788 entry: the EL requires strictly increasing timestamps (ANCHORLESS.md section 3: "Derived L2 timestamps strictly increase"), and both roots would be authentic L1 state roots in any case.
20. A checkpoint id could mean both an L1 block number and an L2 timestamp on L2 (`EtnaSignalService.sol:83-88`): both lookups return L1 state roots that the chain authenticated, so a proof against either shows a signal that was sent (ANCHORLESS.md section 4, "On L2 both sources authenticate L1 state roots").
21. The miss counter addition could overflow uint16 (`EtnaStaking.sol:538`): after every call an occupied seat's count is at most `missReleaseLimit − 1 ≤ 65,534` (`:570-571`, STAKE-4.2-6a), and an empty seat's count is zero (`:518`).
22. `decompress` could return Y = p for a point with Y = 0 (`LibEtnaKeys.sol:66`): secp256k1 has prime order, so it has no point of order 2 and no X with X³ + 7 ≡ 0.
23. A failing token transfer makes `onBlockStart` revert when penalties are due (`EtnaStaking.sol:351`): a recorded README choice ("A failing transfer reverts the whole call"), and CONS-3.2-13 defines the failed call.
24. `activate` through `upgradeToAndCall` might not see the owner as caller: the nested delegatecall keeps `msg.sender`; a recorded README choice, and `test/layer1/etna/EtnaInboxGenesis.t.sol:208` covers the owner check.
25. The preamble of `docs/etna/rules/vectors/8.3.md` quotes RECOV-8-39 as "Validate the list and all state before applying", which are not SPEC.md's words, and `docs/etna/ACCEPTANCE.md:56` speaks of "the five-argument recover call" where RECOV-8-37a and the code have four arguments: both are wording in non-normative text; ACCEPTANCE.md is context only, and no vector row's expected result depends on the misquoted words.
26. Open questions I met at step 6 that touch code I reviewed, none of which changes a conclusion above: Q1-1 (which pause MODEL-1-3 means), Q6.1-1 and Q6.1-5 (the normative status and order of `land`'s listed checks), Q10-7, Q8-9 (the `Recovered` event's fields, a recorded README choice) and Q-B-2 (slot 261, a recorded README choice).
