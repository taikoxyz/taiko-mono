//! Turns verified Inbox witnesses into facts. No I/O.
//!
//! Neither verifier checks that the L1 header is canonical and final (`l1::source` does).

use alloy_primitives::{Address, B256, U256};

use crate::{
    envelope::AnchorWitness,
    l1::{
        header::RawL1Header,
        layout::{inbox, word_u48},
        mpt::{MptError, VerifiedStorage, verify_account_witness},
    },
    types::{AccountWitness, AnchorState, GenesisRecord, InboxFacts},
};
use etna_core::types::GenerationRecord;

/// Why an anchor or genesis witness was rejected.
#[derive(Debug, thiserror::Error, PartialEq, Eq)]
pub enum WitnessError {
    /// The witness proves an account other than the configured Inbox.
    #[error("witness proves {got}, expected the inbox at {expected}")]
    WrongContract {
        /// The configured Inbox address (chain constant).
        expected: Address,
        /// The address the witness proves.
        got: Address,
    },
    /// The account or storage proofs do not verify, or prove the wrong slot set.
    #[error(transparent)]
    Mpt(#[from] MptError),
    /// Genesis only: generation 0's record names no L1 block, so the start is not written.
    #[error("the Etna start is not written: generation 0's record names no L1 block")]
    StartNotWritten,
    /// A packed Inbox slot sets bits above its fields.
    #[error("inbox slot {slot} sets reserved bits")]
    ReservedBits {
        /// The plain Inbox slot number ([`inbox::slot`]).
        slot: u64,
    },
    /// Generation 0's generation record sets reserved bits or names no fallback key list.
    #[error("invalid generation-zero record")]
    InvalidGenerationRecord,
    /// Genesis only: S's landing record is not the start write's: its EL hash is zero, or its
    /// parent, generation or Comet hash is not S, 0 and 0.
    #[error("invalid landing record at the Etna start")]
    InvalidStartLanding,
    /// The generation's maximum anchor age is below the minimum. Only the generation
    /// being started has to meet this bound.
    #[error("maximum anchor age {0} s must be at least {min}", min = crate::MIN_MAX_ANCHOR_AGE)]
    InvalidMaxAnchorAge(u64),
}

/// Authenticates the fixed Inbox anchor slots under the anchor's L1 header and decodes its facts.
pub fn verify_anchor_witness(
    w: &AnchorWitness,
    inbox: Address,
) -> Result<AnchorState, WitnessError> {
    check_contract(&w.inbox, inbox)?;
    let header = &w.l1_header;
    let storage = verify_account_witness(header.state_root(), &w.inbox, &inbox::anchor_slots())?;
    let rules_schedule = inbox_word(&storage, inbox::RULES_SCHEDULE);
    if rules_schedule >> inbox::RulesSchedule::RESERVED_BIT != U256::ZERO {
        return Err(WitnessError::ReservedBits { slot: inbox::RULES_SCHEDULE });
    }
    let facts = InboxFacts {
        rules_schedule,
        recovery_generation: word_u48(inbox_word(&storage, inbox::RECOVERY_GENERATION), 0),
        last_checkpoint_height: word_u48(inbox_word(&storage, inbox::LAST_CHECKPOINT_HEIGHT), 0),
        last_checkpoint_hash: inbox_word(&storage, inbox::LAST_CHECKPOINT_HASH).into(),
        fallback_keys_hash: inbox_word(&storage, inbox::FALLBACK_KEYS_HASH).into(),
        min_total_stake: inbox_word(&storage, inbox::MIN_TOTAL_STAKE),
    };
    Ok(anchor_state(header, facts))
}

/// The anchor at `header` with the Inbox facts proven against its `stateRoot`.
pub(crate) fn anchor_state(header: &RawL1Header, inbox: InboxFacts) -> AnchorState {
    AnchorState {
        number: header.number(),
        hash: header.hash(),
        state_root: header.state_root(),
        timestamp: header.timestamp(),
        inbox,
    }
}

/// Verifies the genesis Inbox witness against the `L1_0` state root and returns the genesis
/// record, the genesis anchor's facts and generation 0's record.
///
/// S and `L1_0` are words 1 and 2 of generation 0's record, and the start's hash is the EL hash of
/// S's landing record. Slots 255 and 256 are not proven: the facts take the generation record's key
/// list hash and a minimum stake of 2^256 − 1 (no candidate usable). The record's maximum anchor
/// age is returned unchecked; only starting generation 0 checks its bounds, as this proof also
/// serves later recoveries.
pub fn verify_genesis_inbox(
    state_root: B256,
    w: &AccountWitness,
    inbox: Address,
) -> Result<(GenesisRecord, InboxFacts, GenerationRecord), WitnessError> {
    check_contract(w, inbox)?;
    let storage = verify_account_witness(
        state_root,
        w,
        &inbox::genesis_slots(claimed_start_height(w).unwrap_or_default()),
    )?;

    if inbox_word(&storage, inbox::RECOVERY_GENERATION) >> 48 != U256::ZERO {
        return Err(WitnessError::ReservedBits { slot: inbox::RECOVERY_GENERATION });
    }
    let generation_record = inbox::decode_generation_record(
        inbox::generation_slots(0).map(|slot| word(&storage, slot)),
    )
    .filter(|generation_record| !generation_record.fallback_keys_hash.is_zero())
    .ok_or(WitnessError::InvalidGenerationRecord)?;
    if generation_record.l1_number == 0 {
        return Err(WitnessError::StartNotWritten);
    }
    let start_height = generation_record.start_height;
    let start = inbox::LandingRecord::decode(
        inbox::landing_record_slots(start_height).map(|slot| word(&storage, slot)),
    )
    .filter(|record| record.valid_at(start_height, start_height))
    .ok_or(WitnessError::InvalidStartLanding)?;
    let genesis = GenesisRecord {
        config_hash: inbox_word(&storage, inbox::CONFIG_HASH).into(),
        genesis_height: start_height,
        l1_0: generation_record.l1_number,
        genesis_hash: start.el_hash,
    };

    let facts = InboxFacts {
        // Initialization writes the zero schedule; each block's own anchor proves the current one.
        rules_schedule: U256::ZERO,
        recovery_generation: word_u48(inbox_word(&storage, inbox::RECOVERY_GENERATION), 0),
        last_checkpoint_height: genesis.genesis_height,
        last_checkpoint_hash: genesis.genesis_hash,
        fallback_keys_hash: generation_record.fallback_keys_hash,
        min_total_stake: U256::MAX,
    };
    Ok((genesis, facts, generation_record))
}

/// The start height S that `w` claims in generation 0's record, which locates S's landing record.
/// Only verifying `w` against [`inbox::genesis_slots`] authenticates it.
pub fn claimed_start_height(w: &AccountWitness) -> Option<u64> {
    let slot = inbox::generation_slots(0)[0];
    w.storage.iter().find(|proof| proof.slot == slot).map(|proof| word_u48(proof.value, 0))
}

/// Rejects a witness that proves an account other than the configured Inbox.
pub(crate) fn check_contract(w: &AccountWitness, inbox: Address) -> Result<(), WitnessError> {
    if w.address != inbox {
        return Err(WitnessError::WrongContract { expected: inbox, got: w.address });
    }
    Ok(())
}

/// The proven word at `slot`; panics if `slot` was not in the verified set.
fn word(storage: &VerifiedStorage, slot: B256) -> U256 {
    storage.get(slot).expect("slot belongs to the verified slot set")
}

/// The proven word at the plain Inbox slot `n` ([`inbox::slot`]); panics like [`word`].
fn inbox_word(storage: &VerifiedStorage, n: u64) -> U256 {
    word(storage, inbox::slot(n))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::test_utils::{
        AccountSpec, InboxStorage, SAMPLE_MAX_ANCHOR_AGE, TestState, anchor_witness,
        anchor_witness_in, edit_l1_header, filler_accounts, genesis_inbox_witness, l1_header,
        sample_genesis_record, vectors,
    };
    use alloy_primitives::{address, keccak256};

    const INBOX: Address = address!("00000000000000000000000000000000e7a10001");
    const OTHER: Address = address!("00000000000000000000000000000000e7a10002");

    /// Every anchor field distinct and at its full width.
    fn live_storage() -> InboxStorage {
        InboxStorage {
            recovery_generation: ((1u64 << 48) - 1) - 1,
            last_checkpoint_height: 0x4567_89ab_cdef,
            last_checkpoint_hash: B256::repeat_byte(0xc4),
            last_checkpoint_comet_hash: B256::ZERO,
            genesis: Some(sample_genesis_record()),
            generation_keys_hash: B256::repeat_byte(0xe0),
            generation_max_anchor_age: SAMPLE_MAX_ANCHOR_AGE,
            fallback_keys_hash: B256::repeat_byte(0xe1),
            min_total_stake: U256::from(0xe2),
        }
    }

    fn generation_keys_hash() -> B256 {
        B256::repeat_byte(0xc0)
    }

    fn live_state_with(words: &[(u64, U256)]) -> TestState {
        let mut account = crate::test_utils::inbox_account(INBOX, &live_storage());
        account.4.extend(words.iter().map(|&(n, word)| (inbox::slot(n), word)));
        let mut accounts = filler_accounts();
        accounts.push(account);
        TestState::new(accounts)
    }

    fn live_witness_with(words: &[(u64, U256)]) -> AnchorWitness {
        anchor_witness_in(&live_state_with(words), INBOX, l1_header(9, 99))
    }

    #[test]
    fn anchor_slots_are_in_the_fixed_order() {
        let fixed: Vec<B256> =
            vectors::u64s_at("/layout/inbox/anchor_slots").into_iter().map(inbox::slot).collect();
        assert_eq!(inbox::anchor_slots(), fixed);
        assert_eq!(
            (inbox::FALLBACK_KEYS_HASH, inbox::MIN_TOTAL_STAKE),
            (255, 256),
            "the anchor-side names of slots 255 and 256"
        );

        let state = live_state_with(&[]);
        let witness = anchor_witness_in(&state, INBOX, l1_header(9, 99));
        verify_anchor_witness(&witness, INBOX).unwrap();
        for (a, b) in [(1, 2), (3, 4)] {
            let mut order = fixed.clone();
            order.swap(a, b);
            let reordered = AnchorWitness {
                l1_header: witness.l1_header.clone(),
                inbox: state.witness(INBOX, &order),
            };
            assert_eq!(
                verify_anchor_witness(&reordered, INBOX),
                Err(WitnessError::Mpt(MptError::SlotSet { expected: fixed.clone(), got: order }))
            );
        }
    }

    #[test]
    fn fallback_keys_hash_is_a_full_word() {
        for hash in [
            B256::repeat_byte(0xff),
            B256::from(U256::from(1) << 255),
            B256::from(U256::from(1)),
            B256::ZERO,
        ] {
            let witness = live_witness_with(&[(inbox::FALLBACK_KEYS_HASH, hash.into())]);
            let facts = verify_anchor_witness(&witness, INBOX).unwrap().inbox;
            assert_eq!(facts.fallback_keys_hash, hash);
        }
    }

    #[test]
    fn witnesses_decode_the_shared_inbox_packing() {
        let slot =
            |name: &str| inbox::slot(vectors::u64_at(&format!("/layout/inbox/slots/{name}")));
        let packed = |name: &str, fields: &[(&str, u64)]| {
            let fields: Vec<(&str, U256)> =
                fields.iter().map(|(field, value)| (*field, U256::from(*value))).collect();
            (slot(name), vectors::pack(&format!("/layout/inbox/packing/{name}"), &fields))
        };
        let word = |name: &str, byte: u8| (slot(name), U256::from_be_bytes([byte; 32]));
        let max48 = (1u64 << 48) - 1;
        let start = 5;
        let mut words = vec![
            (slot("recovery_generation"), U256::from((1u64 << 48) - 2)),
            (slot("last_checkpoint_height"), U256::from(0x4567_89ab_cdefu64)),
            word("last_checkpoint_hash", 0xc4),
            packed(
                "rules_schedule",
                &[
                    ("active_rules", 7),
                    ("next_rules", 8),
                    ("rules_time", max48),
                    ("stop_time", max48),
                ],
            ),
            word("config_hash", 0xa3),
            (slot("min_total_stake"), U256::from((1u64 << 48) - 5)),
            word("fallback_keys_hash", 0xa4),
        ];
        words.extend(inbox::landing_record_slots(start).into_iter().zip([
            vectors::pack(
                "/layout/inbox/packing/landing_word1",
                &[("parent_height", U256::from(start)), ("generation", U256::ZERO)],
            ),
            U256::from_be_bytes([0xa1; 32]),
            U256::ZERO,
        ]));
        words.extend(inbox::generation_slots(0).into_iter().zip([
            U256::from(start),
            U256::from(max48 - 2),
            U256::from(1),
            U256::from_be_bytes([0xa5; 32]),
            U256::from(max48),
        ]));
        let mut accounts = filler_accounts();
        accounts.push((INBOX, 1, U256::ZERO, keccak256(b"etna inbox code"), words));
        let state = TestState::new(accounts);

        let genesis_witness = state.witness(INBOX, &inbox::genesis_slots(start));
        let (genesis, _, generation_record) =
            verify_genesis_inbox(state.state_root(), &genesis_witness, INBOX).unwrap();
        assert_eq!(
            genesis,
            GenesisRecord {
                config_hash: B256::repeat_byte(0xa3),
                genesis_height: start,
                l1_0: ((1u64 << 48) - 1) - 2,
                genesis_hash: B256::repeat_byte(0xa1),
            }
        );
        assert_eq!(generation_record.fallback_keys_hash, B256::repeat_byte(0xa5));
        assert_eq!(generation_record.max_anchor_age, max48);

        let anchor = anchor_witness_in(&state, INBOX, l1_header(4_242, 1_760_000_123));
        assert_eq!(
            verify_anchor_witness(&anchor, INBOX).unwrap().inbox,
            InboxFacts {
                rules_schedule: U256::from(7) |
                    (U256::from(8) << 48) |
                    (U256::from(max48) << 96) |
                    (U256::from(max48) << 144),
                recovery_generation: ((1u64 << 48) - 1) - 1,
                last_checkpoint_height: 0x4567_89ab_cdef,
                last_checkpoint_hash: B256::repeat_byte(0xc4),
                fallback_keys_hash: B256::repeat_byte(0xa4),
                min_total_stake: U256::from((1u64 << 48) - 5),
            }
        );
    }

    #[test]
    fn anchor_decodes_every_field() {
        let min_total_stake = U256::from_be_bytes([0x9e; 32]);
        let state = live_state_with(&[
            (inbox::FALLBACK_KEYS_HASH, U256::from_be_bytes([0xfa; 32])),
            (inbox::MIN_TOTAL_STAKE, min_total_stake),
        ]);
        let w = anchor_witness_in(&state, INBOX, l1_header(4_242, 1_760_000_123));
        let anchor = verify_anchor_witness(&w, INBOX).unwrap();

        assert_eq!(anchor.number, 4_242);
        assert_eq!(anchor.timestamp, 1_760_000_123);
        assert_eq!(anchor.state_root, state.state_root());
        assert_eq!(
            anchor.inbox,
            InboxFacts {
                rules_schedule: alloy_primitives::U256::ZERO,
                recovery_generation: ((1u64 << 48) - 1) - 1,
                last_checkpoint_height: 0x4567_89ab_cdef,
                last_checkpoint_hash: B256::repeat_byte(0xc4),
                fallback_keys_hash: B256::repeat_byte(0xfa),
                min_total_stake,
            }
        );
    }

    #[test]
    fn anchor_hash_is_the_l1_header_hash() {
        let (w, _) = anchor_witness(INBOX, &live_storage(), l1_header(9, 99));
        let anchor = verify_anchor_witness(&w, INBOX).unwrap();
        assert_eq!(anchor.hash, w.l1_header.hash());
        assert_eq!(anchor.hash, keccak256(w.l1_header.raw()));
    }

    #[test]
    fn anchor_proves_only_the_fixed_slots() {
        let (w, _) = anchor_witness(INBOX, &live_storage(), l1_header(9, 99));
        assert_eq!(
            w.inbox.storage.iter().map(|proof| proof.slot).collect::<Vec<_>>(),
            inbox::anchor_slots()
        );
        verify_anchor_witness(&w, INBOX).unwrap();
    }

    #[test]
    fn anchor_ignores_bits_above_packed_fields() {
        // Other variables packed into the same slots must not leak into the facts.
        let dirty = |n: u64, low: U256, width: usize| {
            (inbox::slot(n), ((U256::MAX >> width) << width) | low)
        };
        let mut accounts: Vec<AccountSpec> = filler_accounts();
        accounts.push((
            INBOX,
            1,
            U256::ZERO,
            keccak256(b"code"),
            vec![
                dirty(inbox::RECOVERY_GENERATION, U256::from(5u64), 64),
                dirty(inbox::LAST_CHECKPOINT_HEIGHT, U256::from(77u64), 64),
            ],
        ));
        let state = TestState::new(accounts);
        let w = anchor_witness_in(&state, INBOX, l1_header(1, 1));
        let facts = verify_anchor_witness(&w, INBOX).unwrap().inbox;
        assert_eq!(facts.recovery_generation, 5);
        assert_eq!(facts.last_checkpoint_height, 77);
        assert_eq!(facts.last_checkpoint_hash, B256::ZERO);
    }

    /// Rules schedule bits above the stop time are reserved, so an anchor setting them fails.
    #[test]
    fn anchor_rejects_reserved_rules_schedule_bits_above_stop_time() {
        for (word, accepted) in [
            (U256::from((1u64 << 48) - 1) << 144, true),
            (U256::from(1) << 192, false),
            (U256::from(6) << 192, false),
            (U256::from(1) << 255, false),
        ] {
            let w = live_witness_with(&[(inbox::RULES_SCHEDULE, word)]);
            match verify_anchor_witness(&w, INBOX) {
                Ok(anchor) => {
                    assert!(accepted, "{word:#x} sets a reserved bit");
                    assert_eq!(anchor.inbox.rules_schedule, word);
                }
                Err(error) => {
                    assert!(!accepted, "{word:#x}: {error}");
                    assert_eq!(error, WitnessError::ReservedBits { slot: inbox::RULES_SCHEDULE });
                }
            }
        }
    }

    #[test]
    fn anchor_rejects_another_contract() {
        let (w, _) = anchor_witness(INBOX, &live_storage(), l1_header(9, 99));
        let err = verify_anchor_witness(&w, OTHER).unwrap_err();
        assert_eq!(err, WitnessError::WrongContract { expected: OTHER, got: INBOX });
    }

    #[test]
    fn anchor_rejects_a_tampered_header_state_root() {
        let (mut w, _) = anchor_witness(INBOX, &live_storage(), l1_header(9, 99));
        w.l1_header = edit_l1_header(&w.l1_header, |h| h.state_root = B256::repeat_byte(0x01));
        let err = verify_anchor_witness(&w, INBOX).unwrap_err();
        assert!(matches!(err, WitnessError::Mpt(MptError::Account(_))), "{err:?}");
    }

    #[test]
    fn anchor_rejects_a_tampered_storage_value() {
        let (mut w, _) = anchor_witness(INBOX, &live_storage(), l1_header(9, 99));
        w.inbox.storage[2].value += U256::from(1u64);
        let err = verify_anchor_witness(&w, INBOX).unwrap_err();
        assert!(matches!(err, WitnessError::Mpt(MptError::Storage { .. })), "{err:?}");
    }

    #[test]
    fn genesis_decodes_the_record_and_facts() {
        let genesis = GenesisRecord {
            config_hash: B256::repeat_byte(0xb1),
            genesis_height: 0,
            l1_0: 0x0304_0506_0708,
            genesis_hash: B256::repeat_byte(0xa1),
        };
        let max_anchor_age = (1u64 << 48) - 1;
        let storage = InboxStorage {
            recovery_generation: 6,
            // Unproven by the genesis witness: slots 253/254 and 255/256.
            last_checkpoint_height: 1,
            last_checkpoint_hash: B256::repeat_byte(0x01),
            fallback_keys_hash: B256::repeat_byte(0x77),
            min_total_stake: U256::from(5),
            generation_max_anchor_age: max_anchor_age,
            ..InboxStorage::genesis(genesis.clone(), generation_keys_hash())
        };
        let (w, state) = genesis_inbox_witness(INBOX, &storage);
        let (decoded, facts, generation_record) =
            verify_genesis_inbox(state.state_root(), &w, INBOX).unwrap();

        assert_eq!(decoded, genesis);
        assert_eq!(
            facts,
            InboxFacts {
                rules_schedule: alloy_primitives::U256::ZERO,
                recovery_generation: 6,
                last_checkpoint_height: genesis.genesis_height,
                last_checkpoint_hash: genesis.genesis_hash,
                fallback_keys_hash: generation_keys_hash(),
                min_total_stake: U256::MAX,
            }
        );
        assert_eq!(
            generation_record,
            GenerationRecord {
                start_height: 0,
                l1_number: genesis.l1_0,
                l1_timestamp: 1_760_000_000 + 12 * genesis.l1_0,
                fallback_keys_hash: generation_keys_hash(),
                max_anchor_age,
            }
        );
    }

    /// The genesis witness of `storage` with `edit` applied to its words.
    fn edited_genesis(
        storage: &InboxStorage,
        edit: impl FnOnce(&mut Vec<(B256, U256)>),
    ) -> Result<(GenesisRecord, InboxFacts, GenerationRecord), WitnessError> {
        let mut words = storage.slots();
        edit(&mut words);
        let mut accounts = filler_accounts();
        accounts.push((INBOX, 1, U256::ZERO, keccak256(b"etna inbox code"), words));
        let state = TestState::new(accounts);
        let start = storage.genesis.as_ref().map_or(0, |a| a.genesis_height);
        let w = state.witness(INBOX, &inbox::genesis_slots(start));
        verify_genesis_inbox(state.state_root(), &w, INBOX)
    }

    /// S's landing record must be the start write: parent S, generation 0, Comet hash 0, a
    /// nonzero EL hash and no reserved bit set.
    #[test]
    fn genesis_requires_the_start_write_at_s() {
        let mut genesis = sample_genesis_record();
        genesis.genesis_height = 3;
        let storage = InboxStorage::genesis(genesis, generation_keys_hash());
        let start = inbox::landing_record_slots(3);
        let set = |slot: B256, value: U256| {
            move |words: &mut Vec<(B256, U256)>| {
                words.iter_mut().find(|(s, _)| *s == slot).unwrap().1 = value;
            }
        };
        assert!(edited_genesis(&storage, |_| {}).is_ok());
        for (name, slot, value) in [
            ("parent", start[0], U256::from(2)),
            ("generation", start[0], U256::from(3) | (U256::from(1) << 48)),
            ("reserved bit 96", start[0], U256::from(3) | (U256::from(1) << 96)),
            ("reserved bit 255", start[0], U256::from(3) | (U256::from(1) << 255)),
            ("zero EL hash", start[1], U256::ZERO),
            ("nonzero Comet hash", start[2], U256::from(1)),
        ] {
            assert_eq!(
                edited_genesis(&storage, set(slot, value)),
                Err(WitnessError::InvalidStartLanding),
                "{name}"
            );
        }
    }

    #[test]
    fn genesis_reads_l1_0_at_its_full_width() {
        let l1_0 = (1u64 << 48) - 1;
        let genesis = GenesisRecord { l1_0, ..sample_genesis_record() };
        let storage = InboxStorage::genesis(genesis, generation_keys_hash());
        let (decoded, _, _) = edited_genesis(&storage, |words| {
            words.push((inbox::generation_slots(0)[2], U256::from(99)));
        })
        .unwrap();
        assert_eq!(decoded.l1_0, l1_0);
    }

    #[test]
    fn genesis_rejects_bits_above_the_generation() {
        let storage = InboxStorage::genesis(sample_genesis_record(), generation_keys_hash());
        let key = inbox::slot(inbox::RECOVERY_GENERATION);
        assert_eq!(
            edited_genesis(&storage, |words| {
                words.iter_mut().find(|(s, _)| *s == key).unwrap().1 |= U256::from(1) << 48;
            }),
            Err(WitnessError::ReservedBits { slot: inbox::RECOVERY_GENERATION })
        );
    }

    /// A nonzero S (a switching network) is accepted, but a generation 0 start that names a height
    /// without the start write is not.
    #[test]
    fn genesis_rejects_a_generation_zero_start_without_its_start_write() {
        let mut genesis = sample_genesis_record();
        genesis.genesis_height = 1;
        let storage = InboxStorage::genesis(genesis, generation_keys_hash());
        let (w, state) = genesis_inbox_witness(INBOX, &storage);
        let (verified, _, _) = verify_genesis_inbox(state.state_root(), &w, INBOX).unwrap();
        assert_eq!(verified.genesis_height, 1);
        for start in [0u64, 2] {
            let mut words = storage.slots();
            words.iter_mut().find(|(s, _)| *s == inbox::generation_slots(0)[0]).unwrap().1 =
                U256::from(start);
            let mut accounts = filler_accounts();
            accounts.push((INBOX, 1, U256::ZERO, keccak256(b"etna inbox code"), words));
            let state = TestState::new(accounts);
            let w = state.witness(INBOX, &inbox::genesis_slots(start));
            assert_eq!(
                verify_genesis_inbox(state.state_root(), &w, INBOX),
                Err(WitnessError::InvalidStartLanding),
                "generation-zero start {start}"
            );
        }
    }

    #[test]
    fn genesis_rejects_another_contract() {
        let storage = InboxStorage::genesis(sample_genesis_record(), generation_keys_hash());
        let (w, state) = genesis_inbox_witness(INBOX, &storage);
        let err = verify_genesis_inbox(state.state_root(), &w, OTHER).unwrap_err();
        assert_eq!(err, WitnessError::WrongContract { expected: OTHER, got: INBOX });
    }

    #[test]
    fn genesis_rejects_a_wrong_state_root() {
        let storage = InboxStorage::genesis(sample_genesis_record(), generation_keys_hash());
        let (w, _) = genesis_inbox_witness(INBOX, &storage);
        let err = verify_genesis_inbox(B256::repeat_byte(0x01), &w, INBOX).unwrap_err();
        assert!(matches!(err, WitnessError::Mpt(MptError::Account(_))), "{err:?}");
    }

    #[test]
    fn genesis_rejects_an_anchor_slot_set() {
        let storage = InboxStorage::genesis(sample_genesis_record(), generation_keys_hash());
        let (w, state) = anchor_witness(INBOX, &storage, l1_header(9, 99));
        let err = verify_genesis_inbox(state.state_root(), &w.inbox, INBOX).unwrap_err();
        assert!(matches!(err, WitnessError::Mpt(MptError::SlotSet { .. })), "{err:?}");
    }

    #[test]
    fn genesis_rejects_an_unwritten_start() {
        let genesis = GenesisRecord { l1_0: 0, ..sample_genesis_record() };
        let storage = InboxStorage::genesis(genesis, generation_keys_hash());
        let (w, state) = genesis_inbox_witness(INBOX, &storage);
        let err = verify_genesis_inbox(state.state_root(), &w, INBOX).unwrap_err();
        assert_eq!(err, WitnessError::StartNotWritten);
    }

    #[test]
    fn genesis_rejects_a_zero_genesis_hash() {
        let genesis = GenesisRecord { genesis_hash: B256::ZERO, ..sample_genesis_record() };
        let storage = InboxStorage::genesis(genesis, generation_keys_hash());
        let (w, state) = genesis_inbox_witness(INBOX, &storage);
        let err = verify_genesis_inbox(state.state_root(), &w, INBOX).unwrap_err();
        assert_eq!(err, WitnessError::InvalidStartLanding);
    }

    #[test]
    fn genesis_rejects_a_generation_record_without_a_fallback_keys_hash() {
        let storage = InboxStorage::genesis(sample_genesis_record(), B256::ZERO);
        let (w, state) = genesis_inbox_witness(INBOX, &storage);
        assert_eq!(
            verify_genesis_inbox(state.state_root(), &w, INBOX),
            Err(WitnessError::InvalidGenerationRecord)
        );
        let storage = InboxStorage::genesis(sample_genesis_record(), generation_keys_hash());
        assert_eq!(
            edited_genesis(&storage, |words| {
                words.push((inbox::generation_slots(0)[0], U256::from(1) << 48));
            }),
            Err(WitnessError::InvalidGenerationRecord)
        );
    }

    #[test]
    fn genesis_returns_the_generation_max_anchor_age_without_checking_its_bounds() {
        for max_anchor_age in [0, 1151, 1152, 7200, (1u64 << 48) - 1] {
            let storage = InboxStorage {
                generation_max_anchor_age: max_anchor_age,
                ..InboxStorage::genesis(sample_genesis_record(), generation_keys_hash())
            };
            let (w, state) = genesis_inbox_witness(INBOX, &storage);
            let (decoded, _, generation_record) =
                verify_genesis_inbox(state.state_root(), &w, INBOX).unwrap();
            assert_eq!(decoded, sample_genesis_record());
            assert_eq!(generation_record.max_anchor_age, max_anchor_age);
        }
    }

    #[test]
    fn genesis_rejects_bits_above_the_max_anchor_age() {
        let storage = InboxStorage::genesis(sample_genesis_record(), generation_keys_hash());
        let target = inbox::generation_slots(0)[4];
        assert_eq!(
            edited_genesis(&storage, |words| {
                words.iter_mut().find(|(s, _)| *s == target).unwrap().1 |= U256::from(1) << 48;
            }),
            Err(WitnessError::InvalidGenerationRecord)
        );
    }

    #[test]
    fn genesis_rejects_an_uninitialized_record() {
        let storage = InboxStorage {
            genesis: None,
            ..InboxStorage::genesis(sample_genesis_record(), generation_keys_hash())
        };
        let (w, state) = genesis_inbox_witness(INBOX, &storage);
        let err = verify_genesis_inbox(state.state_root(), &w, INBOX).unwrap_err();
        assert_eq!(err, WitnessError::InvalidGenerationRecord);
    }
}
