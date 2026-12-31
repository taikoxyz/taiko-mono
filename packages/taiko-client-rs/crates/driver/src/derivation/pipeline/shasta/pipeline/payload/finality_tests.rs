use super::*;
use std::sync::Arc;

use alethia_reth_primitives::payload::attributes::RpcL1Origin;
use alloy_consensus::{SignableTransaction, TxLegacy, transaction::Recovered};
use alloy_primitives::Signature;
use alloy_provider::ProviderBuilder;
use alloy_rpc_types::{BlockTransactions, TransactionInfo, eth::Block as RpcBlock};
use alloy_rpc_types_engine::ForkchoiceState;
use alloy_transport::mock::Asserter;
use protocol::shasta::constants::TAIKO_MAINNET_CHAIN_ID;
use rpc::blob::BlobDataSource;

use crate::{
    sync::error::EngineSubmissionError,
    test_support::{
        RecordedRequests, mock_client_with_asserters, push_geth_server_error, recording_rpc_client,
        sample_engine_outcome, sample_payload,
    },
};

struct CanonicalRefreshFixture {
    pipeline: ShastaDerivationPipeline,
    meta: BundleMeta,
    blocks: Vec<KnownCanonicalBlock>,
    l2: Asserter,
    engine: Asserter,
    requests: RecordedRequests,
}

fn block_at(number: u64) -> RpcBlock<TxEnvelope> {
    sample_engine_outcome(number).block
}

async fn finality_fixture() -> CanonicalRefreshFixture {
    let l2 = Asserter::new();
    let engine = Asserter::new();
    let (auth_client, requests) = recording_rpc_client(engine.clone());
    let mut client =
        mock_client_with_asserters(Asserter::new(), l2.clone(), engine.clone(), Address::ZERO);
    client.l2_auth_provider =
        ProviderBuilder::new().disable_recommended_fillers().connect_client(auth_client);
    l2.push_success(&TAIKO_MAINNET_CHAIN_ID);
    l2.push_success(&TAIKO_MAINNET_CHAIN_ID);
    let blob_source = Arc::new(BlobDataSource::new(None, None, true).await.unwrap());
    let pipeline = ShastaDerivationPipeline::new(client, blob_source, U256::ZERO).await.unwrap();
    let meta = BundleMeta {
        proposal_id: 11,
        last_finalized_proposal: Some(FinalizedProposal { id: 9, block_hash: block_at(10).hash() }),
        proposal_timestamp: 100,
        l1_block_number: 100,
        l1_block_hash: B256::repeat_byte(0x11),
        origin_block_number: 99,
        proposer: Address::ZERO,
        basefee_sharing_pctg: 0,
    };
    let blocks = vec![KnownCanonicalBlock {
        payload: sample_payload(20),
        outcome: sample_engine_outcome(20),
        is_final_block: true,
    }];
    CanonicalRefreshFixture { pipeline, meta, blocks, l2, engine, requests }
}

async fn canonical_refresh_fixture() -> CanonicalRefreshFixture {
    let fixture = finality_fixture().await;
    fixture.origin_updates();
    fixture
}

impl CanonicalRefreshFixture {
    async fn refresh(&self) -> Result<(), DerivationError> {
        self.pipeline.update_canonical_proposal_origins(&self.meta, &self.blocks).await
    }

    fn origin_updates(&self) {
        // Origin lookup, origin update, confirmed-head update, and proposal mapping write.
        self.l2.push_success(&None::<RpcL1Origin>);
        self.engine.push_success(&None::<RpcL1Origin>);
        self.engine.push_success(&U256::from(20));
        self.engine.push_success(&U256::from(11));
    }

    fn checkpoint_rpc_failure(&self, mapping: bool) {
        if mapping {
            self.engine.push_failure_msg("mapping temporarily unavailable");
        } else {
            self.engine.push_success(&Some(U256::from(10)));
            self.l2.push_failure_msg("checkpoint temporarily unavailable");
        }
    }

    fn checkpoint(&self) {
        self.engine.push_success(&Some(U256::from(10)));
        self.l2.push_success(&Some(block_at(10)));
    }

    fn forkchoice_response(&self, status: &str) {
        self.engine.push_success(&serde_json::json!({
            "payloadStatus": { "status": status, "latestValidHash": null,
                "validationError": if status == "INVALID" { Some("unknown head") } else { None } },
            "payloadId": null,
        }));
    }

    fn assert_no_forkchoice(&self) {
        assert!(
            self.requests
                .lock()
                .unwrap()
                .iter()
                .all(|(method, _)| method != "engine_forkchoiceUpdatedV2")
        );
        assert!(self.engine.read_q().is_empty());
        assert!(self.l2.read_q().is_empty());
    }
}

#[tokio::test]
async fn canonical_origin_refresh_advances_finality_without_rewinding_unsafe_head() {
    let fixture = canonical_refresh_fixture().await;
    fixture.checkpoint();
    fixture.l2.push_success(&Some(block_at(8)));
    fixture.l2.push_success(&Some(block_at(30)));
    fixture.forkchoice_response("VALID");

    fixture.refresh().await.unwrap();

    let requests = fixture.requests.lock().unwrap();
    let (method, params) = requests.last().unwrap();
    assert_eq!(method, "engine_forkchoiceUpdatedV2");
    let state: ForkchoiceState = serde_json::from_value(params[0].clone()).unwrap();
    assert_eq!(state.head_block_hash, block_at(30).hash());
    assert_eq!(state.safe_block_hash, block_at(10).hash());
    assert_eq!(state.finalized_block_hash, block_at(10).hash());
    assert!(params[1].is_null(), "finality refresh must not build another payload");
    assert_eq!(requests.len(), 5, "origins and mapping must be written before forkchoice");
    assert!(fixture.engine.read_q().is_empty());
    assert!(fixture.l2.read_q().is_empty());
}

#[tokio::test]
async fn canonical_origin_refresh_preserves_equal_or_newer_finality() {
    for finalized_number in [10, 12] {
        let fixture = canonical_refresh_fixture().await;
        fixture.checkpoint();
        fixture.l2.push_success(&Some(block_at(finalized_number)));
        fixture.refresh().await.unwrap();
        fixture.assert_no_forkchoice();
    }
}

#[tokio::test]
async fn canonical_origin_refresh_tolerates_unresolved_checkpoints() {
    for missing in 0..3 {
        let mut fixture = canonical_refresh_fixture().await;
        match missing {
            0 => fixture.meta.last_finalized_proposal = None,
            1 => fixture.engine.push_success(&None::<U256>),
            _ => {
                fixture.engine.push_success(&Some(U256::from(10)));
                fixture.l2.push_success(&None::<RpcBlock<TxEnvelope>>);
            }
        }
        fixture.refresh().await.unwrap();
        fixture.assert_no_forkchoice();
    }
}

#[tokio::test]
async fn canonical_origin_refresh_skips_block_with_other_hash_than_inbox_finalized() {
    let mut fixture = canonical_refresh_fixture().await;
    fixture.meta.last_finalized_proposal.as_mut().unwrap().block_hash = B256::repeat_byte(0xff);
    fixture.checkpoint();
    fixture.refresh().await.expect("a different local block must not stop derivation");
    fixture.assert_no_forkchoice();
}

#[tokio::test]
async fn canonical_origin_refresh_handles_first_finality() {
    for geth in [false, true] {
        let fixture = canonical_refresh_fixture().await;
        fixture.checkpoint();
        if geth {
            push_geth_server_error(&fixture.l2, "finalized block not found");
        } else {
            fixture.l2.push_success(&None::<RpcBlock<TxEnvelope>>);
        }
        fixture.l2.push_success(&Some(block_at(30)));
        fixture.forkchoice_response("VALID");
        fixture.refresh().await.unwrap();
        assert_eq!(
            fixture.requests.lock().unwrap().last().unwrap().0,
            "engine_forkchoiceUpdatedV2"
        );
        assert!(fixture.engine.read_q().is_empty());
        assert!(fixture.l2.read_q().is_empty());
    }
}

#[tokio::test]
async fn canonical_origin_refresh_retries_nonvalid_forkchoice() {
    for status in ["SYNCING", "INVALID", "ACCEPTED"] {
        let fixture = canonical_refresh_fixture().await;
        fixture.checkpoint();
        fixture.l2.push_success(&Some(block_at(8)));
        fixture.l2.push_success(&Some(block_at(30)));
        fixture.forkchoice_response(status);
        let result = fixture.refresh().await;
        assert!(
            matches!(
                result,
                Err(DerivationError::Engine(
                    EngineSubmissionError::EngineSyncing(30) |
                        EngineSubmissionError::UnexpectedPayloadStatus(30, _)
                ))
            ),
            "forkchoice {status} must remain retryable: {result:?}"
        );
    }
}

#[tokio::test]
async fn canonical_origin_refresh_retries_missing_head() {
    let fixture = canonical_refresh_fixture().await;
    fixture.checkpoint();
    fixture.l2.push_success(&Some(block_at(8)));
    fixture.l2.push_success(&None::<RpcBlock<TxEnvelope>>);
    let result = fixture.refresh().await;
    assert!(result.is_err(), "missing current head must not use the older proposal head");
    fixture.assert_no_forkchoice();
}

#[tokio::test]
async fn canonical_origin_refresh_retries_checkpoint_rpc_errors() {
    for mapping in [true, false] {
        let fixture = canonical_refresh_fixture().await;
        fixture.checkpoint_rpc_failure(mapping);
        let result = fixture.refresh().await;
        assert!(
            matches!(result, Err(DerivationError::Rpc(_))),
            "checkpoint RPC error must remain retryable: {result:?}"
        );
        fixture.assert_no_forkchoice();

        // Origin persistence on the failed attempt must not prevent retrying the same proposal.
        fixture.origin_updates();
        fixture.checkpoint();
        fixture.l2.push_success(&Some(block_at(8)));
        fixture.l2.push_success(&Some(block_at(30)));
        fixture.forkchoice_response("VALID");
        fixture.refresh().await.unwrap();
        assert_eq!(
            fixture.requests.lock().unwrap().last().unwrap().0,
            "engine_forkchoiceUpdatedV2"
        );
        assert!(fixture.engine.read_q().is_empty());
        assert!(fixture.l2.read_q().is_empty());
    }
}

#[tokio::test]
async fn canonical_block_must_be_the_one_its_origin_records() {
    let fixture = finality_fixture().await;
    let anchor_tx: TxEnvelope = TxLegacy::default().into_signed(Signature::test_signature()).into();
    let mut block = block_at(20);
    block.header.base_fee_per_gas = Some(0);
    block.transactions = BlockTransactions::Full(vec![anchor_tx.clone()]);
    let block = block.map_transactions(|tx| {
        let tx = Recovered::new_unchecked(tx, Address::ZERO);
        RpcTransaction::from_transaction(tx, TransactionInfo::default())
    });
    let mut derived = BlockDerivationContext {
        payload: sample_payload(20),
        anchor_tx,
        parent_hash: B256::ZERO,
        block_number: 20,
        anchor_block_number: 0,
        is_final_block: true,
    };
    let derived_origin = derived.payload.l1_origin.as_mut().unwrap();
    derived_origin.build_payload_args_id = [1; 8];
    let derived_origin = derived_origin.clone();

    for (l2_block_hash, canonical) in [(block.header.hash, true), (B256::ZERO, false)] {
        let origin = RpcL1Origin { l2_block_hash, ..derived_origin.clone() };
        fixture.l2.push_success(&Some(origin));
        fixture.l2.push_success(&Some(block.clone()));
        let verified =
            fixture.pipeline.verify_canonical_block(&fixture.meta, &derived).await.unwrap();
        assert_eq!(verified.is_some(), canonical, "origin hash {l2_block_hash}");
    }
}

#[tokio::test]
async fn payload_building_tolerates_checkpoint_rpc_errors() {
    for mapping in [true, false] {
        let fixture = finality_fixture().await;
        fixture.checkpoint_rpc_failure(mapping);
        let mut state = ParentState {
            header: block_at(20).header.inner,
            parent_block_time_delta_secs: 0,
            anchor_block_number: 0,
            shasta_fork_timestamp: 0,
            min_base_fee_to_clamp: 0,
            chain_id: 0,
        };
        let result = fixture
            .pipeline
            .build_payloads_from_sources(
                Vec::new(),
                &fixture.meta,
                &mut state,
                &fixture.pipeline.rpc,
            )
            .await;
        assert!(
            result.is_ok(),
            "checkpoint RPC errors must not block payload building: {result:?}"
        );
        fixture.assert_no_forkchoice();
    }
}
