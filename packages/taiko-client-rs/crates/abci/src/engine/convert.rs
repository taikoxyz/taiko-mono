//! Conversion between Engine API execution payloads and [`ExecutionBlock`]s, and the build
//! attributes that re-execute a block. No I/O.

use alethia_reth_primitives::payload::attributes::TaikoPayloadAttributes;
use alloy_consensus::{
    EMPTY_OMMER_ROOT_HASH, EMPTY_ROOT_HASH, Header, TxEnvelope, constants::MAXIMUM_EXTRA_DATA_SIZE,
    proofs::ordered_trie_root_encoded,
};
use alloy_eips::{eip2718::Decodable2718, eip7685::EMPTY_REQUESTS_HASH};
use alloy_primitives::{B64, B256, Bytes, U256, keccak256};
use alloy_rpc_types_engine::{ExecutionPayloadV2, ExecutionPayloadV3, ExecutionPayloadV4};
use protocol::shasta::{PayloadAttributesInput, build_payload_attributes, encode_transactions};

use super::EngineError;
use crate::envelope::ExecutionBlock;

/// Rebuilds an Etna header with zero difficulty and verifies the payload hash. The block access
/// list keeps only its hash, in the header.
pub fn block_from_payload(
    p: &ExecutionPayloadV4,
    parent_beacon_block_root: B256,
) -> Result<ExecutionBlock, EngineError> {
    let ExecutionPayloadV4 {
        payload_inner:
            ExecutionPayloadV3 {
                payload_inner: ExecutionPayloadV2 { payload_inner: v1, withdrawals },
                blob_gas_used,
                excess_blob_gas,
            },
        block_access_list,
        slot_number,
    } = p;
    if !withdrawals.is_empty() {
        return Err(EngineError::Withdrawals(withdrawals.len()));
    }
    if (*blob_gas_used, *excess_blob_gas) != (0, 0) {
        return Err(EngineError::BlobGas {
            blob_gas_used: *blob_gas_used,
            excess_blob_gas: *excess_blob_gas,
        });
    }
    let base_fee = u64::try_from(v1.base_fee_per_gas)
        .map_err(|_| EngineError::BaseFeeOverflow(v1.base_fee_per_gas))?;
    check_extra_data(&v1.extra_data)?;

    let header = Header {
        block_access_list_hash: Some(keccak256(block_access_list)),
        slot_number: Some(*slot_number),
        parent_hash: v1.parent_hash,
        ommers_hash: EMPTY_OMMER_ROOT_HASH,
        beneficiary: v1.fee_recipient,
        state_root: v1.state_root,
        transactions_root: ordered_trie_root_encoded(&v1.transactions),
        receipts_root: v1.receipts_root,
        logs_bloom: v1.logs_bloom,
        difficulty: U256::ZERO,
        number: v1.block_number,
        gas_limit: v1.gas_limit,
        gas_used: v1.gas_used,
        timestamp: v1.timestamp,
        extra_data: v1.extra_data.clone(),
        mix_hash: v1.prev_randao,
        nonce: B64::ZERO,
        base_fee_per_gas: Some(base_fee),
        withdrawals_root: Some(EMPTY_ROOT_HASH),
        blob_gas_used: Some(0),
        excess_blob_gas: Some(0),
        parent_beacon_block_root: Some(parent_beacon_block_root),
        requests_hash: Some(EMPTY_REQUESTS_HASH),
    };
    let computed = header.hash_slow();
    if computed != v1.block_hash {
        return Err(EngineError::BlockHashMismatch { expected: v1.block_hash, computed });
    }
    Ok(ExecutionBlock { header, transactions: v1.transactions.clone() })
}

/// The `engine_forkchoiceUpdatedV4` attributes under which the EL rebuilds `b` from its own
/// inputs: its header fields, with its transactions as a given list. Blocks carry only the hash
/// of their block access list, so this rebuild is how an import learns the list.
///
/// Rejects any header [`block_from_payload`] could not have produced. The values of
/// `block_access_list_hash` and `slot_number` are [`crate::rules::check_fixed_fields`]'s to check.
pub fn rebuild_attributes(b: &ExecutionBlock) -> Result<TaikoPayloadAttributes, EngineError> {
    let h = &b.header;
    let root =
        h.parent_beacon_block_root.ok_or(EngineError::NotEtnaShaped("parent_beacon_block_root"))?;
    let base_fee = h.base_fee_per_gas.ok_or(EngineError::NotEtnaShaped("base_fee_per_gas"))?;
    let slot_number = h.slot_number.ok_or(EngineError::NotEtnaShaped("slot_number"))?;
    etna_field("block_access_list_hash", h.block_access_list_hash.is_some())?;
    etna_field("requests_hash", h.requests_hash == Some(EMPTY_REQUESTS_HASH))?;
    etna_field("blob_gas_used", h.blob_gas_used == Some(0))?;
    etna_field("excess_blob_gas", h.excess_blob_gas == Some(0))?;
    etna_field("withdrawals_root", h.withdrawals_root == Some(EMPTY_ROOT_HASH))?;
    etna_field("ommers_hash", h.ommers_hash == EMPTY_OMMER_ROOT_HASH)?;
    etna_field("nonce", h.nonce == B64::ZERO)?;
    etna_field(
        "transactions_root",
        h.transactions_root == ordered_trie_root_encoded(&b.transactions),
    )?;
    check_extra_data(&h.extra_data)?;
    etna_field("difficulty", h.difficulty.is_zero())?;
    let transactions = b
        .transactions
        .iter()
        .enumerate()
        .map(|(index, tx)| {
            TxEnvelope::decode_2718_exact(tx)
                .map_err(|_| EngineError::UndecodableTransaction(index))
        })
        .collect::<Result<Vec<_>, _>>()?;

    let mut attrs = build_payload_attributes(PayloadAttributesInput {
        beneficiary: h.beneficiary,
        timestamp: h.timestamp,
        mix_hash: h.mix_hash,
        gas_limit: h.gas_limit,
        tx_list: Some(encode_transactions(&transactions)),
        extra_data: h.extra_data.clone(),
        base_fee_per_gas: U256::from(base_fee),
        block_number: h.number,
        l1_block_height: None,
        l1_block_hash: None,
        is_forced_inclusion: false,
        signature: [0; 65],
        parent_beacon_block_root: Some(root),
        anchor_transaction: None,
    });
    attrs.payload_attributes.slot_number = Some(slot_number);
    attrs.payload_attributes.target_gas_limit = Some(h.gas_limit);
    Ok(attrs)
}

/// `Ok` iff `ok`, else [`EngineError::NotEtnaShaped`] naming `field`.
fn etna_field(field: &'static str, ok: bool) -> Result<(), EngineError> {
    if ok { Ok(()) } else { Err(EngineError::NotEtnaShaped(field)) }
}

/// Rejects an `extraData` longer than the EL's 32-byte cap.
fn check_extra_data(extra_data: &Bytes) -> Result<(), EngineError> {
    etna_field("extra_data", extra_data.len() <= MAXIMUM_EXTRA_DATA_SIZE)
}

#[cfg(test)]
mod tests {
    use super::*;
    use alloy_consensus::{SignableTransaction, TxEip1559, TxLegacy};
    use alloy_eips::{eip2718::Encodable2718, eip4895::Withdrawal};
    use alloy_primitives::{Address, Bloom, Signature, TxKind, bytes};
    use alloy_rpc_types_engine::ExecutionPayloadV1;

    /// Pinned alethia-reth `engine_getPayloadV6` output for a devnet block 1, the build's
    /// `parentBeaconBlockRoot`, and the `transactionsRoot` and `blockAccessListHash` the EL's
    /// header reports after import.
    const GOLDEN: &str = include_str!("testdata/etna_block_1.json");

    #[derive(serde::Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct Golden {
        #[serde(rename = "executionPayload")]
        payload: ExecutionPayloadV4,
        #[serde(rename = "parentBeaconBlockRoot")]
        root: B256,
        transactions_root: B256,
        block_access_list_hash: B256,
    }

    fn golden() -> Golden {
        serde_json::from_str(GOLDEN).expect("valid Amsterdam block fixture")
    }

    fn v1(payload: &ExecutionPayloadV4) -> &ExecutionPayloadV1 {
        &payload.payload_inner.payload_inner.payload_inner
    }

    /// A legacy and an EIP-1559 transaction; signatures are not checked here.
    fn transactions() -> Vec<Bytes> {
        let signature = Signature::new(U256::from(1), U256::from(1), false);
        let legacy = TxLegacy {
            chain_id: Some(167_001),
            nonce: 7,
            gas_price: 1_000_000_000,
            gas_limit: 21_000,
            to: TxKind::Call(Address::repeat_byte(0x33)),
            value: U256::from(1),
            input: Bytes::new(),
        };
        let eip1559 = TxEip1559 {
            chain_id: 167_001,
            nonce: 8,
            gas_limit: 21_000,
            max_fee_per_gas: 2_000_000_000,
            max_priority_fee_per_gas: 1,
            to: TxKind::Call(Address::repeat_byte(0x34)),
            value: U256::from(2),
            access_list: Default::default(),
            input: bytes!("abcd"),
        };
        vec![
            TxEnvelope::Legacy(legacy.into_signed(signature)).encoded_2718().into(),
            TxEnvelope::Eip1559(eip1559.into_signed(signature)).encoded_2718().into(),
        ]
    }

    /// An Etna-shaped Amsterdam block with two transactions.
    fn etna_block() -> ExecutionBlock {
        let transactions = transactions();
        let header = Header {
            block_access_list_hash: Some(keccak256(access_list())),
            slot_number: Some(42),
            parent_hash: B256::repeat_byte(0x01),
            ommers_hash: EMPTY_OMMER_ROOT_HASH,
            beneficiary: Address::repeat_byte(0x03),
            state_root: B256::repeat_byte(0x04),
            transactions_root: ordered_trie_root_encoded(&transactions),
            receipts_root: B256::repeat_byte(0x05),
            logs_bloom: Bloom::repeat_byte(0x06),
            difficulty: U256::ZERO,
            number: 42,
            gas_limit: 45_000_000,
            gas_used: 63_000,
            timestamp: 1_791_526_500,
            extra_data: bytes!("64000000000002000000000007" "00000000000000000000000000000001"),
            mix_hash: B256::repeat_byte(0x07),
            nonce: B64::ZERO,
            base_fee_per_gas: Some(25_000_000),
            withdrawals_root: Some(EMPTY_ROOT_HASH),
            blob_gas_used: Some(0),
            excess_blob_gas: Some(0),
            parent_beacon_block_root: Some(B256::repeat_byte(0x5a)),
            requests_hash: Some(EMPTY_REQUESTS_HASH),
        };
        ExecutionBlock { header, transactions }
    }

    /// The opaque block access list bytes of [`etna_block`].
    fn access_list() -> Bytes {
        bytes!("f84bc0c0")
    }

    /// The `engine_getPayloadV6` payload an EL returns for `b` with access list `bal`.
    fn payload_of(b: &ExecutionBlock, bal: Bytes) -> ExecutionPayloadV4 {
        let h = &b.header;
        ExecutionPayloadV4 {
            payload_inner: ExecutionPayloadV3 {
                payload_inner: ExecutionPayloadV2 {
                    payload_inner: ExecutionPayloadV1 {
                        parent_hash: h.parent_hash,
                        fee_recipient: h.beneficiary,
                        state_root: h.state_root,
                        receipts_root: h.receipts_root,
                        logs_bloom: h.logs_bloom,
                        prev_randao: h.mix_hash,
                        block_number: h.number,
                        gas_limit: h.gas_limit,
                        gas_used: h.gas_used,
                        timestamp: h.timestamp,
                        extra_data: h.extra_data.clone(),
                        base_fee_per_gas: U256::from(h.base_fee_per_gas.unwrap()),
                        block_hash: h.hash_slow(),
                        transactions: b.transactions.clone(),
                    },
                    withdrawals: Vec::new(),
                },
                blob_gas_used: 0,
                excess_blob_gas: 0,
            },
            block_access_list: bal,
            slot_number: h.slot_number.unwrap(),
        }
    }

    fn withdrawal() -> Withdrawal {
        Withdrawal { index: 0, validator_index: 1, address: Address::repeat_byte(0x09), amount: 1 }
    }

    #[test]
    fn golden_alethia_reth_payload_reproduces_its_block_hash() {
        let g = golden();
        let block = block_from_payload(&g.payload, g.root).expect("golden converts");

        let h = &block.header;
        let p = v1(&g.payload);
        assert_eq!(h.hash_slow(), p.block_hash);
        assert_eq!(h.difficulty, U256::ZERO);
        assert_eq!(h.transactions_root, g.transactions_root);
        assert_eq!(h.block_access_list_hash, Some(g.block_access_list_hash));
        assert_eq!(h.slot_number, Some(h.number));
        assert_eq!(h.number, 1);
        assert_eq!(h.parent_beacon_block_root, Some(g.root));
        assert_eq!(h.requests_hash, Some(EMPTY_REQUESTS_HASH));
        assert_eq!(block.transactions, p.transactions);
        assert_eq!(block.transactions.len(), 1);
    }

    /// Only the access list's hash reaches the block, so Comet and blobs never carry the list.
    #[test]
    fn golden_block_bytes_carry_no_access_list() {
        let g = golden();
        let block = block_from_payload(&g.payload, g.root).expect("golden converts");
        let bal = g.payload.block_access_list.as_ref();
        assert!(bal.len() > 32, "the system calls give block 1 a nontrivial access list");
        let encoded = alloy_rlp::encode(&block);
        assert!(!encoded.windows(bal.len()).any(|window| window == bal));
    }

    /// The golden block, rebuilt from its own inputs, asks the EL for exactly that block.
    #[test]
    fn golden_block_rebuild_attributes_reproduce_its_inputs() {
        let g = golden();
        let block = block_from_payload(&g.payload, g.root).expect("golden converts");
        let p = v1(&g.payload);
        let attrs = rebuild_attributes(&block).expect("golden block is Etna-shaped");

        let eth = &attrs.payload_attributes;
        assert_eq!(eth.timestamp, p.timestamp);
        assert_eq!(eth.prev_randao, p.prev_randao);
        assert_eq!(eth.suggested_fee_recipient, p.fee_recipient);
        assert_eq!(eth.withdrawals, Some(Vec::new()));
        assert_eq!(eth.parent_beacon_block_root, Some(g.root));
        assert_eq!(eth.slot_number, Some(1));
        assert_eq!(eth.target_gas_limit, Some(p.gas_limit));
        assert_eq!(attrs.base_fee_per_gas, p.base_fee_per_gas);
        let meta = &attrs.block_metadata;
        assert_eq!(
            (meta.beneficiary, meta.gas_limit, meta.timestamp, meta.mix_hash),
            (p.fee_recipient, p.gas_limit, U256::from(p.timestamp), p.prev_randao)
        );
        assert_eq!(meta.extra_data, p.extra_data);
        assert_eq!(attrs.anchor_transaction, None);
        // One typed transaction: a list holding its EIP-2718 bytes as one string.
        let tx = &p.transactions[0];
        let mut expected = Vec::new();
        alloy_rlp::Header { list: true, payload_length: alloy_rlp::Encodable::length(tx) }
            .encode(&mut expected);
        alloy_rlp::Encodable::encode(tx, &mut expected);
        assert_eq!(meta.tx_list, Some(Bytes::from(expected)));
    }

    /// The given list uses the block-body encoding: a legacy transaction is its own RLP list, a
    /// typed one an RLP string of its EIP-2718 bytes.
    #[test]
    fn rebuild_tx_list_uses_the_block_body_encoding() {
        let block = etna_block();
        let [legacy, typed] = &block.transactions[..] else { panic!("two transactions") };
        assert!(legacy[0] >= 0xc0 && typed[0] == 0x02);
        let mut items = legacy.to_vec();
        alloy_rlp::Encodable::encode(typed, &mut items);
        let mut expected = Vec::new();
        alloy_rlp::Header { list: true, payload_length: items.len() }.encode(&mut expected);
        expected.extend_from_slice(&items);

        let attrs = rebuild_attributes(&block).expect("Etna-shaped");
        assert_eq!(attrs.block_metadata.tx_list, Some(Bytes::from(expected)));
        assert_eq!(attrs.payload_attributes.slot_number, Some(42));
        assert_eq!(attrs.payload_attributes.target_gas_limit, Some(45_000_000));
        assert_eq!(attrs.base_fee_per_gas, U256::from(25_000_000));
        assert_eq!(attrs.l1_origin.block_id, U256::from(42));
    }

    #[test]
    fn an_empty_block_rebuilds_from_an_empty_given_list() {
        let mut block = etna_block();
        block.transactions.clear();
        block.header.transactions_root = EMPTY_ROOT_HASH;
        let attrs = rebuild_attributes(&block).expect("Etna-shaped");
        assert_eq!(attrs.block_metadata.tx_list, Some(Bytes::from_static(&[0xc0])));
    }

    #[test]
    fn rebuild_rejects_an_undecodable_transaction() {
        for (index, bad) in [(0, bytes!("02f801aa")), (1, Bytes::from(vec![0x7f; 300]))] {
            let mut block = etna_block();
            block.transactions[index] = bad;
            block.header.transactions_root = ordered_trie_root_encoded(&block.transactions);
            assert_eq!(
                rebuild_attributes(&block),
                Err(EngineError::UndecodableTransaction(index)),
                "transaction {index}"
            );
        }
    }

    #[test]
    fn golden_payload_round_trips_through_the_block() {
        let g = golden();
        let block = block_from_payload(&g.payload, g.root).expect("golden converts");
        assert_eq!(payload_of(&block, g.payload.block_access_list.clone()), g.payload);
    }

    #[test]
    fn block_round_trips_through_the_payload() {
        let block = etna_block();
        let payload = payload_of(&block, access_list());
        assert_eq!(block_from_payload(&payload, B256::repeat_byte(0x5a)), Ok(block));
    }

    #[test]
    fn empty_block_round_trips() {
        let mut block = etna_block();
        block.transactions.clear();
        block.header.transactions_root = EMPTY_ROOT_HASH;
        let payload = payload_of(&block, access_list());
        assert_eq!(block_from_payload(&payload, B256::repeat_byte(0x5a)), Ok(block));
    }

    #[test]
    fn wrong_block_hash_is_rejected() {
        let g = golden();
        let real = v1(&g.payload).block_hash;
        let mut payload = g.payload;
        payload.payload_inner.payload_inner.payload_inner.block_hash = B256::repeat_byte(0xee);
        assert_eq!(
            block_from_payload(&payload, g.root),
            Err(EngineError::BlockHashMismatch {
                expected: B256::repeat_byte(0xee),
                computed: real
            })
        );
    }

    #[test]
    fn root_is_bound_by_the_block_hash() {
        let g = golden();
        let wrong_root = block_from_payload(&g.payload, B256::repeat_byte(0x5b));
        assert!(matches!(wrong_root, Err(EngineError::BlockHashMismatch { .. })), "{wrong_root:?}");
    }

    #[test]
    fn access_list_and_slot_are_bound_by_the_block_hash() {
        type Mutation = fn(&mut ExecutionPayloadV4);
        let cases: [Mutation; 3] = [
            |p| p.block_access_list = bytes!("c0"),
            |p| p.block_access_list = Bytes::new(),
            |p| p.slot_number += 1,
        ];
        for mutate in cases {
            let g = golden();
            let mut payload = g.payload;
            mutate(&mut payload);
            let result = block_from_payload(&payload, g.root);
            assert!(matches!(result, Err(EngineError::BlockHashMismatch { .. })), "{result:?}");
        }
    }

    #[test]
    fn payload_with_withdrawals_is_rejected() {
        let g = golden();
        let mut payload = g.payload;
        payload.payload_inner.payload_inner.withdrawals = vec![withdrawal(), withdrawal()];
        assert_eq!(block_from_payload(&payload, g.root), Err(EngineError::Withdrawals(2)));
    }

    #[test]
    fn payload_with_blob_gas_is_rejected() {
        let g = golden();
        for (used, excess) in [(1, 0), (0, 1), (131_072, 393_216)] {
            let mut payload = g.payload.clone();
            payload.payload_inner.blob_gas_used = used;
            payload.payload_inner.excess_blob_gas = excess;
            assert_eq!(
                block_from_payload(&payload, g.root),
                Err(EngineError::BlobGas { blob_gas_used: used, excess_blob_gas: excess })
            );
        }
    }

    #[test]
    fn base_fee_over_u64_is_rejected() {
        let g = golden();
        let mut payload = g.payload;
        let fee = U256::from(u64::MAX) + U256::from(1);
        payload.payload_inner.payload_inner.payload_inner.base_fee_per_gas = fee;
        assert_eq!(block_from_payload(&payload, g.root), Err(EngineError::BaseFeeOverflow(fee)));
    }

    #[test]
    fn non_etna_headers_are_rejected() {
        type Mutation = fn(&mut Header);
        let cases: [(&str, Mutation); 16] = [
            ("difficulty", |h| h.difficulty = U256::from(1)),
            ("parent_beacon_block_root", |h| h.parent_beacon_block_root = None),
            ("requests_hash", |h| h.requests_hash = None),
            ("requests_hash", |h| h.requests_hash = Some(B256::repeat_byte(0x01))),
            ("blob_gas_used", |h| h.blob_gas_used = Some(1)),
            ("blob_gas_used", |h| h.blob_gas_used = None),
            ("excess_blob_gas", |h| h.excess_blob_gas = Some(1)),
            ("withdrawals_root", |h| h.withdrawals_root = Some(B256::repeat_byte(0x02))),
            ("withdrawals_root", |h| h.withdrawals_root = None),
            ("ommers_hash", |h| h.ommers_hash = B256::ZERO),
            ("nonce", |h| h.nonce = B64::with_last_byte(1)),
            ("transactions_root", |h| h.transactions_root = EMPTY_ROOT_HASH),
            ("base_fee_per_gas", |h| h.base_fee_per_gas = None),
            ("extra_data", |h| h.extra_data = Bytes::from(vec![0; 33])),
            ("block_access_list_hash", |h| h.block_access_list_hash = None),
            ("slot_number", |h| h.slot_number = None),
        ];
        assert!(rebuild_attributes(&etna_block()).is_ok());
        for (field, mutate) in cases {
            let mut block = etna_block();
            mutate(&mut block.header);
            assert_eq!(
                rebuild_attributes(&block),
                Err(EngineError::NotEtnaShaped(field)),
                "mutating {field}"
            );
        }
    }
}
