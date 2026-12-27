//! abci's readers of the shared Etna vectors, and the keys and number words only etna-core reads.

use alloy_primitives::U256;

use crate::key::{ConsensusKey, KeyError};

#[allow(dead_code)]
#[path = "../../../abci/src/test_utils/vectors.rs"]
mod shared;
pub(crate) use shared::{at, b256_at, len_at, str_at, u64_at};

/// The 32-byte hex word at `pointer`, as a number.
pub(crate) fn word_at(pointer: &str) -> U256 {
    U256::from_be_bytes(b256_at(pointer).0)
}

/// The keys at `pointer`, each parsed or its error.
pub(crate) fn key_results_at(pointer: &str) -> Vec<Result<ConsensusKey, KeyError>> {
    (0..len_at(pointer))
        .map(|index| {
            let prefix = u8::try_from(u64_at(&format!("{pointer}/{index}/ck_prefix")))
                .unwrap_or_else(|e| panic!("Etna vector {pointer}/{index}/ck_prefix: {e}"));
            let x = b256_at(&format!("{pointer}/{index}/ck_x"));
            ConsensusKey::from_slice(&[&[prefix][..], x.as_slice()].concat())
        })
        .collect()
}

/// The keys at `pointer`, all valid.
pub(crate) fn keys_at(pointer: &str) -> Vec<ConsensusKey> {
    key_results_at(pointer)
        .into_iter()
        .enumerate()
        .map(|(index, key)| key.unwrap_or_else(|_| panic!("Etna vector {pointer}/{index}: no key")))
        .collect()
}
