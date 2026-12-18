# B — accept/reject vectors

**Non-normative.** Rule text lives in [SPEC.md](../../SPEC.md). Appendix B states a layout; a vector here takes a claimed layout or a piece of data and says whether it is the layout the text states. Where the text states a requirement but **not the consequence of violating it**, the vector says "violates STOR-B-n" and does not name an outcome. Anything undetermined has no vector; it is listed under "Not covered" and raised in [review/B.md](../review/B.md).

`accept` means the claimed layout or data is the one Appendix B states. `reject` means it contradicts the text. Appendix B names one enforcement consequence of its own — "Writing a value wider than its field reverts" (STOR-B-25) — so only those vectors say `reverts`. It also restates two from 4.3: a snapshot seat record with a nonzero unused bit (STOR-B-21a, COMM-4.3-8), and a `snapshotHeight` word with a bit set at or above bit 48 (STOR-B-21, COMM-4.3-3a), make the candidate unusable. Every other reject is a violation whose consequence is [Q-B-4](../review/B.md#q-b-4), unless the row cites the rule that states one.

## STOR-B-2

| Vector     | Claimed layout or data                                                     | Expected                                                            |
| ---------- | -------------------------------------------------------------------------- | ------------------------------------------------------------------- |
| 2.a accept | 251 holds `recoveryGeneration`, 252 holds `configHash`                     | matches                                                             |
| 2.b reject | 252 holds `recoveryGeneration`, 251 holds `configHash`                     | violates STOR-B-2                                                   |
| 2.c reject | `configHash` alone at 251, `recoveryGeneration` unplaced                   | violates STOR-B-2 (both slots are named)                            |
| 2.d accept | 252 is zero before Inbox initialization and holds the config hash after it | matches                                                             |
| 2.e reject | the Inbox is initialized and 252 is zero                                   | violates STOR-B-2 ("nonzero exactly when the Inbox is initialized") |

## STOR-B-3

| Vector     | Claimed layout or data                                    | Expected                      |
| ---------- | --------------------------------------------------------- | ----------------------------- |
| 3.a accept | 253 holds the `lastCheckpoint` height, 254 holds its hash | matches                       |
| 3.b reject | 253 holds the hash, 254 holds the height                  | violates STOR-B-3             |
| 3.c reject | height and hash packed into one word at 253               | violates STOR-B-3 (two slots) |

## STOR-B-4

| Vector     | Claimed layout or data                                                                                  | Expected                                         |
| ---------- | ------------------------------------------------------------------------------------------------------- | ------------------------------------------------ |
| 4.a accept | 255 packs `[genesisHeight, L1_0]` with genesisHeight = S, 256 holds the start's hash, 257 its stateRoot | matches                                          |
| 4.b reject | 256 holds the start's stateRoot, 257 the start's hash                                                   | violates STOR-B-4                                |
| 4.c reject | the start's hash stored at 255 beside the packed start word                                             | violates STOR-B-4                                |
| 4.d reject | 255 packs a third nonzero field above `L1_0`                                                            | violates STOR-B-4 (and STOR-B-24)                |
| 4.e reject | 255 is nonzero after Inbox initialization and before the start write                                    | violates STOR-B-4 ("written by the start write") |

## STOR-B-5

| Vector     | Claimed layout or data                                                                                     | Expected                                                                     |
| ---------- | ---------------------------------------------------------------------------------------------------------- | ---------------------------------------------------------------------------- |
| 5.a accept | 258 holds `fallbackKeysHash` and 259 holds `minTotalStake`, both set at Inbox initialization               | matches                                                                      |
| 5.b reject | 258 holds `minTotalStake`, 259 the hash                                                                    | violates STOR-B-5                                                            |
| 5.c accept | an anchor witness proves 258 and 259                                                                       | matches ("part of every anchor witness")                                     |
| 5.d reject | an anchor witness omits 258 or 259                                                                         | violates STOR-B-5 and ENC-A-25a; consequence — [Q-A-4](../review/A.md#q-a-4) |
| 5.e reject | 259 changes in a call other than Inbox initialization or `setMinTotalStake`                                | violates STOR-B-5 ("changed only by")                                        |
| 5.f accept | the list `getFallbackKeys()` returns hashes under ENC-A-36a to the value of 258                            | matches                                                                      |
| 5.g reject | a guest accepts a fallback key list whose hash under ENC-A-36a differs from the 258 that its anchor proves | violates STOR-B-5 and COMM-4.3-3a                                            |

## STOR-B-7

| Vector     | Claimed layout or data                                                                                                                               | Expected                                   |
| ---------- | ---------------------------------------------------------------------------------------------------------------------------------------------------- | ------------------------------------------ |
| 7.a accept | 260 holds `maxAnchorAge`; 1152 means 1152 seconds                                                                                                    | matches                                    |
| 7.b reject | `maxAnchorAge` stored in milliseconds (1,152,000 for 1152 s)                                                                                         | violates STOR-B-7 ("(seconds)")            |
| 7.c reject | `maxAnchorAge` at 261                                                                                                                                | violates STOR-B-7                          |
| 7.d reject | a node or a guest takes a generation's `maxAnchorAge` from slot 260 where it differs from the fifth word of the generation record of that generation | violates STOR-B-7 ("never from this slot") |

## STOR-B-9

| Vector     | Claimed layout or data                                                                                                        | Expected                                                               |
| ---------- | ----------------------------------------------------------------------------------------------------------------------------- | ---------------------------------------------------------------------- |
| 9.a accept | the record for h is three words: word 1 packs actual parentHeight=c and generation; words 2 and 3 are the EL and Comet hashes | matches                                                                |
| 9.b accept | the start record at S has parent S, generation 0, EL hash equal to the start's hash and Comet hash 0                          | matches                                                                |
| 9.c accept | a proof with parent p reads its own retained record at p after later landings                                                 | matches ("never pruned")                                               |
| 9.d reject | the record for h stores the proof's parent p as parentHeight when p is below c                                                | violates STOR-B-9 ("actual parentHeight=c")                            |
| 9.e reject | a later landing overwrites the record at an older parent p                                                                    | violates STOR-B-9                                                      |
| 9.f reject | the start record carries the start's hash as its Comet hash                                                                   | violates STOR-B-9 ("Comet hash 0")                                     |
| 9.g accept | S = 1000 with start hash H                                                                                                    | landings[1000] is (parent 1000, generation 0, EL hash H, Comet hash 0) |
| 9.i reject | the record carries a fourth word, for example a validator-state hash                                                          | violates STOR-B-9 ("three words")                                      |

## STOR-B-13

| Vector      | Claimed layout or data                                                                                                                     | Expected                                                     |
| ----------- | ------------------------------------------------------------------------------------------------------------------------------------------ | ------------------------------------------------------------ |
| 13.a accept | per generation, five consecutive words from the mapping base: startHeight, l1BlockNumber, l1Timestamp, fallbackKeysHash, the slot 260 word | matches                                                      |
| 13.b accept | generation 0 has a record, written under 8.4                                                                                               | matches ("Includes generation 0")                            |
| 13.c reject | a gap between the words (l1Timestamp not at base+2, fallbackKeysHash not at base+3, or the slot 260 word not at base+4)                    | violates STOR-B-13                                           |
| 13.d reject | a record written without the height, block and timestamp range checks                                                                      | violates STOR-B-13                                           |
| 13.e reject | a cached latest generation record read instead of the per-generation record                                                                | violates STOR-B-13                                           |
| 13.f reject | the generation record of the current generation added to the ordinary anchor witness                                                       | violates STOR-B-13                                           |
| 13.g reject | an existing generation's record overwritten by a later recovery                                                                            | violates STOR-B-13 (fixed per generation; 8.4: written once) |
| 13.h accept | `setFallbackKeys` stores the hash F2 in 258, then a recovery writes generation 1's record                                                  | the record's fourth word is F2                               |
| 13.i reject | a later `setFallbackKeys` changes the fourth word of generation 1's record                                                                 | violates STOR-B-13 (fixed per generation)                    |
| 13.j reject | the record has four words, without the slot 260 word                                                                                       | violates STOR-B-13 ("five consecutive words")                |
| 13.k accept | an Inbox upgrade stores the word W2 in 260, then a recovery writes generation 1's record                                                   | the record's fifth word is W2                                |
| 13.l reject | a later write to slot 260 changes the fifth word of generation 1's record                                                                  | violates STOR-B-13 (fixed per generation)                    |

## STOR-B-15

| Vector      | Claimed layout or data                                                                                   | Expected                                       |
| ----------- | -------------------------------------------------------------------------------------------------------- | ---------------------------------------------- |
| 15.a accept | 263 holds `recoveryNonce` as a uint256, 0 at initialization                                              | matches                                        |
| 15.b accept | `recoveryNonce` is incremented by recover and preserved-and-incremented by the verifier-failure rollback | matches                                        |
| 15.c reject | the rollback restores an older `recoveryNonce`                                                           | violates STOR-B-15 ("monotonically increased") |
| 15.d reject | `recoveryNonce` stored in fewer than 256 bits                                                            | violates STOR-B-15 ("uint256")                 |
| 15.e reject | `recoveryNonce` included in an ordinary anchor witness                                                   | violates STOR-B-15                             |

## STOR-B-15a

| Vector       | Claimed layout or data                                                                           | Expected                                                      |
| ------------ | ------------------------------------------------------------------------------------------------ | ------------------------------------------------------------- |
| 15a.a accept | slot 264 packs `activeRules`, `nextRules`, `rulesTime`, `stopTime` and is 0 after initialization | matches                                                       |
| 15a.b reject | slot 264 is written by a call other than `scheduleRules`, `scheduleStop` or `recover`            | violates STOR-B-15a                                           |
| 15a.c reject | the anchor witness omits slot 264                                                                | violates STOR-B-15a and ENC-A-25a; block invalid (3.4 rule 2) |

## STOR-B-16

| Vector      | Claimed layout or data                                                                                                                               | Expected           |
| ----------- | ---------------------------------------------------------------------------------------------------------------------------------------------------- | ------------------ |
| 16.a accept | the node verifies the latest checkpoint under 3.3/3.4, its slot-261 record under section 9, and slot 262 for startup, recovery and proving under 8.4 | matches            |
| 16.b reject | the node trusts the latest checkpoint without reading its slot-261 record                                                                            | violates STOR-B-16 |
| 16.c reject | a startup path skips the slot-262 record                                                                                                             | violates STOR-B-16 |

## STOR-B-18

| Vector      | Claimed layout or data                                        | Expected                                                 |
| ----------- | ------------------------------------------------------------- | -------------------------------------------------------- |
| 18.a accept | the only recovery-related Inbox storage is the slot-263 nonce | matches                                                  |
| 18.b reject | the Inbox stores a recovery queue                             | violates STOR-B-18                                       |
| 18.c reject | the Inbox stores a scheduled recovery or a stall timer        | violates STOR-B-18                                       |
| 18.d accept | the Inbox also stores the rules schedule in slot 264          | consistent with STOR-B-18 (separate from recovery, 10.1) |

## STOR-B-19

| Vector      | Claimed layout or data                                           | Expected                                     |
| ----------- | ---------------------------------------------------------------- | -------------------------------------------- |
| 19.a accept | a node does not decode a layout unlike Appendix B                | matches                                      |
| 19.b reject | a node decodes an Inbox whose slots are assigned differently     | violates STOR-B-19                           |
| 19.c reject | an in-place migration rewrites an existing Inbox to a new layout | violates STOR-B-19 ("nor migrated in place") |

## STOR-B-20

| Vector      | Claimed layout or data                                                                                                                                                                                          | Expected                                                                 |
| ----------- | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------ |
| 20.a accept | the staking storage that nodes and guests read is rooted at T = `keccak256(abi.encode(uint256(keccak256("taiko.etna.staking")) - 1)) & ~bytes32(uint256(0xff))`, the ERC-7201 base slot of `taiko.etna.staking` | T = `0x5cfa9ae4fa3ccb6db5189dbaff84335bb566ebd2f7442638272a1d81ccb19e00` |
| 20.b reject | that storage is rooted at the base slot of a different namespace id                                                                                                                                             | violates STOR-B-20                                                       |
| 20.c reject | T is set to an arbitrary constant unrelated to that namespace                                                                                                                                                   | violates STOR-B-20                                                       |
| 20.d reject | the namespace lives in an L1 contract                                                                                                                                                                           | violates STOR-B-20 (the L2 staking contract)                             |

## STOR-B-21

T is the base slot of 20.a.

| Vector      | Claimed layout or data                                                                                                         | Expected                                                                                                                                                           |
| ----------- | ------------------------------------------------------------------------------------------------------------------------------ | ------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| 21.a accept | `snapshotHeight` at T with every bit at or above bit 48 zero; `snapshotTotalStake` at T + 1                                    | matches                                                                                                                                                            |
| 21.k reject | at H, the word at T has bit 48 set and its low 48 bits equal H                                                                 | the candidate is not usable: "a word with any of those bits set never equals H and makes the candidate unusable" (STOR-B-21, COMM-4.3-3a)                          |
| 21.l reject | a node or guest masks the word at T to its low 48 bits before comparing it with H                                              | violates STOR-B-21 ("in all 256 bits without masking") and COMM-4.3-3a                                                                                             |
| 21.b accept | snapshot seat record 5                                                                                                         | word 1 at T + 13, word 2 at T + 14                                                                                                                                 |
| 21.c accept | snapshot seat record 127                                                                                                       | word 1 at T + 257 = `0x5cfa9ae4fa3ccb6db5189dbaff84335bb566ebd2f7442638272a1d81ccb19f01`, word 2 at T + 258                                                        |
| 21.d accept | n_max = 64                                                                                                                     | nodes and guests still read all 128 records, from T + 3 to T + 258 ("whatever n_max is")                                                                           |
| 21.e reject | a node reads only the first n_max records                                                                                      | violates STOR-B-21 and COMM-4.3-3                                                                                                                                  |
| 21.f accept | the key-to-seat element for `ckAddr` = `0x7E5F4552091A69125d5DfCb7b8C2659029395Bdf`                                            | at `keccak256(abi.encode(ckAddr, T + 2))` = `0x5aed0c9b66e2d0fa057ebed89e910688ada65f4c543b321333450c21264ccf27`                                                   |
| 21.g reject | a record's word 1 is the packed word and word 2 is `ckX`                                                                       | violates STOR-B-21                                                                                                                                                 |
| 21.h reject | a node reads miss counts, forfeiture flags or bond records to decide the candidate                                             | violates STOR-B-21 ("only these words")                                                                                                                            |
| 21.i reject | a node decides H's candidate from the records in H's parent's post-state                                                       | violates STOR-B-21 and COMM-4.3-3                                                                                                                                  |
| 21.j reject | a node sets block H's missBitmap from the key-to-seat mapping in H's own post-state                                            | violates STOR-B-21 and STAKE-4.2-5                                                                                                                                 |
| 21.m accept | on a switching network, the guest of a proof from S reads the staking proxy's EIP-1967 implementation slot under S's stateRoot | conforms: STOR-B-21 excepts that slot ("checked at S on a switching network", PROOF-6.2-46a)                                                                       |
| 21.n reject | a node or guest reads minStake, for example to leave candidate members below it out of the set                                 | violates STOR-B-21 ("only these words"; minStake is "other staking storage that nodes and guests do not read")                                                     |
| 21.o accept | `setMinStake` raises minStake and releases a seat in block X                                                                   | the key-to-seat entry of the released bond's key reads 0 in X's post-state (STOR-B-21b); T + 1 and the 128 records change only at the next full store (STOR-B-21b) |
| 21.p reject | a node or guest reads the allowlist flags, for example to leave a member whose key `registrar` removed out of the set          | violates STOR-B-21 ("only these words"; the allowlist flags are "other staking storage that nodes and guests do not read")                                         |

## STOR-B-21a

| Vector       | Claimed layout or data                                                                                                                                    | Expected                                                                                                     |
| ------------ | --------------------------------------------------------------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------ |
| 21a.a accept | both words of record s are zero                                                                                                                           | seat s is empty                                                                                              |
| 21a.b accept | record s has word 1 = `0x79be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798` and word 2 = `0x3d09002`, that is ckPrefix 2 and power 250,000 | a member with the key `(0x02, word 1)` and power 250,000                                                     |
| 21a.c reject | the record of 21a.b with bit 72 of word 2 also set, just above `power`                                                                                    | the candidate is not usable (COMM-4.3-8)                                                                     |
| 21a.d accept | word 1 is nonzero and word 2 is zero                                                                                                                      | a member with ckPrefix 0, so the candidate is not usable (COMM-4.3-4)                                        |
| 21a.e reject | the contract leaves a nonzero record at s = n_max                                                                                                         | violates STOR-B-21a ("keeps the records at or above n_max zero"); nodes and guests still read it as a member |
| 21a.f reject | a node skips a nonzero record because its seat number is at or above n_max                                                                                | violates STOR-B-21a ("any other record is a member") and COMM-4.3-3                                          |

## STOR-B-21b

| Vector       | Claimed layout or data                                                                         | Expected                                                                                                                       |
| ------------ | ---------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------ |
| 21b.a accept | a bond registers in block X and takes seat 5                                                   | in X's post-state its key maps to `0x0501` (holdsSeat 1, seat 5); T, T + 1 and the records are as X's `onBlockStart` left them |
| 21b.b reject | a `topUp` or `requestExit` transaction rewrites a snapshot seat record or `snapshotTotalStake` | violates STOR-B-21b and STAKE-4.2-7                                                                                            |
| 21b.c accept | the bond of 21b.a requests an exit in block Y                                                  | in Y's post-state its key maps to 0                                                                                            |
| 21b.d reject | the key-to-seat mapping changes only at the next `onBlockStart`                                | violates STOR-B-21b ("updates it in that call")                                                                                |
| 21b.e accept | a key no bond registered, or the key of a withdrawn bond                                       | maps to 0                                                                                                                      |
| 21b.f reject | after the bond of 21b.a releases seat 5, its key maps to `0x0500` (holdsSeat 0, seat 5 kept)   | violates STOR-B-21b ("maps to 0")                                                                                              |
| 21b.g accept | a successful call at H between full stores releases a seat                                     | T becomes H and the key maps to 0. T + 1 and the records are unchanged                                                         |
| 21b.h reject | the same call rewrites T + 1 or a seat record to reflect the release                           | violates STOR-B-21b                                                                                                            |

## STOR-B-22

| Vector      | Claimed layout or data                                                | Expected                                   |
| ----------- | --------------------------------------------------------------------- | ------------------------------------------ |
| 22.a accept | an issued bond's `exitHeight` is 2^48 − 1                             | no exit is set                             |
| 22.b reject | `exitHeight` = 2^48 − 1 is treated as an exit set at that L2 height   | violates STOR-B-22                         |
| 22.c accept | default storage at an unissued id, with `exitHeight` 0                | neither a bond nor an exit (STAKE-4.1-13a) |
| 22.d reject | an unissued id's zero `exitHeight` is read as an exit set at height 0 | violates STOR-B-22                         |

## STOR-B-23

| Vector      | Claimed layout or data                                                                                                   | Expected                                                                    |
| ----------- | ------------------------------------------------------------------------------------------------------------------------ | --------------------------------------------------------------------------- |
| 23.a accept | slot 255: `genesisHeight` in the least-significant 48 bits, `L1_0` next                                                  | matches                                                                     |
| 23.b accept | slot 261 word 1: parentHeight c in the least-significant field, then generation                                          | matches                                                                     |
| 23.c reject | slot 255 with `L1_0` in the least-significant 48 bits                                                                    | violates STOR-B-23                                                          |
| 23.d reject | slot 261 word 1 with `generation` in the least-significant field                                                         | violates STOR-B-23                                                          |
| 23.e accept | slot 264: `activeRules` in the least-significant 48 bits, then `nextRules`, `rulesTime`, `stopTime`                      | matches                                                                     |
| 23.f reject | slot 264 with `stopTime` in the least-significant 48 bits                                                                | violates STOR-B-23                                                          |
| 23.g accept | a key whose bond holds seat 5                                                                                            | its key-to-seat value is `0x0501`: holdsSeat in bits 0–7, seat in bits 8–15 |
| 23.h accept | record word 2 for ckPrefix 3 and power 250,000                                                                           | `0x3d09003`: ckPrefix in bits 0–7, power in bits 8–71                       |
| 23.i reject | record word 2 with `power` in the least-significant bits and `ckPrefix` above it                                         | violates STOR-B-23                                                          |
| 23.j accept | slot 260 and its copy in word five of a new generation record hold `maxAnchorAge` in the low 48 bits with zero high bits | matches                                                                     |

## STOR-B-24

| Vector      | Claimed layout or data                                                                           | Expected           |
| ----------- | ------------------------------------------------------------------------------------------------ | ------------------ |
| 24.a accept | record word 2 with `ckPrefix` in 8 bits, `power` in the 64 bits above it and the other bits zero | matches            |
| 24.b accept | a 48-bit field holding 2^48 − 1 with no bits above it                                            | matches            |
| 24.c reject | a 16-bit `ckPrefix` field                                                                        | violates STOR-B-24 |
| 24.d reject | nonzero bits above the highest used field                                                        | violates STOR-B-24 |
| 24.e accept | a key-to-seat value with holdsSeat and seat in 8 bits each and every bit from bit 16 up zero     | matches            |
| 24.f reject | `power` stored in a 48-bit field                                                                 | violates STOR-B-24 |

## STOR-B-25

| Vector      | Claimed layout or data                                       | Expected         |
| ----------- | ------------------------------------------------------------ | ---------------- |
| 25.a accept | writing 2^48 − 1 into a 48-bit field                         | succeeds         |
| 25.b reject | writing 2^48 into a 48-bit field                             | reverts (stated) |
| 25.c reject | writing a 256-bit value into the 8-bit `ckPrefix` field      | reverts (stated) |
| 25.d reject | writing a power of 2^64 into a record's 64-bit `power` field | reverts (stated) |

## Not covered

Everything below is a question, not a vector. Each has an entry in [review/B.md](../review/B.md).

| Rule                   | Gap                                                                                                                                                                                       | Question                      |
| ---------------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ----------------------------- |
| STOR-B-9, STOR-B-13    | the storage-key derivation for the 261 landing record and the 262 generation record (mapping element base, and whether its three (261) or five (262) words are consecutive) is not stated | [Q-B-1](../review/B.md#q-b-1) |
| all sections           | slots that the table does not list (265 and above) have no stated disposition                                                                                                             | [Q-B-2](../review/B.md#q-b-2) |
| STOR-B-24, STOR-B-25   | read-side handling of an Inbox packed word whose fields exceed their width or whose unused bits are nonzero                                                                               | [Q-B-3](../review/B.md#q-b-3) |
| STOR-B-16 to STOR-B-22 | consequence of a layout violation that states no consequence                                                                                                                              | [Q-B-4](../review/B.md#q-b-4) |
| STOR-B-9               | whether "never pruned" is a requirement with an enforcement path or an operational promise                                                                                                | [Q-B-5](../review/B.md#q-b-5) |
