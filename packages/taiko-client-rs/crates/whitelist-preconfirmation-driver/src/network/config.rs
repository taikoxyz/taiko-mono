//! Gossipsub configuration and message-ID helpers.
//!
//! Uses [`kona_gossip::default_config_builder`] for gossipsub parameters (mesh sizes,
//! heartbeat, duplicate cache, etc.) and overrides only the `message_id_fn` with
//! Taiko's topic-inclusive message ID function for Go client interop.

use libp2p::gossipsub;
use sha2::{Digest, Sha256};

use crate::{
    codec::bounded_decompress_snappy,
    error::{Result, WhitelistPreconfirmationDriverError},
};

/// Domain prefix used in message-ID hashing when snappy decompression succeeds.
const MESSAGE_ID_PREFIX_VALID_SNAPPY: [u8; 4] = [1, 0, 0, 0];

/// Domain prefix used in message-ID hashing when snappy decompression fails.
const MESSAGE_ID_PREFIX_INVALID_SNAPPY: [u8; 4] = [0, 0, 0, 0];

/// Build the gossipsub behaviour using kona's default config with Taiko's message-ID function.
///
/// Kona's [`kona_gossip::default_config_builder`] sets mesh params (D=8, Dlo=6, Dhi=12,
/// Dlazy=6), heartbeat (500ms), fanout TTL (60s), history (length=12, gossip=3),
/// flood_publish=false, floodsub support, max_transmit_size (10 MiB), duplicate_cache_time
/// (120s), and `ValidationMode::None` with `validate_messages`.
///
/// We override ONLY `message_id_fn` because kona's `compute_message_id` omits the topic from
/// the hash. Taiko's Go client includes the topic, so we must match that for interop:
/// `SHA-256(domain(4B) + topicLen(8B LE) + topic + data)[:20]`.
pub(crate) fn build_gossipsub() -> Result<gossipsub::Behaviour> {
    let config = kona_gossip::default_config_builder()
        .message_id_fn(taiko_message_id)
        .build()
        .map_err(WhitelistPreconfirmationDriverError::p2p)?;

    gossipsub::Behaviour::new(gossipsub::MessageAuthenticity::Anonymous, config)
        .map_err(WhitelistPreconfirmationDriverError::p2p)
}

/// Compute a gossipsub message ID that includes the topic in the hash.
///
/// Format: `SHA-256(domain(4B) + topicLen(8B LE) + topic + data)[:20]`
///
/// The domain prefix is `[1,0,0,0]` when snappy decompression succeeds or `[0,0,0,0]`
/// when it fails. This matches the Taiko Go client's message-ID computation.
pub(crate) fn taiko_message_id(message: &gossipsub::Message) -> gossipsub::MessageId {
    let (valid_snappy, data) = try_decompress_snappy(&message.data);

    let topic = message.topic.as_str().as_bytes();
    let topic_len = (topic.len() as u64).to_le_bytes();

    let prefix = if valid_snappy {
        MESSAGE_ID_PREFIX_VALID_SNAPPY
    } else {
        MESSAGE_ID_PREFIX_INVALID_SNAPPY
    };

    let mut hasher = Sha256::new();
    hasher.update(prefix);
    hasher.update(topic_len);
    hasher.update(topic);
    hasher.update(&data);

    let hash = hasher.finalize();
    gossipsub::MessageId::from(hash[..20].to_vec())
}

/// Try to decompress snappy data. Returns `(is_valid_snappy, data)`.
///
/// If decoding fails or the decompressed length exceeds the gossip limit, the
/// original compressed bytes are returned alongside `false`.
fn try_decompress_snappy(compressed: &[u8]) -> (bool, Vec<u8>) {
    match bounded_decompress_snappy(compressed) {
        Ok(data) => (true, data),
        Err(_) => (false, compressed.to_vec()),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Fixed IDs computed outside this crate from the layout of the Go client's `BuildMsgIdFn`.
    #[test]
    fn message_ids_match_the_go_client() {
        let raw = vec![1u8, 2, 3, 4, 5];
        let snappy = snap::raw::Encoder::new().compress_vec(&raw).expect("snappy compress");

        for (topic, data, expected) in [
            ("test-topic", &snappy, "a66ff727ef2c23d546a3fc38b96301d099acae2d"),
            ("test-topic", &raw, "346f9126250dae24ee4c326b3e09bf9ac79ae75e"),
            ("other-topic", &snappy, "40a3c6db6a9981e4d5d0125cb55beb3d71003a21"),
        ] {
            let message = gossipsub::Message {
                source: None,
                data: data.clone(),
                sequence_number: None,
                topic: gossipsub::TopicHash::from_raw(topic),
            };
            assert_eq!(taiko_message_id(&message).to_string(), expected, "{topic} {data:?}");
        }
    }
}
