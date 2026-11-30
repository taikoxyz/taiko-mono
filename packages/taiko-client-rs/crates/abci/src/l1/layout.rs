//! Normative L1 Inbox storage slots and, from etna-core, the L2 staking contract's. No I/O.
//!
//! Inbox activation authenticates status, generation, the start write, the configuration hash
//! and generation 0's origin record, whose fourth word names the fallback key list that signs
//! the first two blocks and whose fifth fixes the generation's forced inclusion delay and maximum
//! anchor age. Runtime anchors
//! prove generation, checkpoint height/hash, the fallback keys hash, the minimum total stake, the
//! forced inclusion queue's head/tail and the rules schedule.
//!
//! Packed Solidity fields are decoded low-order-first.

use alloy_primitives::U256;

/// The L2 `EtnaStaking` storage layout: candidate snapshot slots and the key-to-seat decoder.
pub use etna_core::staking;

/// Inbox storage slots (contract address = chain constant `ETNA_INBOX`).
pub mod inbox {
    use alloy_primitives::{B256, U256};

    /// Inbox initialization status: `uint8`, bits 0–7. Slot 258 remains compatible with
    /// the contract's `migrationState()` getter.
    pub const STATUS: u64 = 258;
    /// `recoveryGeneration` (slot pinned by #22262): `uint48`, bits 0–47.
    pub const RECOVERY_GENERATION: u64 = 268;
    /// `lastCheckpoint.height`: `uint48`, bits 0–47.
    pub const LAST_CHECKPOINT_HEIGHT: u64 = 270;
    /// `lastCheckpoint.blockHash`: `bytes32`.
    pub const LAST_CHECKPOINT_HASH: u64 = 271;
    /// Activation record, packed: `genesisHeight` (the Etna start S, bits 0–47) and `l1Block`
    /// (L1_0, bits 48–95); bits from 96 up are reserved.
    pub const GENESIS_PACKED: u64 = 272;
    /// Etna start record: Solidity `startBlockHash`, the start hash (the Etna start block's hash),
    /// `bytes32`.
    pub const START_BLOCK_HASH: u64 = 273;
    /// Etna start record: Solidity `startStateRoot`, the start state root (the Etna start block's
    /// state root), `bytes32`.
    pub const START_STATE_ROOT: u64 = 274;
    /// The configuration hash over the L2 chain id, the `EtnaStaking` proxy and U, which
    /// initialization writes and every node checks against its built-in values.
    pub const CONFIG_HASH: u64 = 269;
    /// `fallbackKeysHash`, a whole `bytes32`: the hash of the DAO's fallback key list, set at
    /// initialization and replaced only by `setFallbackKeys`. Every anchor witness proves it.
    pub const FALLBACK_KEYS_HASH: u64 = 278;
    /// `minTotalStake`, a whole `uint256` read without masking: the least `snapshotTotalStake` of
    /// a usable candidate, set at initialization and replaced only by `setMinTotalStake`. Every
    /// anchor witness proves it; 2^256 − 1 makes no candidate usable.
    pub const MIN_TOTAL_STAKE: u64 = 279;
    /// The forced inclusion `queue` mapping (`LibForcedInclusion.Storage.queue`), keyed by entry
    /// index; see [`forced_inclusion_entry_slots`].
    pub const FORCED_INCLUSION_QUEUE: u64 = 280;
    /// The forced inclusion queue's `head` (`uint48`, bits 0–47: the next entry not yet settled
    /// on L1) and `tail` (`uint48`, bits 48–95: the next free index).
    pub const FORCED_INCLUSION_HEAD_TAIL: u64 = 281;
    /// The Inbox's current `forcedInclusionDelay` (`uint48` seconds, bits 0–47) and
    /// `maxAnchorAge` (`uint48` seconds, bits 48–95). The node never reads it: each origin record
    /// copies this word when it is written ([`ORIGINS`]), and a generation's blocks take both
    /// values from their generation's record, so a later write here applies only from the next
    /// record.
    pub const FORCED_INCLUSION_CONFIG: u64 = 282;
    /// Checkpoint landing records, keyed by endpoint height, three words each (STOR-B-9); see
    /// [`landing_record_slots`] and [`LandingRecord`].
    pub const LANDINGS: u64 = 285;
    /// Immutable generation origin records, keyed by generation, five words each; see
    /// [`origin_slots`] and [`decode_origin_record`].
    pub const ORIGINS: u64 = 290;
    /// Four packed uint48 fields: active rules, next rules, rules time and stop time
    /// (STOR-B-15a); see [`RulesSchedule`].
    pub const RULES_SCHEDULE: u64 = 293;

    /// Returns the `N` consecutive words at a Solidity mapping element: `base =
    /// keccak256(abi.encode(uint256(key), uint256(mapping)))` and the words after it, with
    /// addition wrapping in 256 bits as in Solidity.
    fn mapping_words<const N: usize>(mapping: u64, key: u64) -> [B256; N] {
        let base = U256::from_be_bytes(
            alloy_primitives::keccak256([slot(key).as_slice(), slot(mapping).as_slice()].concat())
                .0,
        );
        std::array::from_fn(|offset| B256::from(base.wrapping_add(U256::from(offset))))
    }

    /// The three words of the slot 285 record of the landed endpoint `height` (STOR-B-9,
    /// ENC-A-3): packed parent/generation/head, EL hash and Comet hash. [`LandingRecord`]
    /// decodes them.
    pub fn landing_record_slots(height: u64) -> [B256; 3] {
        mapping_words(LANDINGS, height)
    }

    /// One decoded slot 285 record (STOR-B-9, ENC-A-3). Word 1 packs, from bit 0, the
    /// actual parent height, the generation that wrote the record and the forced inclusion
    /// head, 48 bits each, and its bits from 144 up are zero (STOR-B-23, STOR-B-24); words 2
    /// and 3 are the EL and Comet hashes. The start write records parent S, generation 0,
    /// head 0 and Comet hash 0.
    #[derive(Clone, Copy, Debug, PartialEq, Eq)]
    pub struct LandingRecord {
        /// The actual parent checkpoint height c the landing settled from.
        pub parent_height: u64,
        /// The recovery generation that wrote the record.
        pub generation: u64,
        /// The forced inclusion queue head after the landed height.
        pub forced_head: u64,
        /// The landed height's EL block hash.
        pub el_hash: B256,
        /// The landed height's Comet block ID hash.
        pub comet_hash: B256,
    }

    impl LandingRecord {
        /// The lowest reserved bit of word 1.
        pub const RESERVED_BIT: usize = 144;

        /// Decodes the words at [`landing_record_slots`], in order, or `None` when word 1 sets
        /// a reserved bit.
        pub fn decode([packed, el_hash, comet_hash]: [U256; 3]) -> Option<Self> {
            (packed >> Self::RESERVED_BIT == U256::ZERO).then(|| Self {
                parent_height: super::word_u48(packed, 0),
                generation: super::word_u48(packed, 48),
                forced_head: super::word_u48(packed, 96),
                el_hash: el_hash.into(),
                comet_hash: comet_hash.into(),
            })
        }
    }

    /// Decoded slot 293, the rules schedule (START-10.1-3e, STOR-B-15a): `activeRules`,
    /// `nextRules`, `rulesTime` and `stopTime`, 48 bits each from bit 0 (STOR-B-23). Bits from
    /// [`RulesSchedule::RESERVED_BIT`] up are zero (STOR-B-24).
    #[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
    pub struct RulesSchedule {
        /// The ruleset a block runs under before `rules_time`.
        pub active_rules: u64,
        /// The ruleset a block runs under from `rules_time` on.
        pub next_rules: u64,
        /// The block timestamp, in Unix seconds, from which `next_rules` applies.
        pub rules_time: u64,
        /// The planned stop time in Unix seconds; 0 means no stop (START-10.1-14d).
        pub stop_time: u64,
    }

    impl RulesSchedule {
        /// The lowest reserved bit of slot 293. Anchor witness verification rejects a word that
        /// sets it or any bit above it.
        pub const RESERVED_BIT: usize = 192;

        /// Decodes the four fields of slot 293's `word`. It reads no bit from
        /// [`Self::RESERVED_BIT`] up; checking those is the L1 witness verifier's job.
        pub fn decode(word: U256) -> Self {
            Self {
                active_rules: super::word_u48(word, 0),
                next_rules: super::word_u48(word, 48),
                rules_time: super::word_u48(word, 96),
                stop_time: super::word_u48(word, 144),
            }
        }

        /// The ruleset of a block whose timestamp is `timestamp`, in Unix seconds:
        /// `next_rules` from `rules_time` on, `active_rules` before (START-10.1-3f).
        pub fn rules_at(&self, timestamp: u64) -> u64 {
            if timestamp >= self.rules_time { self.next_rules } else { self.active_rules }
        }
    }

    /// The five words of `generation`'s fixed origin record at slot 290: start height, L1 block
    /// number, L1 timestamp, `fallbackKeysHash` and the slot 282 word the record copied.
    /// [`decode_origin_record`] decodes them.
    pub fn origin_slots(generation: u64) -> [B256; 5] {
        mapping_words(ORIGINS, generation)
    }

    /// The lowest reserved bit of an origin record's fifth word, which packs
    /// `forcedInclusionDelay` (bits 0–47) and `maxAnchorAge` (bits 48–95) as slot 282 does.
    pub const ORIGIN_TIMING_RESERVED_BIT: usize = 96;

    /// Decodes the words at [`origin_slots`], in order, or `None` when one of the first three,
    /// each a `uint48`, sets a bit from 48 up, or the fifth sets a bit from
    /// [`ORIGIN_TIMING_RESERVED_BIT`] up. The fourth word, `fallbackKeysHash`, is a whole
    /// `bytes32`. A zero word decodes as zero: rejecting a missing record, or a fifth word whose
    /// values break the deployment bounds, is the reader's job.
    pub fn decode_origin_record(
        [height, number, timestamp, fallback_keys_hash, timing]: [U256; 5],
    ) -> Option<etna_core::types::OriginRecord> {
        let limit = U256::from(1u64 << 48);
        (height < limit &&
            number < limit &&
            timestamp < limit &&
            timing >> ORIGIN_TIMING_RESERVED_BIT == U256::ZERO)
            .then(|| etna_core::types::OriginRecord {
                start_height: height.to::<u64>(),
                l1_number: number.to::<u64>(),
                l1_timestamp: timestamp.to::<u64>(),
                fallback_keys_hash: fallback_keys_hash.into(),
                timing: etna_core::types::GenerationTiming {
                    forced_inclusion_delay: super::word_u48(timing, 0),
                    max_anchor_age: super::word_u48(timing, 48),
                },
            })
    }

    /// The words Inbox initialization fixes for good, which every recovery observation must still
    /// show as the proof at `L1_0` does: the genesis slots ([`genesis_slots`]) except the
    /// generation, which recovery advances. The genesis slots hold neither `fallbackKeysHash`
    /// nor `minTotalStake`, which `setFallbackKeys` and `setMinTotalStake` replace at any time,
    /// nor slot 282, which an Inbox upgrade may rewrite before a recovery.
    pub fn deployment_slots() -> Vec<B256> {
        let generation = slot(RECOVERY_GENERATION);
        genesis_slots().into_iter().filter(|word| *word != generation).collect()
    }

    /// Exact slot order for a recovery observation: the deployment facts
    /// ([`deployment_slots`]), the anchor slots ([`anchor_slots`], from which R's anchor is
    /// projected; they hold `fallbackKeysHash` and `minTotalStake`, which the deployment facts do
    /// not, so both are read there as R's values), the generation's fixed origin record and the
    /// retained landing at `height`.
    pub fn recovery_slots(generation: u64, height: u64) -> Vec<B256> {
        let mut slots = deployment_slots();
        slots.extend(anchor_slots());
        slots.extend(origin_slots(generation));
        slots.extend(landing_record_slots(height));
        slots
    }

    /// Inbox status after genesis initialization.
    pub const ETNA_ACTIVE: u8 = 3;

    /// The 32-byte storage slot for the plain slot number `n`.
    pub fn slot(n: u64) -> B256 {
        B256::from(U256::from(n))
    }

    /// The fixed slots every per-block anchor witness proves, in this order: generation, last
    /// checkpoint height and hash, fallback keys hash, minimum total stake, the forced inclusion
    /// queue's head/tail and the rules schedule.
    pub fn anchor_slots() -> Vec<B256> {
        [
            RECOVERY_GENERATION,
            LAST_CHECKPOINT_HEIGHT,
            LAST_CHECKPOINT_HASH,
            FALLBACK_KEYS_HASH,
            MIN_TOTAL_STAKE,
            FORCED_INCLUSION_HEAD_TAIL,
            RULES_SCHEDULE,
        ]
        .map(slot)
        .to_vec()
    }

    /// The genesis witness's slots, in this order: status, generation, the start write's packed
    /// record, hash and state root, the configuration hash and generation 0's five-word origin
    /// record. Slots 278, 279 and 282 are not among them: all three change after initialization,
    /// and the origin record's fourth and fifth words fix the keys that sign the first two blocks
    /// and the generation's forced inclusion delay and maximum anchor age.
    pub fn genesis_slots() -> Vec<B256> {
        let mut slots = [
            STATUS,
            RECOVERY_GENERATION,
            GENESIS_PACKED,
            START_BLOCK_HASH,
            START_STATE_ROOT,
            CONFIG_HASH,
        ]
        .map(slot)
        .to_vec();
        slots.extend(origin_slots(0));
        slots
    }

    /// The two slots of forced inclusion `queue[index]`: the transaction hash, then the packed
    /// uint48 timestamp/L1 block.
    pub fn forced_inclusion_entry_slots(index: u64) -> [B256; 2] {
        mapping_words(FORCED_INCLUSION_QUEUE, index)
    }
}

/// The `uint64` packed at `bit_offset` (low-order-first) in a storage word.
///
/// Bits beyond the word's end read as zero.
pub fn word_u64(word: U256, bit_offset: usize) -> u64 {
    (word >> bit_offset).wrapping_to::<u64>()
}

/// The `uint48` packed at `bit_offset` (low-order-first) in a storage word, widened to `u64`.
///
/// Bits beyond the word's end read as zero.
pub fn word_u48(word: U256, bit_offset: usize) -> u64 {
    word_u64(word, bit_offset) & ((1 << 48) - 1)
}

/// The `uint32` packed at `bit_offset` (low-order-first) in a storage word.
///
/// Bits beyond the word's end read as zero.
#[cfg(test)]
pub fn word_u32(word: U256, bit_offset: usize) -> u32 {
    (word >> bit_offset).wrapping_to::<u32>()
}

/// The `uint8` packed at `bit_offset` (low-order-first) in a storage word.
///
/// Bits beyond the word's end read as zero.
pub fn word_u8(word: U256, bit_offset: usize) -> u8 {
    (word >> bit_offset).wrapping_to::<u8>()
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::test_utils::vectors;
    use alloy_primitives::{B256, b256, keccak256};

    #[test]
    fn inbox_plain_slots_are_big_endian_numbers() {
        assert_eq!(
            inbox::slot(inbox::STATUS),
            b256!("0000000000000000000000000000000000000000000000000000000000000102")
        );
        assert_eq!(
            inbox::slot(inbox::FALLBACK_KEYS_HASH),
            b256!("0000000000000000000000000000000000000000000000000000000000000116")
        );
        assert_eq!(
            inbox::slot(inbox::MIN_TOTAL_STAKE),
            b256!("0000000000000000000000000000000000000000000000000000000000000117")
        );
        assert_eq!(inbox::slot(0), B256::ZERO);
        assert_eq!(inbox::slot(u64::MAX), B256::from(U256::from(u64::MAX)));
    }

    /// Every plain Inbox slot, the active status and the origin and landing slots match the
    /// shared layout vectors (`testdata/etna_vectors`), which the contracts check against a
    /// deployed Inbox; the anchor slot list is checked against them in
    /// `anchor_slots_are_in_the_fixed_order` (the witness tests). The node proves none of the
    /// reserved slots.
    #[test]
    fn inbox_slots_match_the_shared_vectors() {
        let slots = vectors::at("/layout/inbox/slots").as_object().expect("named slots");
        assert_eq!(slots.len(), 17);
        for name in slots.keys() {
            let constant = match name.as_str() {
                "initialization_status" => inbox::STATUS,
                "recovery_generation" => inbox::RECOVERY_GENERATION,
                "config_hash" => inbox::CONFIG_HASH,
                "last_checkpoint_height" => inbox::LAST_CHECKPOINT_HEIGHT,
                "last_checkpoint_hash" => inbox::LAST_CHECKPOINT_HASH,
                "genesis_packed" => inbox::GENESIS_PACKED,
                "genesis_block_hash" => inbox::START_BLOCK_HASH,
                "genesis_state_root" => inbox::START_STATE_ROOT,
                "fallback_keys_hash" => inbox::FALLBACK_KEYS_HASH,
                "min_total_stake" => inbox::MIN_TOTAL_STAKE,
                "forced_inclusion_queue" => inbox::FORCED_INCLUSION_QUEUE,
                "forced_inclusion_head_tail" => inbox::FORCED_INCLUSION_HEAD_TAIL,
                "forced_inclusion_config" => inbox::FORCED_INCLUSION_CONFIG,
                "landings" => inbox::LANDINGS,
                "origins" => inbox::ORIGINS,
                // Governance authorization state is deliberately absent from node witnesses.
                "recovery_nonce" => 292,
                "rules_schedule" => inbox::RULES_SCHEDULE,
                other => panic!("the node reads no Inbox slot named {other}"),
            };
            assert_eq!(constant, vectors::u64_at(&format!("/layout/inbox/slots/{name}")), "{name}");
        }
        assert_eq!(
            u64::from(inbox::ETNA_ACTIVE),
            vectors::u64_at("/layout/inbox/initialized_status")
        );
        assert!(!inbox::anchor_slots().contains(&inbox::slot(292)));
        for reserved in vectors::u64s_at("/layout/inbox/reserved_slots") {
            let reserved = inbox::slot(reserved);
            assert!(!inbox::recovery_slots(1, 6).contains(&reserved), "{reserved}");
        }
        let origin_slots: fn(u64) -> Vec<B256> =
            |generation| inbox::origin_slots(generation).into();
        let landing_slots: fn(u64) -> Vec<B256> =
            |height| inbox::landing_record_slots(height).into();
        for (table, key, slots_fn) in [
            ("origin_slots", "generation", origin_slots),
            ("landing_slots", "height", landing_slots),
        ] {
            for case in vectors::at(&format!("/layout/inbox/{table}")).as_array().unwrap() {
                let index = case[key].as_str().unwrap().parse().unwrap();
                let expected: Vec<B256> = case["slots"]
                    .as_array()
                    .unwrap()
                    .iter()
                    .map(|v| v.as_str().unwrap().parse().unwrap())
                    .collect();
                assert_eq!(slots_fn(index), expected, "{table} {index}");
            }
        }
    }

    /// Slot 290 holds five consecutive words per generation from its mapping element base: start
    /// height, L1 block number, L1 timestamp, `fallbackKeysHash` and the slot 282 word.
    #[test]
    fn origin_record_is_five_consecutive_words() {
        for index in 0..vectors::len_at("/layout/inbox/origin_slots") {
            let path = format!("/layout/inbox/origin_slots/{index}");
            let generation = vectors::u64_at(&format!("{path}/generation"));
            let base = U256::from_be_bytes(vectors::b256_at(&format!("{path}/slots/0")).0);
            let expected = [0u64, 1, 2, 3, 4].map(|i| B256::from(base + U256::from(i)));
            assert_eq!(inbox::origin_slots(generation), expected, "generation {generation}");
            assert_eq!(vectors::b256s_at(&format!("{path}/slots")), expected);
        }
    }

    /// The origin record's first three words are `uint48`s, its fourth a whole `bytes32` and its
    /// fifth the slot 282 word; the shared origin word vectors decode to their fields.
    #[test]
    fn origin_record_decodes_three_uint48_words_and_a_whole_hash() {
        let no_timing =
            etna_core::types::GenerationTiming { forced_inclusion_delay: 0, max_anchor_age: 0 };
        for index in 0..vectors::len_at("/origin_words") {
            let field = |name: &str| vectors::u64_at(&format!("/origin_words/{index}/{name}"));
            let hash = vectors::b256_at(&format!("/origin_words/{index}/fallback_keys_hash"));
            let words = ["start_height", "l1_block_number", "l1_timestamp"].map(field);
            let timing = |name: &str| {
                vectors::u64_at(&format!("/origin_words/{index}/forced_inclusion_config/{name}"))
            };
            let fifth =
                vectors::b256_at(&format!("/origin_words/{index}/forced_inclusion_config/word"));
            assert_eq!(
                inbox::decode_origin_record([
                    U256::from(words[0]),
                    U256::from(words[1]),
                    U256::from(words[2]),
                    U256::from_be_bytes(hash.0),
                    U256::from_be_bytes(fifth.0),
                ]),
                Some(etna_core::types::OriginRecord {
                    start_height: words[0],
                    l1_number: words[1],
                    l1_timestamp: words[2],
                    fallback_keys_hash: hash,
                    timing: etna_core::types::GenerationTiming {
                        forced_inclusion_delay: timing("forced_inclusion_delay"),
                        max_anchor_age: timing("max_anchor_age"),
                    },
                }),
                "origin words {index}"
            );
        }
        let max48 = U256::from((1u64 << 48) - 1);
        let hash = U256::MAX;
        assert_eq!(
            inbox::decode_origin_record([max48, U256::from(9), U256::from(10), hash, U256::ZERO]),
            Some(etna_core::types::OriginRecord {
                start_height: (1 << 48) - 1,
                l1_number: 9,
                l1_timestamp: 10,
                fallback_keys_hash: B256::repeat_byte(0xff),
                timing: no_timing,
            })
        );
        for index in 0..3 {
            let mut words = [U256::from(1); 5];
            words[index] = U256::from(1) << 48;
            assert_eq!(inbox::decode_origin_record(words), None, "word {index}");
        }
    }

    /// The fifth word packs `forcedInclusionDelay` in bits 0–47 and `maxAnchorAge` in bits
    /// 48–95, as slot 282 does, each read at its full width; a bit from 96 up refuses the record.
    #[test]
    fn origin_record_fifth_word_packs_delay_then_max_anchor_age() {
        let max48 = (1u64 << 48) - 1;
        let decode = |timing: U256| {
            inbox::decode_origin_record([
                U256::from(1),
                U256::from(2),
                U256::from(3),
                U256::from(4),
                timing,
            ])
        };
        let timing = |forced_inclusion_delay, max_anchor_age| etna_core::types::GenerationTiming {
            forced_inclusion_delay,
            max_anchor_age,
        };
        let word = U256::from(3_600) | (U256::from(7_200) << 48);
        assert_eq!(decode(word).map(|record| record.timing), Some(timing(3_600, 7_200)));
        let full = U256::from(max48) | (U256::from(max48 - 1) << 48);
        assert_eq!(decode(full).map(|record| record.timing), Some(timing(max48, max48 - 1)));
        for bit in [inbox::ORIGIN_TIMING_RESERVED_BIT, 200, 255] {
            assert_eq!(decode(word | (U256::from(1) << bit)), None, "bit {bit}");
        }
        assert_eq!(inbox::ORIGIN_TIMING_RESERVED_BIT, 96);
        // The shared packing table and packed words, which the contracts check against their
        // own storage: the fifth word is packed as slot 282 is.
        for name in ["forced_inclusion_delay", "max_anchor_age"] {
            for key in ["offset", "bits"] {
                assert_eq!(
                    vectors::at(&format!("/layout/inbox/packing/origin_word5/{name}/{key}")),
                    vectors::at(&format!(
                        "/layout/inbox/packing/forced_inclusion_config/{name}/{key}"
                    )),
                    "{name} {key}"
                );
            }
        }
        for index in 0..vectors::len_at("/packed_words/inbox_290_word5") {
            let path = |field: &str| format!("/packed_words/inbox_290_word5/{index}/{field}");
            let word = U256::from_be_bytes(vectors::b256_at(&path("word")).0);
            assert_eq!(
                decode(word).map(|record| record.timing),
                Some(timing(
                    vectors::u64_at(&path("forced_inclusion_delay")),
                    vectors::u64_at(&path("max_anchor_age"))
                )),
                "packed word {index}"
            );
        }
    }

    /// The genesis witness proves status, generation, the start write, the configuration hash
    /// and generation 0's five origin words, in that order, and none of slots 278, 279 and 282:
    /// generation 0's forced inclusion delay and maximum anchor age come from its origin record.
    #[test]
    fn genesis_slots_exclude_278_279_and_282() {
        let mut expected: Vec<B256> = [
            "initialization_status",
            "recovery_generation",
            "genesis_packed",
            "genesis_block_hash",
            "genesis_state_root",
            "config_hash",
        ]
        .map(|name| inbox::slot(vectors::u64_at(&format!("/layout/inbox/slots/{name}"))))
        .to_vec();
        expected.extend(inbox::origin_slots(0));
        assert_eq!(inbox::genesis_slots(), expected);
        for slot in
            [inbox::FALLBACK_KEYS_HASH, inbox::MIN_TOTAL_STAKE, inbox::FORCED_INCLUSION_CONFIG]
        {
            assert!(!inbox::genesis_slots().contains(&inbox::slot(slot)), "{slot}");
        }
        assert_eq!(inbox::CONFIG_HASH, 269);
    }

    /// A recovery observation proves the deployment facts, then the anchor slots, the
    /// generation's origin record and the retained landing. The generation and slots 278 and 279
    /// are mutable: they are anchor slots and never deployment facts, which recovery compares
    /// with the proof at `L1_0`. Slots 278 and 279 are in the recovery slots only as anchor
    /// slots, from which R's anchor is projected. Slot 282, which an Inbox upgrade may rewrite
    /// before a recovery, is neither: the new origin record's fifth word copies it.
    #[test]
    fn recovery_slots_keep_the_mutable_words_out_of_the_deployment_facts() {
        let deployment = inbox::deployment_slots();
        for mutable in
            [inbox::RECOVERY_GENERATION, inbox::FALLBACK_KEYS_HASH, inbox::MIN_TOTAL_STAKE]
        {
            assert!(!deployment.contains(&inbox::slot(mutable)), "{mutable}");
            assert!(inbox::anchor_slots().contains(&inbox::slot(mutable)), "{mutable}");
            assert!(inbox::recovery_slots(2, 6).contains(&inbox::slot(mutable)), "{mutable}");
        }
        assert!(deployment.iter().all(|word| inbox::genesis_slots().contains(word)));
        assert!(deployment.contains(&inbox::origin_slots(0)[3]));
        assert!(deployment.contains(&inbox::origin_slots(0)[4]));
        assert!(
            !inbox::recovery_slots(2, 6).contains(&inbox::slot(inbox::FORCED_INCLUSION_CONFIG))
        );
        let mut expected = deployment;
        expected.extend(inbox::anchor_slots());
        expected.extend(inbox::origin_slots(2));
        expected.extend(inbox::landing_record_slots(6));
        assert_eq!(inbox::recovery_slots(2, 6), expected);
    }

    /// STOR-B-9, STOR-B-23/24: slot 285's record is three words; word 1 packs parent height,
    /// generation and forced inclusion head, 48 bits each from bit 0, and its bits from 144 up
    /// are reserved. Words after the third are not part of the record.
    #[test]
    fn landing_record_decodes_three_words_and_rejects_reserved_bits() {
        let max48 = (1u64 << 48) - 1;
        let packed = U256::from(max48) | (U256::from(max48 - 1) << 48) | (U256::from(7) << 96);
        let el = U256::from_be_bytes([0xe1; 32]);
        let comet = U256::from_be_bytes([0xc1; 32]);
        assert_eq!(
            inbox::LandingRecord::decode([packed, el, comet]),
            Some(inbox::LandingRecord {
                parent_height: max48,
                generation: max48 - 1,
                forced_head: 7,
                el_hash: B256::repeat_byte(0xe1),
                comet_hash: B256::repeat_byte(0xc1),
            })
        );
        assert_eq!(
            inbox::LandingRecord::decode([U256::from(max48) << 96, el, comet])
                .map(|record| record.forced_head),
            Some(max48)
        );
        for bit in [144, 200, 255] {
            assert_eq!(inbox::LandingRecord::decode([U256::from(1) << bit, el, comet]), None);
        }
        let [first, second, third] = inbox::landing_record_slots(12);
        assert_eq!(
            U256::from_be_bytes(second.0),
            U256::from_be_bytes(first.0).wrapping_add(U256::from(1))
        );
        assert_eq!(
            U256::from_be_bytes(third.0),
            U256::from_be_bytes(first.0).wrapping_add(U256::from(2))
        );
    }

    /// STOR-B-15a, START-10.1-3f: slot 293 packs `activeRules`, `nextRules`, `rulesTime` and
    /// `stopTime`, 48 bits each from bit 0; a block's ruleset is `nextRules` from `rulesTime` on.
    #[test]
    fn rules_schedule_decodes_four_fields() {
        let max48 = (1u64 << 48) - 1;
        let word = U256::from(2) |
            (U256::from(3) << 48) |
            (U256::from(100) << 96) |
            (U256::from(max48) << 144) |
            (U256::from(9) << inbox::RulesSchedule::RESERVED_BIT);
        let schedule = inbox::RulesSchedule::decode(word);
        assert_eq!(
            schedule,
            inbox::RulesSchedule {
                active_rules: 2,
                next_rules: 3,
                rules_time: 100,
                stop_time: max48
            }
        );
        assert_eq!((schedule.rules_at(99), schedule.rules_at(100)), (2, 3));
        assert_eq!(inbox::RulesSchedule::RESERVED_BIT, 192);
        assert_eq!(inbox::RulesSchedule::decode(U256::ZERO), inbox::RulesSchedule::default());
        assert_eq!(inbox::RulesSchedule::default().rules_at(0), 0);
        // The shared packing table names the same offsets for the four fields.
        for (name, offset) in
            [("active_rules", 0), ("next_rules", 48), ("rules_time", 96), ("stop_time", 144)]
        {
            let field = format!("/layout/inbox/packing/rules_schedule/{name}");
            assert_eq!(vectors::u64_at(&format!("{field}/offset")), offset, "{name}");
            assert_eq!(vectors::u64_at(&format!("{field}/bits")), 48, "{name}");
        }
    }

    /// Entry `i` of the `queue` mapping at slot 280 is a `ForcedInclusion` struct at
    /// `keccak256(abi.encode(i, 280))`: `txHash`, then `timestamp | l1Block << 48` (two
    /// `uint48`s) in the next slot.
    #[test]
    fn forced_inclusion_entry_slots_follow_solidity_layout() {
        let slots = inbox::forced_inclusion_entry_slots(7);

        let mut preimage = [0u8; 64];
        preimage[..32].copy_from_slice(&U256::from(7u64).to_be_bytes::<32>());
        preimage[32..].copy_from_slice(&U256::from(280u64).to_be_bytes::<32>());
        let base = U256::from_be_bytes(keccak256(preimage).0);
        assert_eq!(slots[0], B256::from(base));
        assert_eq!(slots[1], B256::from(base + U256::from(1)));
        assert_ne!(inbox::forced_inclusion_entry_slots(8)[0], slots[0]);

        // The shared vectors (`cast index uint256 <i> 280`), which the contracts check against
        // a deployed Inbox's queue.
        for k in 0..vectors::len_at("/layout/inbox/forced_inclusion_entry_slots") {
            let p = format!("/layout/inbox/forced_inclusion_entry_slots/{k}");
            let index = vectors::u64_at(&format!("{p}/index"));
            assert_eq!(
                inbox::forced_inclusion_entry_slots(index).to_vec(),
                vectors::b256s_at(&format!("{p}/slots")),
                "entry {index}"
            );
        }
    }

    /// Slot 281 packs `head` (`uint48`, bits 0–47) and `tail` (`uint48`, bits 48–95).
    #[test]
    fn uint48_fields_are_read_low_order_first() {
        let max = (1u64 << 48) - 1;
        let word = U256::from(3u64) | (U256::from(9u64) << 48) | (U256::MAX << 96);
        assert_eq!(word_u48(word, 0), 3);
        assert_eq!(word_u48(word, 48), 9);
        assert_eq!(word_u48(U256::MAX, 0), max);
        assert_eq!(word_u48(U256::MAX, 48), max);
        assert_eq!(word_u48(U256::MAX, 232), 0x00ff_ffff);
        assert_eq!(word_u48(U256::MAX, 256), 0);
    }

    #[test]
    fn packed_fields_are_read_low_order_first() {
        // Activation-style word: four uint64 fields at bits 0 / 64 / 128 / 192.
        let word = U256::from_limbs([
            0x0000_0000_0000_0007,
            0x0000_0000_0000_1234,
            0x0000_0000_0000_0014,
            0xffff_ffff_ffff_fffe,
        ]);
        assert_eq!(word_u64(word, 0), 7);
        assert_eq!(word_u64(word, 64), 0x1234);
        assert_eq!(word_u64(word, 128), 20);
        assert_eq!(word_u64(word, 192), 0xffff_ffff_ffff_fffe);

        // Checkpoint-style word: uint64 l1Block at bit 0, uint32 count at bit 64, junk above.
        let word = U256::from_limbs([0xdead_beef_0000_0042, 0xaaaa_aaaa_0000_0009, u64::MAX, 0]);
        assert_eq!(word_u64(word, 0), 0xdead_beef_0000_0042);
        assert_eq!(word_u32(word, 64), 9);
        assert_eq!(word_u32(word, 96), 0xaaaa_aaaa);

        // uint8 at bit 0 ignores higher bits; a field straddling the top reads zeros past bit 255.
        let word = U256::from(0x1_03u64);
        assert_eq!(word_u8(word, 0), 3);
        assert_eq!(word_u8(word, 8), 1);
        assert_eq!(word_u8(U256::MAX, 252), 0x0f);
        assert_eq!(word_u64(U256::MAX, 256), 0);
    }
}
