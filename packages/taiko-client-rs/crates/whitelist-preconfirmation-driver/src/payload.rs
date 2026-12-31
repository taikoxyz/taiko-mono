//! Shared construction of driver payload attributes and wire payloads for
//! preconfirmation blocks.

use alethia_reth_consensus::validation::ANCHOR_V3_V4_GAS_LIMIT;
use alethia_reth_primitives::payload::attributes::TaikoPayloadAttributes;
use alloy_consensus::{EMPTY_ROOT_HASH, Header, TxEnvelope, proofs::calculate_transaction_root};
use alloy_eips::eip7685::EMPTY_REQUESTS_HASH;
use alloy_primitives::{B256, Bytes, U256};
use alloy_rlp::Decodable;
use alloy_rpc_types_engine::ExecutionPayloadV1;
use protocol::shasta::{
    PayloadAttributesInput, build_payload_attributes_with_id, constants::MAX_BLOCK_GAS_LIMIT,
};

use crate::codec::{WhitelistExecutionPayloadEnvelope, decompress_tx_list};

/// Most transactions that fit in a block, at 21,000 gas each.
const MAX_BLOCK_TRANSACTIONS: usize =
    ((MAX_BLOCK_GAS_LIMIT + ANCHOR_V3_V4_GAS_LIMIT) / 21_000) as usize;

/// Build the [`TaikoPayloadAttributes`] submitted to the driver for a preconfirmation block.
///
/// `tx_list` carries the already-decompressed transaction list bytes; the L1 origin
/// `signature` is zeroed for local builds and carries the sequencer signature for
/// P2P imports.
pub(crate) fn build_driver_payload(
    execution_payload: &ExecutionPayloadV1,
    tx_list: Vec<u8>,
    is_forced_inclusion: bool,
    signature: [u8; 65],
) -> TaikoPayloadAttributes {
    build_payload_attributes_with_id(
        PayloadAttributesInput {
            beneficiary: execution_payload.fee_recipient,
            timestamp: execution_payload.timestamp,
            mix_hash: execution_payload.prev_randao,
            gas_limit: execution_payload.gas_limit,
            tx_list: Some(Bytes::from(tx_list)),
            extra_data: execution_payload.extra_data.clone(),
            base_fee_per_gas: execution_payload.base_fee_per_gas,
            block_number: execution_payload.block_number,
            l1_block_height: None,
            l1_block_hash: None,
            is_forced_inclusion,
            signature,
            // Always zero before Etna, so a root in the envelope is ignored, as in the Go driver.
            parent_beacon_block_root: None,
            anchor_transaction: None,
        },
        &execution_payload.parent_hash,
    )
}

/// Build the wire [`ExecutionPayloadV1`] view of an executed L2 block header.
///
/// `base_fee_per_gas` is caller-resolved because the header field is optional, and
/// `transactions` carries the single compressed tx-list entry used on the wire.
pub(crate) fn execution_payload_from_header(
    header: &alloy_rpc_types::Header,
    base_fee_per_gas: u64,
    transactions: Vec<Bytes>,
) -> ExecutionPayloadV1 {
    ExecutionPayloadV1 {
        parent_hash: header.parent_hash,
        fee_recipient: header.beneficiary,
        state_root: header.state_root,
        receipts_root: header.receipts_root,
        logs_bloom: header.logs_bloom,
        prev_randao: header.mix_hash,
        block_number: header.number,
        gas_limit: header.gas_limit,
        gas_used: header.gas_used,
        timestamp: header.timestamp,
        extra_data: header.extra_data.clone(),
        base_fee_per_gas: U256::from(base_fee_per_gas),
        block_hash: header.hash,
        transactions,
    }
}

/// Whether the fields of an Unzen envelope hash to its block hash.
///
/// Also false for an envelope without the execution roots, or with a transaction that the block
/// dropped, so false does not prove that the envelope was altered.
pub(crate) fn matches_block_hash(envelope: &WhitelistExecutionPayloadEnvelope) -> bool {
    let payload = &envelope.execution_payload;
    let [tx_list] = payload.transactions.as_slice() else {
        return false;
    };
    let Some(transactions_root) = transactions_root(tx_list) else {
        return false;
    };
    payload.clone().into_block_raw_with_transactions_root(transactions_root).is_ok_and(|block| {
        let header = Header {
            difficulty: envelope.header_difficulty.unwrap_or_default(),
            withdrawals_root: Some(EMPTY_ROOT_HASH),
            blob_gas_used: Some(0),
            excess_blob_gas: Some(0),
            parent_beacon_block_root: Some(B256::ZERO),
            requests_hash: Some(EMPTY_REQUESTS_HASH),
            ..block.header
        };
        header.hash_slow() == payload.block_hash
    })
}

/// Transactions root of a compressed tx list, or `None` if no block can hold the list.
fn transactions_root(tx_list: &[u8]) -> Option<B256> {
    let tx_list = decompress_tx_list(tx_list).ok()?;
    let mut rest = tx_list.as_slice();
    let mut items = alloy_rlp::Header::decode_bytes(&mut rest, true).ok()?;
    let mut transactions = Vec::new();
    while !items.is_empty() {
        if transactions.len() == MAX_BLOCK_TRANSACTIONS {
            return None;
        }
        transactions.push(TxEnvelope::decode(&mut items).ok()?);
    }
    rest.is_empty().then(|| calculate_transaction_root(&transactions))
}

#[cfg(test)]
pub(crate) mod tests {
    use alloy_consensus::{SignableTransaction, TxLegacy};
    use alloy_primitives::{Address, Bloom, Signature};

    use super::*;

    /// A Taiko Mainnet block after Unzen.
    pub(crate) fn mainnet_block() -> alloy_rpc_types::Block {
        serde_json::from_str(include_str!("../testdata/mainnet_unzen_block.json")).unwrap()
    }

    /// The response that a node builds for [`mainnet_block`].
    pub(crate) fn mainnet_response() -> WhitelistExecutionPayloadEnvelope {
        let block = mainnet_block();
        let transactions: Vec<TxEnvelope> =
            block.transactions.into_transactions().map(Into::into).collect();
        response(&block.header, &alloy_rlp::encode(&transactions))
    }

    fn response(
        header: &alloy_rpc_types::Header,
        tx_list: &[u8],
    ) -> WhitelistExecutionPayloadEnvelope {
        WhitelistExecutionPayloadEnvelope {
            end_of_sequencing: None,
            is_forced_inclusion: None,
            parent_beacon_block_root: None,
            header_difficulty: Some(header.difficulty),
            execution_payload: execution_payload_from_header(
                header,
                header.base_fee_per_gas.unwrap(),
                vec![compress(tx_list)],
            ),
            signature: None,
        }
    }

    fn compress(data: &[u8]) -> Bytes {
        let mut encoder = flate2::write::ZlibEncoder::new(Vec::new(), Default::default());
        std::io::Write::write_all(&mut encoder, data).unwrap();
        encoder.finish().unwrap().into()
    }

    /// Whether `tx_list` matches the header of a block that holds `count` legacy transactions.
    fn matches(count: usize, tx_list: impl Fn(Vec<TxEnvelope>) -> Vec<u8>) -> bool {
        let transaction = TxLegacy::default().into_signed(Signature::test_signature()).into();
        let transactions = vec![transaction; count];
        let header = alloy_rpc_types::Header::new(Header {
            transactions_root: calculate_transaction_root(&transactions),
            ..mainnet_block().header.inner
        });
        matches_block_hash(&response(&header, &tx_list(transactions)))
    }

    #[test]
    fn only_the_unaltered_response_matches() {
        assert!(matches_block_hash(&mainnet_response()));

        type Alter = fn(&mut WhitelistExecutionPayloadEnvelope);
        let alterations: [(&str, Alter); 16] = [
            ("header_difficulty", |r| r.header_difficulty = None),
            ("parent_hash", |r| r.execution_payload.parent_hash = B256::ZERO),
            ("fee_recipient", |r| r.execution_payload.fee_recipient = Address::ZERO),
            ("state_root", |r| r.execution_payload.state_root = B256::ZERO),
            ("receipts_root", |r| r.execution_payload.receipts_root = B256::ZERO),
            ("logs_bloom", |r| r.execution_payload.logs_bloom = Bloom::repeat_byte(1)),
            ("prev_randao", |r| r.execution_payload.prev_randao = B256::ZERO),
            ("block_number", |r| r.execution_payload.block_number += 1),
            ("gas_limit", |r| r.execution_payload.gas_limit += 1),
            ("gas_used", |r| r.execution_payload.gas_used += 1),
            ("timestamp", |r| r.execution_payload.timestamp += 1),
            ("extra_data", |r| r.execution_payload.extra_data = Bytes::new()),
            ("base_fee", |r| r.execution_payload.base_fee_per_gas += U256::from(1)),
            ("block_hash", |r| r.execution_payload.block_hash = B256::ZERO),
            ("no tx list", |r| r.execution_payload.transactions.clear()),
            ("tx list", |r| r.execution_payload.transactions = vec![compress(&[0xc0])]),
        ];
        for (field, alter) in alterations {
            let mut altered = mainnet_response();
            alter(&mut altered);
            assert!(!matches_block_hash(&altered), "{field}");
        }
    }

    /// An execution engine can refuse these lists, so they must not count as the signed block.
    #[test]
    fn malformed_tx_list_does_not_match() {
        assert!(matches(1, alloy_rlp::encode));
        assert!(!matches(1, |txs| [alloy_rlp::encode(txs).as_slice(), &[0]].concat()));
        // ZlibTxListCodec accepts a legacy transaction that is wrapped in a byte string.
        assert!(!matches(1, |txs| {
            alloy_rlp::encode(vec![Bytes::from(alloy_rlp::encode(&txs[0]))])
        }));
    }

    #[test]
    fn tx_list_longer_than_a_block_does_not_match() {
        assert!(matches(MAX_BLOCK_TRANSACTIONS, alloy_rlp::encode));
        assert!(!matches(MAX_BLOCK_TRANSACTIONS + 1, alloy_rlp::encode));
    }
}
