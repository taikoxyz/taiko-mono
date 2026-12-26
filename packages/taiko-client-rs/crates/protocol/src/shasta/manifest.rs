//! Manifest types for encoding block proposals and metadata.

use std::{convert::TryFrom, io::Write};

use alloy::primitives::{Address, U256};
use alloy_consensus::{TxEip4844Variant, TxEnvelope, TxLegacy, transaction::RlpEcdsaDecodableTx};
use alloy_rlp::{self, Decodable, Encodable, Header, RlpDecodable, RlpEncodable};
use flate2::{Compression, Decompress, FlushDecompress, Status, write::ZlibEncoder};
use serde::{Deserialize, Serialize};

use crate::shasta::{
    constants::{DERIVATION_SOURCE_MAX_BLOCKS, SHASTA_PAYLOAD_VERSION},
    error::{ProtocolError, Result},
};
use tracing::warn;

/// Manifest of a single block proposal, matching `LibManifest.ProtocolBlockManifest`.
#[derive(Debug, Clone, Serialize, Deserialize, Default, RlpEncodable)]
#[serde(rename_all = "camelCase")]
pub struct BlockManifest {
    /// The timestamp of the block.
    pub timestamp: u64,
    /// The block coinbase.
    pub coinbase: Address,
    /// The anchor block number used for derivation.
    pub anchor_block_number: u64,
    /// The block gas limit.
    pub gas_limit: u64,
    /// Transactions that make up the block.
    #[serde(default)]
    pub transactions: Vec<TxEnvelope>,
}

impl Decodable for BlockManifest {
    /// Decode each transaction within its own RLP frame, matching Go's transaction decoder.
    fn decode(buf: &mut &[u8]) -> alloy_rlp::Result<Self> {
        let mut fields = Header::decode_bytes(buf, true)?;
        let block = Self {
            timestamp: u64::decode(&mut fields)?,
            coinbase: Address::decode(&mut fields)?,
            anchor_block_number: u64::decode(&mut fields)?,
            gas_limit: u64::decode(&mut fields)?,
            transactions: decode_manifest_transactions(&mut fields)?,
        };
        if !fields.is_empty() {
            return Err(alloy_rlp::Error::UnexpectedLength);
        }
        Ok(block)
    }
}

/// Accept legacy lists or RLP strings containing exactly one supported typed transaction.
/// Bounding Alloy's decoder to the declared frame prevents it from reading into the next
/// transaction; checking the remainder also rejects strings containing multiple transactions.
fn decode_manifest_transactions(buf: &mut &[u8]) -> alloy_rlp::Result<Vec<TxEnvelope>> {
    let mut list = Header::decode_bytes(buf, true)?;
    let mut transactions = Vec::new();
    while !list.is_empty() {
        let mut payload = list;
        let header = Header::decode(&mut payload)?;
        if !header.list &&
            (header.payload_length < 2 ||
                !matches!(payload[..header.payload_length].first(), Some(1..=4)))
        {
            return Err(alloy_rlp::Error::Custom("invalid manifest transaction envelope"));
        }
        let frame_len = list.len() - payload.len() + header.payload_length;
        let (mut frame, rest) = list.split_at(frame_len);
        // Go interprets a list only as Legacy. The generic envelope fallback may
        // try typed variants after a failed Legacy decode has advanced the cursor.
        let transaction = if header.list {
            TxEnvelope::Legacy(TxLegacy::rlp_decode_signed(&mut frame)?)
        } else {
            TxEnvelope::decode(&mut frame)?
        };
        transactions.push(transaction);
        if !frame.is_empty() {
            return Err(alloy_rlp::Error::UnexpectedLength);
        }
        list = rest;
    }
    Ok(transactions)
}

/// Manifest for a derivation source, matching `LibManifest.DerivationSourceManifest`.
#[derive(Debug, Clone, Serialize, Deserialize, RlpEncodable, RlpDecodable)]
#[serde(rename_all = "camelCase")]
pub struct DerivationSourceManifest {
    /// Blocks included in this source.
    pub blocks: Vec<BlockManifest>,
}

impl Default for DerivationSourceManifest {
    fn default() -> Self {
        Self { blocks: vec![BlockManifest::default()] }
    }
}

impl DerivationSourceManifest {
    /// Encode and compress the derivation source manifest following the Shasta protocol payload
    /// format. Ref: https://github.com/taikoxyz/taiko-mono/blob/main/packages/protocol/docs/Derivation.md
    pub fn encode_and_compress(&self) -> Result<Vec<u8>> {
        encode_manifest_payload(self)
    }

    /// Decompress and decode a derivation source manifest from the Shasta protocol payload bytes.
    /// Ref: https://github.com/taikoxyz/taiko-mono/blob/main/packages/protocol/docs/Derivation.md
    pub fn decompress_and_decode(bytes: &[u8], offset: usize) -> Result<Self> {
        Self::decompress_and_decode_with_max_blocks(bytes, offset, DERIVATION_SOURCE_MAX_BLOCKS)
    }

    /// Decompress and decode a derivation source manifest with a caller-selected block limit.
    pub fn decompress_and_decode_with_max_blocks(
        bytes: &[u8],
        offset: usize,
        max_blocks: usize,
    ) -> Result<Self> {
        let decoded = match decode_manifest_payload(bytes, offset) {
            Ok(d) => d,
            Err(err) => {
                warn!(?err, "failed to decode manifest payload; returning default manifest");
                return Ok(DerivationSourceManifest::default());
            }
        };

        // Decode with `decode_exact`, which rejects any bytes left after the RLP structure instead
        // of silently ignoring them. A lenient decode would let a proposer append junk to an
        // otherwise valid manifest and still have the crafted blocks derived; such trailing data
        // must instead degrade the source to the default payload.
        let manifest = match alloy_rlp::decode_exact::<DerivationSourceManifest>(&decoded) {
            Ok(m) => m,
            Err(err) => {
                warn!(?err, "failed to decode derivation manifest RLP; returning default manifest");
                return Ok(DerivationSourceManifest::default());
            }
        };

        if !manifest_transactions_are_engine_encodable(&manifest) {
            warn!("manifest contains a blob sidecar wrapper; returning default manifest");
            return Ok(DerivationSourceManifest::default());
        }

        if manifest.blocks.len() > max_blocks {
            warn!(
                blocks = manifest.blocks.len(),
                max = max_blocks,
                "manifest contains too many blocks; returning default manifest"
            );
            return Ok(DerivationSourceManifest::default());
        }

        Ok(manifest)
    }
}

/// Reject network-only wrappers before constructing an execution transaction list.
/// The engine decodes bare EIP-4844 transactions, whereas the manifest envelope also accepts
/// sidecars. Passing a wrapper through would make the engine discard the entire list.
fn manifest_transactions_are_engine_encodable(manifest: &DerivationSourceManifest) -> bool {
    manifest.blocks.iter().flat_map(|block| &block.transactions).all(|tx| {
        !matches!(
            tx,
            TxEnvelope::Eip4844(signed)
                if matches!(signed.tx(), TxEip4844Variant::TxEip4844WithSidecar(_))
        )
    })
}

/// Encode a manifest into the Shasta protocol payload format.
fn encode_manifest_payload<T>(manifest: &T) -> Result<Vec<u8>>
where
    T: Encodable,
{
    let rlp_encoded = alloy_rlp::encode(manifest);

    let mut encoder = ZlibEncoder::new(Vec::new(), Compression::default());
    encoder
        .write_all(&rlp_encoded)
        .map_err(|e| ProtocolError::Compression(format!("failed to compress manifest: {e}")))?;
    let compressed = encoder
        .finish()
        .map_err(|e| ProtocolError::Compression(format!("failed to compress manifest: {e}")))?;

    let mut output = Vec::with_capacity(64 + compressed.len());

    let mut version_bytes = [0u8; 32];
    version_bytes[31] = SHASTA_PAYLOAD_VERSION;
    output.extend_from_slice(&version_bytes);

    let len_bytes = U256::from(compressed.len()).to_be_bytes::<32>();
    output.extend_from_slice(&len_bytes);
    output.extend_from_slice(&compressed);

    Ok(output)
}

/// Return the least significant 64 bits of a 32-byte big-endian word.
fn low_u64_from_word(word: &[u8]) -> u64 {
    let mut low = [0u8; 8];
    low.copy_from_slice(&word[24..32]);
    u64::from_be_bytes(low)
}

/// Decode a manifest from the Shasta protocol payload format.
fn decode_manifest_payload(bytes: &[u8], offset: usize) -> Result<Vec<u8>> {
    if bytes.len() < offset + 64 {
        return Err(ProtocolError::InvalidPayload(format!(
            "payload too short for header: expected at least {} bytes, got {}",
            offset + 64,
            bytes.len()
        )));
    }

    let version_raw = U256::from_be_slice(&bytes[offset..offset + 32]);
    let version_u64 = u64::try_from(version_raw).map_err(|_| {
        ProtocolError::InvalidPayload(format!("version field exceeds u64 range: {version_raw}"))
    })?;
    let version = version_u64 as u32;
    if version != SHASTA_PAYLOAD_VERSION as u32 {
        return Err(ProtocolError::InvalidPayload(format!(
            "unsupported payload version: expected {SHASTA_PAYLOAD_VERSION}, got {version}"
        )));
    }

    let size_u64 = low_u64_from_word(&bytes[offset + 32..offset + 64]);
    let size = usize::try_from(size_u64).map_err(|_| {
        ProtocolError::InvalidPayload(format!("size field exceeds usize range: {size_u64}"))
    })?;

    // Bound the compressed slice `[start, start + size)` with subtraction so a hostile `size`
    // (attacker-controlled up to `u64::MAX` in a forced-inclusion blob) cannot overflow the
    // `start + size` addition and panic. The header check above guarantees `start <= bytes.len()`,
    // so `bytes.len() - start` never underflows, and `size <= remaining` keeps `start + size`
    // within bounds. Mirrors the Go reference `DerivationSourceFetcher.manifestFromBlobBytes`.
    let start = offset + 64;
    let remaining = bytes.len() - start;
    if remaining < size {
        return Err(ProtocolError::InvalidPayload(format!(
            "payload too short for compressed data: need {size} bytes after offset {start}, got {remaining}"
        )));
    }

    let compressed = &bytes[start..start + size];
    decompress_manifest_zlib(compressed, &mut [0u8; 8192])
}

/// Decompress the first complete zlib stream, validating its checksum.
/// Exhausted input is not completion: a truncated stream may have emitted an entire manifest.
/// Bytes after the first completed stream are ignored, matching the Go source decoder.
fn decompress_manifest_zlib(compressed: &[u8], chunk: &mut [u8]) -> Result<Vec<u8>> {
    debug_assert!(!chunk.is_empty());
    let mut dictionary_set = false;
    let mut decoder = Decompress::new(true);
    let mut decoded = Vec::new();

    loop {
        let input_before = decoder.total_in();
        let output_before = decoder.total_out();
        let status = match decoder.decompress(
            &compressed[input_before as usize..],
            chunk,
            FlushDecompress::None,
        ) {
            Ok(status) => status,
            Err(err) if !dictionary_set && err.needs_dictionary() == Some(1) => {
                // Go's NewReader uses a nil dictionary, whose Adler-32 is 1. C zlib
                // requests that dictionary explicitly even when no history is needed.
                decoder.set_dictionary(&[]).map_err(|err| {
                    ProtocolError::Compression(format!("failed to set empty dictionary: {err}"))
                })?;
                dictionary_set = true;
                continue;
            }
            Err(err) => {
                return Err(ProtocolError::Compression(format!(
                    "failed to decompress zlib data: {err}"
                )));
            }
        };
        let produced = (decoder.total_out() - output_before) as usize;
        decoded.extend_from_slice(&chunk[..produced]);

        if status == Status::StreamEnd {
            return Ok(decoded);
        }
        if decoder.total_in() == input_before && produced == 0 {
            return Err(ProtocolError::Compression("incomplete zlib stream".to_string()));
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn manifest_with_gas_limit(gas_limit: u64) -> DerivationSourceManifest {
        DerivationSourceManifest { blocks: vec![BlockManifest { gas_limit, ..Default::default() }] }
    }

    fn assert_decoded_gas_limit(payload: &[u8], expected_gas_limit: u64) {
        let decoded = DerivationSourceManifest::decompress_and_decode(payload, 0)
            .expect("manifest decoding should not return a hard error");
        assert_eq!(decoded.blocks.len(), 1);
        assert_eq!(decoded.blocks[0].gas_limit, expected_gas_limit);
    }

    #[test]
    fn test_decode_manifest_payload_version_truncates_uint64_to_uint32() {
        let manifest = manifest_with_gas_limit(98_765);
        let mut payload = manifest.encode_and_compress().unwrap();
        let go_accepted_version = (1u64 << 32) + u64::from(SHASTA_PAYLOAD_VERSION);

        payload[..32].copy_from_slice(&U256::from(go_accepted_version).to_be_bytes::<32>());

        assert_decoded_gas_limit(&payload, 98_765);
    }

    #[test]
    fn test_derivation_manifest_too_many_blocks() {
        // Create manifest with DERIVATION_SOURCE_MAX_BLOCKS + 1 blocks
        let blocks: Vec<BlockManifest> =
            (0..=DERIVATION_SOURCE_MAX_BLOCKS).map(|_| BlockManifest::default()).collect();
        let manifest = DerivationSourceManifest { blocks };
        let encoded = manifest.encode_and_compress().unwrap();

        let decoded = DerivationSourceManifest::decompress_and_decode(&encoded, 0).unwrap();
        assert_eq!(decoded.blocks.len(), DerivationSourceManifest::default().blocks.len());
    }

    #[test]
    fn test_derivation_manifest_default_max_blocks_boundary() {
        // Exactly DERIVATION_SOURCE_MAX_BLOCKS blocks must decode on the default (non-Unzen)
        // path; one block more falls back (covered by `test_derivation_manifest_too_many_blocks`).
        let blocks: Vec<BlockManifest> =
            (0..DERIVATION_SOURCE_MAX_BLOCKS).map(|_| BlockManifest::default()).collect();
        let manifest = DerivationSourceManifest { blocks };
        let encoded = manifest.encode_and_compress().unwrap();

        let decoded = DerivationSourceManifest::decompress_and_decode(&encoded, 0).unwrap();
        assert_eq!(decoded.blocks.len(), DERIVATION_SOURCE_MAX_BLOCKS);
    }
}

#[cfg(test)]
#[path = "manifest_vectors.rs"]
mod manifest_vectors;
