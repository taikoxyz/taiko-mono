# Current conformance vectors

The Etna model in `packages/formal/etna` generates every file here. No expected value is typed by
hand. The formal gate compares the files with a fresh run.

From `packages/formal/etna`:

```sh
lake exe etna-vectors --write ../../../testdata/etna_current_conformance
```

| File                  | Reader                                             |
| --------------------- | -------------------------------------------------- |
| `snapshot_seats.json` | `committee_tests.rs` in the Rust crate `etna-core` |
| `staking_traces.json` | `EtnaStakingReplay.t.sol`                          |

A change here runs the CI of both packages.

## `snapshot_seats.json`

Schema `etna-current-snapshot-seats-1`, from `PerBlockCommittee.packSnapshotSeat`,
`decodeSeat` and `candidateMembers`. `records` cases give a seat record's `word1` (T + 3 + 2s)
and `word2` (T + 4 + 2s) and expect whether the record is `empty` (both words zero), whether
word 2 `fits` (no bit at or above bit 72) and the decoded `ckPrefix`, `ckX` and `power`
(STOR-B-21, STOR-B-23, STOR-B-24). `snapshots` cases give the 128 records, all zero except
the listed `[seat, word1, word2]`, and expect whether the candidate's members are `valid`
(COMM-4.3-3, COMM-4.3-4, COMM-4.3-8, STOR-B-21a) and, if so, its `members` as `[key, power]`
in seat order. The snapshot height and `minTotalStake` checks of COMM-4.3-3a are outside these
vectors.

## `staking_traces.json`

Schema `etna-current-staking-traces-1`, from `L2Staking.callResult`: 24 random runs of the
staking ledger with 160 calls each. The calls aim at the limits of the rules, and many are rejected.
The votes and signatures of a double-sign report are valid or break exactly one condition.
The generator fails unless the runs accept and reject each operation at least once. The seeds in
`EtnaVectors/StakingTraces.lean` are fixed. Raise `runs` or change the seeds there for a longer
local search.

`config` gives the parameters that differ between runs. Accounts and keys are small numbers:

- Accounts 1 to 5 start with 2^120 tokens and approve the ledger. Account 6 has none.
- Account 7 is the slash sink, 8 the DAO and 9 the registrar. Number 0 is the zero address.
- The keys are 1 to 9. A key's number stands for both its prefix and its X coordinate.
  Any other key is 0.

`calls` is the calls one after another, as big-endian bytes. Each call gives its height in 4 bytes,
the operation and the caller in 1 byte each, the arguments, 1 byte that is 1 when the ledger accepts
the call, and five digests of 4 bytes. The time of a block is 1000 + 2 × height.

| Operation           | Arguments, in bytes                                                                                                              |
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

A hash is one more than its value, and 0 is an empty hash. The first vote has the timestamp 5 s and
6 ns, the second 7 s and 8 ns.

A digest folds words into `sum = (sum * 1000003 + word) mod (2^32 - 5)` from zero. A value that can
be absent is one more than itself, and 0 when absent. The digests cover the state after the call:

1. The number of bonds, then each bond's owner, key, stake, exit height, seat and forfeiture flag.
2. Each seat's bond and miss count.
3. minStake, the generation, the snapshot height, the height of the last full store and the total
   stake, then each member's seat, key and voting power.
4. Each key's bond, allowlist flag and key-to-seat word.
5. The token balances of the ledger and of accounts 1 to 7.

The Solidity test also checks three things that the digests do not show. The contract returns 0 for
the number of an absent seat or bond, the bitmap of occupied seats agrees with the seats, and no
snapshot record has a bit outside its fields.
The test does not compare events or returned values.
