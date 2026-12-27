//! abci's readers of the shared Etna vectors, and the types only the lander reads.

use alloy_primitives::{Address, Bytes, U256};

#[allow(dead_code)]
#[path = "../../../abci/src/test_utils/vectors.rs"]
mod shared;
pub(crate) use shared::{b256_at, b256s_at, len_at, str_at, u64_at};

/// The decimal integer at `pointer`.
pub(crate) fn u256_at(pointer: &str) -> U256 {
    U256::from_str_radix(str_at(pointer), 10)
        .unwrap_or_else(|e| panic!("Etna vector {pointer}: {e}"))
}

/// The address at `pointer`.
pub(crate) fn address_at(pointer: &str) -> Address {
    str_at(pointer).parse().unwrap_or_else(|e| panic!("Etna vector {pointer}: {e}"))
}

/// The hex byte string at `pointer`.
pub(crate) fn bytes_at(pointer: &str) -> Bytes {
    str_at(pointer).parse().unwrap_or_else(|e| panic!("Etna vector {pointer}: {e}"))
}
