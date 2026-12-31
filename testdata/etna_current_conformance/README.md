# Current conformance vectors

The Etna model in `packages/formal/etna` generates the JSON files here. The formal gate compares
them with a fresh run. To rewrite them, run this in `packages/formal/etna`:

```sh
lake exe etna-vectors --write ../../../testdata/etna_current_conformance
```

| File                  | Reader                                             |
| --------------------- | -------------------------------------------------- |
| `snapshot_seats.json` | `committee_tests.rs` in the Rust crate `etna-core` |
| `staking_traces.json` | `EtnaStakingReplay.t.sol`                          |
| `inbox_traces.json`   | `EtnaInboxReplay.t.sol`                            |

`snapshot_seats.json` has storage words of seat records, and expects whether each record is `empty`,
whether it `fits` its fields, and what it decodes to. It also has whole snapshots, given as their
nonzero `[seat, word1, word2]`, and expects whether the candidate is `valid` and its `members` as
`[key, power]`.

## Runs

The other two files hold random runs of the staking ledger and of the L1 Inbox. A run is a list of
calls, and many of them are rejected. The tests make each call on the contract. They compare whether
it succeeds, and digests of the state after it. The generator fails unless the runs accept and
reject every modeled call at least once. The seeds are fixed. For a longer local search, raise
`runs` in `StakingTraces.lean` or `InboxTraces.lean`.

Numbers are big-endian bytes. A digest folds words into `sum = (sum * 1000003 + word) mod (2^32 - 5)`
from zero.

### `staking_traces.json`

`config` gives the parameters that differ between runs. Accounts 1 to 5 have tokens, 6 has none, 7
is the slash sink, 8 the DAO and 9 the registrar. The keys are 1 to 9. A call is its height (4
bytes), the operation (1), the caller (1), the arguments, 1 if the ledger accepts it (1), and five
digests (4 each). The time of a block is 1000 + 2 × height.

| Operation           | Arguments, with their bytes                                                                                                      |
| ------------------- | -------------------------------------------------------------------------------------------------------------------------------- |
| 1 `register`        | key 1, amount 16, account in the proof of possession 1                                                                           |
| 2 `topUp`           | bond 1, amount 16                                                                                                                |
| 3 `requestExit`     | bond 1                                                                                                                           |
| 4 `withdraw`        | bond 1, recipient 1                                                                                                              |
| 5 `slashDoubleSign` | generation 1, generation of the signed chain_id 1, then two votes: signer 1, type 1, height 8, round 4, hash 1, total 1, parts 1 |
| 6 `forfeit`         | bond 1, validUntil 4                                                                                                             |
| 7 `setMinStake`     | value 16                                                                                                                         |
| 8 `setKeyAllowed`   | key 1, flag 1                                                                                                                    |
| 9 `onBlockStart`    | generation 1, missBitmap 1                                                                                                       |

The digests cover the bonds, the seats, the snapshot with its totals, the key records, and the token
balances. A value that can be absent is one more than itself, and 0 when absent.

### `inbox_traces.json`

`keys` lists the fallback keys that the runs name by index, 34 bytes each. The first 129 are valid
and in ascending order, the next 9 are invalid, and the last is the generator.

In `calls` every number is its length (1 byte), then its bytes. Account 1 is the owner. Hashes are
small numbers, and 0 is the zero word. A run starts with 1 if the network switches from Unzen,
`maxBatchBlocks`, `maxAnchorAge`, `minTotalStake`, and the first fallback keys as a count and
indexes. A call is its L1 block, the time, the operation, the caller, the arguments, and 1 if the
Inbox accepts it. Five digests follow an accepted call.

- 0, `activate`, or `setEtnaGenesis` on a switching network: height, block hash, state root.
- 1, `land`: the six fields of `LandInput`, the reference block's hash, the number of blobs, the
  number of leaves, and one leaf as its index, height, EL hash and Comet hash. The other leaves are
  fillers. Then what the statement takes from the state: the generation and the parent's EL and
  Comet hashes. Then the statement word that the proof has wrong, where 15 means a bad proof and 16
  no error. Last, 1 if the SignalService accepts the write.
- 2, `recover`: checkpoint, nonce, validUntil, rules.
- 3, `setMinTotalStake` with the highest value and `recover` in one batch: the same.
- 4, `setMinTotalStake`: value.
- 5, `setFallbackKeys`: the number of keys, then their indexes.
- 6, `invalidateRecoveryNonce`: nonce.
- 7, `scheduleRules`: generation, rules, time.
- 8, `scheduleStop`: generation, time.
- 9, an upgrade that changes only `maxAnchorAge`: the new age.
- 10, `saveCheckpoint` by the Unzen Inbox: height, state root.
- 11, no call. The test writes a generation, a nonce and rules near their limits.

The digests cover these parts of the state, records newest first:

1. Slots 251, 253, 254, 259 and 260.
2. The hash of the fallback keys, `minTotalStake`, and the key list.
3. The landing records.
4. The generation records.
5. The state roots in the SignalService and, for `land`, the checkpoint that it saved.

The test also checks the config hash in slot 252, and it fails if an accepted call other than the
upgrade writes a slot that no digest covers.

## What the replays do not cover

- Neither replay compares events, returned values or revert reasons. The one exception is the
  SignalService event for an accepted `land`.
- The staking replay uses nine keys, so most of the 128 seats stay empty.
- The Inbox replay does not cover the reentrancy lock, ownership transfer, pausing, or any upgrade
  but the one of `maxAnchorAge`. It makes no owner call before `activate`. Its start always comes
  from the right caller, after the fork time and with a finalized Unzen Inbox.
