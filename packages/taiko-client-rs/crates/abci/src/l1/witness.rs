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
    types::{AccountWitness, AnchorState, InboxFacts},
};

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
    /// A packed Inbox slot sets bits above its fields.
    #[error("inbox slot {slot} sets reserved bits")]
    ReservedBits {
        /// The plain Inbox slot number ([`inbox::slot`]).
        slot: u64,
    },
    /// A generation record sets reserved bits or names no fallback key list.
    #[error("invalid generation record")]
    InvalidGenerationRecord,
    /// A generation start's landing record is not valid, or not an older generation's.
    #[error("invalid landing record at the generation's start")]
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
        InboxStorage, SAMPLE_MAX_ANCHOR_AGE, TestState, anchor_witness, anchor_witness_in,
        edit_l1_header, filler_accounts, l1_header, sample_genesis_record, vectors,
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
        let fixed = inbox::anchor_slots();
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
        let words = vec![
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
            word("min_total_stake", 0x9e),
            word("fallback_keys_hash", 0xa4),
        ];
        let mut accounts = filler_accounts();
        accounts.push((INBOX, 1, U256::ZERO, keccak256(b"etna inbox code"), words));
        let state = TestState::new(accounts);

        let anchor = anchor_witness_in(&state, INBOX, l1_header(4_242, 1_760_000_123));
        assert_eq!(
            verify_anchor_witness(&anchor, INBOX).unwrap(),
            AnchorState {
                number: 4_242,
                hash: keccak256(anchor.l1_header.raw()),
                state_root: state.state_root(),
                timestamp: 1_760_000_123,
                inbox: InboxFacts {
                    rules_schedule: U256::from(7) |
                        (U256::from(8) << 48) |
                        (U256::from(max48) << 96) |
                        (U256::from(max48) << 144),
                    recovery_generation: ((1u64 << 48) - 1) - 1,
                    last_checkpoint_height: 0x4567_89ab_cdef,
                    last_checkpoint_hash: B256::repeat_byte(0xc4),
                    fallback_keys_hash: B256::repeat_byte(0xa4),
                    min_total_stake: U256::from_be_bytes([0x9e; 32]),
                },
            }
        );
    }

    /// A proposer can prove any word under a header it made up, so high bits must not panic.
    #[test]
    fn anchor_ignores_bits_above_packed_fields() {
        let dirty = |low: u64| (U256::MAX << 48) | U256::from(low);
        let w = live_witness_with(&[
            (inbox::RECOVERY_GENERATION, dirty(5)),
            (inbox::LAST_CHECKPOINT_HEIGHT, dirty(77)),
        ]);
        let facts = verify_anchor_witness(&w, INBOX).unwrap().inbox;
        assert_eq!((facts.recovery_generation, facts.last_checkpoint_height), (5, 77));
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
}
