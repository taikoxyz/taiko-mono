//! V6 payload blobs in Unzen's blob encoding, through `protocol::shasta::BlobCoder`.
use alloy_eips::eip7594::BlobTransactionSidecarVariant;
use alloy_primitives::B256;
/// Sidecar and immutable ordered commitments generated for one complete V6 payload.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct PreparedBlobs {
    /// Number of V6 payload bytes before field-element encoding.
    pub payload_bytes: usize,
    /// Explicit target-fork sidecar representation.
    pub sidecar: BlobTransactionSidecarVariant,
    /// Transaction-order KZG versioned hashes.
    pub versioned_hashes: Vec<B256>,
}

use crate::{
    error::{LanderError, Result},
    types::{Limits, SidecarMode},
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

/// Build and verify the sidecar of a selected V6 payload; a failed KZG check is a safety error.
pub fn build(payload: &[u8], limits: &Limits, mode: SidecarMode) -> Result<PreparedBlobs> {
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
    let builder = SidecarBuilder::<BlobCoder>::from_slice(payload);
    let sidecar = match mode {
        SidecarMode::Eip4844 => BlobTransactionSidecarVariant::Eip4844(
            builder.build_4844().map_err(|e| LanderError::Encoding(format!("KZG sidecar: {e}")))?,
        ),
        SidecarMode::Eip7594 => BlobTransactionSidecarVariant::Eip7594(
            builder
                .build_7594()
                .map_err(|e| LanderError::Encoding(format!("KZG cell sidecar: {e}")))?,
        ),
    };
    if sidecar.blobs().len() != count {
        return Err(LanderError::Safety(
            "blob coder capacity disagrees with counted payload".into(),
        ));
    }
    let versioned_hashes = sidecar.versioned_hashes().collect();
    let prepared = PreparedBlobs { payload_bytes: payload.len(), sidecar, versioned_hashes };
    // The hashes enter the statement only once the sidecar verifies.
    verify(&prepared).map_err(|error| LanderError::Safety(format!("built blob {error}")))?;
    Ok(prepared)
}

#[cfg(test)]
thread_local! {
    /// KZG sidecar checks [`verify`] ran on this thread; KZG never runs in `spawn_blocking`.
    static KZG_VERIFICATIONS: std::cell::Cell<usize> = const { std::cell::Cell::new(0) };
}

/// Number of KZG sidecar checks run so far on the calling thread.
#[cfg(test)]
pub(crate) fn kzg_verifications() -> usize {
    KZG_VERIFICATIONS.with(std::cell::Cell::get)
}

/// Verify that the sidecar binds its blobs to the ordered versioned hashes. The lander's only
/// KZG sidecar check.
pub fn verify(blobs: &PreparedBlobs) -> Result<()> {
    #[cfg(test)]
    KZG_VERIFICATIONS.with(|count| count.set(count.get() + 1));
    blobs
        .sidecar
        .validate(
            &blobs.versioned_hashes,
            alloy_eips::eip4844::env_settings::EnvKzgSettings::Default.get(),
        )
        .map_err(|e| LanderError::Safety(format!("sidecar fails KZG verification: {e}")))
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
            let prepared = build(&payload, &limits(2), SidecarMode::Eip4844).unwrap();
            assert_eq!(prepared.payload_bytes, bytes);
            assert_eq!(prepared.sidecar.blobs().len(), required_blobs(bytes));
            assert_eq!(payload_in(prepared.sidecar.blobs()), payload);
            prepared
                .sidecar
                .validate(&prepared.versioned_hashes, EnvKzgSettings::Default.get())
                .unwrap();
        }
    }

    #[test]
    fn sidecar_modes_bind_identical_blobs_and_ordered_hashes() {
        let payload = vec![0x5a; PAYLOAD_BYTES_PER_BLOB + 1];
        let old = build(&payload, &limits(2), SidecarMode::Eip4844).unwrap();
        let new = build(&payload, &limits(2), SidecarMode::Eip7594).unwrap();
        assert!(old.sidecar.is_eip4844());
        assert!(new.sidecar.is_eip7594());
        assert_eq!(old.sidecar.blobs(), new.sidecar.blobs());
        assert_eq!(old.versioned_hashes, new.versioned_hashes);
        new.sidecar.validate(&new.versioned_hashes, EnvKzgSettings::Default.get()).unwrap();
        let mut reversed = old.versioned_hashes.clone();
        reversed.reverse();
        assert_ne!(
            crate::statement::packed_hash(&reversed),
            crate::statement::packed_hash(&old.versioned_hashes)
        );
        let mut corrupted = old.sidecar.clone();
        if let BlobTransactionSidecarVariant::Eip4844(sidecar) = &mut corrupted {
            sidecar.blobs[0][100] ^= 1;
        }
        assert!(corrupted.validate(&old.versioned_hashes, EnvKzgSettings::Default.get()).is_err());
    }

    #[test]
    fn rejects_empty_and_overlimit_payloads() {
        let over = |blobs: usize| vec![0; blobs * PAYLOAD_BYTES_PER_BLOB + 1];
        assert!(build(&[], &limits(2), SidecarMode::Eip4844).is_err());
        assert!(build(&over(1), &limits(1), SidecarMode::Eip4844).is_err());
        // The protocol's ceiling holds whatever the operator allows.
        assert!(
            build(&over(MAX_LANDING_BLOBS), &limits(MAX_LANDING_BLOBS + 1), SidecarMode::Eip4844)
                .is_err()
        );
    }
}
