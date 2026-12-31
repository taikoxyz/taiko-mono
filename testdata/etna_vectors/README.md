# Etna vectors

`vectors.json` holds the values that the Etna Inbox on L1, the `EtnaStaking` contract on L2, the
Etna node and both proving guests must agree on byte for byte: storage layout, ABI encodings and hashes, signature and key formats,
and the accept/reject cases of every boundary rule. [Consumers](#consumers) lists what reads it.
The Spec column of the table below names the
Etna specification sections each entry covers; A is the encodings appendix and B the storage
layout appendix (the Inbox on L1, the staking contract on L2).

Schema version is `"13"`; clients refuse any other value. All integers are decimal strings, so
values above 2^53 survive every JSON parser. Hex values are `0x`-prefixed. JSON null appears in one
field only, under [Staking and the fallback key set](#staking-and-the-fallback-key-set). Clients must decode every
input exactly: a decoder consumes all of its input and rejects trailing bytes, as the reject cases
below require.

`governance_abi` encodes calldata, each entry labelled with its `contract` (`inbox` or `staking`):
the Inbox's nonce/deadline-bound recovery `recover(expectedC, expectedRecoveryNonce,
validUntil, rules)`, explicit recovery invalidation, the rules
schedule calls `scheduleRules(expectedGeneration, rules, time)` and
`scheduleStop(expectedGeneration, time)`, the start write `setEtnaGenesis(S)`, which only the genesis
setter sends and which takes only the height, and the DAO's `setFallbackKeys` and `setMinTotalStake`; and the staking
contract's `register`, `topUp`,
`requestExit`, `withdraw`, the three-argument lifetime forfeiture `forfeit(bondId, incidentId,
validUntil)`, the DAO's `setMinStake(value)`, the registrar's `setKeyAllowed(ckAddr, allowed)`, the block-start call `onBlockStart(generation, missBitmap)` and `slashDoubleSign`
(the `votes.slash_abi` call). `governance_events` gives each
event's contract, topics and data: the Inbox's `FallbackKeysUpdated` (the list's hash indexed, the
stored list as data), `MinTotalStakeUpdated`, `RecoveryNonceInvalidated`, the unindexed
`RulesScheduleUpdated` (the packed slot-260 word) and `StartWritten`, `Landed` (its three heights indexed, no data) and
`Recovered` (the new generation indexed, then c); and the staking contract's
`TopUpDeposited(bondId, amount)` and `Forfeited(bondId, incidentId, balanceBefore, penalty)` (the
bond id indexed), `MinStakeUpdated(value)` and `KeyAllowedSet(ckAddr, allowed)` (the key's address indexed). `view_abi` gives the calldata and return data of the Inbox's `configHash()`,
`etnaStaking()`, `unsettledLimit()`, `getFallbackKeys()`, `fallbackKeysHash()` and
`minTotalStake()`; the Unzen Inbox's
`proposeCutoff()` (contract `unzen_inbox`), 0 until a cutoff is installed; and the staking
contract's lookups `bondForKey` and `bondInSeat`, where `(true, 0)` names bond 0 or
seat 0 and `(false, 0)` is absence, `snapshot()` (an encoding-only example: its powers are far
below what a stake of at least `min_stake` gives), `registerDigest(owner)` and `minStake()`. `forfeitures` pins the rounded-up deduction
`ceil(balance × forfeitBps / 10,000)` from the bond's whole principal, including uint256 boundary
balances.

## Sections

| Section               | Spec          | What it pins                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                               |
| --------------------- | ------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `deployment`          | 10, 11        | The deployment every other section uses: L1 chain id 1, L2 chain id 167001, Inbox proxy `0x1111…11`, the `EtnaStaking` proxy `0x1670…010003` and the bridged TAIKO token `0x1670…000007` (chain 167001's genesis predeploys), the staking contract's parameters (`min_stake` 1,000,000 TAIKO, the reference, `1000000 × 10^18` base units, which `init` sets and the owner's `setMinStake` changes; the immutables `vp_unit` 10^9; `n_max` 128; `miss_limit` 3,600 and `miss_release_limit` 10,800, the client test devnet's values, not the references 21,600 and 64,800; `miss_slash_bps`, `slash_bounty_bps` and `forfeit_bps` 1,000; `withdrawal_delay` 302,529 L2 blocks, U + 128 + 1 + the evidence window), U (`unsettled_limit`) 151,200, the evidence window (`evidence_window_blocks`) 151,200, and a new network: Etna start S = 0 (`etna_start`) and zero switch immutables (`unzen_inbox`, `etna_fork_time`). |
| `keys`                | 4.1, A        | Six secp256k1 consensus keys (scalars 0xA1–0xA5 and the first scalar whose X has a zero top byte): the 33-byte compressed key, `ckPrefix`, `ckX`, `ckY` and `ckAddr = keccak256(ckX ‖ ckY)[12:]`.                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                          |
| `key_decompression`   | 4.1, A        | Every key decoded from its own prefix and from the other one (the negated point, a different `ckAddr`), and the inputs registration rejects, each with a `reason`: X ≥ p (X is never reduced mod p), off-curve X, bad prefix, uncompressed (64 or 65 bytes), hybrid, trailing bytes, short, empty, the 66-byte ASCII hex text of a key (`textual`) and the single byte 0x00 (`identity`).                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                  |
| `register_digests`    | 4.1, A        | The EIP-712 `Register(address owner)` domain separator (name `EtnaStaking`, version 1, the L2 chain id and the staking proxy as verifying contract), struct hash and digest, and a proof of possession (65 bytes, V ∈ {0, 1}, low s) by every key for two owners.                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                          |
| `pop_rejections`      | 4.1           | PoPs a registration by `owner` rejects although the key decodes: V of 27 or 2, high s, r or s zero, r = n, an r with no curve point, 64 or 66 bytes, and well-formed signatures bound to another owner, key, chain or verifying contract, or submitted with the other-parity key of their signer. `wrong_chain` is signed for the L1 chain id 1 and `wrong_registry` with the Inbox `0x1111…11` as verifying contract.                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                     |
| `config`              | 6.4, 10, A, B | `configHash` (Inbox slot 252): the four input words (`ETNA_CONFIG_V1`, L2 chain id, the staking proxy, U 151,200), the 128-byte preimage and the hash.                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                     |
| `cuts`                | 6.1, 6.3, A   | Cut leaves `keccak256(abi.encode(x, blockHash, cometHash))` (three words) for heights 0–18 of a fixed model (EL hash 100 + x, Comet hash 200 + x and 0 at x = 0), and cut hashes `keccak256(abi.encodePacked(leaves))` over the h − p − 1 leaves of the heights strictly between p and h, whose preimage is the leaves alone: the empty list (`keccak256("")`) at h = p + 1, one leaf at h = p + 2, the 17 and 11 leaves of the two statements, and p = 1000 with h = 1003, whose two leaves are at 1001 and 1002.                                                                                                                                                                                                                                                                                                                                                                                                         |
| `land_statements`     | 6.1, 6.2, A   | The 15-word (480-byte) `TAIKO_ETNA_LAND_V1` statement, with the config hash eighth and no L2 chain id, L1 reference block number, staking address or committee snapshot, for a generation-0 landing from block 0 and a generation-1 landing from height 6. `l1_reference_block_number` is the `land` input that selects the reference block, not a statement word.                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                         |
| `land_abi`            | 6.1           | The `land(input, leaves, proof)` signature (six-field LandInput), selector `0x8c825a70` and complete calldata of the generation-1 statement with its 11 leaves.                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                            |
| `chain_domains`       | 3.1, A        | `chainDomain` and the 48-byte CometBFT chain id `"etna-" + base64url_no_padding(chainDomain)` for generations 0, 1, 2 and 2^48 − 1 and for another Inbox.                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                  |
| `votes`               | 4.1, A        | CometBFT vote sign bytes and secp256k1eth signatures by key a1, each case under the chain id of its `generation`: round 0 omitted, nil and partial block ids, a hash with an empty part set header (`12 00`), a zero timestamp (`2a 00`), negative and boundary timestamps (see below), the largest signable values and one- and two-byte length prefixes. `pairs` are double-sign evidence, slashed with vote a's `generation`, with the verdict at a given current generation: conflicts (including one from a historical generation and one between two backdated votes) and non-slashable pairs that differ in type, height or round (each also with conflicting block ids), share a block id, are signed under different generations, or come from a future generation or another deployment.                                                                                                                         |
| `extra_data`          | 3.2, 4.2, A   | The 29-byte `extraData = 0x64 ‖ uint48_be(generation) ‖ uint48_be(anchorNumber) ‖ uint128_be(missBitmap)`, where seat s is bit s of missBitmap (seat 0 the low bit of the last byte, seat 127 the high bit of byte 13), and the 68-byte block-start calldata `onBlockStart(generation, missBitmap)` (selector `0xea987592`, then one word each): all zero, generation 1 with anchor 258 and missBitmap 2^127 + 1, every field at its maximum, and seat 0 and seat 127 alone.                                                                                                                                                                                                                                                                                                                                                                                                                                               |
| `packed_words`        | B             | Every packed storage word (Inbox slot 260 and the first word of a slot-257 record; the staking contract's key-to-seat value `[holdsSeat 8 bits, seat 8 bits]` and the second word of a snapshot seat record `[ckPrefix 8 bits, power 64 bits]`) with an ordinary and an all-max item (ckPrefix 3, holdsSeat 1, seat 127, every other field all ones). Slot 260 packs four 48-bit fields, so its bits from 192 up are zero.                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                 |
| `generation_words`    | 8.4, B        | Slot-258 generation records `(startHeight, l1BlockNumber, l1Timestamp, fallbackKeysHash, maxAnchorAge)`, five words each, the first four full words; the fourth is the value of slot 255 and the fifth the implementation's `maxAnchorAge` when the record is written (`max_anchor_age`). Generation 1 holds a fifth word other than generation 0's, as after an Inbox upgrade to an implementation with another `maxAnchorAge`. The items are encoding-only.                                                                                                                                                                                                                                                                                                                                                                                                                                                              |
| `layout`              | A, B          | For the Inbox: the named slots (252 the config hash, 255 the fallback key hash, 256 `minTotalStake`, 260 the rules schedule), the packing table, the anchor witness slots in proof order (251, 253, 254, 255, 256, 260) and the mapping slots of landings and five-word generation records.                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                |
| `fallback_keys`       | 4.3, A        | The DAO's fallback key lists under `ETNA_FALLBACK_KEYS_V1` (Ki is the key of private key i): `accepted` lists with their preimage (3 + 2n words), `fallbackKeysHash`, `FallbackKeysUpdated` event (topic0, the hash as topic 1, the list as data) and the validators they sign as (each key's secp256k1eth address, power 1): [K1] and [K1, K2] (the spec's hashes), [K3, K9] (prefix 0x02 before 0x03 although K9's X is smaller) and the 128 keys of private keys 1–128 (an 8,288-byte preimage, 258 words of event data); `rejected` lists with the condition each breaks: `count` (empty, 129 keys), `order` ([K2, K1], [K1, K1], [K9, K3]) or `key` (prefix 0x04, X = p, X = 5).                                                                                                                                                                                                                                      |
| `staking_layout`      | 4.1, 4.2, B   | The staking contract's words that nodes and guests read: the ERC-7201 base T of `taiko.etna.staking`, `snapshotHeight` at T, `snapshotTotalStake` at T + 1, the key-to-seat mapping at T + 2 with the elements of K1, K2 and keys a1–a4, snapshot seat records 0, 5 and 127 at T + 3 + 2s and T + 4 + 2s, how key-to-seat values decode (`seat` is null for no seat), record second words `[ckPrefix 8 bits, power 64 bits]`, the proxy's EIP-1967 implementation slot and `exitHeight`'s no-exit value 2^48 − 1.                                                                                                                                                                                                                                                                                                                                                                                                          |
| `miss_bitmap`         | 3.4, 4.2      | The missBitmap a block sets from the validators of the set that signs its parent. See the notes below.                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                     |
| `on_block_start`      | 4.1, 4.2      | `onBlockStart` on a fresh staking contract and the state it leaves. See the notes below.                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                   |
| `appendix_a_examples` | A             | The literal hashes and byte strings of the spec's appendix A vectors that the tests read, recomputed: `enc_a_10_f` and `enc_a_10_h` (extraData), `enc_a_10c_a` and `enc_a_10c_b` (the missBitmap bit order), `enc_a_10d_a` and `enc_a_10d_b` (the block-start calldata and selector), `enc_a_36_a` and `enc_a_36_f` (the config hash of L2 chain id 167000, staking `0x1111…11` and U = 151,200, and its rejected dynamic-string twin), `enc_a_36a_a`, `enc_a_36a_b` and `enc_a_36a_g` (the fallback key hashes of [K1] and [K1, K2], K1 and K2 the keys of private keys 1 and 2, and the rejected dynamic-string twin of the first), and `dynamic_tag_rejects`: for each domain-tagged hash, the preimage with its tag encoded as a dynamic string and the hash it gives instead.                                                                                                                                         |

### Vote hash presence and ABI

`Vote.blockHash` and `Vote.partsHash` are raw `bytes`, either empty (`"0x"`) or exactly 32
bytes. A present all-zero hash is encoded unchanged. Only two empty hashes with total 0 make a
nil BlockID. The zero-hash cases include complete non-nil BlockIDs and partial BlockIDs with
total 0, including either or both hashes present. `votegen/` passes these raw fields to stock
CometBFT without normalization; the independent Python encoder and Solidity tests compare the
resulting sign bytes and signatures.

`votes.slash_abi` pins the staking contract's `slashDoubleSign(generation, voteA, voteB)`
signature, selector and calldata of the generation-0 zero-parts-hash conflict;
`governance_abi.slash_double_sign` repeats it.

### Vote timestamps

- CometBFT v0.40.1 signs and accepts a vote with any timestamp protobuf's `Timestamp` can hold,
  0001-01-01T00:00:00Z (−62,135,596,800 s) up to 9999-12-31T23:59:59Z (253,402,300,799 s),
  negative (pre-1970) seconds included; each vote carries its own, so both votes of a double sign
  can be backdated. `negative_timestamp`, `min_timestamp`, `max_timestamp_seconds` and the
  `backdated_conflict` pair cover this.
- `timestampSeconds` is the signed decimal int64 (e.g. `"-1"`); `timestampSecondsU64` is its
  64-bit two's-complement pattern (seconds mod 2^64, e.g. `"18446744073709551615"`), the value
  the staking contract's `uint64 Vote.timestampSeconds` carries. The two always agree.
- The sign bytes write the seconds as protobuf's int64 varint, which is the uvarint of the
  two's-complement pattern: a negative second takes ten bytes (−1 is
  `ff ff ff ff ff ff ff ff ff 01`).

### Staking and the fallback key set

- `miss_bitmap`: each case lists the validators of the set that signs the parent, candidate members
  or fallback keys, with `ck_addr`, `block_id_flag` in the block's LastCommit (1 absent, 2 commit,
  3 nil) and `key_seat_word`, the key-to-seat value of that address in the parent's post-state. A
  validator is missing unless its flag is 2. A word gives seat s only when holdsSeat (bits 0–7) is
  1, seat (bits 8–15) is below 128 and every higher bit is 0; bit s is 1 exactly when a missing
  validator has seat s. A block with `first_block_of_generation` has no LastCommit and sets 0,
  whatever its validators show. The bits of the missing validators are OR-ed: a reader that assigns
  each validator's bit instead fails `two_seats`, and one that toggles it fails
  `two_addresses_one_seat_both_missing`. The cases: every validator committed; an absent validator
  in seat 5, a nil one in seat 0; two missing validators in seats 0 and 3 (bitmap 9); seat 127; the
  fallback key set signing the parent, with a missing key that no bond uses (word 0) and one that is
  also the key of a bond in seat 7; a key whose bond left its seat in the parent (word 0); words
  that are not well formed (0x0502, 0x8001, 0x10501); two addresses that map to seat 3, one missing
  and then both (the bit is set once); seat 100, set whatever n_max is (with n_max ≤ 100,
  `onBlockStart` then ignores it); and a generation's first block.
- JSON null appears in one place: `staking_layout.key_seat_words[].seat` is null when the value
  gives the key no seat (null, not 0, since 0 is seat 0).
- `on_block_start`: `deployment` holds the staking parameters every case starts from (those of the
  top-level `deployment`) and `overrides` the ones a case changes; m is `min_stake`. Bond i
  registers the key of `private_key` 0x100 + i with `amount` and takes `seat`, the lowest empty
  seat. After the registrations, the `prior_calls` run in order, one block each, before the call in
  boundary block `block_number`; they may take penalties but release no seat. `expect` is the state the call
  leaves: `miss_counts` of the seats held when the call starts (every other seat's count is 0, and
  so is the count of a seat the call releases), every bond's effStake, the bonds whose seats the
  call `released`, the `penalty_total` the call itself sends to `slashSink`, the nonzero `records`
  (all others are zero), `snapshot_total_stake`, `snapshot_height` (the block number) and
  `last_generation`. The cases: a miss count rising to 3 and one reset to 0; a bit of an empty
  seat; a zero bitmap; bitmap 4, which counts only seat 2; bit 100 with n_max 64; with missLimit
  10, the penalty on 10m (m) and on 10m + 1 (m + 1, rounded up), each leaving the count at 10, and
  one miss short of it; a penalty that leaves a bond below m and releases its seat; missLimit 1;
  missSlashBps 10,000, which takes the whole stake; seats 0, 2 and 5 left after three releases in
  the same call; no seat with every bit set; vp_unit = m, where 2.5m gives power 2; n_max 64 with
  every seat held, records 64–127 zero; and, with missLimit 10 and missReleaseLimit 30, the second
  penalty at count 20 on the 9m the first left, a 0 bit after the penalty at 10, which resets the
  count, the release at count 30 after that count's penalty, the release at count 25 with
  missReleaseLimit 25 and no penalty, one penalty and the release at count 10 with both limits 10,
  and 1.2m, which the penalty at count 20 leaves below m, released before the limit.

## Regenerating

Run from the repository root, with Foundry's `cast`, Go and the workspace's dependencies
installed (the output is formatted by running the repository root's `node_modules/.bin/prettier`
directly; generation stops if it is missing):

```bash
python3 -I testdata/etna_vectors/generate.py
```

`generate.py` holds the inputs, the packing table and the storage slot numbers, written from the
specification. Every ABI encoding, hash and storage slot is computed by `cast`, independently of
the contracts and of the node. Every literal in the specification's examples must reproduce, or
generation stops; the validator-set arithmetic examples are the exception, since only the node
computes them. One Go module, in its own directory and never imported by the root module, is
run with `go run` (a `GOFLAGS` in the environment, such as `-p=2`, is kept):

- `votegen/` signs every vote with stock CometBFT v0.40.1 (`types.VoteSignBytes` and the
  secp256k1eth key type). Generation stops if any sign-byte string differs from a separate Python
  encoder written from the specification; neither side is adjusted to match the other.

Regeneration is deterministic: two runs produce identical bytes.

## Consumers

- Contracts (`packages/protocol`; `foundry.toml` grants read access to this directory):
  `test/shared/etna/LibEtnaVectors.sol` loads the file for the Etna Solidity tests, and the key,
  vote and staking tests check their own sections.
- `fallback_keys`, `staking_layout` and `on_block_start` pin what the Inbox and the staking
  contract must do; `miss_bitmap` pins the node's and the guests' own rules.
- Node (`packages/taiko-client-rs`): the tests of the `abci`, `etna-core` and `lander` crates read the
  file. `tools/etna-comet/key_commands_test.go` reads the keys and the registration signatures.
- Design proofs (`packages/formal/etna`): `lake exe etna-vectors --check` compares the encodings of the
  Lean model with the file.
- Guests ([raiko2](https://github.com/taikoxyz/raiko2)): the SGX and SP1 guests build on `etna-core`, so
  the tests of that crate cover the rules that it implements. raiko2's
  `crates/protocol-etna/tests/shared_vectors.rs` checks its own landing statement, cuts, Inbox slot
  numbers and generation records. It reads this file at the commit that raiko2 pins for `etna-core`, so
  a change here reaches raiko2 only when that pin moves.
