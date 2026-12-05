//! Property tests of the decoders a proposer controls and of their encoders.
//!
//! Decoding never panics, and every accepted input is canonical: two encodings of one value
//! would let one block travel under several CometBFT transaction hashes.

use std::fmt::Debug;

use alloy_rlp::{Decodable, Encodable};
use proptest::prelude::*;

/// The block envelope and `single_envelope`.
mod envelope;
/// Canonical forced transactions and the forced inclusion witness.
mod forced;
/// The raw L1 header.
mod l1_header;
/// Byte-level and RLP-aware mutations of valid encodings.
mod mutate;
/// Generators of the values the properties encode and decode.
mod strategies;

/// Decodes a `T` from the front of `bytes` and checks the consumed bytes are canonical.
fn assert_canonical<T>(bytes: &[u8]) -> Result<(), TestCaseError>
where
    T: Encodable + Decodable + Debug,
{
    let mut rest = bytes;
    if let Ok(value) = T::decode(&mut rest) {
        let consumed = &bytes[..bytes.len() - rest.len()];
        let reencoded = alloy_rlp::encode(&value);
        prop_assert_eq!(reencoded.as_slice(), consumed, "decoded {:?}", value);
    }
    Ok(())
}
