//! The V6 payload codec, `0x06 || zlib(rlp([ExecutionBlock, ...]))`.

use abci::EtnaEnvelope;
use proptest::{collection::vec, prelude::*};

use super::strategies::{bytes, envelope_with};
use crate::{
    blob::{MAX_LANDING_BLOBS, PAYLOAD_BYTES_PER_BLOB},
    codec,
    config::COMET_BLOCK_MAX_BYTES,
    test_utils::{consensus, payload::published},
    types::{CertifiedBlock, Limits},
};

/// Limits every generated payload fits: up to eight blocks of CometBFT-sized messages in a
/// landing's six blobs.
fn limits() -> Limits {
    Limits {
        max_blocks: 8,
        max_blobs: MAX_LANDING_BLOBS,
        max_payload_bytes: MAX_LANDING_BLOBS * PAYLOAD_BYTES_PER_BLOB,
        max_message_bytes: COMET_BLOCK_MAX_BYTES,
        max_decompressed_bytes: 1 << 24,
    }
}

/// A signed chain of consecutive blocks from height 1, one per envelope.
fn chain(envelopes: Vec<EtnaEnvelope>) -> Vec<CertifiedBlock> {
    let (_, committee, keys) = consensus::committee(&[1]);
    let mut blocks: Vec<CertifiedBlock> = Vec::new();
    for (height, mut envelope) in (1..).zip(envelopes) {
        envelope.block.header.number = height;
        if let Some(previous) = blocks.last() {
            envelope.block.header.parent_hash =
                EtnaEnvelope::decode(&previous.block.data[0]).unwrap().block.header.hash_slow();
        }
        blocks.push(consensus::pair_with_envelope(envelope, &committee, &keys, blocks.last()));
    }
    blocks
}

proptest! {
    #![proptest_config(ProptestConfig { cases: 128, ..ProptestConfig::default() })]

    /// A signed chain of one to four blocks round-trips through the codec.
    #[test]
    fn payload_publishes_the_execution_blocks_of_a_chain(
        envelopes in vec(envelope_with(vec(bytes(300), 0..=3)), 1..=4),
    ) {
        let blocks = chain(envelopes);
        let payload = codec::encode(&blocks, &limits())?;
        prop_assert_eq!(published(&payload), consensus::executions(&blocks));
    }
}
