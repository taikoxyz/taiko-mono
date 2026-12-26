//! The block header's `extraData`.
//!
//! Decoders return fields verbatim; callers compare them with what the block must carry. The
//! 13-byte prefix is kept by every ruleset and decodes before the ruleset is known; the rest is
//! ruleset 0's.

use crate::params::UINT48_MAX;

/// The length of an Etna `extraData` in bytes under ruleset 0: `1 + 6 + 6 + 16`.
pub const EXTRA_DATA_LEN: usize = 29;

/// The length of the deployment-core prefix of every Etna `extraData`: `1 + 6 + 6`.
pub const EXTRA_DATA_PREFIX_LEN: usize = 13;

/// The base-fee sharing percentage every Etna block carries in `extraData[0]`.
pub const BASEFEE_SHARING_PCTG: u8 = 100;

/// The fields of an Etna `extraData`.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct ExtraData {
    /// `extraData[0]`, the base-fee sharing percentage.
    pub basefee_sharing_pctg: u8,
    /// The recovery generation, a `uint48`.
    pub generation: u64,
    /// The anchor L1 block number, a `uint48`.
    pub anchor: u64,
    /// Seats missing from the block's LastCommit; bit `s` is seat `s`.
    pub miss_bitmap: u128,
}

/// The prefix fields every ruleset keeps; they select the anchor and thus the ruleset.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct ExtraDataPrefix {
    /// `extraData[0]`, the base-fee sharing percentage.
    pub basefee_sharing_pctg: u8,
    /// The recovery generation, a `uint48`.
    pub generation: u64,
    /// The anchor L1 block number, a `uint48`.
    pub anchor: u64,
}

impl ExtraDataPrefix {
    /// The prefix fields of `bytes`; bytes after the prefix are not read.
    pub fn decode(bytes: &[u8]) -> Result<Self, ExtraDataError> {
        let prefix: &[u8; EXTRA_DATA_PREFIX_LEN] = bytes
            .get(..EXTRA_DATA_PREFIX_LEN)
            .and_then(|prefix| prefix.try_into().ok())
            .ok_or(ExtraDataError::PrefixLength(bytes.len()))?;
        let mut generation = [0u8; 8];
        generation[2..].copy_from_slice(&prefix[1..7]);
        let mut anchor = [0u8; 8];
        anchor[2..].copy_from_slice(&prefix[7..13]);
        Ok(Self {
            basefee_sharing_pctg: prefix[0],
            generation: u64::from_be_bytes(generation),
            anchor: u64::from_be_bytes(anchor),
        })
    }
}

/// Why an `extraData` could not be encoded or decoded.
#[derive(Clone, Copy, Debug, PartialEq, Eq, thiserror::Error)]
pub enum ExtraDataError {
    /// The bytes are not [`EXTRA_DATA_LEN`] long; their length.
    #[error("extraData is {0} bytes, not {EXTRA_DATA_LEN}")]
    Length(usize),
    /// The bytes are shorter than [`EXTRA_DATA_PREFIX_LEN`]; their length.
    #[error("extraData is {0} bytes, shorter than its {EXTRA_DATA_PREFIX_LEN}-byte prefix")]
    PrefixLength(usize),
    /// A `uint48` field holds a larger value.
    #[error("extraData {field} {value} exceeds uint48")]
    Overflow {
        /// The field, `generation` or `anchor`.
        field: &'static str,
        /// The value that does not fit.
        value: u64,
    },
}

impl ExtraData {
    /// The 29 bytes of these fields, refused when `generation` or `anchor` exceeds `uint48`.
    pub fn encode(&self) -> Result<[u8; EXTRA_DATA_LEN], ExtraDataError> {
        let mut bytes = [0u8; EXTRA_DATA_LEN];
        bytes[0] = self.basefee_sharing_pctg;
        bytes[1..7].copy_from_slice(&uint48_be("generation", self.generation)?);
        bytes[7..13].copy_from_slice(&uint48_be("anchor", self.anchor)?);
        bytes[13..].copy_from_slice(&self.miss_bitmap.to_be_bytes());
        Ok(bytes)
    }

    /// The fields of `bytes` under ruleset 0, which must be [`EXTRA_DATA_LEN`] bytes long.
    pub fn decode(bytes: &[u8]) -> Result<Self, ExtraDataError> {
        let bytes: &[u8; EXTRA_DATA_LEN] =
            bytes.try_into().map_err(|_| ExtraDataError::Length(bytes.len()))?;
        let ExtraDataPrefix { basefee_sharing_pctg, generation, anchor } =
            ExtraDataPrefix::decode(bytes)?;
        let mut miss_bitmap = [0u8; 16];
        miss_bitmap.copy_from_slice(&bytes[EXTRA_DATA_PREFIX_LEN..]);
        Ok(Self {
            basefee_sharing_pctg,
            generation,
            anchor,
            miss_bitmap: u128::from_be_bytes(miss_bitmap),
        })
    }
}

/// `value` as a 6-byte big-endian `uint48`, naming `field` when it does not fit.
fn uint48_be(field: &'static str, value: u64) -> Result<[u8; 6], ExtraDataError> {
    if value > UINT48_MAX {
        return Err(ExtraDataError::Overflow { field, value });
    }
    let mut bytes = [0u8; 6];
    bytes.copy_from_slice(&value.to_be_bytes()[2..]);
    Ok(bytes)
}

#[cfg(test)]
mod tests {
    use super::*;
    use alloy_primitives::{B128, Bytes, hex};
    use serde::Deserialize;

    fn extra(generation: u64, anchor: u64, miss_bitmap: u128) -> ExtraData {
        ExtraData { basefee_sharing_pctg: BASEFEE_SHARING_PCTG, generation, anchor, miss_bitmap }
    }

    #[test]
    fn zero_fields_encode_as_0x64_and_28_zero_bytes() {
        let bytes = extra(0, 0, 0).encode().unwrap();
        assert_eq!(bytes.len(), EXTRA_DATA_LEN);
        assert_eq!(bytes[0], 0x64);
        assert_eq!(bytes[1..], [0u8; 28]);
        assert_eq!(ExtraData::decode(&bytes), Ok(extra(0, 0, 0)));
    }

    #[test]
    fn vector_with_high_and_low_bitmap_bits() {
        let data = extra(1, 258, (1 << 127) + 1);
        let bytes = data.encode().unwrap();
        assert_eq!(
            bytes.as_slice(),
            hex::decode(crate::test_utils::vectors::str_at("/extra_data/1/extra_data")).unwrap()
        );
        assert_eq!(ExtraData::decode(&bytes), Ok(data));
    }

    #[test]
    fn shared_vectors_encode_and_decode() {
        use crate::test_utils::vectors::{len_at, str_at, u64_at};
        for index in 0..len_at("/extra_data") {
            let path = |field: &str| format!("/extra_data/{index}/{field}");
            let data = extra(
                u64_at(&path("generation")),
                u64_at(&path("anchor_number")),
                str_at(&path("miss_bitmap")).parse().unwrap(),
            );
            let bytes = hex::decode(str_at(&path("extra_data"))).unwrap();
            assert_eq!(data.encode().unwrap().as_slice(), bytes, "extraData {index}");
            assert_eq!(ExtraData::decode(&bytes), Ok(data), "extraData {index}");
        }
    }

    /// `decode` returns the first byte verbatim, so its callers refuse a value other than 100.
    #[test]
    fn conformance_vectors_encode_and_decode() {
        use crate::test_utils::conformance::{EXTRA_DATA, cases};
        #[derive(Deserialize)]
        #[serde(rename_all = "camelCase")]
        struct Case {
            extra_data: Bytes,
            expect: Expect,
        }
        #[derive(Deserialize)]
        #[serde(rename_all = "camelCase")]
        struct Expect {
            valid: bool,
            reasons: Vec<String>,
            generation: Option<u64>,
            anchor_number: Option<u64>,
            miss_bitmap: Option<B128>,
            missed_seats: Option<Vec<u32>>,
        }
        for (id, Case { extra_data, expect }) in cases::<Case>(EXTRA_DATA, "vectors") {
            let decoded = ExtraData::decode(&extra_data);
            let wrong_length = expect.reasons.iter().any(|reason| reason == "length");
            assert_eq!(decoded.is_err(), wrong_length, "{id}: {decoded:?}");
            let accepted =
                decoded.ok().filter(|data| data.basefee_sharing_pctg == BASEFEE_SHARING_PCTG);
            assert_eq!(accepted.is_some(), expect.valid, "{id}: {decoded:?}");
            let Some(data) = accepted else { continue };
            assert_eq!(Some(data.generation), expect.generation, "{id}");
            assert_eq!(Some(data.anchor), expect.anchor_number, "{id}");
            assert_eq!(Some(data.miss_bitmap), expect.miss_bitmap.map(Into::into), "{id}");
            let missed = (0..128).filter(|seat| data.miss_bitmap >> seat & 1 == 1).collect();
            assert_eq!(Some(missed), expect.missed_seats, "{id}");
            assert_eq!(data.encode().map(Bytes::from), Ok(extra_data), "{id}");
        }
    }

    #[test]
    fn prefix_decodes_the_first_13_bytes_of_any_longer_extra_data() {
        let data = extra(7, 258, u128::MAX);
        let bytes = data.encode().unwrap();
        let prefix = ExtraDataPrefix { basefee_sharing_pctg: 0x64, generation: 7, anchor: 258 };
        assert_eq!(ExtraDataPrefix::decode(&bytes), Ok(prefix));
        for len in [13, 14, 28, 30, 64] {
            let mut other = bytes.to_vec();
            other.resize(len, 0xee);
            assert_eq!(ExtraDataPrefix::decode(&other), Ok(prefix), "{len} bytes");
            if len != EXTRA_DATA_LEN {
                assert_eq!(ExtraData::decode(&other), Err(ExtraDataError::Length(len)));
            }
        }
        for len in [0, 1, 12] {
            assert_eq!(
                ExtraDataPrefix::decode(&bytes[..len]),
                Err(ExtraDataError::PrefixLength(len))
            );
        }
    }

    #[test]
    fn seat_zero_is_the_low_bit_of_the_last_byte() {
        let bytes = extra(0, 0, 5).encode().unwrap();
        assert_eq!(bytes[28], 0x05);
        assert_eq!(bytes[13..28], [0u8; 15]);
        assert_eq!(ExtraData::decode(&bytes).unwrap().miss_bitmap, 5);
    }

    #[test]
    fn seat_127_is_the_high_bit_of_byte_13() {
        let bytes = extra(0, 0, 1 << 127).encode().unwrap();
        assert_eq!(bytes[13], 0x80);
        assert_eq!(bytes[14..], [0u8; 15]);
        assert_eq!(ExtraData::decode(&bytes).unwrap().miss_bitmap, 1 << 127);
    }

    #[test]
    fn decode_rejects_13_and_30_bytes() {
        let bytes = extra(1, 258, 7).encode().unwrap();
        assert_eq!(ExtraData::decode(&bytes[..13]), Err(ExtraDataError::Length(13)));
        let mut longer = bytes.to_vec();
        longer.push(0);
        assert_eq!(ExtraData::decode(&longer), Err(ExtraDataError::Length(30)));
        assert_eq!(ExtraData::decode(&[]), Err(ExtraDataError::Length(0)));
    }

    #[test]
    fn decode_returns_the_first_byte_verbatim() {
        let mut bytes = extra(3, 9, 1).encode().unwrap();
        bytes[0] = 0x65;
        let decoded = ExtraData::decode(&bytes).unwrap();
        assert_eq!(decoded, ExtraData { basefee_sharing_pctg: 0x65, ..extra(3, 9, 1) });
        assert_ne!(decoded, extra(3, 9, 1));
        assert_eq!(decoded.encode().unwrap(), bytes);
    }

    #[test]
    fn uint48_overflow_is_refused() {
        assert_eq!(
            extra(1 << 48, 0, 0).encode(),
            Err(ExtraDataError::Overflow { field: "generation", value: 1 << 48 })
        );
        assert_eq!(
            extra(0, 1 << 48, 0).encode(),
            Err(ExtraDataError::Overflow { field: "anchor", value: 1 << 48 })
        );
        let max = (1 << 48) - 1;
        let bytes = extra(max, max, u128::MAX).encode().unwrap();
        assert_eq!(bytes[1..13], [0xff; 12]);
        assert_eq!(ExtraData::decode(&bytes), Ok(extra(max, max, u128::MAX)));
    }
}
