//! The owned raw L1 header an anchor or genesis witness carries. No I/O.
//!
//! The header travels as its exact RLP bytes and the node reads its few fields by position, so
//! an L1 fork that appends header fields changes neither the decoding nor the hash.

use alloy_consensus::Header;
use alloy_primitives::{B256, Bytes};
use alloy_rlp::{BufMut, Decodable, Encodable};
use etna_core::l1_header::L1HeaderView;

pub use etna_core::l1_header::L1HeaderError;

/// An L1 header as its exact RLP bytes, with the fields the node reads decoded by position.
///
/// Built only through [`RawL1Header::from_raw`], so the accessors cannot fail. RLP: a byte
/// string holding the raw header.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct RawL1Header {
    /// The header's RLP list, exactly as the L1 node serves it.
    raw: Bytes,
    /// `keccak256(raw)`: the L1 block hash.
    hash: B256,
    /// `parentHash` (position 0).
    parent_hash: B256,
    /// `stateRoot` (position 3).
    state_root: B256,
    /// `number` (position 8).
    number: u64,
    /// `timestamp` (position 11), in seconds since the Unix epoch.
    timestamp: u64,
}

impl RawL1Header {
    /// Checks that `raw` is an L1 header and decodes the fields the node reads by position.
    /// Fields past those are only checked to be well-formed RLP items.
    pub fn from_raw(raw: Bytes) -> Result<Self, L1HeaderError> {
        let view = L1HeaderView::from_raw(raw.as_ref())?;
        Ok(Self {
            hash: view.hash(),
            parent_hash: view.parent_hash(),
            state_root: view.state_root(),
            number: view.number(),
            timestamp: view.timestamp(),
            raw,
        })
    }

    /// The header's RLP list, exactly as received.
    pub const fn raw(&self) -> &Bytes {
        &self.raw
    }

    /// The L1 block hash, `keccak256(raw)`.
    pub const fn hash(&self) -> B256 {
        self.hash
    }

    /// The parent block's hash.
    pub const fn parent_hash(&self) -> B256 {
        self.parent_hash
    }

    /// The L1 state root.
    pub const fn state_root(&self) -> B256 {
        self.state_root
    }

    /// The L1 block number.
    pub const fn number(&self) -> u64 {
        self.number
    }

    /// The L1 block timestamp, in seconds since the Unix epoch.
    pub const fn timestamp(&self) -> u64 {
        self.timestamp
    }
}

impl From<&Header> for RawL1Header {
    /// The RLP encoding of an alloy header.
    fn from(header: &Header) -> Self {
        Self::from_raw(alloy_rlp::encode(header).into())
            .expect("an alloy header encodes as a canonical list of at least 15 fields")
    }
}

impl Encodable for RawL1Header {
    /// Writes the raw header as one RLP byte string.
    fn encode(&self, out: &mut dyn BufMut) {
        self.raw.encode(out);
    }

    /// Length of the RLP byte string holding the raw header.
    fn length(&self) -> usize {
        self.raw.length()
    }
}

impl Decodable for RawL1Header {
    /// Reads one RLP byte string and checks it holds an L1 header.
    fn decode(buf: &mut &[u8]) -> alloy_rlp::Result<Self> {
        Self::from_raw(Bytes::decode(buf)?).map_err(|e| e.as_rlp_error())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use alloy_primitives::{Address, B64, Bloom, U64, U256, b256, hex, keccak256};
    use etna_core::l1_header::{
        MIN_FIELDS, NUMBER_INDEX, PARENT_HASH_INDEX, STATE_ROOT_INDEX, TIMESTAMP_INDEX,
    };

    /// A post-Prague header (21 fields).
    fn prague() -> Header {
        Header {
            parent_hash: B256::repeat_byte(0x01),
            beneficiary: Address::repeat_byte(0x02),
            state_root: B256::repeat_byte(0x03),
            transactions_root: B256::repeat_byte(0x04),
            receipts_root: B256::repeat_byte(0x05),
            logs_bloom: Bloom::repeat_byte(0x06),
            difficulty: U256::ZERO,
            number: 0x0123_4567,
            gas_limit: 36_000_000,
            gas_used: 21_000,
            timestamp: 0x68e7_7800,
            extra_data: Bytes::from_static(b"geth"),
            mix_hash: B256::repeat_byte(0x07),
            nonce: B64::ZERO,
            base_fee_per_gas: Some(7),
            withdrawals_root: Some(B256::repeat_byte(0x08)),
            blob_gas_used: Some(0),
            excess_blob_gas: Some(0),
            parent_beacon_block_root: Some(B256::repeat_byte(0x09)),
            requests_hash: Some(B256::repeat_byte(0x0a)),
            ..Header::default()
        }
    }

    fn list(items: &[Vec<u8>]) -> Vec<u8> {
        let payload = items.concat();
        let mut out = Vec::new();
        alloy_rlp::Header { list: true, payload_length: payload.len() }.encode(&mut out);
        out.extend(payload);
        out
    }

    fn fields(header: &Header) -> Vec<Vec<u8>> {
        let encoded = alloy_rlp::encode(header);
        let mut buf = encoded.as_slice();
        match alloy_rlp::Header::decode_raw(&mut buf).expect("an alloy header encodes") {
            alloy_rlp::PayloadView::List(items) => items.iter().map(|i| i.to_vec()).collect(),
            alloy_rlp::PayloadView::String(_) => unreachable!("a header is a list"),
        }
    }

    #[test]
    fn rlp_decoding_rejects_a_malformed_raw_header() {
        let mut short = fields(&Header::default());
        short.truncate(11);
        let encoded = alloy_rlp::encode(Bytes::from(list(&short)));
        assert_eq!(
            RawL1Header::decode(&mut encoded.as_slice()),
            Err(alloy_rlp::Error::Custom("raw L1 header has too few fields"))
        );
        let encoded = alloy_rlp::encode(prague());
        assert_eq!(
            RawL1Header::decode(&mut encoded.as_slice()),
            Err(alloy_rlp::Error::UnexpectedList)
        );
    }

    /// Mainnet block `0x18f1a77` as `eth_getBlockByNumber` served it, with its raw header.
    #[derive(serde::Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct MainnetHeader {
        number: U64,
        hash: B256,
        state_root: B256,
        timestamp: U64,
        raw: Bytes,
    }

    #[test]
    fn decodes_a_real_mainnet_header() {
        let fixture: MainnetHeader =
            serde_json::from_str(include_str!("testdata/mainnet_header_26155639.json"))
                .expect("the fixture parses");
        assert_eq!(fixture.number, U64::from(0x018f_1a77));
        assert_eq!(keccak256(&fixture.raw), fixture.hash, "the fixture is the block's header");

        let header = RawL1Header::from_raw(fixture.raw.clone()).expect("a mainnet header decodes");
        assert_eq!(header.hash(), fixture.hash);
        assert_eq!(header.state_root(), fixture.state_root);
        assert_eq!(header.number(), fixture.number.to::<u64>());
        assert_eq!(header.timestamp(), fixture.timestamp.to::<u64>());

        let mut buf = fixture.raw.as_ref();
        let Ok(alloy_rlp::PayloadView::List(items)) = alloy_rlp::Header::decode_raw(&mut buf)
        else {
            panic!("a list");
        };
        assert_eq!(items.len(), 21, "a post-Prague header");
        let decoded =
            <Header as Decodable>::decode(&mut fixture.raw.as_ref()).expect("alloy decodes it");
        assert_eq!(RawL1Header::from(&decoded), header, "alloy re-encodes the same bytes");
    }

    #[test]
    fn field_positions_are_ethereums() {
        assert_eq!(
            (PARENT_HASH_INDEX, STATE_ROOT_INDEX, NUMBER_INDEX, TIMESTAMP_INDEX, MIN_FIELDS),
            (0, 3, 8, 11, 12)
        );
        let header = Header {
            parent_hash: b256!("0101010101010101010101010101010101010101010101010101010101010101"),
            ..prague()
        };
        let items = fields(&header);
        assert_eq!(items.len(), 21);
        assert_eq!(items[PARENT_HASH_INDEX], [vec![0xa0], vec![0x01; 32]].concat());
        assert_eq!(items[STATE_ROOT_INDEX], [vec![0xa0], vec![0x03; 32]].concat());
        assert_eq!(items[NUMBER_INDEX], hex!("8401234567"));
        assert_eq!(items[TIMESTAMP_INDEX], hex!("8468e77800"));
    }
}
