# A — accept/reject vectors

**Non-normative.** Rule text lives in [SPEC.md](../../SPEC.md). This file states only what the text states: each vector either follows directly from a numbered statement, or reports that a requirement was violated. Where the text states a requirement but **not the consequence of violating it**, the vector says "violates ENC-A-N" and does not name an outcome. Anything undetermined has no vector; it is listed under "Not covered" and raised in [review/A.md](../review/A.md).

`accept` means the described encoding satisfies the rule cited. `reject` means a stated requirement is violated. Appendix A states one consequence: ENC-A-16's "any violation makes the proposal invalid". It covers the envelope grammar (ENC-A-11–ENC-A-15) and the strict-decoding conditions (ENC-A-16–ENC-A-21), so those reject rows say "proposal invalid (ENC-A-16)". Rows elsewhere say "violates ENC-A-N" where the text states no consequence. Where a definition spans several lines, the marker and the ID sit above its first line, and the ID cites the whole definition (see [../README.md](../README.md#how-far-an-id-extends)).

**Scope note.** Appendix A's grammar — `chainDomain`, `chain_id`, `extraData`, the `missBitmap` bit order, the `onBlockStart` calldata, the envelope and payload layouts, `AccountWitness`, `cutLeaf`, `valStateHash`, `appHash`, `cutHash`, `statement`, `configHash`, `fallbackKeysHash`, the fallback keys' voting power, `SeatMember`, the two Inbox events, `voteSignBytes`, the vote signature, the claim, the signature program, the signature verifier and its image authorization, registration, `slashDoubleSign` and the `recover` and staking-contract interfaces — sits inside four fenced blocks in appendix A. Under the `code-before` exception in [../README.md](../README.md), ENC-A-6–ENC-A-50a mark the definition lines (ENC-A-52–ENC-A-55 are a separate supplement); each marker is a new `// [ID]` line above an unchanged governed line. Lines in those blocks that carry no ID remain uncited. The form question (whether to restructure the blocks into prose or tables) is still [Q-A-1](../review/A.md#q-a-1).

## ENC-A-1

| Vector     | Setup                                                                                                                                | Expected                                           |
| ---------- | ------------------------------------------------------------------------------------------------------------------------------------ | -------------------------------------------------- |
| 1.a accept | envelope begins `0x06` followed by one RLP list; payload begins `0x06` followed by one zlib stream                                   | prefix is the stated one                           |
| 1.b accept | every domain tag used in a hash preimage is a V1 tag (for example `ETNA_COMET_DOMAIN_V1`, `ETNA_LAND_CUTS_V1`, `TAIKO_ETNA_LAND_V1`) | consistent with "every versioned domain tag is V1" |
| 1.c accept | the deployment exposes `APP_VERSION` 1 (CometBFT genesis, Info at height 0)                                                          | matches                                            |
| 1.d reject | envelope begins `0x07`                                                                                                               | violates ENC-A-1                                   |
| 1.e reject | payload begins `0x06` but the envelope begins `0x05`                                                                                 | violates ENC-A-1                                   |
| 1.f reject | a hash preimage uses a V2 domain tag                                                                                                 | violates ENC-A-1                                   |
| 1.g reject | the deployment reports `APP_VERSION` 2                                                                                               | violates ENC-A-1                                   |

## ENC-A-2

| Vector     | Setup                                                 | Expected         |
| ---------- | ----------------------------------------------------- | ---------------- |
| 2.a accept | config preimage is exactly four ABI words (128 bytes) | matches          |
| 2.b reject | config preimage is three words (96 bytes)             | violates ENC-A-2 |
| 2.c reject | config preimage is five words (160 bytes)             | violates ENC-A-2 |

_Which four words: [ENC-A-36](#enc-a-36)._

## ENC-A-3

| Vector     | Setup                                                                    | Expected                         |
| ---------- | ------------------------------------------------------------------------ | -------------------------------- |
| 3.a accept | the slot-285 record at any height is three words                         | matches                          |
| 3.b accept | the start record at S (block 0 on a new network) is three words          | matches (no exemption is stated) |
| 3.c reject | a slot-285 record of four words, for example with a validator-state hash | violates ENC-A-3                 |
| 3.d reject | a slot-285 record of two words                                           | violates ENC-A-3                 |

_Which fields occupy the three words: [STOR-B-9](B.md#stor-b-9)._

## ENC-A-4a

| Vector      | Setup                                                                     | Expected                                       |
| ----------- | ------------------------------------------------------------------------- | ---------------------------------------------- |
| 4a.a accept | a new guest image is registered in the verifier and slot 293 is unchanged | the ruleset applied to each block is unchanged |
| 4a.b accept | clients are upgraded and slot 293 is unchanged                            | the ruleset applied to each block is unchanged |
| 4a.c reject | registering an image alone changes the rules applied to later blocks      | violates ENC-A-4a                              |
| 4a.d reject | changing client software alone changes the rules applied to later blocks  | violates ENC-A-4a                              |
| 4a.e accept | guest-image acceptance is the verifier's accepted set (6.2)               | conforms                                       |

## ENC-A-5

| Vector     | Setup                                                                                                                | Expected                                                                                                      |
| ---------- | -------------------------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------- |
| 5.a accept | `cutHash`, `statement` and `chainDomain` preimages are `abi.encode(...)`                                             | matches                                                                                                       |
| 5.b accept | a domain tag is its ASCII bytes followed by zero bytes to 32 (for example `ETNA_LAND_CUTS_V1` plus 15 zero bytes)    | matches "right-zero-padded `bytes32` ASCII"                                                                   |
| 5.d accept | the blob hash list and the cut leaf list are hashed with `abi.encodePacked`                                          | stated exceptions                                                                                             |
| 5.e reject | a protocol hash uses `abi.encodePacked` where the rule requires `abi.encode`                                         | violates ENC-A-5                                                                                              |
| 5.f reject | a domain tag is left-padded with zeros                                                                               | violates ENC-A-5 ("right-zero-padded")                                                                        |
| 5.h reject | the blob hash list is hashed as keccak256(abi.encode(blobHashes))                                                    | violates ENC-A-5                                                                                              |
| 5.i reject | the cut leaf list is hashed with `abi.encode`                                                                        | violates ENC-A-5                                                                                              |
| 5.j reject | the `configHash` preimage encodes its domain tag as a dynamic string: 192 bytes instead of 128                       | violates ENC-A-5 ("never encoded as a dynamic string")                                                        |
| 5.k reject | the `fallbackKeysHash` keys are hashed with `abi.encodePacked`, 1,952 bytes per key with no offset or length words   | violates ENC-A-5 (only the blob hash list, the cut leaf list and a claim's list of message hashes are packed) |
| 5.l accept | a claim's list of message hashes is hashed with `abi.encodePacked`: 32 bytes for one message, 64 for two (ENC-A-46a) | stated exception                                                                                              |
| 5.m reject | a claim's list of message hashes is hashed as `keccak256(abi.encode(bytes32[]))`, with an offset and a length word   | violates ENC-A-5 ("a claim's list of message hashes (`abi.encodePacked`)") and ENC-A-46a                      |

## ENC-A-6

| Vector     | Setup                                                                                                                               | Expected                                     |
| ---------- | ----------------------------------------------------------------------------------------------------------------------------------- | -------------------------------------------- |
| 6.a accept | preimage is the `bytes32` V1 tag, `uint256(l1ChainId)`, `uint256(l2ChainId)`, `address(inbox)`, `uint48(generation)`, in that order | 32-byte digest; matches the definition       |
| 6.b reject | tag is `ETNA_COMET_DOMAIN_V2`                                                                                                       | violates ENC-A-6 (tag is V1)                 |
| 6.c reject | `l1ChainId` and `l2ChainId` are swapped                                                                                             | violates ENC-A-6 (argument order)            |
| 6.d reject | the generation argument is omitted                                                                                                  | violates ENC-A-6 (generation is an argument) |
| 6.e reject | the tag is encoded as a dynamic string instead of `bytes32`                                                                         | violates ENC-A-6                             |

## ENC-A-7

| Vector     | Setup                                                                                          | Expected                                                     |
| ---------- | ---------------------------------------------------------------------------------------------- | ------------------------------------------------------------ |
| 7.a accept | 32-byte `chainDomain`; `chain_id` is `"etna-"` followed by `base64url_no_padding(chainDomain)` | 43-character suffix plus 5-character prefix = 48 ASCII bytes |
| 7.b reject | standard base64 is used, so `+` or `/` can appear                                              | violates ENC-A-7 (`base64url`)                               |
| 7.c reject | the encoding carries one or two `=` padding characters                                         | violates ENC-A-7 (`no_padding`)                              |
| 7.d reject | `chain_id` is 47 or 49 ASCII bytes                                                             | violates ENC-A-7 (43 + 5 = 48)                               |
| 7.e reject | `chain_id` is the hex encoding of `chainDomain`                                                | violates ENC-A-7 (base64url, not hex)                        |

## ENC-A-8

| Vector     | Setup                                                                                            | Expected                                     |
| ---------- | ------------------------------------------------------------------------------------------------ | -------------------------------------------- |
| 8.a accept | final base64url character leaves the two unused pad bits zero; no `=`, whitespace or case change | canonical RFC 4648 section 5 encoding        |
| 8.b reject | the final character's unused pad bits are nonzero                                                | violates ENC-A-8 ("canonical zero pad bits") |
| 8.c reject | one or two `=` characters are appended                                                           | violates ENC-A-8 (no "=" padding)            |
| 8.d reject | a space, tab or newline is inserted                                                              | violates ENC-A-8 ("no ... whitespace")       |
| 8.e reject | an uppercase letter is replaced by its lowercase form                                            | violates ENC-A-8 ("case-sensitive")          |
| 8.f reject | `+` or `/` appears                                                                               | violates ENC-A-8 (section 5 alphabet)        |

## ENC-A-9

| Vector     | Setup                                                                       | Expected                                 |
| ---------- | --------------------------------------------------------------------------- | ---------------------------------------- |
| 9.a accept | `inbox` is the `EtnaInbox` proxy address and `generation` is 0 at the start | matches                                  |
| 9.b reject | `inbox` is the implementation address behind the proxy                      | violates ENC-A-9 ("proxy address")       |
| 9.c accept | generations 0, 1, 2 are used in succession                                  | starts at 0 and increases                |
| 9.d reject | generation decreases (2 then 1)                                             | violates ENC-A-9 ("never ... decreases") |
| 9.e reject | generation wraps from `2^48 - 1` to 0                                       | violates ENC-A-9 ("never wraps")         |
| 9.f reject | the first generation is 1                                                   | violates ENC-A-9 ("starts at 0")         |

## ENC-A-10

| Vector      | Setup                                                                                                                     | Expected                                                                    |
| ----------- | ------------------------------------------------------------------------------------------------------------------------- | --------------------------------------------------------------------------- |
| 10.a accept | `0x64`, then a 6-byte big-endian generation, then a 6-byte big-endian anchor number, then a 16-byte big-endian missBitmap | 29 bytes                                                                    |
| 10.b reject | `extraData` is 13 bytes, with no missBitmap, or 30 bytes                                                                  | violates ENC-A-10 ("29 bytes")                                              |
| 10.c reject | the first byte is `0x65`                                                                                                  | violates ENC-A-10 (`0x64`)                                                  |
| 10.d reject | generation is little-endian                                                                                               | violates ENC-A-10 (`uint48_be`)                                             |
| 10.e reject | anchor number precedes generation                                                                                         | violates ENC-A-10 (field order)                                             |
| 10.f accept | generation 0, anchor number 0 and missBitmap 0                                                                            | `0x64` followed by 28 zero bytes                                            |
| 10.g reject | missBitmap is little-endian, or placed before the anchor number                                                           | violates ENC-A-10 (`uint128_be`, field order)                               |
| 10.h accept | generation 1, anchor number 258, missBitmap 2^127 + 1                                                                     | `0x64 000000000001 000000000102 80000000000000000000000000000001`, 29 bytes |

## ENC-A-10a

Chain id 167000 unless a row says otherwise. The parent's gasLimit is 30,000,000 in every row, so `target` is 15,000,000. Amounts are in wei.

| Vector       | Setup                                                                                      | Expected                                                                                         |
| ------------ | ------------------------------------------------------------------------------------------ | ------------------------------------------------------------------------------------------------ |
| 10a.a accept | parent base fee 100,000,000, gasUsed 15,000,000; parent minus grandparent timestamp is 4 s | `adjusted` = 15,000,000 = gasUsed; base fee 100,000,000                                          |
| 10a.b accept | parent base fee 100,000,000, gasUsed 30,000,000; interval 4 s                              | `delta` = 12,500,000; base fee 112,500,000                                                       |
| 10a.c accept | parent base fee 100,000,000, gasUsed 15,000,000; interval 8 s                              | `adjusted` = min(30,000,000, 28,500,000) = 28,500,000; `delta` = 11,250,000; base fee 88,750,000 |
| 10a.d accept | parent base fee 10,000,000, gasUsed 0; interval 4 s                                        | `raw` = 8,750,000, raised to the minimum 10,000,000                                              |
| 10a.e accept | the parent of 10a.d on a chain id other than 167000                                        | 8,750,000                                                                                        |
| 10a.f accept | parent base fee 10,000,000, gasUsed 15,000,001; interval 4 s                               | `delta` floors to 0 and counts as 1; base fee 10,000,001                                         |
| 10a.g accept | parent base fee 950,000,000, gasUsed 30,000,000; interval 4 s                              | `raw` = 1,068,750,000, lowered to 1,000,000,000                                                  |
| 10a.h reject | the interval is the block's own timestamp minus its parent's                               | violates ENC-A-10a (`p.timestamp - g.timestamp`); block invalid (3.4 rule 7)                     |
| 10a.i reject | a division rounds to nearest instead of flooring                                           | violates ENC-A-10a ("every division floors"); block invalid (3.4 rule 7)                         |
| 10a.j reject | the parent's gasLimit is reduced by a reserve before `target` is computed                  | violates ENC-A-10a ("the values in p's header"); block invalid (3.4 rule 7)                      |
| 10a.k accept | parent base fee 100,000,000, gasUsed 7,500,000; interval 2 s                               | `adjusted` = 7,500,000 = gasUsed; base fee 100,000,000                                           |
| 10a.l accept | parent base fee 100,000,000, gasUsed 15,000,000; interval 2 s                              | `adjusted` = 7,500,000; `delta` = 6,250,000; base fee 106,250,000                                |
| 10a.m reject | the interval is divided by 2 s, Unzen's target, for an Etna block                          | violates ENC-A-10a (`BLOCK_TIME_TARGET = 4 s`); block invalid (3.4 rule 7)                       |

## ENC-A-10b

| Vector       | Setup                                                                  | Expected                                                                       |
| ------------ | ---------------------------------------------------------------------- | ------------------------------------------------------------------------------ |
| 10b.a accept | the parent's `difficulty` is 1,000,000 and the block's number is 12345 | `mixHash = 0x05a173eee05e0e03682acaef0ca4dea2f32b47cd3e10eed85233465b524d4507` |
| 10b.b reject | the preimage is packed without padding instead of two 32-byte words    | violates ENC-A-10b (`abi.encode`, 64 bytes); block invalid (3.4 rule 7)        |
| 10b.c reject | the first word is the parent's `mixHash` instead of its `difficulty`   | violates ENC-A-10b; block invalid (3.4 rule 7)                                 |

## ENC-A-10c

| Vector       | Setup                                                                 | Expected                                                               |
| ------------ | --------------------------------------------------------------------- | ---------------------------------------------------------------------- |
| 10c.a accept | missBitmap = 5                                                        | seats 0 and 2 have bit 1, every other seat 0; `extraData[28]` = `0x05` |
| 10c.b accept | missBitmap = 2^127                                                    | only seat 127 has bit 1; `extraData[13]` = `0x80`                      |
| 10c.c reject | seat s is read as bit 127 − s, so missBitmap = 1 is taken as seat 127 | violates ENC-A-10c                                                     |
| 10c.d reject | seat 0 is read from the low bit of `extraData[13]`                    | violates ENC-A-10c                                                     |

## ENC-A-10d

| Vector       | Setup                                                                                 | Expected                                                                                      |
| ------------ | ------------------------------------------------------------------------------------- | --------------------------------------------------------------------------------------------- |
| 10d.a accept | a block with generation 1 and missBitmap 5                                            | calldata `0xea987592`, then 31 zero bytes and `0x01`, then 31 zero bytes and `0x05`: 68 bytes |
| 10d.b accept | the selector is computed as `bytes4(keccak256("onBlockStart(uint48,uint128)"))`       | `0xea987592`                                                                                  |
| 10d.c reject | the arguments follow the selector packed as 6 + 16 bytes, 26 bytes of calldata in all | violates ENC-A-10d (two 32-byte words, 68 bytes)                                              |
| 10d.d reject | missBitmap is the first argument word and generation the second                       | violates ENC-A-10d (argument order)                                                           |
| 10d.e reject | the arguments are taken from the parent's `extraData`                                 | violates ENC-A-10d ("the block's own extraData fields") and STAKE-4.2-4                       |
| 10d.f reject | the calldata carries a third word after missBitmap                                    | violates ENC-A-10d ("no other bytes follow")                                                  |

## ENC-A-11

| Vector      | Setup                                                                   | Expected                                                                               |
| ----------- | ----------------------------------------------------------------------- | -------------------------------------------------------------------------------------- |
| 11.a accept | `0x06` followed by one RLP list `[block, anchor, forced]`               | matches                                                                                |
| 11.b reject | prefix is `0x07`                                                        | violates ENC-A-11 (`0x06`); proposal invalid (ENC-A-16)                                |
| 11.c reject | `0x06` is followed by a bare RLP byte string                            | violates ENC-A-11 (RLP list); proposal invalid (ENC-A-16)                              |
| 11.d reject | list order is `[block, forced, anchor]`                                 | violates ENC-A-11 (named order); proposal invalid (ENC-A-16)                           |
| 11.e reject | two RLP lists follow `0x06`                                             | violates ENC-A-11 (one list); trailing bytes are ENC-A-16; proposal invalid (ENC-A-16) |
| 11.f reject | the list has a fourth item, an empty list between `anchor` and `forced` | violates ENC-A-11 and ENC-A-17 (exactly the items above); proposal invalid (ENC-A-16)  |

## ENC-A-12

| Vector      | Setup                                                                   | Expected                                                               |
| ----------- | ----------------------------------------------------------------------- | ---------------------------------------------------------------------- |
| 12.a accept | `block = [elHeader, [tx, ...]]`; each transaction is an RLP byte string | matches                                                                |
| 12.b accept | a legacy transaction is included as an RLP byte string                  | stated ("legacy included")                                             |
| 12.c reject | a transaction is encoded as an RLP list of its fields                   | violates ENC-A-12 (byte string); proposal invalid (ENC-A-16)           |
| 12.d reject | a typed transaction has its EIP-2718 type byte stripped                 | violates ENC-A-12 (its EIP-2718 encoding); proposal invalid (ENC-A-16) |
| 12.e reject | `block` has three items, or its second item is not a list               | violates ENC-A-12; proposal invalid (ENC-A-16)                         |

## ENC-A-13

| Vector      | Setup                                                                                               | Expected                                                                   |
| ----------- | --------------------------------------------------------------------------------------------------- | -------------------------------------------------------------------------- |
| 13.a accept | `anchor = []`                                                                                       | empty is allowed                                                           |
| 13.b accept | `anchor = [[rawL1Header, inboxWitness]]`; `rawL1Header` is a byte string of the L1 header's raw RLP | matches                                                                    |
| 13.c reject | `anchor = [rawL1Header, inboxWitness]` (one nesting level missing)                                  | violates ENC-A-13 (one item holding the pair); proposal invalid (ENC-A-16) |
| 13.d reject | `anchor` holds two entries                                                                          | violates ENC-A-13 (empty or one item); proposal invalid (ENC-A-16)         |
| 13.e reject | `rawL1Header` is a structured list rather than a byte string                                        | violates ENC-A-13; proposal invalid (ENC-A-16)                             |
| 13.f reject | `rawL1Header` is re-encoded rather than the L1 header's raw RLP                                     | violates ENC-A-13 ("raw RLP"); proposal invalid (ENC-A-16)                 |

## ENC-A-15

| Vector      | Setup                                                                                                                             | Expected                                                                            |
| ----------- | --------------------------------------------------------------------------------------------------------------------------------- | ----------------------------------------------------------------------------------- |
| 15.a accept | `forced = []`                                                                                                                     | empty is allowed                                                                    |
| 15.b accept | `[[index, entryWitness, tx]]` with `tx` empty                                                                                     | "tx may be empty"                                                                   |
| 15.c accept | `tx` nonempty and its hash equals the entry's hash                                                                                | matches                                                                             |
| 15.d reject | `tx` nonempty and its hash differs from the entry's hash                                                                          | violates ENC-A-15 ("its hash must match"); proposal invalid (ENC-A-16)              |
| 15.e reject | a skip of an entry whose submission was nonempty carries an empty `tx`                                                            | violates ENC-A-15 ("required for skips") and FI-7.2-11; proposal invalid (ENC-A-16) |
| 15.h accept | a skip of an entry whose `txHash` is `keccak256("")` (an empty submission, or an entry blanked by recovery) carries an empty `tx` | conforms: the empty string is that entry's raw bytes (FI-7.2-11, FI-7.2-13)         |
| 15.f reject | two forced entries                                                                                                                | violates ENC-A-15 (empty or one); proposal invalid (ENC-A-16)                       |
| 15.g reject | order is `[index, tx, entryWitness]`                                                                                              | violates ENC-A-15 (order); proposal invalid (ENC-A-16)                              |

## ENC-A-16

| Vector      | Setup                                                                    | Expected                                     |
| ----------- | ------------------------------------------------------------------------ | -------------------------------------------- |
| 16.a accept | the envelope ends immediately after the one RLP list that follows `0x06` | matches                                      |
| 16.b reject | one or more bytes follow the RLP list                                    | violates ENC-A-16; proposal invalid (stated) |
| 16.c reject | a second envelope is concatenated after the first                        | violates ENC-A-16; proposal invalid (stated) |
| 16.d reject | `0x06` is followed by zero or two RLP lists                              | violates ENC-A-16; proposal invalid (stated) |

## ENC-A-17

| Vector      | Setup                                                                                                      | Expected                                                               |
| ----------- | ---------------------------------------------------------------------------------------------------------- | ---------------------------------------------------------------------- |
| 17.a accept | every list has exactly the named items; anchor and forced are empty or hold one item; integers are minimal | matches                                                                |
| 17.b reject | `block` carries three items                                                                                | violates ENC-A-17; proposal invalid (ENC-A-16)                         |
| 17.c reject | `anchor` carries two items                                                                                 | violates ENC-A-17; proposal invalid (ENC-A-16)                         |
| 17.d reject | integer 5 is encoded as the two-byte string `0x00 0x05`                                                    | violates ENC-A-17 (leading zero); proposal invalid (ENC-A-16)          |
| 17.e reject | integer 0 is encoded as `0x00`                                                                             | violates ENC-A-17 (0 is the empty string); proposal invalid (ENC-A-16) |
| 17.f accept | integer 0 is encoded as the empty string (`0x80`)                                                          | matches                                                                |
| 17.g reject | a list carries an item beyond the named items                                                              | violates ENC-A-17; proposal invalid (ENC-A-16)                         |
| 17.h reject | `forced` holds two items                                                                                   | violates ENC-A-17 (empty or one item); proposal invalid (ENC-A-16)     |

## ENC-A-18

| Vector      | Setup                                                                  | Expected                                       |
| ----------- | ---------------------------------------------------------------------- | ---------------------------------------------- |
| 18.a accept | hashes and stateRoots are 32 bytes, slots 32 bytes, addresses 20 bytes | matches                                        |
| 18.b reject | a hash or stateRoot is 31 or 33 bytes                                  | violates ENC-A-18; proposal invalid (ENC-A-16) |
| 18.c reject | an address is 19 or 21 bytes                                           | violates ENC-A-18; proposal invalid (ENC-A-16) |
| 18.d reject | a slot key is 33 bytes                                                 | violates ENC-A-18; proposal invalid (ENC-A-16) |
| 18.e reject | an unknown field or an extra item is appended                          | violates ENC-A-18; proposal invalid (ENC-A-16) |

## ENC-A-19

| Vector      | Setup                                                                                                       | Expected                                                                  |
| ----------- | ----------------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------- |
| 19.a accept | hashes, stateRoots and slots are 32-byte strings; addresses 20-byte strings; all other numbers are integers | matches                                                                   |
| 19.d reject | a slot key is encoded as an integer with leading zeros stripped                                             | violates ENC-A-19 (slot is a 32-byte string); proposal invalid (ENC-A-16) |
| 19.f reject | the forced item's `index` is encoded as a 32-byte string                                                    | violates ENC-A-19 (integer); proposal invalid (ENC-A-16)                  |
| 19.g reject | an `AccountWitness` nonce or balance is encoded as a fixed 32-byte string                                   | violates ENC-A-19 (integer); proposal invalid (ENC-A-16)                  |
| 19.h accept | a slot key beginning with zero bytes is a 32-byte string that keeps them                                    | matches                                                                   |

## ENC-A-20

| Vector      | Setup                                                                                     | Expected                                                            |
| ----------- | ----------------------------------------------------------------------------------------- | ------------------------------------------------------------------- |
| 20.a accept | storage value 0 is the empty string; nonzero values are minimal; RLP prefixes are minimal | matches                                                             |
| 20.b reject | storage value 5 is encoded as `0x00 0x05`                                                 | violates ENC-A-20 (leading zero); proposal invalid (ENC-A-16)       |
| 20.c reject | a 2-byte string uses the long form `0xb8 0x02 ...`                                        | violates ENC-A-20 (prefix not minimal); proposal invalid (ENC-A-16) |
| 20.d reject | the single byte `0x05` is encoded as `0x81 0x05`                                          | violates ENC-A-20 (prefix not minimal); proposal invalid (ENC-A-16) |
| 20.g accept | a slot whose value is a hash uses minimal integer encoding, stripping leading zero bytes  | stated ("including slots that hold hashes")                         |

## ENC-A-21

| Vector      | Setup                                                                    | Expected                                       |
| ----------- | ------------------------------------------------------------------------ | ---------------------------------------------- |
| 21.a accept | anchor witness address is the Inbox; forced witness address is the Inbox | matches                                        |
| 21.b reject | anchor witness address is the L1 SignalService or another contract       | violates ENC-A-21; proposal invalid (ENC-A-16) |
| 21.d reject | forced witness address is an unrelated contract                          | violates ENC-A-21; proposal invalid (ENC-A-16) |
| 21.f reject | anchor witness address is the L2 staking contract's address              | violates ENC-A-21; proposal invalid (ENC-A-16) |

## ENC-A-23

| Vector      | Setup                                                                                                                                         | Expected                                  |
| ----------- | --------------------------------------------------------------------------------------------------------------------------------------------- | ----------------------------------------- |
| 23.a accept | `0x06`, then a zlib stream whose decompressed bytes are one RLP list whose items are the lists `[elHeader, [tx, ...]]`                        | matches                                   |
| 23.b reject | prefix is `0x07`                                                                                                                              | violates ENC-A-23 (`0x06`)                |
| 23.c reject | the bytes after `0x06` are raw RLP, not a zlib stream                                                                                         | violates ENC-A-23                         |
| 23.d reject | the zlib stream decompresses to something that is not an RLP list                                                                             | violates ENC-A-23                         |
| 23.e reject | a block item in the decompressed list is an RLP byte string that holds the encoding `rlp([elHeader, [tx, ...]])` rather than that list itself | violates ENC-A-23 ("a list encoded once") |

## ENC-A-23a

| Vector       | Setup                                                                                             | Expected                                   |
| ------------ | ------------------------------------------------------------------------------------------------- | ------------------------------------------ |
| 23a.a accept | a blob is read as 4096 field elements of 32 bytes, each one header byte followed by 31 body bytes | matches                                    |
| 23a.b reject | the header byte is read from the end of each field element                                        | violates ENC-A-23a (`hdr[i] \|\| body[i]`) |

## ENC-A-23b

| Vector       | Setup                                                                                                      | Expected                                                                                                                                               |
| ------------ | ---------------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------ |
| 23b.a accept | data is 28 bytes of `0xff`, so its last byte is round 0's `x`                                              | `hdr[0] = 0x3f` and `hdr[1] = 0x30`: blob bytes 0 to 4 are `3f 00 00 00 1c`, bytes 5 to 31 are `0xff`, byte 32 is `0x30`, and every other byte is zero |
| 23b.b reject | `x` is stored whole in `hdr[4r]`                                                                           | violates ENC-A-23b (`x & 0x3f`)                                                                                                                        |
| 23b.c reject | the three single bytes are taken from the end of the round instead of after each of its first three bodies | violates ENC-A-23b (stream order)                                                                                                                      |

## ENC-A-23c

| Vector       | Setup                               | Expected                                                                |
| ------------ | ----------------------------------- | ----------------------------------------------------------------------- |
| 23c.a accept | data is the single byte `0xff`      | blob bytes 0 to 5 are `00 00 00 00 01 ff`, and every other byte is zero |
| 23c.b accept | data is 130,044 bytes               | the length bytes are `01 fb fc` and the stream has no fill              |
| 23c.c reject | the length is written little-endian | violates ENC-A-23c (`uint24_be`)                                        |
| 23c.d reject | data is 130,045 bytes in one blob   | violates ENC-A-23c (`n <= 130,044`)                                     |

## ENC-A-23d

| Vector       | Setup                                                                                                                                                                                       | Expected                                                      |
| ------------ | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ------------------------------------------------------------- |
| 23d.a reject | the version byte is `0x01`                                                                                                                                                                  | violates ENC-A-23d; the blob does not decode                  |
| 23d.b reject | the length bytes give n = 130,045                                                                                                                                                           | violates ENC-A-23d; the blob does not decode                  |
| 23d.c reject | a header byte has one of its top two bits set, the first field element's included                                                                                                           | violates ENC-A-23d ("every hdr[i]"); the blob does not decode |
| 23d.d reject | a stream byte after data is nonzero                                                                                                                                                         | violates ENC-A-23d; the blob does not decode                  |
| 23d.e accept | two blobs carry D0 of 130,044 bytes and D1                                                                                                                                                  | the blob payload is D0 followed by D1                         |
| 23d.f reject | the blob of 23c.a with byte 0 changed from `0x00` to `0x40`: the first field element is still below the BLS12-381 modulus, and a decoder that masks the two bits would return the same data | violates ENC-A-23d ("every hdr[i]"); the blob does not decode |

## ENC-A-24

| Vector      | Setup                                                                                                              | Expected                                   |
| ----------- | ------------------------------------------------------------------------------------------------------------------ | ------------------------------------------ |
| 24.a accept | seven items in order: address, nonce, balance, storageRoot, codeHash, accountProof, list of `[slot, value, proof]` | matches                                    |
| 24.b reject | six or eight items                                                                                                 | violates ENC-A-24                          |
| 24.c reject | nonce precedes address                                                                                             | violates ENC-A-24 (order)                  |
| 24.d reject | a storage entry has two or four items                                                                              | violates ENC-A-24 (`[slot, value, proof]`) |
| 24.e reject | the seventh item is one `[slot, value, proof]` rather than a list of them                                          | violates ENC-A-24                          |

## ENC-A-25a

| Vector       | Setup                                                                               | Expected                                                                             |
| ------------ | ----------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------ |
| 25a.a accept | anchor witness proves slots `[268, 270, 271, 278, 279, 281, 293]` in that order     | matches                                                                              |
| 25a.b reject | anchor slots are `[268, 271, 270, 278, 279, 281, 293]`                              | violates ENC-A-25a ("exactly in order"); consequence — [Q-A-4](../review/A.md#q-a-4) |
| 25a.c reject | the anchor witness omits 278, 279, 281 or 293, or adds 269                          | violates ENC-A-25a ("exactly")                                                       |
| 25a.g reject | anchor slots are `[268, 270, 271, 279, 278, 281, 293]`                              | violates ENC-A-25a ("exactly in order"); consequence — [Q-A-4](../review/A.md#q-a-4) |
| 25a.d accept | forced entry `i` proves `base` and `base+1`, `base = keccak256(abi.encode(i, 280))` | matches                                                                              |
| 25a.e reject | `base` is computed as `keccak256(abi.encode(i, 281))` or with another index         | violates ENC-A-25a                                                                   |
| 25a.f reject | forced slots are `[base+1, base]`                                                   | violates ENC-A-25a (order); consequence — [Q-A-4](../review/A.md#q-a-4)              |

## ENC-A-26a

| Vector       | Setup                                                                                                  | Expected                                           |
| ------------ | ------------------------------------------------------------------------------------------------------ | -------------------------------------------------- |
| 26a.a accept | `accountProof` and each storage proof are exactly the ordered MPT path from the root to the leaf       | matches                                            |
| 26a.b accept | a storage proof ends at the node that proves the slot is absent                                        | matches ("or to the node proving absence")         |
| 26a.c reject | a proof carries an extra node beyond that path                                                         | violates ENC-A-26a ("no extra nodes")              |
| 26a.d reject | a proven value is written with leading zero bytes, or 0 is not the empty string                        | violates ENC-A-26a ("minimal big-endian encoding") |
| 26a.e reject | the value differs from the proven value, or an account field differs from the account RLP in the proof | violates ENC-A-26a                                 |

## ENC-A-29

| Vector      | Setup                                                                                      | Expected                                             |
| ----------- | ------------------------------------------------------------------------------------------ | ---------------------------------------------------- |
| 29.a accept | `keccak256(abi.encode(uint256(x), blockHash(x), cometHash(x), forcedHead(x)))`, four words | matches                                              |
| 29.b reject | three or five words, for example a leaf that appends `valStateHash(x)`                     | violates ENC-A-29                                    |
| 29.c reject | order is `(blockHash(x), uint256(x), ...)`                                                 | violates ENC-A-29                                    |
| 29.d reject | blockHash, cometHash or forcedHead is taken at a height other than `x`                     | violates ENC-A-29 (all at height x)                  |
| 29.e reject | `x` or `forcedHead(x)` is encoded in fewer than 32 bytes (for example packed as uint48)    | violates ENC-A-29 (`uint256(x)`, four 32-byte words) |

## ENC-A-29a

| Vector       | Setup                                                                                                                                                                                                                                                                                                                                                                                                                                                  | Expected                                                                                                      |
| ------------ | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ | ------------------------------------------------------------------------------------------------------------- |
| 29a.a accept | `keccak256(abi.encode(bytes32("ETNA_VAL_STATE_V1"), uint256(x), current(x), uint256(currentProposer(x)), next(x), uint256(nextProposer(x))))`, each set a `ValEntry[]` of `(bytes32 ckHash, uint64 votingPower, int64 proposerPriority)`                                                                                                                                                                                                               | matches                                                                                                       |
| 29a.b accept | current(x) and next(x) are CometBFT's `State.Validators` and `State.NextValidators` after committing x, each ordered by votingPower descending and then address ascending                                                                                                                                                                                                                                                                              | matches                                                                                                       |
| 29a.c reject | in a set whose members have unequal powers, the entries are ordered by seat number or by address                                                                                                                                                                                                                                                                                                                                                       | violates ENC-A-29a                                                                                            |
| 29a.d reject | in a set of at least two members whose CometBFT priorities are not all zero, every `proposerPriority` is written as 0                                                                                                                                                                                                                                                                                                                                  | violates ENC-A-29a                                                                                            |
| 29a.e reject | a negative `proposerPriority` is encoded as an unsigned value instead of sign-extended `int64`                                                                                                                                                                                                                                                                                                                                                         | violates ENC-A-29a                                                                                            |
| 29a.f reject | current(x) is the set that signed x (`State.LastValidators`)                                                                                                                                                                                                                                                                                                                                                                                           | violates ENC-A-29a                                                                                            |
| 29a.g reject | the tag is `ETNA_VAL_STATE_V2`                                                                                                                                                                                                                                                                                                                                                                                                                         | violates ENC-A-29a (and ENC-A-1)                                                                              |
| 29a.h accept | x = H, at or after o + 1: next(x) is the set that signs H + 2, decided at H (4.3), with the priorities and stored proposer CometBFT holds for it after committing H                                                                                                                                                                                                                                                                                    | matches (next(x) signs x + 2)                                                                                 |
| 29a.i reject | in a set whose lowest-priority (or highest-priority) member differs from the validator CometBFT stores as the set's proposer, `currentProposer(x)` names that member                                                                                                                                                                                                                                                                                   | violates ENC-A-29a                                                                                            |
| 29a.j reject | a proposer index counts from seat order instead of the set's own order                                                                                                                                                                                                                                                                                                                                                                                 | violates ENC-A-29a                                                                                            |
| 29a.k accept | x = o, a generation's start height: current(o) and next(o) are the two sets CometBFT builds from that generation's genesis                                                                                                                                                                                                                                                                                                                             | matches                                                                                                       |
| 29a.l accept | x = 6; K1 = `0x1111111111111111111111111111111111111111111111111111111111111111` and K2 = `0x2222222222222222222222222222222222222222222222222222222222222222` are two `ckHash` values; current = [(K1, 10, −5), (K2, 10, 5)] with currentProposer 1; next = [(K1, 10, 5), (K2, 10, −5)] with nextProposer 0; the encoding is six head words, then 7 words per array (the length and three words per entry): 6 + 2 × (1 + 2 × 3) = 20 words, 640 bytes | valStateHash = `0x43102d1346d02e818b454f2da1911ec0b79b5f3ed83a38f262e3c13d9c041371`                           |
| 29a.m reject | a cut leaf, a slot 285 record or the statement carries `valStateHash`                                                                                                                                                                                                                                                                                                                                                                                  | violates ENC-A-29a ("no L1 record, cut or statement holds valStateHash")                                      |
| 29a.n accept | equal power 1 for addresses A < B, priorities (−3, 2), one increment                                                                                                                                                                                                                                                                                                                                                                                   | spread 5 exceeds 4, rescale toward zero to (−1, 1), centre to (−1, 1); B wins and final priorities are (0, 0) |
| 29a.o accept | same members with priorities (−1, 0), no update, spread below the rescale threshold, one increment                                                                                                                                                                                                                                                                                                                                                     | the average floors to −1, centred priorities are (0, 1), B wins and final priorities are (1, 0)               |
| 29a.p accept | an update adds a new member and removes another; power after additions and reweights but before removals is 17                                                                                                                                                                                                                                                                                                                                         | new priority starts at −19 before rescaling and centering                                                     |
| 29a.q accept | a set member is a fallback key P, a 1,952-byte `ml_dsa_65` public key                                                                                                                                                                                                                                                                                                                                                                                  | its entry's first word is sha256(P), the same `ckHash` a candidate member's entry holds (ENC-A-29a)           |
| 29a.r reject | an entry carries the member's 1,952-byte key, or its 20-byte validator address, in place of `ckHash`                                                                                                                                                                                                                                                                                                                                                   | violates ENC-A-29a (`ValEntry = (bytes32 ckHash, uint64 votingPower, int64 proposerPriority)`)                |
| 29a.s reject | an entry carries a fourth word, such as a key-type byte before `ckHash`                                                                                                                                                                                                                                                                                                                                                                                | violates ENC-A-29a ("three words per entry")                                                                  |
| 29a.t reject | in a set whose members have equal powers, the entries are ordered by the last 20 bytes of `ckHash`                                                                                                                                                                                                                                                                                                                                                     | violates ENC-A-29a ("the first 20 bytes of ckHash") and CONS-3.1-3                                            |

_29a.l checks only the byte encoding of the entries as given. Each entry's address is the first 20 bytes of its `ckHash` (CONS-3.1-3), so K1's address is below K2's and, with equal powers, K1 comes first in CometBFT's set order; whether those priorities and proposer indexes are ones CometBFT reaches is not checked._

## ENC-A-29b

| Vector       | Setup                                                                                                                                                  | Expected                                                                       |
| ------------ | ------------------------------------------------------------------------------------------------------------------------------------------------------ | ------------------------------------------------------------------------------ |
| 29b.a accept | `keccak256(abi.encode(bytes32("ETNA_APP_HASH_V1"), blockHash(x), valStateHash(x)))`, three words                                                       | matches                                                                        |
| 29b.b reject | the app returns `blockHash(x)` alone as `app_hash`                                                                                                     | violates ENC-A-29b (and CONS-3.1-8)                                            |
| 29b.c reject | `blockHash(x)` is paired with `valStateHash(x - 1)` or `valStateHash(x + 1)`                                                                           | violates ENC-A-29b (both at height x)                                          |
| 29b.d accept | header x + 1 carries appHash(x) as its AppHash                                                                                                         | matches                                                                        |
| 29b.e accept | x = o, a generation's start height: InitChain returns appHash(o), from the origin's EL hash and the genesis validator state of ENC-A-29a               | matches                                                                        |
| 29b.f reject | the tag word is omitted, or the tag is `ETNA_APP_HASH_V2`                                                                                              | violates ENC-A-29b (and ENC-A-1)                                               |
| 29b.g accept | x = 6; blockHash(6) = `0x1111111111111111111111111111111111111111111111111111111111111111`; valStateHash(6) is 29a.l's value; the encoding is 96 bytes | appHash = `0x571d8989d56b8e7b5c07a7fbd331003d22570ffcb02e9826fcb1abe010894332` |

_Reproduce 29a.l with Foundry's `cast`: `cast keccak $(cast abi-encode 'f(bytes32,uint256,(bytes32,uint64,int64)[],uint256,(bytes32,uint64,int64)[],uint256)' $(cast format-bytes32-string ETNA_VAL_STATE_V1) 6 '[(K1,10,-5),(K2,10,5)]' 1 '[(K1,10,5),(K2,10,-5)]' 0)`, with K1 and K2 the two 32-byte values in the row._

## ENC-A-30

| Vector      | Setup                                                                                                                                                             | Expected                           |
| ----------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------- | ---------------------------------- |
| 30.a accept | preimage is `bytes32("ETNA_LAND_CUTS_V1")`, `uint256(generation)`, `uint256(p)`, `uint256(h)`, then `keccak256(abi.encodePacked(cut leaves))`: five 32-byte words | matches                            |
| 30.b reject | the tag is `ETNA_LAND_CUTS_V2`                                                                                                                                    | violates ENC-A-30                  |
| 30.c reject | generation, `p` or `h` is omitted or reordered                                                                                                                    | violates ENC-A-30                  |
| 30.d reject | the leaf list is hashed with `abi.encode` rather than `abi.encodePacked`                                                                                          | violates ENC-A-30                  |
| 30.e reject | generation, `p` or `h` is encoded in fewer than 32 bytes (for example packed as uint48)                                                                           | violates ENC-A-30 (`uint256(...)`) |
| 30.f reject | the fifth word is the packed cut-leaf list itself, not its `keccak256`                                                                                            | violates ENC-A-30                  |

## ENC-A-31

| Vector      | Setup                                                                                        | Expected                                                  |
| ----------- | -------------------------------------------------------------------------------------------- | --------------------------------------------------------- |
| 31.a accept | list length `h-p-1`; leaves are cutLeaf(p+1) through cutLeaf(h-1) in increasing height order | matches                                                   |
| 31.b reject | the list includes cutLeaf(p) or cutLeaf(h)                                                   | violates ENC-A-31 ("strictly between")                    |
| 31.c reject | list length is off by one                                                                    | violates ENC-A-31                                         |
| 31.d reject | leaves are out of height order                                                               | violates ENC-A-31                                         |
| 31.e accept | `h = p + 2`: exactly one leaf, cutLeaf(p + 1)                                                | matches the formula                                       |
| 31.f reject | leaves are spaced by 2, skipping every other height                                          | violates ENC-A-31 (every height strictly between p and h) |

## ENC-A-32

| Vector      | Setup                                                              | Expected          |
| ----------- | ------------------------------------------------------------------ | ----------------- |
| 32.a accept | `h = p + 1`: the inner list is empty and hashed as `keccak256("")` | matches           |
| 32.b reject | `h = p + 1` and the list holds one leaf                            | violates ENC-A-32 |
| 32.c reject | `h = p + 1` and the empty list is hashed as `keccak256(0xc0)`      | violates ENC-A-32 |
| 32.d reject | `h = p + 1` and the empty list is hashed as a zero `bytes32`       | violates ENC-A-32 |

## ENC-A-33

| Vector      | Setup                                          | Expected                             |
| ----------- | ---------------------------------------------- | ------------------------------------ |
| 33.a accept | `leaves.length == h-p-1`, `c < h`              | checks pass                          |
| 33.d reject | `leaves.length = h-p` (one too many)           | violates ENC-A-33                    |
| 33.e reject | `c >= h`                                       | rejected as already settled (stated) |
| 33.f accept | `S = 1000`, `p = 1000`, `h = 1003`, two leaves | checks pass                          |
| 33.g reject | `p = 1000`, `h = 1003`, one leaf               | violates ENC-A-33                    |

## ENC-A-34

| Vector      | Setup                                                                          | Expected                       |
| ----------- | ------------------------------------------------------------------------------ | ------------------------------ |
| 34.a accept | `c > p`: `leaves[c-p-1]` equals `cutLeaf(c)` computed from c's slot 285 record | matches                        |
| 34.b reject | `c > p` and the leaf equals `cutLeaf(c')` for another height `c'`              | violates ENC-A-34              |
| 34.c reject | `c > p` and the leaf is computed from a record other than c's slot 285         | violates ENC-A-34              |
| 34.d accept | `c == p`: the overlap check does not apply                                     | the text conditions on `c > p` |
| 34.e reject | `c > p` and the indexed leaf is not the required one                           | violates ENC-A-34              |

## ENC-A-35

| Vector      | Setup                                                                                               | Expected                                |
| ----------- | --------------------------------------------------------------------------------------------------- | --------------------------------------- |
| 35.a accept | `keccak256(abi.encode(...))` with the 19 static ABI words of the definition, 608 bytes              | matches                                 |
| 35.b reject | the preimage has 20 or 21 words, for example with a `parentValStateHash` or `lastValStateHash` word | violates ENC-A-35 (19 words, 608 bytes) |
| 35.g reject | the preimage carries the staking contract's address after `inbox`, 20 words                         | violates ENC-A-35 (19 words, 608 bytes) |
| 35.h reject | `configHash` precedes `parentCometHash`                                                             | violates ENC-A-35 (field order)         |
| 35.c reject | `TAIKO_ETNA_LAND_V1` is replaced by a V2 tag                                                        | violates ENC-A-35 (and ENC-A-1)         |
| 35.d reject | `blobHashes` are hashed with `abi.encode` instead of `abi.encodePacked`                             | violates ENC-A-35                       |
| 35.e reject | `l2ChainId` precedes `l1ChainId`                                                                    | violates ENC-A-35 (field order)         |
| 35.f reject | `lastStateRoot` precedes `lastCometHash`                                                            | violates ENC-A-35 (field order)         |

## ENC-A-36

| Vector      | Setup                                                                                                                                                                                         | Expected                                                             |
| ----------- | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | -------------------------------------------------------------------- |
| 36.a accept | `keccak256(abi.encode(bytes32("ETNA_CONFIG_V1"), l2ChainId, staking, U))` for l2ChainId = 167000, staking = `0x1111111111111111111111111111111111111111` and U = 151,200: a 128-byte preimage | `0x78f4b267763e0c4b58a0606e29530287b1761bf4155630c82e79d3e1215fe3b6` |
| 36.b reject | tag is `ETNA_CONFIG_V2`                                                                                                                                                                       | violates ENC-A-36 (and ENC-A-1)                                      |
| 36.c reject | three or five words, for example with `vp_unit` or `minStake` added                                                                                                                           | violates ENC-A-36 (4 words, 128 bytes)                               |
| 36.d reject | `staking` precedes `l2ChainId`, or `U` precedes `staking`                                                                                                                                     | violates ENC-A-36 (order)                                            |
| 36.e reject | `staking` is the Inbox address, or the staking contract's implementation address rather than its proxy                                                                                        | violates ENC-A-36 ("the address of the EtnaStaking proxy on L2")     |
| 36.f reject | the preimage of 36.a with the tag encoded as a dynamic string: 192 bytes, hash `0x4a305a25878a5ab6f2d7bd36fcdd3d7a5549d0b55471d812df821723caa6383c`                                           | violates ENC-A-36 and ENC-A-5                                        |

## ENC-A-36a

P1 is the 1,952-byte string whose every byte is `0x01` and P2 the one whose every byte is `0x02`; every 1,952-byte string is a valid key (ENC-A-47). sha256(P1) = `0x594bdcb078a5b2534d67a0685557d748654fcfea8f3c363f476e01c10a8f95bb` and sha256(P2) = `0x9caa6ccb2d62942b3711ad6bd4a196379b3b4c7662fb2d57c13b7f252e3f26ec`, so their validator addresses, the first 20 bytes (CONS-3.1-3), are `0x594bdcb078a5b2534d67a0685557d748654fcfea` and `0x9caa6ccb2d62942b3711ad6bd4a196379b3b4c76`, and address(P1) < address(P2). P3 is the 1,952-byte string whose every byte is `0x11`; its address is `0x3c6bce8452a6cbb9aa377713253b8c4259f57539`, below P1's. A key is 1,952 = 61 × 32 bytes, so it takes its length word and 61 words, and with its offset word 63 words in all.

| Vector       | Setup                                                                                                                                                                            | Expected                                                                                                        |
| ------------ | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | --------------------------------------------------------------------------------------------------------------- |
| 36a.a accept | `keys` = [P1]: the tag, the offset, the length 1, one offset word, the length word 1,952 and P1's 61 words: 3 + 63 = 66 words, 2,112 bytes                                       | `fallbackKeysHash` = `0x957fadbf49df7e3ad60ebc506660fe34a8026bc6e08faf7feb7a42beb6f7a076`                       |
| 36a.b accept | `keys` = [P1, P2], ascending by validator address: 3 + 63 × 2 = 129 words, 4,128 bytes                                                                                           | `0x0f725473e8d91f31043437ead814c5f38c36c688ea7303a22e750b1e27c6a844`                                            |
| 36a.c reject | `keys` = [P2, P1]                                                                                                                                                                | violates ENC-A-36a (strictly ascending); `setFallbackKeys` reverts (COMM-4.3-18)                                |
| 36a.d reject | `keys` = [P1, P1]                                                                                                                                                                | violates ENC-A-36a (strictly ascending); `setFallbackKeys` reverts (COMM-4.3-18)                                |
| 36a.e reject | `keys` is empty, or holds 33 keys                                                                                                                                                | violates ENC-A-36a (1 to 32 keys); `setFallbackKeys` reverts (COMM-4.3-18)                                      |
| 36a.f reject | `keys` = [P1, P3], ascending by the keys' bytes but not by their validator addresses                                                                                             | violates ENC-A-36a (strictly ascending "of their validator addresses"); `setFallbackKeys` reverts (COMM-4.3-18) |
| 36a.g reject | the preimage of 36a.a with the tag encoded as a dynamic string: an offset word in the head, then the tag's length word and one data word, 68 words, 2,176 bytes instead of 2,112 | violates ENC-A-36a and ENC-A-5                                                                                  |
| 36a.h accept | 32 keys                                                                                                                                                                          | 3 + 63 × 32 = 2,019 words, 64,608 bytes ("64,608 bytes for 32")                                                 |
| 36a.i reject | the keys are hashed with `abi.encodePacked`, 1,952 bytes each with no offset or length words                                                                                     | violates ENC-A-36a and ENC-A-5                                                                                  |
| 36a.j reject | a key of 1,951 or 1,953 bytes                                                                                                                                                    | violates ENC-A-36a ("each exactly 1,952 bytes"); `setFallbackKeys` reverts (COMM-4.3-18)                        |
| 36a.k reject | the list is ordered by an address taken from the keccak256 of each key                                                                                                           | violates ENC-A-36a ("the first 20 bytes of each key's SHA-256") and CONS-3.1-3                                  |

_Reproduce 36a.b with Foundry's `cast`: `cast keccak $(cast abi-encode 'f(bytes32,bytes[])' $(cast format-bytes32-string ETNA_FALLBACK_KEYS_V1) '[P1,P2]')`, with P1 and P2 written as hex strings of 1,952 bytes._

## ENC-A-36b

| Vector       | Setup                                                                                                                  | Expected                                                                                                             |
| ------------ | ---------------------------------------------------------------------------------------------------------------------- | -------------------------------------------------------------------------------------------------------------------- |
| 36b.a accept | the fallback key set of 36a.b signs H + 2                                                                              | two validators, P1 and P2, each with voting power 1; total power 2                                                   |
| 36b.b accept | o + 1 and o + 2 of a generation whose origin record holds the hash of 36a.a                                            | P1 alone signs, with voting power 1 (COMM-4.3-9)                                                                     |
| 36b.c reject | a fallback key signs with the power of a bond registered to the same key                                               | violates ENC-A-36b and COMM-4.3-8b                                                                                   |
| 36b.d accept | P1's validator address                                                                                                 | `0x594bdcb078a5b2534d67a0685557d748654fcfea`, the first 20 bytes of sha256(P1), its `ml_dsa_65` address (CONS-3.1-3) |
| 36b.e reject | a fallback key's validator address is computed from the keccak256 of the key, or from the last 20 bytes of its SHA-256 | violates ENC-A-36b and CONS-3.1-3                                                                                    |
| 36b.f accept | a fallback key set of 32 keys signs H + 2                                                                              | 32 validators, each with voting power 1; total power 32                                                              |

## ENC-A-36c

| Vector       | Setup                                                                                                | Expected                                                                                            |
| ------------ | ---------------------------------------------------------------------------------------------------- | --------------------------------------------------------------------------------------------------- |
| 36c.a accept | seat 0 holds P1 with power 100,000 and seat 2 holds P2 with power 250,000; every other seat is empty | `snapshot()` returns the members (0, sha256(P1), 100000) and (2, sha256(P2), 250000), in that order |
| 36c.b reject | `snapshot()` lists the members of 36c.a by descending power, seat 2 first                            | violates ENC-A-36c and STAKE-4.2-7 (ascending seat order)                                           |
| 36c.c reject | `snapshot()` lists seat 1 of 36c.a as an all-zero entry                                              | violates ENC-A-36c and STAKE-4.2-7 (occupied records only)                                          |
| 36c.d reject | a node or guest takes the candidate from `snapshot()` instead of the snapshot seat records           | violates ENC-A-36c and COMM-4.3-3                                                                   |
| 36c.e reject | `seat` or `power` is returned as a uint256                                                           | violates ENC-A-36c                                                                                  |
| 36c.f reject | a member is returned with its 1,952-byte key, or with its `ckAddr`, in place of `ckHash`             | violates ENC-A-36c (`SeatMember = (uint8 seat, bytes32 ckHash, uint64 power)`)                      |

## ENC-A-36d

| Vector       | Setup                                                                                                                                       | Expected                                                                                                                                                                                                                                               |
| ------------ | ------------------------------------------------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| 36d.a accept | `setFallbackKeys([P1])`                                                                                                                     | one log with topic0 `0x031ab3b0c111163590d2e98a7d36dd93b32e0b766f26f8ac6cb6d5b7796c0f80`, topic1 the list's `fallbackKeysHash` and 65 data words, 2,080 bytes: the offset word, the length 1, one offset word, the length word 1,952 and P1's 61 words |
| 36d.b accept | Inbox initialization sets a list of 32 keys                                                                                                 | the same event with that list's hash as topic1 and 2 + 63 × 32 = 2,018 data words, 64,576 bytes, the keys in the order of the list whose hash the call stored                                                                                          |
| 36d.c reject | `fallbackKeysHash` is written to the data instead of to topic1                                                                              | violates ENC-A-36d (`indexed`)                                                                                                                                                                                                                         |
| 36d.d reject | topic0 is computed over another signature, such as `FallbackKeysUpdated(bytes32,bytes)` or `FallbackKeysUpdated(bytes32,(uint8,bytes32)[])` | violates ENC-A-36d (`keccak256("FallbackKeysUpdated(bytes32,bytes[])")`)                                                                                                                                                                               |
| 36d.e accept | a node holds only `fallbackKeysHash` H                                                                                                      | it finds the list as the data of the `FallbackKeysUpdated` log whose topic1 is H (SYNC-9-16)                                                                                                                                                           |
| 36d.f reject | `setFallbackKeys([P1, P2])` emits the keys as [P2, P1]                                                                                      | violates ENC-A-36d ("the list whose hash the call stored, in its order")                                                                                                                                                                               |
| 36d.g reject | a node or prover takes a fallback key list from Inbox storage or a view call rather than from this log                                      | violates ENC-A-36d ("Inbox stores no list, so nodes and provers take the keys from this log") and SYNC-9-16                                                                                                                                            |

## ENC-A-36e

| Vector       | Setup                                                         | Expected                                                                                                                                          |
| ------------ | ------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------- |
| 36e.a accept | `setMinTotalStake(2^256 − 1)`                                 | one log with the single topic `0xfd570c3cd5a2dd2e25a4647876d87fd36c533b77efb87ca66499f6cec64a25a1` and one data word `0xff…ff` (32 bytes of 0xff) |
| 36e.b accept | Inbox initialization with `minTotalStake` = M                 | the same event with M as its data word                                                                                                            |
| 36e.c reject | `value` is indexed, so the log has a second topic and no data | violates ENC-A-36e                                                                                                                                |

## ENC-A-43

| Vector      | Setup                                                             | Expected                       |
| ----------- | ----------------------------------------------------------------- | ------------------------------ |
| 43.a accept | `uvarint(len(cv))` followed by `cv`                               | matches CometBFT VoteSignBytes |
| 43.b reject | the length prefix is omitted                                      | violates ENC-A-43              |
| 43.c reject | the length prefix is a fixed 8-byte integer rather than a uvarint | violates ENC-A-43              |
| 43.d reject | the length prefix does not equal `len(cv)`                        | violates ENC-A-43              |

## ENC-A-44

| Vector      | Setup                                                             | Expected                                                                                       |
| ----------- | ----------------------------------------------------------------- | ---------------------------------------------------------------------------------------------- |
| 44.a accept | fields in order: type, height, round, blockId, timestamp, chainId | matches                                                                                        |
| 44.b reject | height is big-endian rather than 8-byte little-endian             | violates ENC-A-44 (height field)                                                               |
| 44.c reject | the chainId field is omitted                                      | violates ENC-A-44                                                                              |
| 44.d reject | blockId precedes round                                            | violates ENC-A-44 (order)                                                                      |
| 44.e reject | type is 3 (not prevote 1 or precommit 2)                          | violates ENC-A-44 (type values)                                                                |
| 44.f accept | a nil vote: both hashes empty and total 0                         | the blockId field is omitted; `cv` holds the type, height, round, timestamp and chainId fields |

## ENC-A-45

| Vector      | Setup                                                                                                      | Expected                                                                                                                                      |
| ----------- | ---------------------------------------------------------------------------------------------------------- | --------------------------------------------------------------------------------------------------------------------------------------------- |
| 45.a accept | numeric fields shown in `[]` are omitted when zero, hash fields only when empty; `len` is a uvarint prefix | matches                                                                                                                                       |
| 45.b reject | a zero numeric field is written explicitly instead of omitted                                              | violates ENC-A-45                                                                                                                             |
| 45.c reject | the blockId of a nil vote is written with length 0 instead of omitted                                      | violates ENC-A-44 ("omitted for a nil vote")                                                                                                  |
| 45.d accept | timestamp is written even when zero                                                                        | "always written"                                                                                                                              |
| 45.e reject | timestamp is omitted when zero                                                                             | violates ENC-A-45                                                                                                                             |
| 45.f reject | a length prefix is not a uvarint                                                                           | violates ENC-A-45                                                                                                                             |
| 45.g accept | a vote timestamp of seconds = −1 and nanos = 0                                                             | the seconds field is `08 ff ff ff ff ff ff ff ff ff 01` (ten varint bytes), and the timestamp field is `2a 0b` followed by those eleven bytes |
| 45.h reject | seconds = −1 is written as a varint shorter than ten bytes                                                 | violates ENC-A-45                                                                                                                             |
| 45.i accept | a hash or partsHash field contains 32 zero bytes                                                           | the field is present with its tag, length 32 and all 32 zero bytes                                                                            |
| 45.j reject | a present 32-byte zero hash is omitted as if empty                                                         | violates ENC-A-45                                                                                                                             |
| 45.k accept | both hash fields contain 32 zero bytes and total = 0                                                       | the non-nil blockId is present; only the zero total is omitted                                                                                |

## ENC-A-46

| Vector      | Setup                                                                                                                                                                              | Expected                                                                    |
| ----------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | --------------------------------------------------------------------------- |
| 46.a accept | `signature = ML-DSA.Sign(sk, voteSignBytes, ctx = "")` with rnd 32 zero bytes, and `ML-DSA.Verify(publicKey, voteSignBytes, signature, ctx = "")` with the signer's 1,952-byte key | matches; the signature is 3,309 bytes                                       |
| 46.f accept | the message ML-DSA-65 signs internally for a vote                                                                                                                                  | `0x00 \|\| 0x00 \|\| voteSignBytes` (pure mode, empty context, no pre-hash) |
| 46.g reject | the signer signs keccak256(voteSignBytes), or a SHA-512 pre-hash of it (HashML-DSA)                                                                                                | violates ENC-A-46 ("the message is voteSignBytes itself, with no pre-hash") |
| 46.h reject | the signer or the verifier uses a nonempty context string                                                                                                                          | violates ENC-A-46 (`ctx = ""`)                                              |
| 46.i reject | a signature of 3,308 or 3,310 bytes                                                                                                                                                | violates ENC-A-46 ("signature is exactly 3,309 bytes")                      |
| 46.j reject | a validator signs with randomized signing, rnd not 32 zero bytes                                                                                                                   | violates ENC-A-46 ("deterministic: rnd is 32 zero bytes")                   |
| 46.k accept | a verifier checks a valid signature that was made with randomized signing                                                                                                          | `valid` holds: "a verifier does not check that signing was deterministic"   |
| 46.l reject | a guest verifies a commit signature over voteSignBytes under a key other than the signer's 1,952-byte key, or with a nonempty context                                              | violates ENC-A-46 and PROOF-6.2-17                                          |

## ENC-A-46a

PK is a 1,952-byte public key, M0 and M1 are byte strings, and C is a `bytes32` word. In 46a.j and 46a.k, PK is P1 of ENC-A-36a, M0 is the one byte `0x01`, M1 the one byte `0x02`, and C is zero.

| Vector       | Setup                                                                                                                                                                                                                                                                                             | Expected                                                                          |
| ------------ | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | --------------------------------------------------------------------------------- |
| 46a.a accept | `claim(sha256(PK), [M0], C)`: the preimage is the tag `ETNA_ML_DSA_65_SIGNED_V1`, sha256(PK), keccak256 of the 32 bytes keccak256(M0), and C: 4 words, 128 bytes                                                                                                                                  | the claim is keccak256 of those 128 bytes (ENC-A-46a)                             |
| 46a.b accept | `claim(sha256(PK), [M0, M1], C)`: the third word is keccak256 of the 64 bytes keccak256(M0) ‖ keccak256(M1)                                                                                                                                                                                       | the claim is keccak256 of that 128-byte preimage (ENC-A-46a)                      |
| 46a.c accept | a claim for one message and a claim for two messages, for any keys, messages and contexts                                                                                                                                                                                                         | the two claims differ: "a claim for one message never equals a claim for two"     |
| 46a.d reject | for [M0, M1] the message hashes are packed in the order keccak256(M1), keccak256(M0)                                                                                                                                                                                                              | violates ENC-A-46a ("hashed in the order given")                                  |
| 46a.e reject | keyHash is keccak256(PK), or the key's `ckAddr`                                                                                                                                                                                                                                                   | violates ENC-A-46a ("keyHash is sha256(publicKey)")                               |
| 46a.f reject | the third word hashes the messages themselves, M0 ‖ M1, rather than their keccak256 hashes                                                                                                                                                                                                        | violates ENC-A-46a                                                                |
| 46a.g reject | the preimage of 46a.a with the tag encoded as a dynamic string: an offset word in the head, then the tag's length word and one data word, 6 words, 192 bytes instead of 128                                                                                                                       | violates ENC-A-46a ("4 words, 128 bytes") and ENC-A-5                             |
| 46a.h reject | a claim over three messages                                                                                                                                                                                                                                                                       | violates ENC-A-46a ("k = 1 or 2")                                                 |
| 46a.i reject | the context word is omitted: 3 words, 96 bytes                                                                                                                                                                                                                                                    | violates ENC-A-46a ("4 words, 128 bytes")                                         |
| 46a.j accept | `claim(sha256(P1), [M0], bytes32(0))`: the tag word is `0x45544e415f4d4c5f4453415f36355f5349474e45445f56310000000000000000`, keyHash `0x594bdcb078a5b2534d67a0685557d748654fcfea8f3c363f476e01c10a8f95bb` and the third word `0xd0555453bba9ca5ab80f541730ee9e8dadf24bb50587cdfcfb5ebd5508fac14b` | the claim is `0x234c46e5c89c2e726639cdb497acee6727001eb213231263ff5714320ca2d01d` |
| 46a.k accept | `claim(sha256(P1), [M0, M1], bytes32(0))`: the third word is `0x71d8979cbfae9b197a4fbcc7d387b1fae9560e2f284d30b4e90c80f6bc074f57`                                                                                                                                                                 | the claim is `0xcde3524f301de8f890d4d508427cccec120d9871489cbd14d6e65ef03243ddf2` |

## ENC-A-46b

PK, M0, M1 and C are as in ENC-A-46a. S0 and S1 are signatures.

| Vector       | Setup                                                                                                                                                        | Expected                                                                                                                                                                                                 |
| ------------ | ------------------------------------------------------------------------------------------------------------------------------------------------------------ | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| 46b.a accept | input PK, [(M0, S0)] and C; PK is 1,952 bytes and S0 is a 3,309-byte signature that verifies over M0 under PK as CometBFT v0.40.1's `ml_dsa_65` key verifies | the program produces a proof whose public output is exactly the 32 bytes of `claim(sha256(PK), [M0], C)`: the RISC0 journal, with journal digest the sha256 of those 32 bytes, and the SP1 public values |
| 46b.b accept | input PK, [(M0, S0), (M1, S1)] and C, both signatures 3,309 bytes and each verifying over its own message under PK                                           | the public output is the 32 bytes of `claim(sha256(PK), [M0, M1], C)`                                                                                                                                    |
| 46b.c reject | as 46b.b, but S1 does not verify over M1 under PK                                                                                                            | the program produces no proof: it produces one only when "every signatures[i] is 3,309 bytes and verifies over messages[i]" under publicKey                                                              |
| 46b.d reject | PK is 1,951 or 1,953 bytes                                                                                                                                   | the program produces no proof ("only when publicKey is 1,952 bytes")                                                                                                                                     |
| 46b.e reject | S0 is 3,310 bytes                                                                                                                                            | the program produces no proof ("every signatures[i] is 3,309 bytes")                                                                                                                                     |
| 46b.f reject | S0 verifies over M0 only with a nonempty context string, or only over a pre-hash of M0                                                                       | the program produces no proof (ML-DSA-65 verification in "pure mode, empty context")                                                                                                                     |
| 46b.g reject | the public output is the 32-byte claim followed by PK, or any output other than those 32 bytes                                                               | violates ENC-A-46b ("Its public output is exactly the 32 bytes of claim(sha256(publicKey), messages, context)")                                                                                          |
| 46b.h reject | the RISC0 journal digest is taken as keccak256 of the 32 bytes                                                                                               | violates ENC-A-46b ("whose digest is the sha256 of those 32 bytes")                                                                                                                                      |
| 46b.i reject | the program takes zero or three (message, signature) pairs                                                                                                   | violates ENC-A-46b ("k = 1 or 2 pairs")                                                                                                                                                                  |

## ENC-A-46c

g is a generation, `claim` a claim of ENC-A-46a, and the RISC0 and SP1 sub-verifiers' backends hold code unless a row says otherwise.

| Vector       | Setup                                                                                                                                                                                                                                                                                                                                                                                                | Expected                                                                                                               |
| ------------ | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ---------------------------------------------------------------------------------------------------------------------- |
| 46c.a accept | `verifyProof(g, claim, proof)`; `proof` lists a RISC0 sub-proof `abi.encode(seal, imageId)` and then an SP1 sub-proof `abi.encode(programVKey, proofBytes)`; imageId is in the RISC0 sub-verifier's list for g and programVKey in the SP1 sub-verifier's; `verify(seal, imageId, sha256(abi.encodePacked(claim)))` and `verifyProof(programVKey, abi.encodePacked(claim), proofBytes)` do not revert | both sub-proofs are accepted; the view call returns nothing                                                            |
| 46c.b reject | `proof` lists the SP1 sub-proof first and the RISC0 one second                                                                                                                                                                                                                                                                                                                                       | violates ENC-A-46c (the RISC0 sub-proof first, the SP1 one second)                                                     |
| 46c.c reject | `proof` lists one sub-proof, three, or an SGX sub-proof                                                                                                                                                                                                                                                                                                                                              | violates ENC-A-46c ("exactly two sub-proofs", "with no SGX sub-verifier")                                              |
| 46c.d reject | as 46c.a, but imageId is in the RISC0 sub-verifier's list only for a generation other than g                                                                                                                                                                                                                                                                                                         | the RISC0 sub-proof is not accepted ("accepted only when imageId is in the sub-verifier's list" for generation)        |
| 46c.e reject | as 46c.a, but the RISC0 backend call reverts                                                                                                                                                                                                                                                                                                                                                         | the RISC0 sub-proof is not accepted: it is accepted only when the backend call "does not revert"                       |
| 46c.f reject | the RISC0 sub-verifier passes keccak256(claim), or the claim itself, as the journal digest                                                                                                                                                                                                                                                                                                           | violates ENC-A-46c (`sha256(abi.encodePacked(claim))`)                                                                 |
| 46c.g reject | as 46c.a, but programVKey is not in the SP1 sub-verifier's list for g                                                                                                                                                                                                                                                                                                                                | the SP1 sub-proof is not accepted: it is accepted only when programVKey is in the "sub-verifier's list for generation" |
| 46c.h reject | a sub-proof's public input is the claim together with the verifier's address or the chain id                                                                                                                                                                                                                                                                                                         | violates ENC-A-46c ("The public input of each sub-proof is the claim alone")                                           |
| 46c.i reject | the RISC0 or the SP1 backend's address holds no code                                                                                                                                                                                                                                                                                                                                                 | that sub-verifier reverts, before it calls the backend (stated)                                                        |
| 46c.j reject | `verifyProof` returns false, or returns a value, instead of reverting on a proof it does not accept                                                                                                                                                                                                                                                                                                  | violates ENC-A-46c ("a view call that returns nothing", "reverts unless it accepts")                                   |
| 46c.k reject | the RISC0 sub-proof is encoded as `abi.encode(imageId, seal)`                                                                                                                                                                                                                                                                                                                                        | violates ENC-A-46c (`abi.encode(bytes seal, bytes32 imageId)`)                                                         |

## ENC-A-46d

| Vector       | Setup                                                                                                | Expected                                                                                          |
| ------------ | ---------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------- |
| 46d.a accept | while `EtnaStaking` holds generation 3, a sub-verifier's owner calls `setImageTrusted(5, I, true)`   | the entry for I is written under generation 5, and it counts only for generation 5                |
| 46d.b reject | an address other than the sub-verifier's owner calls `setImageTrusted`                               | violates ENC-A-46d ("sub-verifier owner only")                                                    |
| 46d.c reject | the call of 46d.a writes the entry under generation 3, the one `EtnaStaking` holds                   | violates ENC-A-46d ("entry under the generation it names, whatever generation EtnaStaking holds") |
| 46d.d reject | an entry written for generation 4 is counted for a proof that `verifyProof` checks with generation 5 | violates ENC-A-46d ("an entry counts only for that generation") and ENC-A-46c                     |

## ENC-A-47

| Vector      | Setup                                                      | Expected                                                                                                    |
| ----------- | ---------------------------------------------------------- | ----------------------------------------------------------------------------------------------------------- |
| 47.a accept | exactly 1,952 raw bytes, the `ml_dsa_65` public key        | matches                                                                                                     |
| 47.b reject | 1,951 or 1,953 bytes                                       | violates ENC-A-47; the contract rejects it (STAKE-4.1-7) and the registration creates no bond (STAKE-4.1-9) |
| 47.f reject | the key as 3,904 hexadecimal characters, or as Base64 text | violates ENC-A-47 ("raw bytes"); the contract rejects textual encodings (STAKE-4.1-7)                       |
| 47.g accept | 1,952 zero bytes, or any other 1,952-byte string           | a valid key ("every 1,952-byte string is a valid key")                                                      |

## ENC-A-48

| Vector      | Setup                                                                             | Expected                                                                                                                |
| ----------- | --------------------------------------------------------------------------------- | ----------------------------------------------------------------------------------------------------------------------- |
| 48.a accept | a 1,952-byte `publicKey`                                                          | `require len(publicKey) == 1952` holds; `ckHash` = sha256 of those 1,952 bytes                                          |
| 48.e reject | the contract rejects a 1,952-byte key after decoding it or checking its structure | violates ENC-A-48 ("Nothing is decoded: the contract checks the length only")                                           |
| 48.f reject | a 1,953-byte `publicKey`                                                          | `require len(publicKey) == 1952` fails; the registration is rejected without creating a bond (STAKE-4.1-7, STAKE-4.1-9) |
| 48.g reject | `ckHash` is keccak256(publicKey), or sha256 of the key's hexadecimal text         | violates ENC-A-48 (`ckHash = sha256(publicKey)`)                                                                        |

## ENC-A-49

| Vector      | Setup                                                                                    | Expected                                                                |
| ----------- | ---------------------------------------------------------------------------------------- | ----------------------------------------------------------------------- |
| 49.a accept | `ckAddr = address(bytes20(ckHash))`                                                      | the first 20 bytes of `ckHash`, the key's `ml_dsa_65` validator address |
| 49.f reject | `ckAddr` is the last 20 bytes of `ckHash`                                                | violates ENC-A-49 ("its first 20 bytes")                                |
| 49.g reject | `ckAddr` is taken from keccak256(publicKey)                                              | violates ENC-A-49 and STAKE-4.1-10                                      |
| 49.h accept | a registration of key P                                                                  | the 1,952 bytes of P are stored once under P's `ckAddr` (STOR-B-21c)    |
| 49.i reject | the registration stores only `ckHash`, not the key                                       | violates ENC-A-49 ("Store publicKey once under ckAddr") and STAKE-4.1-5 |
| 49.j reject | `slashDoubleSign` takes a public key from the caller and computes its claim for that key | violates ENC-A-49 ("the caller supplies no key") and STAKE-4.1-33       |

## ENC-A-49a

| Vector       | Setup                                                                                                                                                                                                                                                      | Expected           |
| ------------ | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ------------------ |
| 49a.a accept | `registerDigest = keccak256(0x1901 ‖ domainSeparator ‖ keccak256(abi.encode(keccak256("Register(address owner)"), owner)))`; the EIP-712 domain is name "EtnaStaking", version "1", chainId = the L2 chain id, verifyingContract = the L2 staking contract | matches            |
| 49a.b reject | the domain uses the L1 chain id                                                                                                                                                                                                                            | violates ENC-A-49a |
| 49a.c reject | `verifyingContract` is the Inbox                                                                                                                                                                                                                           | violates ENC-A-49a |
| 49a.d reject | the struct hash omits `owner` or uses another type string                                                                                                                                                                                                  | violates ENC-A-49a |
| 49a.e reject | the domain name is not "EtnaStaking", or the version is not "1"                                                                                                                                                                                            | violates ENC-A-49a |

## ENC-A-50

PK is a 1,952-byte public key and D the 32-byte `registerDigest` of ENC-A-49a.

| Vector      | Setup                                                                                                                              | Expected                                                                                                                                   |
| ----------- | ---------------------------------------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------ |
| 50.a accept | `registerClaim = claim(sha256(PK), [D], bytes32(0))`                                                                               | the claim of ENC-A-46a with one message, the 32 bytes of D, and the zero context; its third word is keccak256 of the 32 bytes keccak256(D) |
| 50.f reject | the context is `msg.sender`, or any nonzero word                                                                                   | violates ENC-A-50 ("zero context")                                                                                                         |
| 50.g reject | the message is the EIP-712 preimage `0x1901 ‖ domainSeparator ‖ structHash` rather than the 32 bytes of D                          | violates ENC-A-50 ("one message, the 32 bytes of registerDigest")                                                                          |
| 50.h reject | the claim carries two messages, D twice                                                                                            | violates ENC-A-50 ("one message")                                                                                                          |
| 50.i reject | `proof` is one that the signature verifier does not accept for `registerClaim`                                                     | `register` reverts (STAKE-4.1-35a: "reverts unless the call returns"); no bond is created (STAKE-4.1-9)                                    |
| 50.j accept | `proof` is a signature proof for `registerClaim` that the signature verifier accepts for the generation `onBlockStart` last stored | the signature check of STAKE-4.1-11 passes                                                                                                 |

## ENC-A-50a

| Vector       | Setup                                                                                                                                                                                                                                                                                      | Expected                                                                                                                                    |
| ------------ | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ | ------------------------------------------------------------------------------------------------------------------------------------------- |
| 50a.a accept | `slashDoubleSign(uint256 bondId, Vote voteA, Vote voteB, address recipient, bytes proof)`, each Vote the nine fields `(uint8 voteType, int64 height, int64 round, bytes blockIdHash, uint32 partSetTotal, bytes partSetHash, int64 seconds, int32 nanos, uint48 generation)` in that order | matches                                                                                                                                     |
| 50a.b reject | a Vote carries a signature field                                                                                                                                                                                                                                                           | violates ENC-A-50a ("no signature")                                                                                                         |
| 50a.c reject | `slashDoubleSign(bondId, voteA, voteB)` with no `recipient` or `proof`                                                                                                                                                                                                                     | violates ENC-A-50a                                                                                                                          |
| 50a.d accept | bond b's stored key is PK and recipient R is nonzero                                                                                                                                                                                                                                       | `slashClaim = claim(sha256(PK), [voteSignBytes(voteA), voteSignBytes(voteB)], C)`, where C has 12 zero high bytes and R in its low 20 bytes |
| 50a.e reject | voteB's sign bytes are the first message and voteA's the second                                                                                                                                                                                                                            | violates ENC-A-50a and ENC-A-46a ("hashed in the order given")                                                                              |
| 50a.f reject | the context word holds R in its high 20 bytes, `bytes32(bytes20(R))`                                                                                                                                                                                                                       | violates ENC-A-50a ("fills the low 20 bytes of the context word, whose 12 high bytes are zero")                                             |
| 50a.g reject | the context word is `msg.sender` when it differs from `recipient`                                                                                                                                                                                                                          | violates ENC-A-50a (`bytes32(uint256(uint160(recipient)))`)                                                                                 |
| 50a.h reject | `recipient` is the zero address                                                                                                                                                                                                                                                            | violates ENC-A-50a ("recipient is nonzero") and STAKE-4.1-33                                                                                |
| 50a.i reject | voteA's sign bytes are built with the chain_id of a generation other than voteA's `generation` field                                                                                                                                                                                       | violates ENC-A-50a ("with the chain_id of v.generation")                                                                                    |
| 50a.j reject | the claim's keyHash is the SHA-256 of a key other than the one stored for `bondId`                                                                                                                                                                                                         | violates ENC-A-50a ("ckHash of bondId's key") and STAKE-4.1-33                                                                              |
| 50a.k accept | a nil vote: `blockIdHash` and `partSetHash` empty, `partSetTotal` 0                                                                                                                                                                                                                        | its sign bytes omit the blockId field (ENC-A-44)                                                                                            |

## ENC-A-52

| Vector      | Setup                                                                                                                 | Expected                                                                                  |
| ----------- | --------------------------------------------------------------------------------------------------------------------- | ----------------------------------------------------------------------------------------- |
| 52.a accept | `invalidateRecoveryNonce` called by the Inbox owner                                                                   | conforms                                                                                  |
| 52.b reject | `invalidateRecoveryNonce` called by the staking contract's owner or the DAO, when that address is not the Inbox owner | violates ENC-A-52 (Inbox owner only)                                                      |
| 52.c accept | the Inbox owner calls `invalidateRecoveryNonce(n)` while the nonce is n                                               | the Inbox emits `RecoveryNonceInvalidated(n, n + 1)`, both values `uint256` (RECOV-8.3-9) |
| 52.d reject | the staking contract emits `RecoveryNonceInvalidated`                                                                 | violates ENC-A-52 (an Inbox event)                                                        |

## ENC-A-53

| Vector      | Setup                                                                                     | Expected          |
| ----------- | ----------------------------------------------------------------------------------------- | ----------------- |
| 53.a accept | `recoveryNonce` is a `uint256`; `recover`'s `validUntil` is a `uint256` L1 Unix timestamp | conforms          |
| 53.b reject | `recover`'s `validUntil` is compared against L2 block time rather than L1 Unix seconds    | violates ENC-A-53 |

## ENC-A-54

| Vector      | Setup                                                                                                           | Expected                         |
| ----------- | --------------------------------------------------------------------------------------------------------------- | -------------------------------- |
| 54.a accept | `forfeit(bondId, incidentId, validUntil)` with exactly those three arguments, called on the L2 staking contract | conforms                         |
| 54.b reject | a call that omits `incidentId` or supplies a different argument list                                            | violates ENC-A-54                |
| 54.c accept | `topUp(bondId, amount)` with a `uint256` bond id and a `uint256` amount                                         | conforms                         |
| 54.d reject | `topUp` takes the amount before the bond id                                                                     | violates ENC-A-54                |
| 54.e reject | `forfeit`'s `validUntil` is compared with an L1 timestamp rather than the L2 `block.timestamp`                  | violates ENC-A-54 and FORF-4.4-6 |

## ENC-A-55

| Vector      | Setup                                                                                                 | Expected                                                               |
| ----------- | ----------------------------------------------------------------------------------------------------- | ---------------------------------------------------------------------- |
| 55.a accept | the staking contract's owner forfeits an issued `bondId` once                                         | conforms                                                               |
| 55.b reject | the Inbox owner, or any address other than the staking contract's owner, calls `forfeit`              | violates ENC-A-55 (owner only) and FORF-4.4-1                          |
| 55.c reject | a second `forfeit` for the same lifetime `bondId`                                                     | violates ENC-A-55 (once per issued bondId)                             |
| 55.d reject | any call that attempts to revoke or reset a forfeiture via a nonce                                    | violates ENC-A-55 (no forfeiture nonce or revocation)                  |
| 55.h accept | key K belongs to bond 0 in seat 0; query `bondForKey(ckAddr(K))`, `bondInSeat(0)` and `seatOfBond(0)` | each returns `(true, 0)` under the specified external-view ABI         |
| 55.i accept | query an unused key, an empty seat or an unissued bond id through its corresponding lookup            | returns `(false, 0)`; the read does not issue a bond                   |
| 55.j accept | withdraw bond 0, then query its key and `seatOfBond(0)`                                               | key lookup returns `(true, 0)`; seat lookup returns `(false, 0)`       |
| 55.k accept | `bondInSeat(n_max)` or a higher seat number is queried                                                | returns `(false, 0)` (ENC-A-55, STAKE-4.1-14d)                         |
| 55.l reject | `bondInSeat(n_max)` reverts, or returns a bond                                                        | violates ENC-A-55 and STAKE-4.1-14d                                    |
| 55.m accept | a top-up emits `TopUpDeposited(bondId, amount)` with two `uint256` values                             | conforms                                                               |
| 55.n accept | `snapshot()` is called                                                                                | returns `(uint256 height, uint256 totalStake, SeatMember[] members)`   |
| 55.o accept | the word at T has a bit at or above bit 48 set                                                        | `snapshot()` returns that whole word as `height`, unmasked (STOR-B-21) |
| 55.p reject | `snapshot()` returns `height` as a `uint48`, or masks the word at T                                   | violates ENC-A-55 ("height is the whole word at T")                    |

## Not covered

Everything below is a question, not a vector. Each has an entry in [review/A.md](../review/A.md).

| Rule                | Gap                                                                                                                                  | Question                      |
| ------------------- | ------------------------------------------------------------------------------------------------------------------------------------ | ----------------------------- |
| ENC-A-6 to ENC-A-55 | whether the now-citable blocks should still be restructured into prose or tables                                                     | [Q-A-1](../review/A.md#q-a-1) |
| ENC-A-24, ENC-A-25a | whether an out-of-order, extra or missing witness slot list makes a witness invalid; the order is now stated, the consequence is not | [Q-A-4](../review/A.md#q-a-4) |
| Shared vectors      | the obligation itself is un-numbered and has no owner                                                                                | [Q-A-5](../review/A.md#q-a-5) |
