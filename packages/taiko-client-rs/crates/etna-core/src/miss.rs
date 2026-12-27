//! The `missBitmap` of a block: the seats of the parent's signers its LastCommit marks absent or
//! nil, from their key-to-seat words in the parent's post-state.

use crate::staking::decode_seat;
use alloc::vec::Vec;
use alloy_primitives::{Address, U256};

/// The `signers` whose LastCommit entry (`committed[i]` for `signers[i]`) is not a commit;
/// `None` when the lengths differ.
pub fn missing_addresses(signers: &[Address], committed: &[bool]) -> Option<Vec<Address>> {
    (signers.len() == committed.len()).then(|| {
        signers
            .iter()
            .zip(committed)
            .filter_map(|(address, &committed)| (!committed).then_some(*address))
            .collect()
    })
}

/// The `missBitmap` of `missing`; a word naming no seat sets no bit. `seat_word` is called only
/// for `missing`.
pub fn miss_bitmap(missing: &[Address], mut seat_word: impl FnMut(Address) -> U256) -> u128 {
    missing
        .iter()
        .filter_map(|&address| decode_seat(seat_word(address)))
        // `decode_seat` names only seats below 128, each a bit of the u128.
        .fold(0, |bitmap, seat| bitmap | (1u128 << seat))
}

#[cfg(test)]
mod tests {
    use super::*;
    use alloy_primitives::B128;
    use serde::Deserialize;
    use std::collections::BTreeMap;

    fn addr(n: u8) -> Address {
        Address::with_last_byte(n)
    }

    /// Flags: 2 commit, 1 absent, 3 nil. A generation's first block's bitmap is 0.
    #[test]
    fn shared_vectors_give_their_bitmaps() {
        use crate::test_utils::vectors::{at, b256_at, len_at, str_at};
        for index in 0..len_at("/miss_bitmap/cases") {
            let path = |field: &str| format!("/miss_bitmap/cases/{index}/{field}");
            let name = str_at(&path("name"));
            let expected: u128 = str_at(&path("miss_bitmap")).parse().unwrap();
            if at(&path("first_block_of_generation")).as_bool().unwrap() {
                continue;
            }
            let mut signers = Vec::new();
            let mut committed = Vec::new();
            let mut words = BTreeMap::new();
            for validator in 0..len_at(&path("validators")) {
                let field = |name: &str| format!("{}/{validator}/{name}", path("validators"));
                let address: Address = str_at(&field("ck_addr")).parse().unwrap();
                signers.push(address);
                committed.push(str_at(&field("block_id_flag")) == "2");
                words.insert(address, U256::from_be_bytes(b256_at(&field("key_seat_word")).0));
            }
            let missing = missing_addresses(&signers, &committed).unwrap();
            assert_eq!(miss_bitmap(&missing, |address| words[&address]), expected, "{name}");
        }
    }

    /// The flags go through the native commit decoder that authenticates a LastCommit. It refuses
    /// a commit with an unknown flag (0) as a whole; that slot counts as missing here.
    #[test]
    fn conformance_vectors_give_their_bitmaps() {
        use crate::{
            comet::native::{CommitSig, RawCommitSig},
            test_utils::conformance::{MISS_BITMAP, cases},
        };
        #[derive(Deserialize)]
        struct Case {
            validators: Vec<(Address, i32, U256)>,
            expect: Expect,
        }
        #[derive(Deserialize)]
        #[serde(rename_all = "camelCase")]
        struct Expect {
            miss_bitmap: B128,
        }
        for (id, Case { validators, expect }) in cases::<Case>(MISS_BITMAP, "vectors") {
            let mut signers = Vec::new();
            let mut committed = Vec::new();
            let mut words = BTreeMap::new();
            for (address, flag, word) in validators {
                let slot = CommitSig::try_from(match flag {
                    1 => CommitSig::BlockIdFlagAbsent.into(),
                    _ => RawCommitSig {
                        block_id_flag: flag,
                        validator_address: address.to_vec(),
                        timestamp: Some(Default::default()),
                        signature: vec![0; 65],
                    },
                });
                assert_eq!(slot.is_err(), flag == 0, "{id}: {slot:?}");
                signers.push(address);
                committed.push(matches!(slot, Ok(CommitSig::BlockIdFlagCommit { .. })));
                words.insert(address, word);
            }
            let missing = missing_addresses(&signers, &committed).expect("one flag per signer");
            let bitmap = miss_bitmap(&missing, |address| words[&address]);
            assert_eq!(B128::from(bitmap), expect.miss_bitmap, "{id}");
        }
    }

    #[test]
    fn length_mismatch_is_none() {
        let signers = [addr(1), addr(2)];
        assert_eq!(missing_addresses(&signers, &[false]), None);
        assert_eq!(missing_addresses(&signers, &[false, true, true]), None);
        assert_eq!(missing_addresses(&[], &[false]), None);
        assert_eq!(missing_addresses(&signers, &[]), None);
    }
}
