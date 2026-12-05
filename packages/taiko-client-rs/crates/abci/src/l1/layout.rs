//! Normative L1 Inbox storage slots and, from etna-core, the L2 staking contract's. No I/O.
//!
//! Packed Solidity fields are decoded low-order-first.

use alloy_primitives::U256;

/// The L2 `EtnaStaking` storage layout: candidate snapshot slots and the key-to-seat decoder.
pub use etna_core::staking;

/// Inbox storage slots (contract address = chain constant `ETNA_INBOX`).
pub mod inbox {
    use alloy_primitives::{B256, U256};

    /// Inbox initialization status (`_initStatus`): `uint8`, bits 0–7.
    pub const STATUS: u64 = 258;
    /// `recoveryGeneration`: `uint48`, bits 0–47.
    pub const RECOVERY_GENERATION: u64 = 268;
    /// `lastCheckpoint.height`: `uint48`, bits 0–47.
    pub const LAST_CHECKPOINT_HEIGHT: u64 = 270;
    /// `lastCheckpoint.blockHash`: `bytes32`.
    pub const LAST_CHECKPOINT_HASH: u64 = 271;
    /// Packed `genesisHeight` (S, bits 0–47) and `l1Block` (L1_0, bits 48–95); rest reserved.
    pub const GENESIS_PACKED: u64 = 272;
    /// `startBlockHash`: the Etna start block's hash.
    pub const START_BLOCK_HASH: u64 = 273;
    /// `startStateRoot`: the Etna start block's state root.
    pub const START_STATE_ROOT: u64 = 274;
    /// The configuration hash over the L2 chain id, the `EtnaStaking` proxy and U.
    pub const CONFIG_HASH: u64 = 269;
    /// `fallbackKeysHash`, a whole `bytes32`; mutable via `setFallbackKeys`.
    pub const FALLBACK_KEYS_HASH: u64 = 278;
    /// `minTotalStake`, a whole `uint256`; mutable via `setMinTotalStake`. 2^256 − 1 makes no
    /// candidate usable.
    pub const MIN_TOTAL_STAKE: u64 = 279;
    /// The forced inclusion `queue` mapping; see [`forced_inclusion_entry_slots`].
    pub const FORCED_INCLUSION_QUEUE: u64 = 280;
    /// The forced inclusion queue's `head` (`uint48`, bits 0–47) and `tail` (bits 48–95).
    pub const FORCED_INCLUSION_HEAD_TAIL: u64 = 281;
    /// `forcedInclusionDelay` (`uint48` seconds, bits 0–47) and `maxAnchorAge` (bits 48–95).
    /// Never read by the node: blocks use the copy in their generation's origin record.
    pub const FORCED_INCLUSION_CONFIG: u64 = 282;
    /// Checkpoint landing records, keyed by endpoint height (STOR-B-9).
    pub const LANDINGS: u64 = 285;
    /// Immutable generation origin records, keyed by generation.
    pub const ORIGINS: u64 = 290;
    /// The rules schedule (STOR-B-15a); see [`RulesSchedule`].
    pub const RULES_SCHEDULE: u64 = 293;

    /// The `N` consecutive words of a Solidity mapping element, wrapping as Solidity does.
    fn mapping_words<const N: usize>(mapping: u64, key: u64) -> [B256; N] {
        let base = U256::from_be_bytes(
            alloy_primitives::keccak256([slot(key).as_slice(), slot(mapping).as_slice()].concat())
                .0,
        );
        std::array::from_fn(|offset| B256::from(base.wrapping_add(U256::from(offset))))
    }

    /// The three words of the slot 285 record of the landed endpoint `height`.
    pub fn landing_record_slots(height: u64) -> [B256; 3] {
        mapping_words(LANDINGS, height)
    }

    /// One decoded slot 285 record (STOR-B-9, ENC-A-3). The start write records parent S,
    /// generation 0, head 0 and Comet hash 0.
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

        /// Decodes the record, or `None` when word 1 sets a reserved bit.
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

    /// Decoded slot 293, the rules schedule (START-10.1-3e, STOR-B-15a).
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
        /// The lowest reserved bit of slot 293.
        pub const RESERVED_BIT: usize = 192;

        /// Decodes slot 293; reserved bits are the L1 witness verifier's to check.
        pub fn decode(word: U256) -> Self {
            Self {
                active_rules: super::word_u48(word, 0),
                next_rules: super::word_u48(word, 48),
                rules_time: super::word_u48(word, 96),
                stop_time: super::word_u48(word, 144),
            }
        }

        /// The ruleset of a block at `timestamp`, in Unix seconds (START-10.1-3f).
        pub fn rules_at(&self, timestamp: u64) -> u64 {
            if timestamp >= self.rules_time { self.next_rules } else { self.active_rules }
        }
    }

    /// The five words of `generation`'s origin record at slot 290.
    pub fn origin_slots(generation: u64) -> [B256; 5] {
        mapping_words(ORIGINS, generation)
    }

    /// The lowest reserved bit of an origin record's fifth word, packed as slot 282.
    pub const ORIGIN_TIMING_RESERVED_BIT: usize = 96;

    /// Decodes the words at [`origin_slots`], or `None` when one sets a reserved bit. A missing
    /// record decodes as zero; rejecting it is the reader's job.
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

    /// The words initialization fixes for good, which every recovery observation must still
    /// show as at `L1_0`: the genesis slots except the generation.
    pub fn deployment_slots() -> Vec<B256> {
        let generation = slot(RECOVERY_GENERATION);
        genesis_slots().into_iter().filter(|word| *word != generation).collect()
    }

    /// Exact slot order for a recovery observation: deployment, anchor, origin record and the
    /// landing at `height`.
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

    /// The fixed slots every per-block anchor witness proves, in this order.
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

    /// The genesis witness's slots, in this order. Slots 278, 279 and 282 are absent: they
    /// change after initialization. The origin record fixes 278 and 282 for generation 0, and
    /// anchors prove 279.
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

    /// The two slots of `queue[index]`: tx hash, then packed `uint48` timestamp and L1 block.
    pub fn forced_inclusion_entry_slots(index: u64) -> [B256; 2] {
        mapping_words(FORCED_INCLUSION_QUEUE, index)
    }
}

/// The `uint64` at `bit_offset` (low-order-first); bits past the word read as zero.
pub fn word_u64(word: U256, bit_offset: usize) -> u64 {
    (word >> bit_offset).wrapping_to::<u64>()
}

/// The `uint48` at `bit_offset` (low-order-first); bits past the word read as zero.
pub fn word_u48(word: U256, bit_offset: usize) -> u64 {
    word_u64(word, bit_offset) & ((1 << 48) - 1)
}

/// The `uint32` at `bit_offset` (low-order-first); bits past the word read as zero.
#[cfg(test)]
pub fn word_u32(word: U256, bit_offset: usize) -> u32 {
    (word >> bit_offset).wrapping_to::<u32>()
}

/// The `uint8` at `bit_offset` (low-order-first); bits past the word read as zero.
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

    /// The contracts check the same vectors against a deployed Inbox.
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
        // The fifth word is packed as slot 282 is.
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

    /// Slot 282 is not read: an Inbox upgrade may rewrite it before a recovery.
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

    /// STOR-B-9, STOR-B-23/24.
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

    /// STOR-B-15a, START-10.1-3f.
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
        for (name, offset) in
            [("active_rules", 0), ("next_rules", 48), ("rules_time", 96), ("stop_time", 144)]
        {
            let field = format!("/layout/inbox/packing/rules_schedule/{name}");
            assert_eq!(vectors::u64_at(&format!("{field}/offset")), offset, "{name}");
            assert_eq!(vectors::u64_at(&format!("{field}/bits")), 48, "{name}");
        }
    }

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

        // Vectors from `cast index uint256 <i> 280`.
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
