use super::*;
use crate::test_utils::consensus_mpt::{Fixture, genesis_doc};
use abci::{AccountWitness, L1Error, RawL1Header};
use alloy_primitives::{Address, U256};
use async_trait::async_trait;
use std::sync::Arc;

struct OwnL1(Arc<Fixture>);
#[async_trait]
impl L1Source for OwnL1 {
    async fn finalized_number(&self) -> Result<u64, L1Error> {
        Ok(self.0.snapshot.l1_block_number)
    }
    async fn canonical_hash(&self, number: u64) -> Result<B256, L1Error> {
        Ok(self.0.l1_headers[&number].hash())
    }
    async fn header(&self, number: u64) -> Result<RawL1Header, L1Error> {
        Ok(self.0.l1_headers[&number].clone())
    }
    async fn account_witness(
        &self,
        address: Address,
        slots: &[B256],
        number: u64,
    ) -> Result<AccountWitness, L1Error> {
        Ok(self.0.import_witness(address, slots, number))
    }
    async fn storage_at(&self, _: Address, _: B256, _: u64) -> Result<U256, L1Error> {
        panic!("unproven storage discovery forbidden during import")
    }
}

async fn authenticate(fx: &Arc<Fixture>, height: u64) -> Result<Checkpoint, ImportError> {
    authenticate_checkpoint(&genesis_doc(fx), height, &fx.params, &OwnL1(fx.clone())).await
}

/// The landing at `height` as the own L1 records it, with no trust root.
fn landed(fx: &Fixture, height: u64, parent_height: u64) -> Checkpoint {
    Checkpoint {
        landing: Landing {
            height,
            parent_height,
            generation: 0,
            el_hash: fx.headers[&height].hash_slow(),
            comet_hash: B256::from_slice(fx.blocks[&height].block.header.hash().as_bytes()),
        },
        start: 0,
        trust_height: 0,
        trust_hash: B256::ZERO,
    }
}

#[test]
fn nonlanded_and_other_generation_are_candidate_errors() {
    for record in [
        Landing {
            height: 12,
            parent_height: 0,
            generation: 1,
            el_hash: B256::ZERO,
            comet_hash: B256::ZERO,
        },
        Landing {
            height: 12,
            parent_height: 6,
            generation: 0,
            el_hash: B256::repeat_byte(1),
            comet_hash: B256::repeat_byte(2),
        },
    ] {
        assert!(matches!(
            validate_selected_landing(&record, 1, 6, 18),
            Err(ImportError::Candidate(_))
        ));
    }
}

/// The trust root is the latest landing, once it stands 17 above s; s must be above the start.
#[tokio::test]
async fn trust_root_is_the_latest_landing_17_above_s() {
    let mut fx = Fixture::new(6, 24);
    fx.advance_import_frontier(18, 6, 0);
    let early = Arc::new(fx);
    assert!(matches!(authenticate(&early, 6).await, Err(ImportError::Unavailable(_))));
    assert!(matches!(authenticate(&early, 0).await, Err(ImportError::Candidate(_))));
    let mut fx = Arc::try_unwrap(early).ok().unwrap();
    fx.advance_import_frontier(24, 18, 0);
    let fx = Arc::new(fx);
    assert_eq!(
        authenticate(&fx, 6).await,
        Ok(Checkpoint {
            trust_height: 24,
            trust_hash: B256::from_slice(fx.blocks[&24].block.header.hash().as_bytes()),
            ..landed(&fx, 6, 0)
        })
    );
    assert!(matches!(authenticate(&fx, 18).await, Err(ImportError::Unavailable(_))));
}

/// The context runs from the header floor through s, with q from s's own-L1 anchor.
#[tokio::test]
async fn el_context_links_the_landed_headers_and_takes_q_from_the_anchor() {
    let fx = Arc::new(Fixture::new(6, 6));
    let checkpoint = landed(&fx, 6, 0);
    let context = el_context(&checkpoint, &fx.params, &OwnL1(fx.clone()), async |n| {
        Ok(fx.headers[&n].clone())
    })
    .await
    .unwrap();
    let anchor = &fx.anchors[&6].inbox;
    assert_eq!(context.finalized_height, anchor.last_checkpoint_height);
    assert_eq!(context.finalized_hash, anchor.last_checkpoint_hash);
    assert_eq!(context.headers, (0..=6).map(|n| fx.headers[&n].clone()).collect::<Vec<_>>());
}

/// The EL source is untrusted: a header off the landed chain is a bad candidate.
#[tokio::test]
async fn el_source_off_the_landed_chain_is_a_candidate() {
    let fx = Arc::new(Fixture::new(6, 6));
    let checkpoint = landed(&fx, 6, 0);
    for changed in [6, 3] {
        let result = el_context(&checkpoint, &fx.params, &OwnL1(fx.clone()), async |n| {
            let mut header = fx.headers[&n].clone();
            if n == changed {
                header.timestamp += 1;
            }
            Ok(header)
        })
        .await;
        assert!(matches!(result, Err(ImportError::Candidate(_))), "{changed}: {result:?}");
    }
}

/// An inherited EL fence that contradicts the landed EL headers halts.
#[tokio::test]
async fn inherited_checkpoint_absent_from_the_authenticated_ancestry_halts() {
    let forged = B256::repeat_byte(0xee);
    let fx = Arc::new(Fixture::with_inherited_checkpoint_hash(12, 12, forged));
    assert_eq!(fx.anchors[&12].inbox.last_checkpoint_height, 6);
    assert_eq!(fx.anchors[&12].inbox.last_checkpoint_hash, forged);
    assert_ne!(fx.headers[&6].hash_slow(), forged);
    let result = el_context(&landed(&fx, 12, 6), &fx.params, &OwnL1(fx.clone()), async |n| {
        Ok(fx.headers[&n].clone())
    })
    .await;
    assert!(
        matches!(result, Err(ImportError::Safety(ref m)) if m.contains("inherited anchor checkpoint")),
        "{result:?}"
    );
}

#[tokio::test]
async fn own_finality_is_required() {
    let mut fixture = Fixture::new(6, 6);
    fixture.snapshot.l1_block_number = 9;
    assert!(matches!(authenticate(&Arc::new(fixture), 6).await, Err(ImportError::Unavailable(_))));
}

#[tokio::test]
async fn a_superseded_generation_is_refused() {
    let previous = Fixture::with_epoch(6, 6, 0, 8);
    let current = crate::test_utils::consensus_mpt::recovery::fixture(8, 12, 12).await;
    let params = current.params.clone();
    let result =
        authenticate_checkpoint(&genesis_doc(&previous), 6, &params, &OwnL1(Arc::new(current)))
            .await;
    assert!(
        matches!(result, Err(ImportError::Candidate(ref message)) if message.contains("current finalized generation")),
        "{result:?}"
    );
}

#[tokio::test]
async fn same_generation_rollback_orphan_is_not_a_retained_settled_landing() {
    let mut fx = Fixture::with_progressing_epochs(12, 42);
    fx.advance_import_frontier(24, 12, 0);
    fx.advance_import_frontier(36, 24, 0);
    fx.advance_import_frontier(12, 0, 1);
    fx.advance_import_frontier(42, 12, 1);
    let fx = Arc::new(fx);
    assert_eq!(fx.snapshot.generation, 0);
    // Both old records still have genuine proofs at the same final root and retain g=0.
    for height in [24, 36] {
        let slots = abci::l1::layout::inbox::landing_record_slots(height);
        let proof = fx.import_witness(fx.params.inbox, &slots, fx.snapshot.l1_block_number);
        let verified =
            verify_account_witness(fx.snapshot.l1_header.state_root(), &proof, &slots).unwrap();
        assert_eq!(B256::from(verified.get(slots[1]).unwrap()), fx.headers[&height].hash_slow());
        let result = authenticate(&fx, height).await;
        assert!(
            matches!(result, Err(ImportError::Candidate(ref m)) if m.contains("selected settled history")),
            "orphan {height}: {result:?}"
        );
    }
    assert_eq!(authenticate(&fx, 12).await.unwrap().trust_height, 42);
}

#[tokio::test]
async fn future_unfinalized_landing_waits_but_rolled_back_record_above_frontier_rejects() {
    let pending = Arc::new(Fixture::new(6, 12));
    assert!(matches!(authenticate(&pending, 12).await, Err(ImportError::Unavailable(_))));
    let mut fx = Arc::try_unwrap(pending).ok().unwrap();
    fx.advance_import_frontier(12, 6, 0);
    fx.advance_import_frontier(6, 0, 1);
    assert!(matches!(authenticate(&Arc::new(fx), 12).await, Err(ImportError::Candidate(_))));
}

#[test]
fn el_manifest_is_the_helpers_parsed_fixture() {
    let mut headers: Vec<Header> = Vec::new();
    for number in 600..=602 {
        headers.push(Header {
            number,
            parent_hash: headers.last().map_or(B256::repeat_byte(0x12), Header::hash_slow),
            timestamp: 1_700_000_000 + number,
            state_root: B256::repeat_byte(0x13),
            gas_limit: 45_000_000,
            base_fee_per_gas: Some(10_000_000),
            extra_data: vec![0x5a; 29].into(),
            withdrawals_root: Some(B256::repeat_byte(0x25)),
            blob_gas_used: Some(0),
            excess_blob_gas: Some(0),
            parent_beacon_block_root: Some(B256::repeat_byte(0x26)),
            requests_hash: Some(B256::repeat_byte(0x27)),
            ..Default::default()
        });
    }
    let mut written = Vec::new();
    write_el_manifest(&mut written, 167001, 600, headers[0].hash_slow(), &headers).unwrap();
    let fixture = include_bytes!(concat!(
        env!("CARGO_MANIFEST_DIR"),
        "/../../tools/etna-el-import/testdata/manifest.jsonl"
    ));
    assert_eq!(String::from_utf8(written).unwrap(), String::from_utf8(fixture.to_vec()).unwrap());
}

#[test]
fn header_floor_covers_blockhash_and_the_inherited_fence() {
    assert_eq!(header_floor(0, 900, 300), 601); // next block must prove q >= s-U+1
    assert_eq!(header_floor(0, 70_000, 65_536), 4_465);
    assert_eq!(header_floor(0, 1000, 100), 745); // s-255 (BLOCKHASH) dominates
    assert_eq!(header_floor(600, 900, 3600), 600); // start bound
    assert_eq!(header_floor(700, 900, 300), 645); // BLOCKHASH context may precede o
    assert_eq!(header_floor(0, 6, 3600), 0);
}
