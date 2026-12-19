//! The CometBFT block envelope.
//!
//! Every CometBFT block's `Data.Txs` holds exactly one item, the envelope:
//!
//! ```text
//! envelope     = 0x06 || rlp(EtnaEnvelope)
//! EtnaEnvelope = [ block, anchor ]
//! block        = [ header, transactions ]   // EL header RLP, EIP-2718 tx bytes as opaque strings
//! anchor       = [] | [ AnchorWitness ]     // empty list = absent
//! ```
//!
//! The anchor's L1 header is one byte string of its raw RLP ([`RawL1Header`]), so headers of a
//! newer L1 fork still decode and hash as on L1.

use alloy_consensus::Header;
use alloy_primitives::Bytes;
use alloy_rlp::{BufMut, Decodable, Encodable, RlpDecodable, RlpEncodable};

use crate::{l1::header::RawL1Header, types::AccountWitness};

/// Leading version byte of every envelope.
pub const ENVELOPE_VERSION: u8 = 6;

/// Longest anchor item (ENC-A-13) a proposal may carry, RLP list header included (ENC-A-21a).
pub const MAX_ANCHOR_BYTES: usize = 262_144;

/// The L2 execution block a CometBFT block carries; withdrawals are empty and there are no blobs.
#[derive(Clone, Debug, PartialEq, Eq, RlpEncodable, RlpDecodable)]
pub struct ExecutionBlock {
    /// The full EL header.
    pub header: Header,
    /// EIP-2718 encoded transactions, carried as opaque byte strings in block order.
    pub transactions: Vec<Bytes>,
}

/// The L1 anchor witness: an L1 header plus Inbox proofs against its `stateRoot`.
#[derive(Clone, Debug, PartialEq, Eq, RlpEncodable, RlpDecodable)]
pub struct AnchorWitness {
    /// The raw anchor L1 header; its hash is the anchor hash.
    pub l1_header: RawL1Header,
    /// EIP-1186 proof of the Inbox account and its anchor slot set, in slot order.
    pub inbox: AccountWitness,
}

/// The execution block plus the optional anchor witness.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct EtnaEnvelope {
    /// The L2 execution block.
    pub block: ExecutionBlock,
    /// Present iff the block moves the anchor or is its generation's first block (spec 3.3).
    pub anchor: Option<AnchorWitness>,
}

/// Why an envelope (or a CometBFT block's transaction list) failed to decode.
#[derive(Debug, thiserror::Error, Clone, Copy, PartialEq, Eq)]
pub enum EnvelopeError {
    /// The envelope is zero bytes long, so it has no version byte.
    #[error("empty envelope")]
    Empty,
    /// The leading version byte is not [`ENVELOPE_VERSION`].
    #[error("unsupported envelope version {0}, expected {ENVELOPE_VERSION}")]
    Version(u8),
    /// The RLP after the version byte is malformed or does not match the envelope shape.
    #[error("malformed envelope RLP: {0}")]
    Rlp(#[from] alloy_rlp::Error),
    /// Bytes remain after the outer envelope list; the value is how many.
    #[error("{0} trailing bytes after the envelope")]
    TrailingBytes(usize),
    /// The CometBFT block does not carry exactly one transaction; the value is how many it has.
    #[error("block must carry exactly one transaction, found {0}")]
    TxCount(usize),
    /// The block item is longer than the block size bound (CONS-3.4-13), read from its RLP
    /// header before the block is decoded.
    #[error("execution block needs {bytes} RLP bytes, above the {max}-byte block size bound")]
    BlockSize {
        /// RLP length of the block item, header included.
        bytes: usize,
        /// The block size bound.
        max: usize,
    },
    /// The anchor item is longer than [`MAX_ANCHOR_BYTES`] (ENC-A-21a), read from its RLP header
    /// before the anchor witness is decoded.
    #[error("anchor item needs {bytes} RLP bytes, above the {max}-byte anchor size bound")]
    AnchorSize {
        /// RLP length of the anchor item, header included.
        bytes: usize,
        /// The anchor size bound.
        max: usize,
    },
}

impl EtnaEnvelope {
    /// Encodes the envelope as `0x06 || rlp([block, anchor])`.
    pub fn encode(&self) -> Bytes {
        let mut out = Vec::with_capacity(1 + Encodable::length(self));
        out.push(ENVELOPE_VERSION);
        Encodable::encode(self, &mut out);
        out.into()
    }

    /// Decodes a full envelope, version byte included; trailing bytes are rejected.
    pub fn decode(bytes: &[u8]) -> Result<Self, EnvelopeError> {
        let (&version, mut body) = bytes.split_first().ok_or(EnvelopeError::Empty)?;
        if version != ENVELOPE_VERSION {
            return Err(EnvelopeError::Version(version));
        }
        check_item_sizes(body)?;
        let envelope = <Self as Decodable>::decode(&mut body)?;
        if !body.is_empty() {
            return Err(EnvelopeError::TrailingBytes(body.len()));
        }
        Ok(envelope)
    }

    /// Length in bytes of the outer list's payload.
    fn payload_length(&self) -> usize {
        self.block.length() + alloy_rlp::list_length(self.anchor.as_slice())
    }
}

impl Encodable for EtnaEnvelope {
    /// Writes the RLP body `[block, anchor]` (without the version byte).
    fn encode(&self, out: &mut dyn BufMut) {
        alloy_rlp::Header { list: true, payload_length: self.payload_length() }.encode(out);
        self.block.encode(out);
        alloy_rlp::encode_list(self.anchor.as_slice(), out);
    }

    /// Length in bytes of the RLP body (without the version byte).
    fn length(&self) -> usize {
        let payload_length = self.payload_length();
        alloy_rlp::length_of_length(payload_length) + payload_length
    }
}

impl Decodable for EtnaEnvelope {
    /// Reads the RLP body `[block, anchor]` (without the version byte).
    fn decode(buf: &mut &[u8]) -> alloy_rlp::Result<Self> {
        let mut payload = alloy_rlp::Header::decode_bytes(buf, true)?;
        let payload_length = payload.len();
        let block = ExecutionBlock::decode(&mut payload)?;
        let items = alloy_rlp::Header::decode_bytes(&mut payload, true)?;
        let anchor = if items.is_empty() { None } else { Some(alloy_rlp::decode_exact(items)?) };
        if !payload.is_empty() {
            return Err(alloy_rlp::Error::ListLengthMismatch {
                expected: payload_length,
                got: payload_length - payload.len(),
            });
        }
        Ok(Self { block, anchor })
    }
}

/// Refuses a block item above the block size bound or an anchor item above [`MAX_ANCHOR_BYTES`]
/// from their RLP headers alone, so megabytes of tiny transactions or proof nodes are never
/// allocated one by one. Malformed RLP is left to the full decode.
fn check_item_sizes(mut body: &[u8]) -> Result<(), EnvelopeError> {
    let max = alethia_reth_primitives::etna::ETNA_MAX_BLOCK_BYTES as usize;
    let Ok(mut items) = alloy_rlp::Header::decode_bytes(&mut body, true) else {
        return Ok(());
    };
    let Ok(block) = alloy_rlp::Header::decode(&mut items) else {
        return Ok(());
    };
    let bytes = block.length_with_payload();
    if bytes > max {
        return Err(EnvelopeError::BlockSize { bytes, max });
    }
    let anchor = items
        .get(block.payload_length..)
        .and_then(|mut rest| alloy_rlp::Header::decode(&mut rest).ok());
    match anchor.map(|header| header.length_with_payload()) {
        Some(bytes) if bytes > MAX_ANCHOR_BYTES => {
            Err(EnvelopeError::AnchorSize { bytes, max: MAX_ANCHOR_BYTES })
        }
        _ => Ok(()),
    }
}

/// Decodes the envelope from a CometBFT transaction list of exactly one item.
pub fn single_envelope(txs: &[Bytes]) -> Result<EtnaEnvelope, EnvelopeError> {
    match txs {
        [tx] => EtnaEnvelope::decode(tx),
        _ => Err(EnvelopeError::TxCount(txs.len())),
    }
}

/// Extracts an undecodable raw anchor header for upgrade classification. Unauthenticated:
/// callers compare its hash with their own L1 first.
pub(crate) fn undecodable_anchor(txs: &[Bytes]) -> Option<(u64, Bytes)> {
    let [tx] = txs else {
        return None;
    };
    let (&version, mut encoded) = tx.split_first()?;
    if version != ENVELOPE_VERSION {
        return None;
    }
    check_item_sizes(encoded).ok()?;
    let mut fields = alloy_rlp::Header::decode_bytes(&mut encoded, true).ok()?;
    let block = ExecutionBlock::decode(&mut fields).ok()?;
    let number = crate::rules::decode_extra_data_prefix(&block.header.extra_data).ok()?.anchor;
    let mut optional = alloy_rlp::Header::decode_bytes(&mut fields, true).ok()?;
    let mut anchor = alloy_rlp::Header::decode_bytes(&mut optional, true).ok()?;
    if !optional.is_empty() {
        return None;
    }
    let raw = Bytes::decode(&mut anchor).ok()?;
    RawL1Header::from_raw(raw.clone()).is_err().then_some((number, raw))
}

#[cfg(test)]
mod tests {
    use super::*;
    use alloy_primitives::{Address, B64, B256, Bloom, U256, address, b256, bytes, hex, keccak256};

    /// `keccak256(rlp([]))`, the root of an empty trie.
    const EMPTY_ROOT: B256 =
        b256!("56e81f171bcc55a6ff8345e692c0f86e5b48e01b996cadc001622fb5e363b421");
    /// EIP-7685 `sha256("")`, the requests hash of a block with no requests.
    const EMPTY_REQUESTS: B256 =
        b256!("e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855");

    fn header(number: u64) -> Header {
        Header {
            parent_hash: B256::repeat_byte(0x01),
            beneficiary: address!("00000000000000000000000000000000e7a10003"),
            state_root: B256::repeat_byte(0x02),
            transactions_root: B256::repeat_byte(0x03),
            receipts_root: B256::repeat_byte(0x04),
            logs_bloom: Bloom::repeat_byte(0x05),
            number,
            gas_limit: 45_000_000,
            gas_used: 42_000,
            timestamp: 1_760_000_000 + number,
            // 100 | generation u48 | anchor u48 | missBitmap u128: 29 bytes.
            extra_data: bytes!("64000000000002000000000400" "00000000000000000000000000000000"),
            mix_hash: B256::repeat_byte(0x06),
            nonce: B64::ZERO,
            base_fee_per_gas: Some(10_000_000),
            withdrawals_root: Some(EMPTY_ROOT),
            blob_gas_used: Some(0),
            excess_blob_gas: Some(0),
            parent_beacon_block_root: Some(B256::repeat_byte(0x07)),
            requests_hash: Some(EMPTY_REQUESTS),
            ..Header::default()
        }
    }

    fn txs() -> Vec<Bytes> {
        vec![bytes!("02f86c82028d8084b2d05e00"), bytes!("f86b808504a817c800825208")]
    }

    fn account_witness(seed: u8) -> AccountWitness {
        AccountWitness {
            address: Address::repeat_byte(seed),
            nonce: 1,
            balance: U256::from(seed),
            storage_root: B256::repeat_byte(seed),
            code_hash: B256::repeat_byte(seed.wrapping_add(1)),
            account_proof: vec![bytes!("f90211a0"), Bytes::from(vec![seed; 33])],
            storage: vec![crate::types::StorageProof {
                slot: B256::with_last_byte(seed),
                value: U256::from(3),
                proof: vec![Bytes::from(vec![seed; 40])],
            }],
        }
    }

    fn anchor() -> AnchorWitness {
        AnchorWitness { l1_header: RawL1Header::from(&header(9_000)), inbox: account_witness(0xa1) }
    }

    fn envelope(anchor: Option<AnchorWitness>) -> EtnaEnvelope {
        EtnaEnvelope {
            block: ExecutionBlock { header: header(1_000), transactions: txs() },
            anchor,
        }
    }

    fn rlp_list(items: &[Vec<u8>]) -> Vec<u8> {
        let payload: Vec<u8> = items.concat();
        let mut out = Vec::new();
        alloy_rlp::Header { list: true, payload_length: payload.len() }.encode(&mut out);
        out.extend_from_slice(&payload);
        out
    }

    fn versioned(body: Vec<u8>) -> Vec<u8> {
        [vec![ENVELOPE_VERSION], body].concat()
    }

    #[test]
    fn round_trips_every_witness_combination() {
        for anchor in [None, Some(anchor())] {
            let env = envelope(anchor);
            let encoded = env.encode();
            assert_eq!(EtnaEnvelope::decode(&encoded), Ok(env));
        }
    }

    #[test]
    fn encode_starts_with_version_byte() {
        let env = envelope(Some(anchor()));
        let encoded = env.encode();
        assert_eq!(encoded[0], 0x06);
        assert_eq!(encoded.len(), 1 + alloy_rlp::encode(env).len());
    }

    #[test]
    fn absent_witness_is_empty_list_and_present_is_one_element_list() {
        let env = envelope(Some(anchor()));
        let expected = versioned(rlp_list(&[
            alloy_rlp::encode(&env.block),
            rlp_list(&[alloy_rlp::encode(anchor())]),
        ]));
        assert_eq!(env.encode().to_vec(), expected);

        let env = envelope(None);
        let expected = versioned(rlp_list(&[alloy_rlp::encode(&env.block), rlp_list(&[])]));
        assert_eq!(env.encode().to_vec(), expected);
    }

    #[test]
    fn decode_rejects_empty_input() {
        assert_eq!(EtnaEnvelope::decode(&[]), Err(EnvelopeError::Empty));
    }

    #[test]
    fn decode_rejects_wrong_version() {
        let mut encoded = envelope(None).encode().to_vec();
        for version in [0x00, 0x01, 0x02, 0x03, 0x04, 0x05, 0xff] {
            encoded[0] = version;
            assert_eq!(EtnaEnvelope::decode(&encoded), Err(EnvelopeError::Version(version)));
        }
    }

    #[test]
    fn decode_rejects_malformed_rlp() {
        let encoded = envelope(Some(anchor())).encode();
        // Version byte only.
        assert!(matches!(EtnaEnvelope::decode(&[ENVELOPE_VERSION]), Err(EnvelopeError::Rlp(_))));
        // Truncated body.
        assert!(matches!(
            EtnaEnvelope::decode(&encoded[..encoded.len() - 1]),
            Err(EnvelopeError::Rlp(_))
        ));
        // A string where the outer list belongs.
        assert_eq!(
            EtnaEnvelope::decode(&[ENVELOPE_VERSION, 0x80]),
            Err(EnvelopeError::Rlp(alloy_rlp::Error::UnexpectedString))
        );
        // A string where an optional witness list belongs.
        let env = envelope(None);
        let block = alloy_rlp::encode(&env.block);
        let empty = rlp_list(&[]);
        let body = rlp_list(&[block.clone(), vec![0x80]]);
        assert_eq!(
            EtnaEnvelope::decode(&versioned(body)),
            Err(EnvelopeError::Rlp(alloy_rlp::Error::UnexpectedString))
        );
        for body in [rlp_list(&[block.clone(), empty.clone(), empty]), rlp_list(&[block])] {
            assert!(matches!(EtnaEnvelope::decode(&versioned(body)), Err(EnvelopeError::Rlp(_))));
        }
    }

    #[test]
    fn decode_rejects_trailing_bytes() {
        let mut encoded = envelope(Some(anchor())).encode().to_vec();
        encoded.extend_from_slice(&[0xc0, 0x00]);
        assert_eq!(EtnaEnvelope::decode(&encoded), Err(EnvelopeError::TrailingBytes(2)));
    }

    #[test]
    fn decode_refuses_a_block_item_above_the_size_bound() {
        let max = alethia_reth_primitives::etna::ETNA_MAX_BLOCK_BYTES as usize;
        let sized = |bytes: usize| {
            let mut block = ExecutionBlock {
                header: header(1_000),
                transactions: vec![Bytes::from(vec![0; bytes - 1_000])],
            };
            while block.length() < bytes {
                block.transactions[0] = Bytes::from(vec![0; block.transactions[0].len() + 1]);
            }
            block
        };
        let at = EtnaEnvelope { block: sized(max), anchor: Some(anchor()) };
        assert_eq!(at.block.length(), max);
        assert_eq!(EtnaEnvelope::decode(&at.encode()), Ok(at));

        let over = EtnaEnvelope { block: sized(max + 1), anchor: Some(anchor()) };
        let refused = EnvelopeError::BlockSize { bytes: max + 1, max };
        assert_eq!(EtnaEnvelope::decode(&over.encode()), Err(refused));
        assert_eq!(
            crate::app::Rejection::from(refused),
            crate::app::Rejection::BlockSizeBound { bytes: max + 1, max }
        );

        let tiny =
            ExecutionBlock { header: header(1_000), transactions: vec![bytes!("01"); 200_000] };
        let bytes = tiny.length();
        let tx = EtnaEnvelope { block: tiny, anchor: None }.encode();
        assert_eq!(single_envelope(&[tx]), Err(EnvelopeError::BlockSize { bytes, max }));
    }

    #[test]
    fn decode_refuses_an_anchor_item_above_the_size_bound() {
        // The anchor item of ENC-A-13: a one-element list holding the witness.
        let item_len = |witness: &AnchorWitness| rlp_list(&[alloy_rlp::encode(witness)]).len();
        // A 64 KiB node already has the 3-byte RLP lengths of a 256 KiB item, so growing it grows
        // the item byte for byte.
        let sized = |bytes: usize| {
            let mut witness = anchor();
            witness.inbox.account_proof.push(Bytes::from(vec![0; 1 << 16]));
            let node = (1 << 16) + bytes - item_len(&witness);
            witness.inbox.account_proof[2] = Bytes::from(vec![0; node]);
            witness
        };
        let at = envelope(Some(sized(262_144)));
        assert_eq!(at.anchor.as_ref().map(item_len), Some(262_144));
        assert_eq!(EtnaEnvelope::decode(&at.encode()), Ok(at));

        let over = envelope(Some(sized(262_145)));
        assert_eq!(over.anchor.as_ref().map(item_len), Some(262_145));
        let refused = EnvelopeError::AnchorSize { bytes: 262_145, max: 262_144 };
        assert_eq!(EtnaEnvelope::decode(&over.encode()), Err(refused));
        assert_eq!(crate::app::Rejection::from(refused), crate::app::Rejection::Envelope(refused));

        let mut tiny = anchor();
        tiny.inbox.account_proof = vec![bytes!("01"); 300_000];
        let bytes = item_len(&tiny);
        let tx = envelope(Some(tiny)).encode();
        assert_eq!(single_envelope(&[tx]), Err(EnvelopeError::AnchorSize { bytes, max: 262_144 }));

        // An unknown L1 header shape in an oversized anchor is not an L1 upgrade.
        let short = Bytes::from(rlp_list(&vec![vec![0x80]; 11]));
        let with_proof = |account_proof: Vec<Bytes>| {
            let inbox = AccountWitness { account_proof, ..account_witness(0xa1) };
            let anchor = rlp_list(&[alloy_rlp::encode(&short), alloy_rlp::encode(inbox)]);
            let block = alloy_rlp::encode(envelope(None).block);
            Bytes::from(versioned(rlp_list(&[block, rlp_list(&[anchor])])))
        };
        assert_eq!(undecodable_anchor(&[with_proof(vec![])]), Some((0x0400, short.clone())));
        assert_eq!(undecodable_anchor(&[with_proof(vec![bytes!("01"); 300_000])]), None);
    }

    #[test]
    fn decode_rejects_optional_list_with_more_than_one_element() {
        let block = alloy_rlp::encode(envelope(None).block);
        let witness = alloy_rlp::encode(anchor());
        let body = rlp_list(&[block, rlp_list(&[witness.clone(), witness])]);
        assert!(matches!(EtnaEnvelope::decode(&versioned(body)), Err(EnvelopeError::Rlp(_))));
    }

    #[test]
    fn decode_rejects_a_malformed_raw_l1_header() {
        let env = envelope(None);
        let inbox = alloy_rlp::encode(account_witness(0xa1));
        let short = rlp_list(&vec![vec![0x80]; 11]);
        let anchor = rlp_list(&[alloy_rlp::encode(Bytes::from(short)), inbox]);
        let body = rlp_list(&[alloy_rlp::encode(&env.block), rlp_list(&[anchor])]);
        assert_eq!(
            EtnaEnvelope::decode(&versioned(body)),
            Err(EnvelopeError::Rlp(alloy_rlp::Error::Custom("raw L1 header has too few fields")))
        );
    }

    #[test]
    fn rlp_decodable_matches_versioned_decode() {
        let env = envelope(Some(anchor()));
        let body = alloy_rlp::encode(&env);
        let mut buf = body.as_slice();
        assert_eq!(<EtnaEnvelope as Decodable>::decode(&mut buf), Ok(env));
        assert!(buf.is_empty());
    }

    #[test]
    fn single_envelope_requires_exactly_one_tx() {
        let env = envelope(Some(anchor()));
        let tx = env.encode();
        assert_eq!(single_envelope(&[]), Err(EnvelopeError::TxCount(0)));
        assert_eq!(single_envelope(std::slice::from_ref(&tx)), Ok(env));
        assert_eq!(single_envelope(&[tx.clone(), tx]), Err(EnvelopeError::TxCount(2)));
        assert_eq!(single_envelope(&[Bytes::new()]), Err(EnvelopeError::Empty));
    }

    /// Pins the consensus wire format; a change breaks replay of committed blocks.
    #[test]
    fn golden_vector_minimal_envelope() {
        let env = EtnaEnvelope {
            block: ExecutionBlock { header: Header::default(), transactions: vec![] },
            anchor: None,
        };
        let expected = hex!(
            "06"       // ENVELOPE_VERSION
            "f901f5"   // envelope list
            "f901f1"   // block list
            "f901ed"   // header list (Header::default(): 15 pre-London fields)
            "a00000000000000000000000000000000000000000000000000000000000000000" // parentHash
            "a01dcc4de8dec75d7aab85b567b6ccd41ad312451b948a7413f0a142fd40d49347" // ommersHash
            "940000000000000000000000000000000000000000" // beneficiary
            "a056e81f171bcc55a6ff8345e692c0f86e5b48e01b996cadc001622fb5e363b421" // stateRoot
            "a056e81f171bcc55a6ff8345e692c0f86e5b48e01b996cadc001622fb5e363b421" // transactionsRoot
            "a056e81f171bcc55a6ff8345e692c0f86e5b48e01b996cadc001622fb5e363b421" // receiptsRoot
            "b90100" // logsBloom header, 256 zero bytes follow
            "0000000000000000000000000000000000000000000000000000000000000000"
            "0000000000000000000000000000000000000000000000000000000000000000"
            "0000000000000000000000000000000000000000000000000000000000000000"
            "0000000000000000000000000000000000000000000000000000000000000000"
            "0000000000000000000000000000000000000000000000000000000000000000"
            "0000000000000000000000000000000000000000000000000000000000000000"
            "0000000000000000000000000000000000000000000000000000000000000000"
            "0000000000000000000000000000000000000000000000000000000000000000"
            "808080808080" // difficulty, number, gasLimit, gasUsed, timestamp, extraData
            "a00000000000000000000000000000000000000000000000000000000000000000" // mixHash
            "880000000000000000" // nonce
            "c0" // transactions: empty list
            "c0" // anchor: absent
        );
        assert_eq!(env.encode().to_vec(), expected.to_vec());
        assert_eq!(EtnaEnvelope::decode(&expected), Ok(env));
    }

    /// Non-canonical RLP would give one block several CometBFT tx hashes.
    #[test]
    fn decode_rejects_non_canonical_rlp() {
        let header = alloy_rlp::encode(Header::default());
        let with_txs = |txs: &[u8]| {
            versioned(rlp_list(&[rlp_list(&[header.clone(), txs.to_vec()]), rlp_list(&[])]))
        };
        let expected = |txs: Vec<Bytes>| {
            Ok(EtnaEnvelope {
                block: ExecutionBlock { header: Header::default(), transactions: txs },
                anchor: None,
            })
        };

        // A one-byte tx `0x05` is its own encoding; the string form `0x81 0x05` is non-canonical.
        assert_eq!(EtnaEnvelope::decode(&with_txs(&hex!("c105"))), expected(vec![bytes!("05")]));
        assert_eq!(
            EtnaEnvelope::decode(&with_txs(&hex!("c28105"))),
            Err(EnvelopeError::Rlp(alloy_rlp::Error::NonCanonicalSingleByte))
        );

        // A 4-byte tx list must use the short list form `0xc4`, not the long form `0xf8 0x04`.
        assert_eq!(
            EtnaEnvelope::decode(&with_txs(&hex!("c483aabbcc"))),
            expected(vec![bytes!("aabbcc")])
        );
        assert_eq!(
            EtnaEnvelope::decode(&with_txs(&hex!("f80483aabbcc"))),
            Err(EnvelopeError::Rlp(alloy_rlp::Error::NonCanonicalSize))
        );
    }

    /// Pins the consensus wire format with an anchor witness. Expected bytes are hand-written per
    /// field, independent of the encoder; sibling fields hold distinct values to catch swaps.
    #[test]
    fn golden_vector_envelope_with_anchor() {
        fn list(items: &[&[u8]]) -> Vec<u8> {
            rlp_list(&items.iter().map(|item| item.to_vec()).collect::<Vec<_>>())
        }
        fn word(byte: u8) -> Vec<u8> {
            [vec![0xa0], vec![byte; 32]].concat()
        }
        /// `0xb9 || len (2 bytes) || bytes`.
        fn string(bytes: &[u8]) -> Vec<u8> {
            let len = u16::try_from(bytes.len()).expect("a header is shorter than 64 KiB");
            assert!(len > 255, "the long-string form with a 2-byte length");
            [vec![0xb9], len.to_be_bytes().to_vec(), bytes.to_vec()].concat()
        }

        let header = |number: u64| Header {
            parent_hash: B256::repeat_byte(0x01),
            beneficiary: address!("00000000000000000000000000000000e7a10003"),
            state_root: B256::repeat_byte(0x02),
            transactions_root: B256::repeat_byte(0x03),
            receipts_root: B256::repeat_byte(0x04),
            logs_bloom: Bloom::repeat_byte(0x05),
            number,
            gas_limit: 0x0200_0000,
            gas_used: 0x5208,
            timestamp: 0x68e7_7800,
            extra_data: bytes!("6401"),
            mix_hash: B256::repeat_byte(0x06),
            nonce: B64::ZERO,
            base_fee_per_gas: Some(0x0098_9680),
            withdrawals_root: Some(EMPTY_ROOT),
            blob_gas_used: Some(0x0002_0000),
            excess_blob_gas: Some(0x0004_0000),
            parent_beacon_block_root: Some(B256::repeat_byte(0x07)),
            requests_hash: Some(EMPTY_REQUESTS),
            ..Header::default()
        };
        let header_rlp = |number: &[u8], extra: &[&[u8]]| {
            let fields: &[&[u8]] = &[
                &word(0x01), // parentHash
                // ommersHash
                &hex!("a01dcc4de8dec75d7aab85b567b6ccd41ad312451b948a7413f0a142fd40d49347"),
                &hex!("9400000000000000000000000000000000e7a10003"), // beneficiary
                &word(0x02),                                         // stateRoot
                &word(0x03),                                         // transactionsRoot
                &word(0x04),                                         // receiptsRoot
                &[hex!("b90100").as_slice(), &[0x05; 256]].concat(), // logsBloom
                &hex!("80"),                                         // difficulty
                number,                                              // number
                &hex!("8402000000"),                                 // gasLimit
                &hex!("825208"),                                     // gasUsed
                &hex!("8468e77800"),                                 // timestamp
                &hex!("826401"),                                     // extraData
                &word(0x06),                                         // mixHash
                &hex!("880000000000000000"),                         // nonce
                &hex!("83989680"),                                   // baseFeePerGas
                // withdrawalsRoot
                &hex!("a056e81f171bcc55a6ff8345e692c0f86e5b48e01b996cadc001622fb5e363b421"),
                &hex!("83020000"), // blobGasUsed
                &hex!("83040000"), // excessBlobGas
                &word(0x07),       // parentBeaconBlockRoot
                // requestsHash
                &hex!("a0e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"),
            ];
            list(&[fields, extra].concat())
        };
        // The same 21 fields plus the two Amsterdam fields, carried opaquely.
        let l1_header = header_rlp(&hex!("822400"), &[&word(0xba), &hex!("8401020304")]);

        let env = EtnaEnvelope {
            block: ExecutionBlock {
                header: header(0x0400),
                transactions: vec![bytes!("02f86c82028d8084b2d05e00")],
            },
            anchor: Some(AnchorWitness {
                l1_header: RawL1Header::from_raw(l1_header.clone().into())
                    .expect("an L1 header with two extra fields"),
                inbox: AccountWitness {
                    address: address!("00000000000000000000000000000000e7a10001"),
                    nonce: 1,
                    balance: U256::from(0x0de0_b6b3_a764_0000u64),
                    storage_root: B256::repeat_byte(0x11),
                    code_hash: B256::repeat_byte(0x12),
                    account_proof: vec![bytes!("e2a0aabb")],
                    storage: vec![crate::types::StorageProof {
                        slot: B256::with_last_byte(0x0e),
                        value: U256::from(3),
                        proof: vec![bytes!("e3a120cc")],
                    }],
                },
            }),
        };

        let block = list(&[
            &header_rlp(&hex!("820400"), &[]), // header (number 0x0400)
            &list(&[&hex!("8c02f86c82028d8084b2d05e00")]), // transactions: one opaque tx
        ]);
        let inbox = list(&[
            &hex!("9400000000000000000000000000000000e7a10001"), // address
            &hex!("01"),                                         // nonce
            &hex!("880de0b6b3a7640000"),                         // balance: 1 ether
            &word(0x11),                                         // storage_root
            &word(0x12),                                         // code_hash
            &list(&[&hex!("84e2a0aabb")]),                       // account_proof: one node
            &list(&[&list(&[
                // storage: one StorageProof
                &[vec![0xa0], vec![0; 31], vec![0x0e]].concat(), // slot 14 (B256 keeps zeros)
                &hex!("03"),                                     // value
                &list(&[&hex!("84e3a120cc")]),                   // proof: one node
            ])]),
        ]);
        let anchor = list(&[
            &string(&l1_header), // l1_header: the raw header as one byte string
            &inbox,              // inbox
        ]);
        let expected = versioned(list(&[
            &block,
            &list(&[&anchor]), // anchor: present, a one-element list
        ]));

        assert_eq!(hex::encode(env.encode()), hex::encode(&expected));
        assert_eq!(EtnaEnvelope::decode(&expected), Ok(env));

        let decoded = EtnaEnvelope::decode(&expected).expect("decodes");
        let l1 = &decoded.anchor.as_ref().expect("an anchor witness").l1_header;
        assert_eq!(l1.raw().as_ref(), l1_header.as_slice());
        assert_eq!(l1.hash(), keccak256(&l1_header));
        assert_eq!(l1.parent_hash(), B256::repeat_byte(0x01));
        assert_eq!(l1.state_root(), B256::repeat_byte(0x02));
        assert_eq!(l1.number(), 0x2400);
        assert_eq!(l1.timestamp(), 0x68e7_7800);
    }
}
