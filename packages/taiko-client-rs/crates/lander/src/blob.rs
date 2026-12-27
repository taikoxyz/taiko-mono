//! V6 payload blobs in Unzen's blob encoding, through `protocol::shasta::BlobCoder`.

use alloy_eips::eip4844::{BYTES_PER_BLOB, BlobTransactionSidecar, builder::SidecarBuilder};
use alloy_primitives::B256;
use protocol::shasta::BlobCoder;

use crate::error::{LanderError, Result};

/// Capacity of one blob in Unzen's blob encoding: 127 usable bytes per four field elements, minus
/// four header bytes.
pub const PAYLOAD_BYTES_PER_BLOB: usize = BYTES_PER_BLOB * 127 / 128 - 4;

/// The most blobs one landing carries; not an operator setting.
pub const MAX_LANDING_BLOBS: usize = 6;

/// Sidecar and ordered commitments of one complete V6 payload.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct PreparedBlobs {
    /// Number of V6 payload bytes before field-element encoding.
    pub payload_bytes: usize,
    /// The blobs and their commitments; the transaction manager builds the network sidecar.
    pub sidecar: BlobTransactionSidecar,
    /// Transaction-order KZG versioned hashes.
    pub versioned_hashes: Vec<B256>,
}

/// Builds the sidecar of a payload of at most [`MAX_LANDING_BLOBS`] full blobs.
pub fn build(payload: &[u8]) -> Result<PreparedBlobs> {
    let sidecar = SidecarBuilder::<BlobCoder>::from_slice(payload)
        .build_4844()
        .map_err(|e| LanderError::Safety(format!("KZG sidecar: {e}")))?;
    let versioned_hashes = sidecar.versioned_hashes().collect();
    Ok(PreparedBlobs { payload_bytes: payload.len(), sidecar, versioned_hashes })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::test_utils::payload::payload_in;
    use alloy_eips::eip4844::env_settings::EnvKzgSettings;

    #[test]
    fn exact_blob_capacity_and_crossing_round_trip_without_truncation() {
        assert_eq!(PAYLOAD_BYTES_PER_BLOB, 130_044);
        for (bytes, blobs) in [
            (1, 1),
            (PAYLOAD_BYTES_PER_BLOB, 1),
            (PAYLOAD_BYTES_PER_BLOB + 1, 2),
            (2 * PAYLOAD_BYTES_PER_BLOB, 2),
        ] {
            let payload = (0..bytes).map(|i| (i % 251) as u8).collect::<Vec<_>>();
            let prepared = build(&payload).unwrap();
            assert_eq!(prepared.payload_bytes, bytes);
            assert_eq!(prepared.sidecar.blobs.len(), blobs);
            assert_eq!(payload_in(&prepared.sidecar.blobs), payload);
            prepared
                .sidecar
                .validate(&prepared.versioned_hashes, EnvKzgSettings::Default.get())
                .unwrap();
        }
    }
}
