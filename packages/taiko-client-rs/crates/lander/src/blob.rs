//! V6 payload blobs in Unzen's blob encoding, through `protocol::shasta::BlobCoder`.
use alloy_eips::eip4844::BlobTransactionSidecar;
use alloy_primitives::B256;
/// Sidecar and immutable ordered commitments generated for one complete V6 payload.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct PreparedBlobs {
    /// Number of V6 payload bytes before field-element encoding.
    pub payload_bytes: usize,
    /// The blobs and their commitments; the transaction manager builds the network sidecar.
    pub sidecar: BlobTransactionSidecar,
    /// Transaction-order KZG versioned hashes.
    pub versioned_hashes: Vec<B256>,
}

use crate::{
    error::{LanderError, Result},
    types::Limits,
};
use alloy_eips::eip4844::BYTES_PER_BLOB;

/// Capacity of one blob in Unzen's blob encoding: 127 usable bytes per four field elements, minus
/// four header bytes.
pub const PAYLOAD_BYTES_PER_BLOB: usize = BYTES_PER_BLOB * 127 / 128 - 4;

/// The most blobs one landing carries; not an operator setting.
pub const MAX_LANDING_BLOBS: usize = 6;

/// Number of blobs needed for a payload; does not allocate or compute KZG proofs.
pub const fn required_blobs(payload_bytes: usize) -> usize {
    if payload_bytes == 0 { 0 } else { (payload_bytes - 1) / PAYLOAD_BYTES_PER_BLOB + 1 }
}

/// Build the sidecar of a selected V6 payload.
pub fn build(payload: &[u8], limits: &Limits) -> Result<PreparedBlobs> {
    use alloy_eips::eip4844::builder::SidecarBuilder;
    use protocol::shasta::BlobCoder;
    let limits = crate::codec::bounded_limits(limits)?;
    let count = required_blobs(payload.len());
    if count == 0 || count > limits.max_blobs || payload.len() > limits.max_payload_bytes {
        return Err(LanderError::Capacity(format!(
            "payload {} bytes needs {count} blobs; a landing carries at most {}",
            payload.len(),
            limits.max_blobs
        )));
    }
    let sidecar = SidecarBuilder::<BlobCoder>::from_slice(payload)
        .build_4844()
        .map_err(|e| LanderError::Encoding(format!("KZG sidecar: {e}")))?;
    if sidecar.blobs.len() != count {
        return Err(LanderError::Safety(
            "blob coder capacity disagrees with counted payload".into(),
        ));
    }
    let versioned_hashes = sidecar.versioned_hashes().collect();
    Ok(PreparedBlobs { payload_bytes: payload.len(), sidecar, versioned_hashes })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::test_utils::payload::payload_in;
    use alloy_eips::eip4844::env_settings::EnvKzgSettings;

    fn limits(blobs: usize) -> Limits {
        Limits {
            max_blocks: 20,
            max_blobs: blobs,
            max_payload_bytes: PAYLOAD_BYTES_PER_BLOB * blobs,
            max_message_bytes: PAYLOAD_BYTES_PER_BLOB * blobs,
            max_decompressed_bytes: PAYLOAD_BYTES_PER_BLOB * blobs,
        }
    }

    #[test]
    fn exact_blob_capacity_and_crossing_round_trip_without_truncation() {
        assert_eq!(PAYLOAD_BYTES_PER_BLOB, 130_044);
        for bytes in
            [1, PAYLOAD_BYTES_PER_BLOB, PAYLOAD_BYTES_PER_BLOB + 1, 2 * PAYLOAD_BYTES_PER_BLOB]
        {
            let payload = (0..bytes).map(|i| (i % 251) as u8).collect::<Vec<_>>();
            let prepared = build(&payload, &limits(2)).unwrap();
            assert_eq!(prepared.payload_bytes, bytes);
            assert_eq!(prepared.sidecar.blobs.len(), required_blobs(bytes));
            assert_eq!(payload_in(&prepared.sidecar.blobs), payload);
            prepared
                .sidecar
                .validate(&prepared.versioned_hashes, EnvKzgSettings::Default.get())
                .unwrap();
        }
    }

    #[test]
    fn rejects_empty_and_overlimit_payloads() {
        let over = |blobs: usize| vec![0; blobs * PAYLOAD_BYTES_PER_BLOB + 1];
        assert!(build(&[], &limits(2)).is_err());
        assert!(build(&over(1), &limits(1)).is_err());
        // The protocol's ceiling holds whatever the operator allows.
        assert!(build(&over(MAX_LANDING_BLOBS), &limits(MAX_LANDING_BLOBS + 1)).is_err());
    }
}
