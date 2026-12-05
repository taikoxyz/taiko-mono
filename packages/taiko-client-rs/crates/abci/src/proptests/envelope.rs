//! The block envelope: `0x06 || rlp([block, anchor, forced])`, the one transaction of every
//! CometBFT block, chosen by the proposer.

use alloy_primitives::Bytes;
use alloy_rlp::{Decodable, Encodable};
use proptest::{collection::vec, prelude::*};

use super::{
    mutate::{mutate, mutation},
    strategies::{bytes, envelope, envelope_shaped_bytes, rlp_item},
};
use crate::envelope::{ENVELOPE_VERSION, EnvelopeError, EtnaEnvelope, single_envelope};

/// Decodes `bytes` as an envelope, alone and as a block's only transaction, and checks that an
/// accepted input is canonical.
fn assert_canonical_envelope(bytes: &[u8]) -> Result<(), TestCaseError> {
    let decoded = EtnaEnvelope::decode(bytes);
    prop_assert_eq!(&single_envelope(&[Bytes::copy_from_slice(bytes)]), &decoded);
    if let Ok(envelope) = &decoded {
        let reencoded = envelope.encode();
        prop_assert_eq!(reencoded.as_ref(), bytes);
    }
    let body = bytes.get(1..).unwrap_or_default();
    let mut rest = body;
    if let Ok(envelope) = <EtnaEnvelope as Decodable>::decode(&mut rest) {
        let consumed = &body[..body.len() - rest.len()];
        let reencoded = alloy_rlp::encode(&envelope);
        prop_assert_eq!(reencoded.as_slice(), consumed);
    }
    Ok(())
}

/// Arbitrary bytes, with or without the version byte, or an envelope-shaped body.
fn arbitrary_envelope_bytes() -> impl Strategy<Value = Vec<u8>> {
    prop_oneof![
        vec(any::<u8>(), 0..=600),
        vec(any::<u8>(), 0..=600).prop_map(|bytes| [vec![ENVELOPE_VERSION], bytes].concat()),
        rlp_item(4).prop_map(|item| [vec![ENVELOPE_VERSION], item].concat()),
        envelope_shaped_bytes(),
    ]
}

proptest! {
    #![proptest_config(ProptestConfig { cases: 1024, ..ProptestConfig::default() })]

    #[test]
    fn envelope_round_trips_through_its_encoding(envelope in envelope()) {
        let encoded = envelope.encode();
        prop_assert_eq!(encoded[0], ENVELOPE_VERSION);
        prop_assert_eq!(encoded.len(), 1 + Encodable::length(&envelope));
        prop_assert_eq!(EtnaEnvelope::decode(&encoded), Ok(envelope.clone()));
        prop_assert_eq!(single_envelope(std::slice::from_ref(&encoded)), Ok(envelope.clone()));
        prop_assert_eq!(alloy_rlp::decode_exact::<EtnaEnvelope>(&encoded[1..]), Ok(envelope));
    }

    #[test]
    fn single_envelope_requires_exactly_one_transaction(txs in vec(bytes(32), 0..=4)) {
        match txs.as_slice() {
            [tx] => prop_assert_eq!(single_envelope(&txs), EtnaEnvelope::decode(tx)),
            _ => prop_assert_eq!(single_envelope(&txs), Err(EnvelopeError::TxCount(txs.len()))),
        }
    }
}

proptest! {
    #![proptest_config(ProptestConfig { cases: 4096, ..ProptestConfig::default() })]

    #[test]
    fn decoding_a_mutated_envelope_accepts_only_canonical_bytes(
        envelope in envelope(),
        mutations in vec(mutation(), 1..=4),
    ) {
        let encoded = envelope.encode();
        let mutated = mutate(&encoded, &mutations, 1);
        assert_canonical_envelope(&mutated)?;
        if mutated == encoded.as_ref() {
            prop_assert_eq!(EtnaEnvelope::decode(&mutated), Ok(envelope));
        }
    }
}

proptest! {
    #![proptest_config(ProptestConfig { cases: 8192, ..ProptestConfig::default() })]

    #[test]
    fn decoding_arbitrary_bytes_accepts_only_canonical_envelopes(
        bytes in arbitrary_envelope_bytes(),
    ) {
        assert_canonical_envelope(&bytes)?;
    }
}
