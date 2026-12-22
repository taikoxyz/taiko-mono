use std::sync::{Arc, Mutex};

use alloy::sol_types::SolError;
use alloy_primitives::Address;
use async_trait::async_trait;

use super::*;
use crate::{
    contracts::IEtnaInbox::AlreadySettled,
    test_utils::chain::{self, Chain, State},
    tx::LandingReceipt,
};

/// The height the default fixture's batch ends at.
const END: u64 = 12;

/// The L1 block that mines every landing.
const LANDED_AT: u64 = 30;

/// A change the test applies to the chain while a proof or a landing is in flight.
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
    /// The manager gave up for a transient reason.
    Temporary,
}

/// The prover's and the sender's behavior and what they were given.
struct Control {
    landing: Landing,
    on_prove: Option<Hook>,
    on_land: Option<Hook>,
    /// The next proof request's failure.
    refuse: Option<ProofError>,
    /// The block count of every batch to prove.
    proofs: Vec<usize>,
    /// Statement and proof of every landing sent.
    lands: Vec<(B256, Bytes)>,
}

/// A prover and a sender over a [`Chain`].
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
            Landing::PendingCompetitor => {
                return Err(crate::tx::tx_error(
                    base_tx_manager::TxManagerError::ExecutionReverted {
                        reason: None,
                        data: Some(AlreadySettled::SELECTOR.into()),
                    },
                ))
            }
            Landing::Temporary => {
                return Err(LanderError::Temporary("mempool deadline expired".into()))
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
            block_hash: chain.l1_hash(LANDED_AT),
            success,
        })
    }
}

struct Fixture {
    chain: Arc<Chain>,
    backend: Arc<Backend>,
    land_to: Option<u64>,
    max_blocks: usize,
    config: RunnerConfig,
}

impl Fixture {
    /// Blocks 1 to `tip` are decided above the start 0, and any backlog starts a batch.
    fn new(tip: u64) -> Self {
        let chain = Arc::new(Chain::new(0, tip));
        let control = Control {
            landing: Landing::Success,
            on_prove: None,
            on_land: None,
            refuse: None,
            proofs: vec![],
            lands: vec![],
        };
        Self {
            backend: Arc::new(Backend { chain: chain.clone(), control: Mutex::new(control) }),
            chain,
            land_to: None,
            max_blocks: 100,
            config: RunnerConfig {
                min_blocks: 1,
                max_wait: Duration::from_secs(60),
                poll_interval: Duration::from_millis(10),
                proof_timeout: Duration::from_secs(10),
                confirmations: 1,
            },
        }
    }

    /// As [`Self::new`], but fewer than `min_blocks` decided blocks wait for 30 seconds.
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
        let batches = BatchBuilder::new(self.chain.clone(), self.chain.clone(), self.max_blocks)
            .with_land_to(self.land_to);
        Runner::new(batches, self.chain.clone(), self.backend.clone(), proofs, self.config)
    }

    fn control(&self) -> std::sync::MutexGuard<'_, Control> {
        self.backend.control.lock().unwrap()
    }

    /// How many batches were built, proved and sent.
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
async fn exact_end_skips_the_wait_and_run_returns_once_it_settles() {
    let mut fixture = Fixture::waiting_for(100, END);
    fixture.land_to = Some(END);
    tokio::time::timeout(Duration::from_secs(20), fixture.runner().run())
        .await
        .expect("an exact run returns once its landing settles")
        .unwrap();
    assert_eq!(fixture.counts(), (1, 1, 1));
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
async fn proof_deadline_retries_and_backend_rejection_stops_without_landing() {
    let fixture = Fixture::new(END);
    let mut runner = fixture.with_proofs(Arc::new(DelayedProof));
    assert!(matches!(runner.step().await, Err(LanderError::Temporary(_))));
    assert!(matches!(runner.step().await, Err(LanderError::Temporary(_))));
    assert_eq!(fixture.counts(), (1, 0, 0));
    fixture.control().refuse = Some(ProofError::Rejected("immutable statement".into()));
    assert!(matches!(fixture.runner().step().await, Err(LanderError::Safety(_))));
    assert_eq!(fixture.counts(), (2, 1, 0));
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

/// Another lander landing the same end ends a `--land-to` run with success, whether it lands
/// while this one proves, estimates or mines.
#[tokio::test(start_paused = true)]
async fn an_identical_landing_by_another_lander_ends_an_exact_run() {
    for (landing, during_proof) in
        [(Landing::Success, true), (Landing::EstimateRevert, false), (Landing::Revert, false)]
    {
        let mut fixture = Fixture::new(END);
        fixture.land_to = Some(END);
        {
            let mut control = fixture.control();
            control.landing = landing;
            let competitor: Option<Hook> = Some(Box::new(|chain| chain.land(END)));
            if during_proof {
                control.on_prove = competitor;
            } else {
                control.on_land = competitor;
            }
        }
        let mut runner = fixture.runner();
        tokio::time::timeout(Duration::from_secs(60), runner.run())
            .await
            .expect("the competitor's landing settles the exact run")
            .unwrap();
        assert_eq!(runner.landed, Some(END), "{landing:?}");
        let (built, proved, _) = fixture.counts();
        assert_eq!((built, proved), (1, 1), "{landing:?}");
    }
}

/// `--land-to 6` exits 0 once a landing ended at 6 on the settled history, whenever it landed
/// and even after a next one passed it. It fails once the checkpoint passes 6 without one,
/// a record that a rollback stranded or voided included.
#[tokio::test(start_paused = true)]
async fn land_to_settles_any_landing_that_ended_there() {
    /// Heights landed in order; 0 rolls the checkpoint back to the start.
    type Landings = &'static [u64];
    const NONE: Landings = &[];
    const SIX: Landings = &[6];
    const SKIP: Landings = &[7];
    const PAST: Landings = &[6, 7];
    const VIA_3: Landings = &[3, 6];
    const ROLLBACK: Landings = &[0, 3, 7];
    fn apply(chain: &mut State, landings: Landings) {
        for &height in landings {
            if height == 0 {
                chain.checkpoint(0);
            } else {
                chain.land(height);
            }
        }
    }
    // Tip, confirmations, landings before the run, after its first (waiting) step and while
    // it proves, whether the prover cancels, and whether the run exits 0.
    for (tip, confirmations, before, waiting, proving, cancel, ok) in [
        (7, 1, SIX, NONE, NONE, false, true),
        (7, 1, SKIP, NONE, NONE, false, false),
        (7, 1, &[3, 6, 0, 3, 7], NONE, NONE, false, false),
        (5, 1, NONE, SIX, NONE, false, true),
        (7, 3, VIA_3, ROLLBACK, NONE, false, false),
        (7, 1, NONE, NONE, SIX, false, true),
        (7, 1, NONE, NONE, SIX, true, true),
        (7, 1, NONE, NONE, PAST, false, true),
        (7, 1, NONE, NONE, SKIP, false, false),
    ] {
        let case = format!("{before:?} {waiting:?} {proving:?} cancel={cancel}");
        let mut fixture = Fixture::new(7);
        fixture.land_to = Some(6);
        fixture.config.confirmations = confirmations;
        {
            let mut chain = fixture.chain.state();
            chain.tip = tip;
            apply(&mut chain, before);
            let mut control = fixture.control();
            control.refuse = cancel.then(|| ProofError::Cancelled("task cancelled".into()));
            control.on_prove = Some(Box::new(move |chain| apply(chain, proving)));
        }
        let mut runner = fixture.runner();
        if !waiting.is_empty() {
            assert_eq!(runner.step().await.unwrap(), StepOutcome::Waiting, "{case}");
            apply(&mut fixture.chain.state(), waiting);
        }
        let result = tokio::time::timeout(Duration::from_secs(30), runner.run()).await.unwrap();
        if ok {
            result.unwrap_or_else(|error| panic!("{case}: {error}"));
        } else {
            assert!(matches!(result, Err(LanderError::Configuration(_))), "{case}: {result:?}");
        }
        assert_eq!(fixture.counts().2, 0, "{case}: another lander reaches the target first");
    }
}

#[tokio::test]
async fn proof_limits_reset_on_checkpoint_progress_and_stop_for_exact_or_single_block() {
    for end in [None, Some(5)] {
        let mut fixture = Fixture::new(END);
        fixture.land_to = end;
        fixture.max_blocks = 5;
        let mut runner = fixture.runner();
        let refuse = || fixture.control().refuse = Some(ProofError::ResourceLimit);
        refuse();
        assert_eq!(runner.step().await.unwrap(), StepOutcome::Rebuild);
        if end.is_none() {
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
        let expected = if end.is_none() { vec![5, 2, 5, 2, 1] } else { vec![5] };
        assert_eq!(fixture.control().proofs, expected);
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
/// kept, and counts as landed once that landing mines, or is sent again if it is dropped.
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
        assert_eq!(runner.step().await.unwrap(), StepOutcome::Settled);
        assert_eq!(runner.landed, Some(END));
        assert_eq!(fixture.counts(), (1, 1, usize::from(!mined)));
    }
}

#[tokio::test]
async fn mined_revert_rebuilds_and_lands_again() {
    let fixture = Fixture::new(END);
    fixture.control().landing = Landing::Revert;
    let mut runner = fixture.runner();
    assert_eq!(runner.step().await.unwrap(), StepOutcome::Rebuild);
    fixture.control().landing = Landing::Success;
    assert_eq!(runner.step().await.unwrap(), StepOutcome::Settled);
    assert_eq!(fixture.counts(), (2, 2, 2));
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

/// A timed-out send mined later: depth counts from the first snapshot block that shows it.
#[tokio::test]
async fn a_kept_batch_settles_at_its_depth_once_its_own_end_is_the_checkpoint() {
    let mut fixture = Fixture::new(END);
    fixture.land_to = Some(END);
    fixture.config.confirmations = 3;
    fixture.control().landing = Landing::Temporary;
    let mut runner = fixture.runner();
    assert!(runner.step().await.is_err());
    fixture.chain.state().land(END);
    assert_eq!(runner.step().await.unwrap(), StepOutcome::Waiting);
    fixture.chain.state().at_l1(21);
    assert_eq!(runner.step().await.unwrap(), StepOutcome::Waiting);
    assert_eq!(runner.landed, None);
    fixture.chain.state().at_l1(22);
    assert_eq!(runner.step().await.unwrap(), StepOutcome::Settled);
    assert_eq!(runner.landed, Some(END));
    assert_eq!(fixture.counts().2, 0);
}

/// A reorg lowering the head below the landing block drops it at once; waiting for the new
/// branch to regrow would stall the batch.
#[tokio::test]
async fn landing_settles_at_its_depth_and_is_sent_again_after_a_reorg() {
    let mut fixture = Fixture::new(END);
    fixture.config.confirmations = 3;
    let mut runner = fixture.runner();
    assert_eq!(runner.step().await.unwrap(), StepOutcome::Waiting);
    fixture.chain.state().at_l1(31);
    assert_eq!(runner.step().await.unwrap(), StepOutcome::Waiting);
    {
        let mut chain = fixture.chain.state();
        chain.branch = 1;
        chain.checkpoint(0);
        chain.at_l1(20);
    }
    assert_eq!(runner.step().await.unwrap(), StepOutcome::Waiting);
    assert_eq!(fixture.counts().2, 2);
    fixture.chain.state().at_l1(32);
    assert_eq!(runner.step().await.unwrap(), StepOutcome::Settled);
    assert_eq!(fixture.counts(), (1, 1, 2));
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

#[tokio::test]
async fn a_new_branch_landing_the_same_end_restarts_the_confirmation_count() {
    let mut fixture = Fixture::new(END);
    fixture.config.confirmations = 3;
    fixture.land_to = Some(END);
    let mut runner = fixture.runner();
    assert_eq!(runner.step().await.unwrap(), StepOutcome::Waiting);
    fixture.chain.state().branch = 1;
    for (l1, outcome) in
        [(31, StepOutcome::Waiting), (32, StepOutcome::Waiting), (33, StepOutcome::Settled)]
    {
        fixture.chain.state().at_l1(l1);
        assert_eq!(runner.step().await.unwrap(), outcome, "{l1}");
    }
    assert_eq!(runner.landed, Some(END));
    assert_eq!(fixture.counts().2, 1);
}

#[tokio::test]
async fn a_landing_seen_in_a_reorganized_snapshot_does_not_settle() {
    let mut fixture = Fixture::new(END);
    fixture.land_to = Some(END);
    fixture.control().landing = Landing::Temporary;
    let mut runner = fixture.runner();
    assert!(runner.step().await.is_err());
    {
        let mut chain = fixture.chain.state();
        chain.land(END);
        chain.reorg_after_snapshot = true;
    }
    assert!(runner.step().await.unwrap_err().is_retryable());
    assert_eq!(runner.landed, None);
    {
        let mut chain = fixture.chain.state();
        chain.checkpoint(0);
        chain.at_l1(20);
    }
    fixture.control().landing = Landing::Success;
    assert_eq!(runner.step().await.unwrap(), StepOutcome::Settled);
    assert_eq!(runner.landed, Some(END));
    assert_eq!(fixture.counts(), (1, 1, 1));
}

#[tokio::test]
async fn a_landing_does_not_settle_on_a_reorganized_head() {
    let mut fixture = Fixture::new(END);
    fixture.config.confirmations = 3;
    fixture.chain.state().fork = LANDED_AT;
    let mut runner = fixture.runner();
    assert_eq!(runner.step().await.unwrap(), StepOutcome::Waiting);
    {
        let mut chain = fixture.chain.state();
        chain.at_l1(32);
        chain.reorg_after_snapshot = true;
    }
    assert!(runner.step().await.unwrap_err().is_retryable());
    assert_eq!(runner.landed, None);
    fixture.chain.state().at_l1(31);
    assert_eq!(runner.step().await.unwrap(), StepOutcome::Waiting);
    fixture.chain.state().at_l1(32);
    assert_eq!(runner.step().await.unwrap(), StepOutcome::Settled);
    assert_eq!(fixture.counts().2, 1);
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
