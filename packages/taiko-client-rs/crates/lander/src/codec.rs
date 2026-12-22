//! The V6 execution-only DA payload, `0x06 || zlib(rlp([ExecutionBlock, ...]))`. Envelopes, Comet
//! headers and certificates stay private inputs.

use crate::{
    error::{LanderError, Result},
    types::{CertifiedBlock, Limits},
};

/// Version prefix of `0x06 || zlib(rlp([ExecutionBlock, ...]))`.
pub const VERSION: u8 = 6;

/// Protocol ceiling on the complete inflated V6 RLP list, independent of operator CLI limits.
pub const MAX_DECOMPRESSED_BYTES: usize = 64 * 1024 * 1024;

use alloy_rlp::Header;
use etna_core::comet::verify::data_hash;
use flate2::{Compression, write::ZlibEncoder};
use prost::Message;
use std::io::Write;
use tendermint_proto::v0_38::types::Commit as RawCommit;

/// Apply fixed public DA ceilings; lower operator budgets refuse work but never change validity.
pub(crate) fn bounded_limits(limits: &Limits) -> Result<Limits> {
    limits.validate()?;
    Ok(Limits {
        max_blobs: limits.max_blobs.min(crate::blob::MAX_LANDING_BLOBS),
        max_payload_bytes: limits
            .max_payload_bytes
            .min(crate::blob::MAX_LANDING_BLOBS * crate::blob::PAYLOAD_BYTES_PER_BLOB),
        max_message_bytes: limits.max_message_bytes.min(crate::config::COMET_BLOCK_MAX_BYTES),
        max_decompressed_bytes: limits.max_decompressed_bytes.min(MAX_DECOMPRESSED_BYTES),
        ..*limits
    })
}

/// Encode complete, consecutive certified blocks as their execution-only projections.
#[cfg(test)]
pub(crate) fn encode(blocks: &[CertifiedBlock], limits: &Limits) -> Result<Vec<u8>> {
    let limits = bounded_limits(limits)?;
    if blocks.is_empty() || blocks.len() > limits.max_blocks {
        return Err(LanderError::Capacity("batch is empty or exceeds block limit".into()));
    }
    let mut list = PayloadList::new(&limits)?;
    for pair in blocks {
        list.push(pair)?;
    }
    compress(&list.to_list(), &limits)
}

/// `0x06 || zlib(list)` at zlib's default level, bounded by `max_payload_bytes`.
pub(crate) fn compress(list: &[u8], limits: &Limits) -> Result<Vec<u8>> {
    let mut encoder = ZlibEncoder::new(vec![VERSION], Compression::default());
    encoder.write_all(list).expect("compressing into a Vec cannot fail");
    let payload = encoder.finish().expect("compressing into a Vec cannot fail");
    if payload.len() > limits.max_payload_bytes {
        return Err(LanderError::Capacity("batch exceeds payload limit".into()));
    }
    Ok(payload)
}

/// An upper bound on [`compress`]'s output for a `list_len`-byte list: the version byte plus
/// zlib's worst case `n + n/4096 + n/16384 + n/2^25 + 13`. A list whose bound fits needs no
/// trial compression.
pub(crate) const fn payload_bound(list_len: usize) -> usize {
    list_len.saturating_add(list_len / 256).saturating_add(64)
}

/// Bound on the block and commit protobuf bytes of a batch, which stays in memory until it lands.
pub(crate) const MAX_PRIVATE_BYTES: usize = 64 * 1024 * 1024;

/// A V6 payload's RLP list, built one validated block at a time so each block is encoded once.
#[derive(Debug)]
pub(crate) struct PayloadList {
    /// Bounds applied to every appended block and to the whole list.
    limits: Limits,
    /// Encoded `ExecutionBlock` items, without the outer list header.
    items: Vec<u8>,
    /// End offset in `items` of each block's item.
    ends: Vec<usize>,
    /// Cumulative block and commit protobuf bytes after each item.
    private_ends: Vec<usize>,
    /// Bound on those bytes ([`MAX_PRIVATE_BYTES`]), which the list does not measure.
    private_limit: usize,
    /// Each block's header, linking its successor.
    headers: Vec<(tendermint::block::Header, alloy_primitives::B256)>,
}

impl PayloadList {
    /// An empty list under `limits`.
    pub(crate) fn new(limits: &Limits) -> Result<Self> {
        let limits = bounded_limits(limits)?;
        Ok(Self {
            limits,
            items: Vec::new(),
            ends: Vec::new(),
            private_ends: Vec::new(),
            private_limit: MAX_PRIVATE_BYTES,
            headers: Vec::new(),
        })
    }

    /// Validates `pair` as the next block and appends its item; on error the list is unchanged.
    pub(crate) fn push(&mut self, pair: &CertifiedBlock) -> Result<()> {
        if self.ends.len() >= self.limits.max_blocks {
            return Err(LanderError::Capacity("batch is empty or exceeds block limit".into()));
        }
        check_message_limits(pair, &self.limits)?;
        let private_bytes = self
            .private_ends
            .last()
            .copied()
            .unwrap_or(0)
            .checked_add(pair.raw_block.len())
            .and_then(|n| n.checked_add(RawCommit::from(pair.commit.clone()).encoded_len()))
            .ok_or_else(|| LanderError::Capacity("private witness size overflow".into()))?;
        if private_bytes > self.private_limit {
            return Err(LanderError::Capacity(
                "private block/commit witness budget exceeded".into(),
            ));
        }
        let block = validate_pair(pair)?.block;
        if block.header.number == 0 {
            return Err(LanderError::Encoding("published execution height is zero".into()));
        }
        if let Some((previous, hash)) = self.headers.last() {
            if previous.height.value().checked_add(1) != Some(block.header.number) ||
                block.header.parent_hash != *hash
            {
                return Err(LanderError::Encoding(
                    "execution blocks do not link consecutively".into(),
                ));
            }
            if pair.block.header.last_block_id.map(|id| id.hash) != Some(previous.hash()) {
                return Err(LanderError::Encoding(
                    "private Comet last block id does not link".into(),
                ));
            }
        }
        let execution = alloy_rlp::encode(&block);
        let length = execution.len();
        let items = self
            .items
            .len()
            .checked_add(length)
            .ok_or_else(|| LanderError::Capacity("RLP payload length overflow".into()))?;
        let total = Header { list: true, payload_length: items }
            .length()
            .checked_add(items)
            .ok_or_else(|| LanderError::Capacity("payload length overflow".into()))?;
        // Bound retained message bytes before appending; no whole-batch allocation precedes this.
        if total > self.limits.max_decompressed_bytes {
            return Err(LanderError::Capacity("batch exceeds decompressed limit".into()));
        }
        self.items.extend_from_slice(&execution);
        self.ends.push(self.items.len());
        self.private_ends.push(private_bytes);
        self.headers.push((pair.block.header.clone(), block.header.hash_slow()));
        Ok(())
    }

    /// Removes the last block, if any.
    pub(crate) fn pop(&mut self) {
        self.ends.pop();
        self.private_ends.pop();
        self.headers.pop();
        self.items.truncate(self.ends.last().copied().unwrap_or(0));
    }

    /// Bytes of the RLP list: the outer header and every item; at most `max_decompressed_bytes`.
    pub(crate) fn list_len(&self) -> usize {
        Header { list: true, payload_length: self.items.len() }.length() + self.items.len()
    }

    /// The RLP list of nested execution blocks.
    pub(crate) fn to_list(&self) -> Vec<u8> {
        let mut list = Vec::with_capacity(self.list_len());
        Header { list: true, payload_length: self.items.len() }.encode(&mut list);
        list.extend_from_slice(&self.items);
        list
    }
}

/// Bound one block and certificate; both protobufs stay in memory until the batch lands, though
/// only the execution is published.
pub(crate) fn check_message_limits(pair: &CertifiedBlock, limits: &Limits) -> Result<()> {
    let commit = RawCommit::from(pair.commit.clone());
    if pair.raw_block.len() > limits.max_message_bytes ||
        commit.encoded_len() > limits.max_message_bytes
    {
        return Err(LanderError::Capacity(format!(
            "protobuf at height {} exceeds message limit",
            pair.block.header.height
        )));
    }
    Ok(())
}

/// Authenticate the private envelope and block identity; signatures are verified elsewhere.
pub(crate) fn validate_pair(pair: &CertifiedBlock) -> Result<abci::EtnaEnvelope> {
    pair.block_proto()?;
    let height = pair.block.header.height.value();
    if pair.commit.height != pair.block.header.height ||
        pair.commit.block_id.hash != pair.block.header.hash()
    {
        return Err(LanderError::Encoding(format!("block/commit disagreement at height {height}")));
    }
    if pair.block.data.len() != 1 {
        return Err(LanderError::Encoding(format!(
            "height {height} must contain one Etna envelope"
        )));
    }
    if pair.block.header.data_hash != Some(data_hash(&pair.block.data)) {
        return Err(LanderError::Encoding(format!(
            "header data hash does not commit to the envelope at height {height}"
        )));
    }
    abci::EtnaEnvelope::decode(&pair.block.data[0])
        .map_err(|e| LanderError::Encoding(format!("invalid envelope at height {height}: {e}")))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::test_utils::{consensus, payload::published};
    use alloy_primitives::B256;
    use etna_core::comet::native::CommitSig;
    use tendermint_proto::v0_38::types::{
        BlockId as RawBlockId, Header as RawHeader, PartSetHeader as RawPartSetHeader,
    };

    fn limits() -> Limits {
        Limits {
            max_blocks: 4,
            max_blobs: 2,
            max_payload_bytes: 250_000,
            max_message_bytes: 200_000,
            max_decompressed_bytes: 1_000_000,
        }
    }

    /// Genuinely signed consecutive blocks from height 1.
    fn chain(len: u64) -> Vec<CertifiedBlock> {
        let (_, committee, keys) = consensus::committee(&[1, 1, 1, 1]);
        let mut blocks: Vec<CertifiedBlock> = Vec::new();
        for height in 1..=len {
            let parent = blocks
                .last()
                .map(|p: &CertifiedBlock| {
                    abci::EtnaEnvelope::decode(&p.block.data[0]).unwrap().block.header.hash_slow()
                })
                .unwrap_or(B256::repeat_byte(1));
            let pair = consensus::pair(height, parent, &committee, &keys, blocks.last());
            blocks.push(pair);
        }
        blocks
    }

    /// Consecutive blocks whose envelopes each carry one all-zero `size`-byte transaction.
    fn zero_heavy_chain(len: u64, size: usize) -> Vec<CertifiedBlock> {
        let (_, committee, keys) = consensus::committee(&[1, 1, 1, 1]);
        let mut blocks: Vec<CertifiedBlock> = Vec::new();
        for height in 1..=len {
            let envelope = abci::EtnaEnvelope {
                block: abci::ExecutionBlock {
                    header: alloy_consensus::Header {
                        number: height,
                        parent_hash: blocks
                            .last()
                            .map(|p: &CertifiedBlock| {
                                abci::EtnaEnvelope::decode(&p.block.data[0])
                                    .unwrap()
                                    .block
                                    .header
                                    .hash_slow()
                            })
                            .unwrap_or(B256::repeat_byte(1)),
                        ..Default::default()
                    },
                    transactions: vec![vec![0; size].into()],
                },
                anchor: None,
            };
            let pair = consensus::pair_with_envelope(envelope, &committee, &keys, blocks.last());
            blocks.push(pair);
        }
        blocks
    }

    /// Each block's execution RLP.
    fn items(blocks: &[CertifiedBlock]) -> Vec<Vec<u8>> {
        consensus::executions(blocks).iter().map(alloy_rlp::encode).collect()
    }

    /// The outer RLP list over `items`, assembled independently of [`PayloadList`].
    fn list(items: &[Vec<u8>]) -> Vec<u8> {
        let body = items.concat();
        let mut bytes = Vec::new();
        Header { list: true, payload_length: body.len() }.encode(&mut bytes);
        bytes.extend(body);
        bytes
    }

    #[test]
    fn canonical_wire_is_nested_execution_rlp_without_consensus() {
        let blocks = chain(3);
        let mut encoder = ZlibEncoder::new(vec![6], Compression::default());
        encoder.write_all(&list(&items(&blocks))).unwrap();
        let payload = encode(&blocks, &limits()).unwrap();
        assert_eq!(payload, encoder.finish().unwrap());
        assert_eq!(published(&payload), consensus::executions(&blocks));
    }

    #[test]
    fn compression_uses_the_pinned_bundled_zlib_version() {
        // zlibVersion returns a process-lifetime NUL-terminated version string.
        let version = unsafe { std::ffi::CStr::from_ptr(libz_sys::zlibVersion()) };
        assert_eq!(version.to_str().unwrap(), "1.3.2");
    }

    #[test]
    fn payload_omits_every_commit_signature() {
        let blocks = chain(3);
        let payload = encode(&blocks, &limits()).unwrap();
        let signatures = blocks
            .iter()
            .flat_map(|pair| {
                pair.commit
                    .signatures
                    .iter()
                    .chain(pair.block.last_commit.iter().flat_map(|c| c.signatures.iter()))
            })
            .filter_map(|sig| match sig {
                CommitSig::BlockIdFlagCommit { signature, .. } |
                CommitSig::BlockIdFlagNil { signature, .. } => signature.clone(),
                CommitSig::BlockIdFlagAbsent => None,
            })
            .collect::<Vec<_>>();
        assert_eq!(signatures.len(), 4 * 3 + 4 * 2);
        for signature in signatures {
            assert!(!payload.windows(64).any(|window| window == signature.as_bytes()));
        }
    }

    #[test]
    fn height_one_native_private_last_block_id_preserves_go_shape() {
        let blocks = chain(1);
        let mut go = RawHeader::from(blocks[0].block.header.clone());
        // Empty Go BlockID/PartSetHeader map to `None`, the only published form.
        go.last_block_id = Some(RawBlockId {
            hash: Vec::new(),
            part_set_header: Some(RawPartSetHeader { total: 0, hash: Vec::new() }),
        });
        let normalized: tendermint::block::Header = go.clone().try_into().unwrap();
        assert_eq!(normalized, blocks[0].block.header);
        assert_eq!(
            blocks[0].block_proto().unwrap().header.unwrap().last_block_id,
            go.last_block_id
        );
    }

    #[test]
    fn private_witness_budget_is_independent_of_published_da() {
        let blocks = chain(2);
        let mut payload = PayloadList::new(&limits()).unwrap();
        payload.private_limit = blocks
            .iter()
            .map(|pair| pair.raw_block.len() + RawCommit::from(pair.commit.clone()).encoded_len())
            .sum::<usize>() -
            1;
        payload.push(&blocks[0]).unwrap();
        let first = payload.to_list();
        assert!(
            matches!(payload.push(&blocks[1]), Err(LanderError::Capacity(reason)) if reason.contains("private"))
        );
        assert_eq!(payload.to_list(), first);
        payload.pop();
        payload.push(&blocks[1]).unwrap();
    }

    #[test]
    fn payload_list_appends_and_removes_whole_blocks() {
        let blocks = chain(3);
        let mut payload_list = PayloadList::new(&limits()).unwrap();
        for pair in &blocks {
            payload_list.push(pair).unwrap();
        }
        assert_eq!(payload_list.to_list(), list(&items(&blocks)));
        payload_list.pop();
        let two = list(&items(&blocks[..2]));
        assert_eq!((payload_list.to_list(), payload_list.list_len()), (two.clone(), two.len()));
        // A block that does not link is refused without changing the list.
        assert!(payload_list.push(&blocks[0]).is_err());
        assert_eq!(payload_list.to_list(), two);
        payload_list.push(&blocks[2]).unwrap();
        assert_eq!(
            compress(&payload_list.to_list(), &limits()).unwrap(),
            encode(&blocks, &limits()).unwrap()
        );

        let cap = Limits { max_decompressed_bytes: two.len(), ..limits() };
        let mut bounded = PayloadList::new(&cap).unwrap();
        bounded.push(&blocks[0]).unwrap();
        bounded.push(&blocks[1]).unwrap();
        assert!(matches!(bounded.push(&blocks[2]), Err(LanderError::Capacity(_))));
        assert_eq!(bounded.to_list(), two);
    }

    #[test]
    fn payload_bound_covers_incompressible_lists() {
        let mut state = 0x2545_f491_4f6c_dd1d_u64;
        let unbounded = Limits { max_payload_bytes: usize::MAX, ..limits() };
        for len in [0, 1, 100, 65_535, 65_536, 300_000, 1 << 20] {
            let data = (0..len)
                .map(|_| {
                    state ^= state << 13;
                    state ^= state >> 7;
                    state ^= state << 17;
                    (state >> 56) as u8
                })
                .collect::<Vec<_>>();
            let payload = compress(&data, &unbounded).unwrap();
            assert!(payload.len() > len, "random bytes do not compress");
            assert!(payload.len() <= payload_bound(len), "{len}: {}", payload.len());
        }
    }

    #[test]
    fn decompressed_size_above_cap_is_rejected() {
        let blocks = chain(3);
        let mut cap = limits();
        cap.max_decompressed_bytes = list(&items(&blocks)).len();
        assert_eq!(encode(&blocks, &cap).unwrap(), encode(&blocks, &limits()).unwrap());
        cap.max_decompressed_bytes -= 1;
        assert!(matches!(encode(&blocks, &cap), Err(LanderError::Capacity(_))));
    }

    #[test]
    fn compressed_limit_counts_compressed_bytes() {
        let blocks = zero_heavy_chain(3, 100_000);
        assert!(list(&items(&blocks)).len() > 300_000);
        let cap = Limits { max_payload_bytes: 4_096, ..limits() };
        let payload = encode(&blocks, &cap).unwrap();
        assert!(payload.len() <= cap.max_payload_bytes);
        let tight = Limits { max_payload_bytes: payload.len() - 1, ..cap };
        assert!(matches!(encode(&blocks, &tight), Err(LanderError::Capacity(_))));
    }

    #[test]
    fn rejects_an_envelope_the_header_data_hash_does_not_commit_to() {
        let blocks = chain(2);
        let mut tampered = blocks[0].clone();
        tampered.block.data[0] = blocks[1].block.data[0].clone();
        tampered = CertifiedBlock::from_raw(consensus::raw_block(&tampered.block), tampered.commit)
            .unwrap();
        assert!(
            matches!(encode(&[tampered], &limits()), Err(LanderError::Encoding(reason)) if reason.contains("data hash"))
        );
    }

    #[test]
    fn rejects_headers_that_do_not_link_by_last_block_id() {
        let blocks = chain(3);
        let mut relinked = blocks[1].block.header.clone();
        let mut id = relinked.last_block_id.unwrap();
        id.hash = tendermint::Hash::Sha256([7; 32]);
        relinked.last_block_id = Some(id);
        let mut changed = blocks[1].clone();
        changed.block.header = relinked;
        assert!(encode(&[blocks[0].clone(), changed], &limits()).is_err());
    }

    #[test]
    fn encode_rejects_pair_height_hash_and_order_disagreement() {
        let blocks = chain(3);
        let mut pair = blocks[0].clone();
        pair.commit.height = 2u32.into();
        assert!(encode(&[pair], &limits()).is_err());
        let mut pair = blocks[0].clone();
        pair.commit.block_id.hash = tendermint::Hash::Sha256([0; 32]);
        assert!(encode(&[pair], &limits()).is_err());
        assert!(encode(&[blocks[0].clone(), blocks[2].clone()], &limits()).is_err());
        assert!(encode(&[blocks[1].clone(), blocks[0].clone()], &limits()).is_err());
    }

    #[test]
    fn bounds_count_message_and_payload_at_exact_capacity() {
        let blocks = chain(2);
        let one = &blocks[..1];
        let encoded = encode(one, &limits()).unwrap();
        let mut cap = limits();
        cap.max_payload_bytes = encoded.len();
        assert!(encode(one, &cap).is_ok());
        cap.max_payload_bytes -= 1;
        assert!(encode(one, &cap).is_err());
        cap = limits();
        cap.max_blocks = 1;
        assert!(encode(&blocks, &cap).is_err());
        assert!(encode(&[], &cap).is_err());
        cap = limits();
        cap.max_message_bytes = 1;
        assert!(encode(one, &cap).is_err());
        cap = limits();
        cap.max_blocks = 0;
        assert!(encode(one, &cap).is_err());
    }
}
