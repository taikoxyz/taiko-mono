use std::sync::{Arc, Mutex};

use alloy::sol_types::SolError;
use alloy_primitives::Address;
use async_trait::async_trait;

use super::*;
use crate::{
    contracts::{AlreadySettled, MissingParentLanding},
    test_utils::{
        chain::{self, Chain, State},
        exported_metrics,
    },
    tx::LandingReceipt,
};

const END: u64 = 12;

const LANDED_AT: u64 = 30;

type Hook = Box<dyn FnOnce(&mut State) + Send>;

/// How the mock sender answers a landing.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Landing {
    /// Mined and successful: the checkpoint moves to the batch's end.
    Success,
    /// Mined and reverted.
    Revert,
    /// Gas estimation executed and reverted.
    EstimateRevert,
    /// Estimation against the pending block reverts `AlreadySettled()`: a landing that covers
    /// the batch is pending, so the latest checkpoint has not moved.
    PendingCompetitor,
    /// Estimation reverts `MissingParentLanding()`.
    MissingParent,
    /// The manager gave up for a transient reason.
    Temporary,
}

struct Control {
    landing: Landing,
    fee: u128,
    on_prove: Option<Hook>,
    on_land: Option<Hook>,
    refuse: Option<ProofError>,
    proofs: Vec<usize>,
    /// Statement and proof of every landing sent.
    lands: Vec<(B256, Bytes)>,
}

struct Backend {
    chain: Arc<Chain>,
    control: Mutex<Control>,
}

#[async_trait]
impl ProofProvider for Backend {
    async fn prove(&self, batch: &PreparedBatch) -> std::result::Result<Bytes, ProofError> {
        let mut control = self.control.lock().unwrap();
        control.proofs.push(batch.block_count());
        if let Some(hook) = control.on_prove.take() {
            hook(&mut self.chain.state());
        }
        control.refuse.take().map_or(Ok(Bytes::from_static(&[0])), Err)
    }
}

/// The error of a gas estimation that reverts with `selector`.
fn estimate_revert(selector: [u8; 4]) -> LanderError {
    crate::tx::tx_error(base_tx_manager::TxManagerError::ExecutionReverted {
        reason: None,
        data: Some(selector.into()),
    })
}

#[async_trait]
impl LandingSender for Backend {
    fn sender(&self) -> Address {
        Address::ZERO
    }

    async fn land(&self, batch: &PreparedBatch, proof: &Bytes) -> Result<LandingReceipt> {
        let mut control = self.control.lock().unwrap();
        let mut chain = self.chain.state();
        if let Some(hook) = control.on_land.take() {
            hook(&mut chain);
        }
        let success = match control.landing {
            Landing::EstimateRevert => {
                return Err(LanderError::Reverted("estimation reverted".into()))
            }
            Landing::PendingCompetitor => return Err(estimate_revert(AlreadySettled::SELECTOR)),
            Landing::MissingParent => return Err(estimate_revert(MissingParentLanding::SELECTOR)),
            Landing::Temporary => {
                return Err(LanderError::Transaction("mempool deadline expired".into()))
            }
            Landing::Revert => false,
            Landing::Success => true,
        };
        control.lands.push((batch.statement_hash, proof.clone()));
        if success {
            chain.land(batch.last_height());
            chain.at_l1(LANDED_AT);
        }
        Ok(LandingReceipt {
            transaction_hash: B256::repeat_byte(7),
            block_number: LANDED_AT,
            success,
            fee: control.fee,
        })
    }
}

struct Fixture {
    chain: Arc<Chain>,
    backend: Arc<Backend>,
    max_blocks: usize,
    config: RunnerConfig,
}

impl Fixture {
    fn new(tip: u64) -> Self {
        let chain = Arc::new(Chain::new(0, tip));
        let control = Control {
            landing: Landing::Success,
            fee: 0,
            on_prove: None,
            on_land: None,
            refuse: None,
            proofs: vec![],
            lands: vec![],
        };
        Self {
            backend: Arc::new(Backend { chain: chain.clone(), control: Mutex::new(control) }),
            chain,
            max_blocks: 100,
            config: RunnerConfig {
                min_blocks: 1,
                max_wait: Duration::from_secs(60),
                poll_interval: Duration::from_millis(10),
                proof_timeout: Duration::from_secs(10),
            },
        }
    }

    fn waiting_for(min_blocks: usize, tip: u64) -> Self {
        let mut fixture = Self::new(END);
        fixture.config.min_blocks = min_blocks;
        fixture.config.max_wait = Duration::from_secs(30);
        fixture.chain.state().tip = tip;
        fixture
    }

    fn runner(&self) -> Runner {
        self.with_proofs(self.backend.clone())
    }

    fn with_proofs(&self, proofs: Arc<dyn ProofProvider>) -> Runner {
        let batches = BatchBuilder::new(self.chain.clone(), self.chain.clone(), self.max_blocks);
        Runner::new(batches, self.chain.clone(), self.backend.clone(), proofs, self.config)
    }

    fn control(&self) -> std::sync::MutexGuard<'_, Control> {
        self.backend.control.lock().unwrap()
    }

    fn counts(&self) -> (usize, usize, usize) {
        let built = self.chain.state().block_reads.iter().filter(|height| **height == 1).count();
        let control = self.control();
        (built, control.proofs.len(), control.lands.len())
    }
}

#[tokio::test]
async fn proves_once_then_lands_the_exact_statement_and_proof() {
    let fixture = Fixture::new(END);
    assert_eq!(fixture.runner().step().await.unwrap(), StepOutcome::Settled);
    assert_eq!(fixture.counts(), (1, 1, 1));
    let statement = chain::batch().await.statement_hash;
    assert_eq!(fixture.control().lands, vec![(statement, Bytes::from_static(&[0]))]);
}

#[tokio::test(start_paused = true)]
async fn batch_waits_for_minimum_or_first_backlog_deadline_without_preparing() {
    let fixture = Fixture::waiting_for(4, 1);
    let mut runner = fixture.runner();
    assert_eq!(runner.step().await.unwrap(), StepOutcome::Waiting);
    assert_eq!(fixture.counts(), (0, 0, 0));
    let original = runner.waiting.unwrap();
    tokio::time::advance(Duration::from_secs(20)).await;
    fixture.chain.state().tip = 2;
    assert_eq!(runner.step().await.unwrap(), StepOutcome::Waiting);
    assert_eq!(runner.waiting, Some(original));
    tokio::time::advance(Duration::from_secs(9)).await;
    assert_eq!(runner.step().await.unwrap(), StepOutcome::Waiting);
    tokio::time::advance(Duration::from_secs(1)).await;
    assert_eq!(runner.step().await.unwrap(), StepOutcome::Settled);
    assert_eq!(fixture.control().proofs, [2]);
    assert!(runner.waiting.is_none());
}

#[tokio::test(start_paused = true)]
async fn batch_wait_lives_in_memory_and_restarts_with_the_process() {
    let fixture = Fixture::waiting_for(4, 2);
    let mut first = fixture.runner();
    assert_eq!(first.step().await.unwrap(), StepOutcome::Waiting);
    tokio::time::advance(Duration::from_secs(25)).await;
    assert_eq!(first.step().await.unwrap(), StepOutcome::Waiting);
    drop(first);
    let mut second = fixture.runner();
    assert_eq!(second.step().await.unwrap(), StepOutcome::Waiting);
    tokio::time::advance(Duration::from_secs(29)).await;
    assert_eq!(second.step().await.unwrap(), StepOutcome::Waiting);
    tokio::time::advance(Duration::from_secs(1)).await;
    assert_eq!(second.step().await.unwrap(), StepOutcome::Settled);
}

#[tokio::test(start_paused = true)]
async fn minimum_is_sufficient_without_waiting_for_the_deadline() {
    let fixture = Fixture::waiting_for(4, 3);
    let mut runner = fixture.runner();
    assert_eq!(runner.step().await.unwrap(), StepOutcome::Waiting);
    fixture.chain.state().tip = 4;
    assert_eq!(runner.step().await.unwrap(), StepOutcome::Settled);
    assert!(runner.waiting.is_none());
}

#[tokio::test(start_paused = true)]
async fn transient_comet_errors_preserve_the_wait_age() {
    let fixture = Fixture::waiting_for(4, 2);
    let mut runner = fixture.runner();
    assert_eq!(runner.step().await.unwrap(), StepOutcome::Waiting);
    let marker = runner.waiting;
    tokio::time::advance(Duration::from_secs(20)).await;
    fixture.chain.state().comet_down = true;
    assert!(matches!(runner.step().await, Err(LanderError::Temporary(_))));
    assert_eq!(runner.waiting, marker);
    tokio::time::advance(Duration::from_secs(10)).await;
    fixture.chain.state().comet_down = false;
    assert_eq!(runner.step().await.unwrap(), StepOutcome::Settled);
}

#[tokio::test(start_paused = true)]
async fn empty_backlog_discards_the_prior_deadline() {
    let fixture = Fixture::waiting_for(4, 2);
    let mut runner = fixture.runner();
    assert_eq!(runner.step().await.unwrap(), StepOutcome::Waiting);
    tokio::time::advance(Duration::from_secs(20)).await;
    fixture.chain.state().tip = 0;
    assert_eq!(runner.step().await.unwrap(), StepOutcome::Waiting);
    assert!(runner.waiting.is_none());
    fixture.chain.state().tip = 2;
    assert_eq!(runner.step().await.unwrap(), StepOutcome::Waiting);
    tokio::time::advance(Duration::from_secs(29)).await;
    assert_eq!(runner.step().await.unwrap(), StepOutcome::Waiting);
    tokio::time::advance(Duration::from_secs(1)).await;
    assert_eq!(runner.step().await.unwrap(), StepOutcome::Settled);
}

#[tokio::test(start_paused = true)]
async fn checkpoint_identity_change_discards_wait_even_when_following_rpc_fails() {
    for change in ["height", "hash", "generation"] {
        let fixture = Fixture::waiting_for(4, 2);
        let mut runner = fixture.runner();
        assert_eq!(runner.step().await.unwrap(), StepOutcome::Waiting);
        tokio::time::advance(Duration::from_secs(20)).await;
        {
            let mut chain = fixture.chain.state();
            match change {
                "height" => chain.land(1),
                "hash" => chain.snapshot.checkpoint_hash = B256::repeat_byte(99),
                _ => chain.snapshot.generation += 1,
            }
            chain.comet_down = true;
        }
        assert!(matches!(runner.step().await, Err(LanderError::Temporary(_))));
        assert!(runner.waiting.is_none(), "{change}");
    }
}

#[tokio::test(start_paused = true)]
async fn run_wakes_at_the_remaining_batch_deadline_before_a_long_poll_interval() {
    for poll_interval in [Duration::from_secs(20), Duration::from_secs(3600)] {
        let mut fixture = Fixture::waiting_for(4, 2);
        fixture.config.poll_interval = poll_interval;
        let mut runner = fixture.runner();
        assert!(tokio::time::timeout(Duration::from_secs(31), runner.run()).await.is_err());
        assert_eq!(fixture.counts().2, 1);
    }
}

struct DelayedProof;

#[async_trait]
impl ProofProvider for DelayedProof {
    async fn prove(&self, _: &PreparedBatch) -> std::result::Result<Bytes, ProofError> {
        tokio::time::sleep(Duration::from_secs(60)).await;
        Ok(Bytes::from_static(&[0]))
    }
}

#[tokio::test(start_paused = true)]
async fn proof_failures_retry_and_backend_rejection_stops_without_landing() {
    let fixture = Fixture::new(END);
    let mut runner = fixture.with_proofs(Arc::new(DelayedProof));
    assert!(matches!(runner.step().await, Err(LanderError::Proof(_))));
    assert!(matches!(runner.step().await, Err(LanderError::Proof(_))));
    assert_eq!(fixture.counts(), (1, 0, 0));
    let mut runner = fixture.runner();
    fixture.control().refuse = Some(ProofError::Temporary("busy".into()));
    assert!(matches!(runner.step().await, Err(LanderError::Proof(_))));
    fixture.control().refuse = Some(ProofError::Rejected("immutable statement".into()));
    assert!(matches!(runner.step().await, Err(LanderError::Safety(_))));
    assert_eq!(fixture.counts(), (2, 2, 0));
}

#[tokio::test]
async fn progress_during_proving_lands_an_overlapping_batch_and_rebuilds_an_obsolete_one() {
    for (change, landed) in [(Some(6), true), (Some(1), true), (Some(END), false), (None, false)] {
        let fixture = Fixture::new(END);
        fixture.control().on_prove = Some(Box::new(move |chain| match change {
            Some(height) => chain.land(height),
            None => chain.reference_current = false,
        }));
        let expected = if landed { StepOutcome::Settled } else { StepOutcome::Rebuild };
        assert_eq!(fixture.runner().step().await.unwrap(), expected, "{change:?}");
        assert_eq!(fixture.counts().2, usize::from(landed), "{change:?}");
    }
}

#[tokio::test]
async fn proof_limits_reset_on_checkpoint_progress_and_stop_for_a_single_block() {
    {
        let mut fixture = Fixture::new(END);
        fixture.max_blocks = 5;
        let mut runner = fixture.runner();
        let refuse = || fixture.control().refuse = Some(ProofError::ResourceLimit);
        refuse();
        assert_eq!(runner.step().await.unwrap(), StepOutcome::Rebuild);
        {
            refuse();
            assert_eq!(runner.step().await.unwrap(), StepOutcome::Rebuild);
            // Another lander advances to 6. The old 2-block refusal must not constrain 7..12.
            fixture.chain.state().land(6);
            for _ in 0..3 {
                refuse();
                assert_eq!(runner.step().await.unwrap(), StepOutcome::Rebuild);
            }
        }
        assert!(matches!(runner.step().await, Err(LanderError::Capacity(_))));
        assert_eq!(fixture.control().proofs, [5, 2, 5, 2, 1]);
    }
}

#[tokio::test]
async fn contradicting_checkpoint_identity_stops_before_landing() {
    for comet in [false, true] {
        let fixture = Fixture::new(END);
        fixture.control().on_prove = Some(Box::new(move |chain| {
            chain.land(6);
            let snapshot = &mut chain.snapshot;
            let hash = if comet {
                &mut snapshot.checkpoint_comet_hash
            } else {
                &mut snapshot.checkpoint_hash
            };
            hash[0] ^= 1;
        }));
        assert!(matches!(fixture.runner().step().await, Err(LanderError::Safety(_))));
        assert_eq!(fixture.counts().2, 0);
    }
}

#[tokio::test]
async fn estimation_revert_stops_only_a_still_current_batch() {
    for competition in [false, true] {
        let fixture = Fixture::new(END);
        fixture.control().landing = Landing::EstimateRevert;
        if competition {
            fixture.control().on_land = Some(Box::new(|chain| chain.land(END)));
        }
        let result = fixture.runner().step().await;
        if competition {
            assert_eq!(result.unwrap(), StepOutcome::Rebuild);
        } else {
            assert!(matches!(result, Err(LanderError::Reverted(_))));
        }
    }
}

/// A pending landing that covers the batch never stops the lander. The batch is
/// kept: it is dropped once that landing mines, or sent again if that landing is dropped.
#[tokio::test]
async fn a_pending_competing_landing_keeps_the_batch() {
    for mined in [true, false] {
        let fixture = Fixture::new(END);
        fixture.control().landing = Landing::PendingCompetitor;
        let mut runner = fixture.runner();
        let error = runner.step().await.unwrap_err();
        assert!(error.is_retryable(), "{error}");
        if mined {
            let mut chain = fixture.chain.state();
            chain.land(END);
            chain.at_l1(LANDED_AT);
        } else {
            fixture.control().landing = Landing::Success;
        }
        let expected = if mined { StepOutcome::Rebuild } else { StepOutcome::Settled };
        assert_eq!(runner.step().await.unwrap(), expected);
        assert_eq!(fixture.counts(), (1, 1, usize::from(!mined)));
        assert_eq!(runner.step().await.unwrap(), StepOutcome::Waiting);
        assert_eq!(fixture.counts(), (1, 1, usize::from(!mined)));
    }
}

/// A landing that reverts in its block, as after a competing landing that covers part of its batch,
/// is sent again with the same proof.
#[tokio::test]
async fn a_mined_revert_keeps_the_proved_batch_while_it_still_lands() {
    const ETHER: u128 = 1_000_000_000_000_000_000;
    let fixture = Fixture::new(END);
    fixture.control().landing = Landing::Revert;
    fixture.control().on_land = Some(Box::new(|chain| chain.land(END - 1)));
    fixture.control().fee = ETHER / 4;
    let mut runner = fixture.runner();
    assert!(matches!(runner.step().await, Err(LanderError::Transaction(_))));
    let exported = exported_metrics();
    assert!(exported.contains("lander_landings_total{outcome=\"reverted\"} 1\n"));
    assert!(exported.contains("lander_l1_fees_eth_total 0.25\n"));
    fixture.control().landing = Landing::Success;
    fixture.control().fee = ETHER / 2;
    assert_eq!(runner.step().await.unwrap(), StepOutcome::Settled);
    assert_eq!(fixture.counts(), (1, 1, 2));
    let exported = exported_metrics();
    assert!(exported.contains("lander_landings_total{outcome=\"reverted\"} 1\n"));
    assert!(!exported.contains("lander_landings_total{outcome=\"settled\"} 0\n"));
    assert!(exported.contains("lander_l1_fees_eth_total 0.75\n"));

    // A competing landing that covers the whole batch leaves nothing to send again.
    let fixture = Fixture::new(END);
    fixture.control().landing = Landing::Revert;
    fixture.control().on_land = Some(Box::new(|chain| chain.land(END)));
    assert_eq!(fixture.runner().step().await.unwrap(), StepOutcome::Rebuild);
}

/// A kept batch that no longer lands is dropped without proving or sending.
#[tokio::test]
async fn temporary_failure_keeps_the_proved_batch_while_it_still_lands() {
    for reference_current in [true, false] {
        let fixture = Fixture::new(END);
        fixture.control().landing = Landing::Temporary;
        let mut runner = fixture.runner();
        let error = runner.step().await.unwrap_err();
        assert!(error.is_retryable(), "{error}");
        fixture.control().landing = Landing::Success;
        fixture.chain.state().reference_current = reference_current;
        let expected = if reference_current { StepOutcome::Settled } else { StepOutcome::Rebuild };
        assert_eq!(runner.step().await.unwrap(), expected);
        assert_eq!(fixture.counts(), (1, 1, usize::from(reference_current)));
    }
}

#[tokio::test]
async fn a_kept_batch_ends_once_its_own_end_is_the_checkpoint() {
    let fixture = Fixture::new(END);
    fixture.control().landing = Landing::Temporary;
    let mut runner = fixture.runner();
    assert!(runner.step().await.is_err());
    fixture.chain.state().land(END);
    assert_eq!(runner.step().await.unwrap(), StepOutcome::Rebuild);
    assert_eq!(runner.step().await.unwrap(), StepOutcome::Waiting);
    assert_eq!(fixture.counts(), (1, 1, 0));
}

#[tokio::test]
async fn a_reorged_landing_is_built_and_sent_again() {
    let fixture = Fixture::new(END);
    let mut runner = fixture.runner();
    assert_eq!(runner.step().await.unwrap(), StepOutcome::Settled);
    fixture.chain.state().checkpoint(0);
    assert_eq!(runner.step().await.unwrap(), StepOutcome::Settled);
    assert_eq!(fixture.counts(), (2, 2, 2));
}

/// A reorg drops the landing at the batch's parent, and a competing landing jumps over it.
#[tokio::test]
async fn a_batch_whose_parent_landing_a_reorg_dropped_is_rebuilt() {
    let fixture = Fixture::new(END);
    fixture.chain.state().land(4);
    fixture.control().landing = Landing::MissingParent;
    fixture.control().on_prove = Some(Box::new(|chain| {
        chain.landings.remove(&4);
        chain.checkpoint(0);
        chain.land(6);
    }));
    let mut runner = fixture.runner();
    assert_eq!(runner.step().await.unwrap(), StepOutcome::Rebuild);
    fixture.control().landing = Landing::Success;
    assert_eq!(runner.step().await.unwrap(), StepOutcome::Settled);
    assert_eq!(fixture.control().proofs, [8, 6]);
}

#[tokio::test]
async fn a_cancelled_request_is_rebuilt_on_the_newest_reference() {
    let fixture = Fixture::new(END);
    fixture.control().refuse = Some(ProofError::Cancelled("by the operator".into()));
    let mut runner = fixture.runner();
    assert_eq!(runner.step().await.unwrap(), StepOutcome::Rebuild);
    fixture.chain.state().finalized = 16;
    assert_eq!(runner.step().await.unwrap(), StepOutcome::Settled);
    assert_eq!(fixture.counts(), (2, 2, 1));
}

/// A checkpoint c inside the interval must recompute the cut leaf at index c - p - 1.
#[tokio::test]
async fn overlap_recomputes_the_leaf_at_c() {
    let batch = chain::batch().await;
    let chain = Chain::new(0, END);
    for c in 0..END {
        if c > 0 {
            chain.state().land(c);
        }
        let mut current = chain.inbox();
        assert!(overlapping_frontier(&current, &batch).unwrap(), "c = {c}");
        current.checkpoint_comet_hash[31] ^= 1;
        assert!(
            matches!(overlapping_frontier(&current, &batch), Err(LanderError::Safety(_))),
            "c = {c}"
        );
    }
    chain.state().land(END);
    assert!(!overlapping_frontier(&chain.inbox(), &batch).unwrap());
}
