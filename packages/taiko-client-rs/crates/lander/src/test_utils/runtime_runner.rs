use crate::{
    LanderError, Result,
    batch::{BatchObservation, BatchPreview, BatchSource},
    config::BatchPolicy,
    contracts::IEtnaInbox::AlreadySettled,
    l1::{LandingSource, ParentContext},
    proof::{ProofError, ProofProvider, ProofRequest},
    runner::{Runner, RunnerConfig, StepOutcome},
    test_utils::runtime::{request, signer},
    tx::{LandingReceipt, LandingSender},
    types::{LandingSnapshot, PreparedBatch},
};
use abci::{AnchorState, l1::header::RawL1Header};
use alloy::sol_types::SolError;
use alloy_primitives::{Address, B256, Bytes};
use async_trait::async_trait;
use std::{
    sync::{Arc, Mutex},
    time::Duration,
};

/// A change the test applies to the mock chain while a proof or a landing is in flight.
type Hook = Box<dyn FnOnce(&mut Control) + Send>;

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

struct Control {
    request: ProofRequest,
    snapshot: LandingSnapshot,
    reference_current: bool,
    landing: Landing,
    on_prove: Option<Hook>,
    on_land: Option<Hook>,
    prepares: usize,
    proofs: usize,
    /// Statement and proof of every landing sent.
    lands: Vec<(B256, Bytes)>,
    decided_height: u64,
    publishable_blocks: usize,
    force_back_pressure: bool,
    /// The exact end the batch source reports (`--land-to`).
    land_to: Option<u64>,
    observation_error: bool,
    checkpoint_error: bool,
    prepare_empty: bool,
    confirmations: u64,
    /// The canonical L1 branch; each branch rehashes every block above `fork`.
    branch: u64,
    /// The highest block every branch shares.
    fork: u64,
    reorg_after_snapshot: bool,
    cancel: bool,
    /// The statement the next prepared batch carries, as after a new reference.
    statement: Option<B256>,
}

fn l1_hash(number: u64, branch: u64) -> B256 {
    B256::from(alloy_primitives::U256::from(number) | (alloy_primitives::U256::from(branch) << 128))
}

impl Control {
    fn hash_of(&self, number: u64) -> B256 {
        l1_hash(number, if number <= self.fork { 0 } else { self.branch })
    }

    fn at_l1(&mut self, number: u64) {
        self.snapshot.l1_block_number = number;
        self.snapshot.l1_block_hash = self.hash_of(number);
    }

    /// Moves the checkpoint to `height`, as a competing landing would.
    fn compete(&mut self, height: u64) {
        let pair = &self.request.batch.blocks[height as usize - 1];
        self.snapshot.checkpoint_height = height;
        self.snapshot.checkpoint_hash =
            abci::EtnaEnvelope::decode(&pair.block.data[0]).unwrap().block.header.hash_slow();
        self.snapshot.checkpoint_comet_hash = B256::from_slice(pair.block.header.hash().as_bytes());
    }
}

struct Fixture {
    request: ProofRequest,
    control: Arc<Mutex<Control>>,
}

impl Fixture {
    fn new() -> Self {
        let request = request();
        let control = Control {
            request: request.clone(),
            snapshot: request.batch.snapshot.clone(),
            reference_current: true,
            landing: Landing::Success,
            on_prove: None,
            on_land: None,
            prepares: 0,
            proofs: 0,
            lands: vec![],
            decided_height: 2,
            publishable_blocks: 2,
            force_back_pressure: false,
            land_to: None,
            observation_error: false,
            checkpoint_error: false,
            prepare_empty: false,
            confirmations: 1,
            branch: 0,
            fork: 0,
            reorg_after_snapshot: false,
            cancel: false,
            statement: None,
        };
        let control = Arc::new(Mutex::new(control));
        control.lock().unwrap().at_l1(request.batch.snapshot.l1_block_number);
        Self { request, control }
    }
    fn runner(&self) -> Runner {
        self.with_policy(BatchPolicy::default())
    }
    fn with_policy(&self, policy: BatchPolicy) -> Runner {
        self.build(policy, Arc::new(CountingProof { control: self.control.clone() }))
    }
    fn with_proofs(&self, proofs: Arc<dyn ProofProvider>) -> Runner {
        self.build(BatchPolicy::default(), proofs)
    }
    fn build(&self, policy: BatchPolicy, proofs: Arc<dyn ProofProvider>) -> Runner {
        Runner::new(
            Arc::new(MockBatch { control: self.control.clone() }),
            Arc::new(MockL1 { request: self.request.clone(), control: self.control.clone() }),
            Arc::new(MockSender { control: self.control.clone() }),
            proofs,
            RunnerConfig {
                batch_policy: policy,
                poll_interval: Duration::from_millis(10),
                proof_timeout: Duration::from_millis(50),
                retry_max_delay: Duration::from_secs(1),
                confirmations: self.control.lock().unwrap().confirmations,
            },
        )
        .unwrap()
    }
    fn set(&self, change: impl FnOnce(&mut Control)) {
        change(&mut self.control.lock().unwrap());
    }
    fn lands(&self) -> usize {
        self.control.lock().unwrap().lands.len()
    }
}

struct MockBatch {
    control: Arc<Mutex<Control>>,
}
#[async_trait]
impl BatchSource for MockBatch {
    async fn observe(&self, _: &LandingSnapshot) -> Result<BatchPreview> {
        let control = self.control.lock().unwrap();
        if control.observation_error {
            return Err(LanderError::Temporary("decided RPC temporarily unavailable".into()));
        }
        Ok(BatchPreview::from_observation(BatchObservation {
            decided_height: control.decided_height,
            publishable_blocks: control.publishable_blocks,
            force_back_pressure: control.force_back_pressure,
        }))
    }
    async fn prepare(&self, snapshot: LandingSnapshot) -> Result<Option<ProofRequest>> {
        let mut control = self.control.lock().unwrap();
        control.prepares += 1;
        if control.prepare_empty {
            return Ok(None);
        }
        let statement = control.statement;
        Ok((snapshot.checkpoint_height == control.request.batch.snapshot.checkpoint_height).then(
            || {
                let mut request = control.request.clone();
                if let Some(statement) = statement {
                    request.batch.statement_hash = statement;
                }
                request
            },
        ))
    }
    async fn validate_checkpoint(&self, _: &LandingSnapshot) -> Result<()> {
        if self.control.lock().unwrap().checkpoint_error {
            Err(LanderError::Temporary("checkpoint RPC temporarily unavailable".into()))
        } else {
            Ok(())
        }
    }
    fn land_to(&self) -> Option<u64> {
        self.control.lock().unwrap().land_to
    }
}

struct MockL1 {
    request: ProofRequest,
    control: Arc<Mutex<Control>>,
}
#[async_trait]
impl LandingSource for MockL1 {
    async fn snapshot(&self) -> Result<LandingSnapshot> {
        let mut control = self.control.lock().unwrap();
        let snapshot = control.snapshot.clone();
        if std::mem::take(&mut control.reorg_after_snapshot) {
            control.branch += 1;
        }
        Ok(snapshot)
    }
    async fn parent_header(&self, _: &LandingSnapshot) -> Result<ParentContext> {
        Ok(ParentContext {
            header: self.request.batch.parent_header.clone(),
            grandparent_timestamp: 0,
        })
    }
    async fn execution_header(&self, _: u64) -> Result<alloy_consensus::Header> {
        unreachable!()
    }
    async fn start_anchor(&self, _: &LandingSnapshot) -> Result<AnchorState> {
        Ok(self.request.batch.parent_anchor.clone())
    }
    async fn starting_inbox_witness(
        &self,
        _: &abci::RawL1Header,
        _: u64,
        _: u64,
    ) -> Result<abci::AnchorWitness> {
        unreachable!()
    }
    async fn fallback_keys(
        &self,
        _: B256,
        _: B256,
        _: u64,
        _: u64,
    ) -> Result<abci::fallback::FallbackKeys> {
        unreachable!("runner mock never reads a fallback key list")
    }
    async fn staking_witness(&self, _: B256, _: &[B256]) -> Result<abci::AccountWitness> {
        unreachable!("runner mock never reads a staking proof")
    }
    async fn reference(&self, _: &LandingSnapshot, _: &[AnchorState]) -> Result<Vec<RawL1Header>> {
        Ok(vec![])
    }
    async fn deployment(&self, _: &LandingSnapshot) -> Result<crate::l1::Deployment> {
        unreachable!("the runner reads no deployment getters")
    }
    async fn landing_witness(&self, _: &LandingSnapshot, _: u64) -> Result<abci::AccountWitness> {
        unreachable!("runner mock never walks past the checkpoint")
    }
    /// As the RPC does, a block above the head is not found.
    async fn canonical_hash(&self, number: u64) -> Result<B256> {
        let control = self.control.lock().unwrap();
        if number > control.snapshot.l1_block_number {
            return Err(LanderError::Temporary(format!("L1 block {number} not found")));
        }
        Ok(control.hash_of(number))
    }
    async fn validate_reference(&self, _: &LandingSnapshot, _: u64, _: B256) -> Result<()> {
        if self.control.lock().unwrap().reference_current {
            Ok(())
        } else {
            Err(LanderError::Stale("reference reorg".into()))
        }
    }
}

struct MockSender {
    control: Arc<Mutex<Control>>,
}
#[async_trait]
impl LandingSender for MockSender {
    fn sender(&self) -> Address {
        signer().address()
    }
    async fn land(&self, batch: &PreparedBatch, proof: &Bytes) -> Result<LandingReceipt> {
        let mut control = self.control.lock().unwrap();
        if let Some(hook) = control.on_land.take() {
            hook(&mut control);
        }
        let block_hash = control.hash_of(30);
        let receipt = |success| LandingReceipt {
            transaction_hash: B256::repeat_byte(7),
            block_number: 30,
            block_hash,
            success,
        };
        match control.landing {
            Landing::EstimateRevert => Err(LanderError::Reverted("estimation reverted".into())),
            Landing::PendingCompetitor => {
                Err(crate::tx::tx_error(base_tx_manager::TxManagerError::ExecutionReverted {
                    reason: None,
                    data: Some(AlreadySettled::SELECTOR.into()),
                }))
            }
            Landing::Temporary => Err(LanderError::Temporary("mempool deadline expired".into())),
            landing => {
                control.lands.push((batch.statement_hash, proof.clone()));
                if landing == Landing::Revert {
                    return Ok(receipt(false));
                }
                control.compete(batch.input.lastHeight.to::<u64>());
                control.at_l1(30);
                Ok(receipt(true))
            }
        }
    }
}

struct CountingProof {
    control: Arc<Mutex<Control>>,
}
#[async_trait]
impl ProofProvider for CountingProof {
    async fn prove(&self, _: &ProofRequest) -> std::result::Result<Bytes, ProofError> {
        let mut control = self.control.lock().unwrap();
        control.proofs += 1;
        if let Some(hook) = control.on_prove.take() {
            hook(&mut control);
        }
        if std::mem::take(&mut control.cancel) {
            return Err(ProofError::Cancelled("operator cancelled the task".into()));
        }
        Ok(Bytes::from_static(&[0]))
    }
}

fn waiting(r: &Runner) -> Option<(super::CheckpointId, tokio::time::Instant)> {
    r.waiting
}

#[tokio::test]
async fn proves_once_then_lands_the_exact_statement_and_proof() {
    let fixture = Fixture::new();
    let mut runner = fixture.runner();
    assert_eq!(runner.step().await.unwrap(), StepOutcome::Settled);
    let control = fixture.control.lock().unwrap();
    assert_eq!((control.prepares, control.proofs), (1, 1));
    assert_eq!(
        control.lands,
        vec![(fixture.request.batch.statement_hash, Bytes::from_static(&[0]))]
    );
}

#[tokio::test(start_paused = true)]
async fn batch_waits_for_minimum_or_first_backlog_deadline_without_preparing() {
    let fixture = Fixture::new();
    let policy = BatchPolicy { min_blocks: 4, max_wait: Duration::from_secs(30) };
    fixture.set(|c| c.publishable_blocks = 1);
    let mut runner = fixture.with_policy(policy);
    assert_eq!(runner.step().await.unwrap(), StepOutcome::Waiting);
    {
        let control = fixture.control.lock().unwrap();
        assert_eq!((control.prepares, control.proofs), (0, 0));
    }
    let original = waiting(&runner).unwrap();
    tokio::time::advance(Duration::from_secs(20)).await;
    fixture.set(|c| {
        c.publishable_blocks = 2;
        c.decided_height = 3;
    });
    assert_eq!(runner.step().await.unwrap(), StepOutcome::Waiting);
    assert_eq!(waiting(&runner), Some(original));
    tokio::time::advance(Duration::from_secs(9)).await;
    assert_eq!(runner.step().await.unwrap(), StepOutcome::Waiting);
    tokio::time::advance(Duration::from_secs(1)).await;
    assert_eq!(runner.step().await.unwrap(), StepOutcome::Settled);
    assert_eq!(fixture.control.lock().unwrap().proofs, 1);
    assert!(waiting(&runner).is_none());
}

#[tokio::test(start_paused = true)]
async fn batch_wait_lives_in_memory_and_restarts_with_the_process() {
    let fixture = Fixture::new();
    let policy = BatchPolicy { min_blocks: 4, max_wait: Duration::from_secs(30) };
    let mut first = fixture.with_policy(policy);
    assert_eq!(first.step().await.unwrap(), StepOutcome::Waiting);
    assert!(waiting(&first).is_some());
    tokio::time::advance(Duration::from_secs(25)).await;
    assert_eq!(first.step().await.unwrap(), StepOutcome::Waiting);
    drop(first);
    let mut second = fixture.with_policy(policy);
    assert_eq!(second.step().await.unwrap(), StepOutcome::Waiting);
    tokio::time::advance(Duration::from_secs(29)).await;
    assert_eq!(second.step().await.unwrap(), StepOutcome::Waiting);
    tokio::time::advance(Duration::from_secs(1)).await;
    assert_eq!(second.step().await.unwrap(), StepOutcome::Settled);
}

#[tokio::test(start_paused = true)]
async fn minimum_is_sufficient_without_waiting_for_the_deadline() {
    let fixture = Fixture::new();
    let policy = BatchPolicy { min_blocks: 2, max_wait: Duration::from_secs(30) };
    fixture.set(|c| c.publishable_blocks = 1);
    let mut runner = fixture.with_policy(policy);
    assert_eq!(runner.step().await.unwrap(), StepOutcome::Waiting);
    fixture.set(|c| c.publishable_blocks = 2);
    assert_eq!(runner.step().await.unwrap(), StepOutcome::Settled);
    assert!(waiting(&runner).is_none());
}

#[tokio::test(start_paused = true)]
async fn incomplete_backlog_retains_its_timer_until_a_complete_prefix_is_available() {
    let fixture = Fixture::new();
    let policy = BatchPolicy { min_blocks: 4, max_wait: Duration::from_secs(30) };
    fixture.set(|c| c.publishable_blocks = 0);
    let mut runner = fixture.with_policy(policy);
    assert_eq!(runner.step().await.unwrap(), StepOutcome::Waiting);
    let marker = waiting(&runner).unwrap();
    tokio::time::advance(Duration::from_secs(31)).await;
    assert_eq!(runner.step().await.unwrap(), StepOutcome::Waiting);
    assert_eq!(fixture.control.lock().unwrap().prepares, 0);
    assert_eq!(waiting(&runner), Some(marker));
    fixture.set(|c| c.publishable_blocks = 1);
    assert_eq!(runner.step().await.unwrap(), StepOutcome::Settled);
}

#[tokio::test(start_paused = true)]
async fn transient_observation_and_checkpoint_errors_preserve_wait_age() {
    for checkpoint_error in [false, true] {
        let fixture = Fixture::new();
        let policy = BatchPolicy { min_blocks: 4, max_wait: Duration::from_secs(30) };
        let mut runner = fixture.with_policy(policy);
        assert_eq!(runner.step().await.unwrap(), StepOutcome::Waiting);
        let marker = waiting(&runner).unwrap();
        tokio::time::advance(Duration::from_secs(20)).await;
        fixture.set(|c| {
            c.observation_error = !checkpoint_error;
            c.checkpoint_error = checkpoint_error;
        });
        assert!(matches!(runner.step().await, Err(LanderError::Temporary(_))));
        assert_eq!(waiting(&runner), Some(marker));
        tokio::time::advance(Duration::from_secs(10)).await;
        fixture.set(|c| {
            c.observation_error = false;
            c.checkpoint_error = false;
        });
        assert_eq!(runner.step().await.unwrap(), StepOutcome::Settled);
    }
}

#[tokio::test(start_paused = true)]
async fn empty_backlog_discards_the_prior_deadline() {
    let fixture = Fixture::new();
    let policy = BatchPolicy { min_blocks: 4, max_wait: Duration::from_secs(30) };
    let mut runner = fixture.with_policy(policy);
    assert_eq!(runner.step().await.unwrap(), StepOutcome::Waiting);
    tokio::time::advance(Duration::from_secs(20)).await;
    fixture.set(|c| c.decided_height = 0);
    assert_eq!(runner.step().await.unwrap(), StepOutcome::Waiting);
    assert!(waiting(&runner).is_none());
    fixture.set(|c| c.decided_height = 2);
    assert_eq!(runner.step().await.unwrap(), StepOutcome::Waiting);
    tokio::time::advance(Duration::from_secs(10)).await;
    assert_eq!(runner.step().await.unwrap(), StepOutcome::Waiting);
    tokio::time::advance(Duration::from_secs(20)).await;
    assert_eq!(runner.step().await.unwrap(), StepOutcome::Settled);
}

#[tokio::test(start_paused = true)]
async fn checkpoint_identity_change_discards_wait_even_when_following_rpc_fails() {
    for identity_field in ["height", "hash", "generation"] {
        for checkpoint_error in [false, true] {
            let fixture = Fixture::new();
            let policy = BatchPolicy { min_blocks: 4, max_wait: Duration::from_secs(30) };
            let mut runner = fixture.with_policy(policy);
            assert_eq!(runner.step().await.unwrap(), StepOutcome::Waiting);
            tokio::time::advance(Duration::from_secs(20)).await;
            fixture.set(|c| {
                match identity_field {
                    "height" => c.snapshot.checkpoint_height += 1,
                    "hash" => c.snapshot.checkpoint_hash = B256::repeat_byte(99),
                    "generation" => c.snapshot.generation += 1,
                    _ => unreachable!(),
                }
                c.observation_error = !checkpoint_error;
                c.checkpoint_error = checkpoint_error;
            });
            assert!(matches!(runner.step().await, Err(LanderError::Temporary(_))));
            assert!(waiting(&runner).is_none());
            fixture.set(|c| {
                c.snapshot = c.request.batch.snapshot.clone();
                c.observation_error = false;
                c.checkpoint_error = false;
            });
            assert_eq!(runner.step().await.unwrap(), StepOutcome::Waiting);
            tokio::time::advance(Duration::from_secs(10)).await;
            assert_eq!(runner.step().await.unwrap(), StepOutcome::Waiting);
            tokio::time::advance(Duration::from_secs(20)).await;
            assert_eq!(runner.step().await.unwrap(), StepOutcome::Settled);
        }
    }
}

#[tokio::test(start_paused = true)]
async fn consensus_pressure_bypasses_high_threshold_and_long_wait() {
    let fixture = Fixture::new();
    let policy = BatchPolicy { min_blocks: 100, max_wait: Duration::from_secs(3600) };
    fixture.set(|c| c.force_back_pressure = true);
    let mut runner = fixture.with_policy(policy);
    assert_eq!(runner.step().await.unwrap(), StepOutcome::Settled);
    assert_eq!(fixture.control.lock().unwrap().proofs, 1);
    assert!(waiting(&runner).is_none());
}

#[tokio::test(start_paused = true)]
async fn exact_end_skips_the_wait_and_run_returns_once_it_settles() {
    let fixture = Fixture::new();
    let end = fixture.request.batch.input.lastHeight.to::<u64>();
    let policy = BatchPolicy { min_blocks: 100, max_wait: Duration::from_secs(3600) };
    fixture.set(|c| c.land_to = Some(end));
    let mut runner = fixture.with_policy(policy);
    tokio::time::timeout(Duration::from_secs(60), runner.run())
        .await
        .expect("an exact run returns once its landing settles")
        .unwrap();
    assert_eq!(fixture.lands(), 1);
}

#[tokio::test(start_paused = true)]
async fn lower_prepared_tip_does_not_bypass_the_minimum_threshold() {
    let fixture = Fixture::new();
    let policy = BatchPolicy { min_blocks: 13, max_wait: Duration::from_secs(30) };
    fixture.set(|c| c.publishable_blocks = 13);
    let mut runner = fixture.with_policy(policy);
    assert_eq!(runner.step().await.unwrap(), StepOutcome::Waiting);
    assert_eq!(fixture.control.lock().unwrap().proofs, 0);
    assert!(waiting(&runner).is_some());
    tokio::time::advance(Duration::from_secs(30)).await;
    assert_eq!(runner.step().await.unwrap(), StepOutcome::Settled);
}

#[tokio::test(start_paused = true)]
async fn empty_fresh_preparation_clears_an_expired_backlog_timer() {
    let fixture = Fixture::new();
    let policy = BatchPolicy { min_blocks: 4, max_wait: Duration::from_secs(30) };
    let mut runner = fixture.with_policy(policy);
    assert_eq!(runner.step().await.unwrap(), StepOutcome::Waiting);
    tokio::time::advance(Duration::from_secs(30)).await;
    fixture.set(|c| c.prepare_empty = true);
    assert_eq!(runner.step().await.unwrap(), StepOutcome::Waiting);
    assert!(waiting(&runner).is_none());
    fixture.set(|c| c.prepare_empty = false);
    assert_eq!(runner.step().await.unwrap(), StepOutcome::Waiting);
    tokio::time::advance(Duration::from_secs(29)).await;
    assert_eq!(runner.step().await.unwrap(), StepOutcome::Waiting);
    tokio::time::advance(Duration::from_secs(1)).await;
    assert_eq!(runner.step().await.unwrap(), StepOutcome::Settled);
}

#[tokio::test(start_paused = true)]
async fn run_wakes_at_the_remaining_batch_deadline_before_a_long_poll_interval() {
    for poll_interval in [Duration::from_secs(20), Duration::from_secs(3600)] {
        let fixture = Fixture::new();
        let policy = BatchPolicy { min_blocks: 4, max_wait: Duration::from_secs(30) };
        let mut runner = fixture.with_policy(policy);
        runner.config.poll_interval = poll_interval;
        runner.config.retry_max_delay = poll_interval;
        assert!(tokio::time::timeout(Duration::from_secs(31), runner.run()).await.is_err());
        assert_eq!(fixture.lands(), 1);
    }
}

struct DelayedProof;
#[async_trait]
impl ProofProvider for DelayedProof {
    async fn prove(&self, _: &ProofRequest) -> std::result::Result<Bytes, ProofError> {
        tokio::time::sleep(Duration::from_secs(60)).await;
        Ok(Bytes::from_static(&[0]))
    }
}
struct RejectingProof;
#[async_trait]
impl ProofProvider for RejectingProof {
    async fn prove(&self, _: &ProofRequest) -> std::result::Result<Bytes, ProofError> {
        Err(ProofError::Rejected("backend rejected immutable statement".into()))
    }
}

#[tokio::test(start_paused = true)]
async fn proof_deadline_retries_and_backend_rejection_stops_without_landing() {
    let fixture = Fixture::new();
    let mut runner = fixture.with_proofs(Arc::new(DelayedProof));
    assert!(matches!(runner.step().await, Err(LanderError::Temporary(_))));
    assert!(matches!(runner.step().await, Err(LanderError::Temporary(_))));
    assert_eq!(fixture.control.lock().unwrap().prepares, 1);
    let mut runner = fixture.with_proofs(Arc::new(RejectingProof));
    assert!(matches!(runner.step().await, Err(LanderError::Safety(_))));
    assert_eq!(fixture.lands(), 0);
}

#[tokio::test]
async fn progress_during_proving_lands_an_overlapping_batch_and_rebuilds_an_obsolete_one() {
    for (change, landed) in [(Some(6), true), (Some(1), true), (Some(12), false), (None, false)] {
        let fixture = Fixture::new();
        fixture.set(|c| {
            c.on_prove = Some(Box::new(move |c: &mut Control| match change {
                Some(height) => c.compete(height),
                None => c.reference_current = false,
            }));
        });
        let mut runner = fixture.runner();
        let expected = if landed { StepOutcome::Settled } else { StepOutcome::Rebuild };
        assert_eq!(runner.step().await.unwrap(), expected, "{change:?}");
        assert_eq!(fixture.lands(), usize::from(landed), "{change:?}");
    }
}

/// Another lander landing the same end ends a `--land-to` run with success, whether it lands
/// while this one proves, estimates or mines.
#[tokio::test(start_paused = true)]
async fn an_identical_landing_by_another_lander_ends_an_exact_run() {
    for (landing, during_proof) in
        [(Landing::Success, true), (Landing::EstimateRevert, false), (Landing::Revert, false)]
    {
        let fixture = Fixture::new();
        let end = fixture.request.batch.input.lastHeight.to::<u64>();
        fixture.set(|c| {
            c.land_to = Some(end);
            c.landing = landing;
            let competitor: Hook = Box::new(move |c: &mut Control| c.compete(end));
            if during_proof {
                c.on_prove = Some(competitor);
            } else {
                c.on_land = Some(competitor);
            }
        });
        let mut runner = fixture.runner();
        tokio::time::timeout(Duration::from_secs(60), runner.run())
            .await
            .expect("the competitor's landing settles the exact run")
            .unwrap();
        assert_eq!(runner.landed, Some(end), "{landing:?}");
        let control = fixture.control.lock().unwrap();
        assert_eq!((control.prepares, control.proofs), (1, 1), "{landing:?}");
    }
}

#[tokio::test]
async fn contradicting_checkpoint_identity_stops_before_landing() {
    for mutation in 0..3 {
        let fixture = Fixture::new();
        fixture.set(|c| {
            c.on_prove = Some(Box::new(move |c: &mut Control| {
                c.compete(6);
                match mutation {
                    0 => c.snapshot.checkpoint_hash[0] ^= 1,
                    1 => c.snapshot.checkpoint_comet_hash[0] ^= 1,
                    _ => c.snapshot.config_hash = B256::ZERO,
                }
            }));
        });
        assert!(matches!(fixture.runner().step().await, Err(LanderError::Safety(_))));
        assert_eq!(fixture.lands(), 0);
    }
}

#[tokio::test]
async fn estimation_revert_stops_only_a_still_current_batch() {
    for competition in [false, true] {
        let fixture = Fixture::new();
        fixture.set(|c| {
            c.landing = Landing::EstimateRevert;
            if competition {
                c.on_land = Some(Box::new(|c: &mut Control| c.compete(12)));
            }
        });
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
        let fixture = Fixture::new();
        let end = fixture.request.batch.input.lastHeight.to::<u64>();
        fixture.set(|c| c.landing = Landing::PendingCompetitor);
        let mut runner = fixture.runner();
        let error = runner.step().await.unwrap_err();
        assert!(error.is_retryable(), "{error}");
        fixture.set(|c| {
            if mined {
                c.compete(end);
                c.at_l1(30);
            } else {
                c.landing = Landing::Success;
            }
        });
        assert_eq!(runner.step().await.unwrap(), StepOutcome::Settled);
        assert_eq!(runner.landed, Some(end));
        let control = fixture.control.lock().unwrap();
        assert_eq!((control.prepares, control.proofs), (1, 1));
        assert_eq!(control.lands.len(), usize::from(!mined));
    }
}

#[tokio::test]
async fn mined_revert_rebuilds_and_lands_again() {
    let fixture = Fixture::new();
    fixture.set(|c| c.landing = Landing::Revert);
    let mut runner = fixture.runner();
    assert_eq!(runner.step().await.unwrap(), StepOutcome::Rebuild);
    fixture.set(|c| c.landing = Landing::Success);
    assert_eq!(runner.step().await.unwrap(), StepOutcome::Settled);
    assert_eq!(fixture.lands(), 2);
}

/// A kept batch that no longer lands is dropped without proving or sending.
#[tokio::test]
async fn temporary_failure_keeps_the_proved_batch_while_it_still_lands() {
    let fixture = Fixture::new();
    fixture.set(|c| c.landing = Landing::Temporary);
    let mut runner = fixture.runner();
    let error = runner.step().await.unwrap_err();
    assert!(error.is_retryable(), "{error}");
    fixture.set(|c| c.landing = Landing::Success);
    assert_eq!(runner.step().await.unwrap(), StepOutcome::Settled);
    {
        let control = fixture.control.lock().unwrap();
        assert_eq!((control.prepares, control.proofs, control.lands.len()), (1, 1, 1));
    }

    let fixture = Fixture::new();
    fixture.set(|c| c.landing = Landing::Temporary);
    let mut runner = fixture.runner();
    assert!(runner.step().await.is_err());
    fixture.set(|c| c.reference_current = false);
    assert_eq!(runner.step().await.unwrap(), StepOutcome::Rebuild);
    let control = fixture.control.lock().unwrap();
    assert_eq!((control.prepares, control.proofs, control.lands.len()), (1, 1, 0));
}

/// A timed-out send mined later: depth counts from the first snapshot block that shows it.
#[tokio::test]
async fn a_kept_batch_settles_at_its_depth_once_its_own_end_is_the_checkpoint() {
    let fixture = Fixture::new();
    let end = fixture.request.batch.input.lastHeight.to::<u64>();
    fixture.set(|c| {
        c.landing = Landing::Temporary;
        c.land_to = Some(end);
        c.confirmations = 3;
    });
    let mut runner = fixture.runner();
    assert!(runner.step().await.is_err());
    fixture.set(|c| c.compete(12));
    assert_eq!(runner.step().await.unwrap(), StepOutcome::Waiting);
    fixture.set(|c| c.at_l1(21));
    assert_eq!(runner.step().await.unwrap(), StepOutcome::Waiting);
    assert_eq!(runner.landed, None);
    fixture.set(|c| c.at_l1(22));
    assert_eq!(runner.step().await.unwrap(), StepOutcome::Settled);
    assert_eq!(runner.landed, Some(end));
    assert_eq!(fixture.lands(), 0);
}

/// A reorg lowering the head below the landing block drops it at once; waiting for the new
/// branch to regrow would stall the batch.
#[tokio::test]
async fn landing_settles_at_its_depth_and_is_sent_again_after_a_reorg() {
    let fixture = Fixture::new();
    fixture.set(|c| c.confirmations = 3);
    let mut runner = fixture.runner();
    assert_eq!(runner.step().await.unwrap(), StepOutcome::Waiting);
    fixture.set(|c| c.at_l1(31));
    assert_eq!(runner.step().await.unwrap(), StepOutcome::Waiting);
    fixture.set(|c| {
        c.branch = 1;
        c.snapshot = c.request.batch.snapshot.clone();
        c.at_l1(20);
    });
    assert_eq!(runner.step().await.unwrap(), StepOutcome::Waiting);
    assert_eq!(fixture.lands(), 2);
    fixture.set(|c| c.at_l1(32));
    assert_eq!(runner.step().await.unwrap(), StepOutcome::Settled);
    let control = fixture.control.lock().unwrap();
    assert_eq!((control.prepares, control.proofs), (1, 1));
}

/// A rebuild is proved only once its statement differs from the cancelled one.
#[tokio::test]
async fn cancelled_request_is_never_resubmitted() {
    let fixture = Fixture::new();
    fixture.set(|c| c.cancel = true);
    let mut runner = fixture.runner();
    assert_eq!(runner.step().await.unwrap(), StepOutcome::Rebuild);
    fixture.set(|c| c.at_l1(51));
    assert_eq!(runner.step().await.unwrap(), StepOutcome::Waiting);
    assert_eq!(fixture.control.lock().unwrap().prepares, 1);
    fixture.set(|c| c.at_l1(52));
    assert_eq!(runner.step().await.unwrap(), StepOutcome::Waiting);
    fixture.set(|c| c.at_l1(83));
    assert_eq!(runner.step().await.unwrap(), StepOutcome::Waiting);
    {
        let control = fixture.control.lock().unwrap();
        assert_eq!((control.prepares, control.proofs), (2, 1));
    }
    fixture.set(|c| {
        c.statement = Some(B256::repeat_byte(0x51));
        c.at_l1(84);
    });
    assert_eq!(runner.step().await.unwrap(), StepOutcome::Settled);
    let control = fixture.control.lock().unwrap();
    assert_eq!((control.prepares, control.proofs, control.lands.len()), (3, 2, 1));
}

#[tokio::test]
async fn a_new_branch_landing_the_same_end_restarts_the_confirmation_count() {
    let fixture = Fixture::new();
    let end = fixture.request.batch.input.lastHeight.to::<u64>();
    fixture.set(|c| {
        c.confirmations = 3;
        c.land_to = Some(end);
    });
    let mut runner = fixture.runner();
    assert_eq!(runner.step().await.unwrap(), StepOutcome::Waiting);
    fixture.set(|c| {
        c.branch = 1;
        c.at_l1(31);
    });
    assert_eq!(runner.step().await.unwrap(), StepOutcome::Waiting);
    fixture.set(|c| c.at_l1(32));
    assert_eq!(runner.step().await.unwrap(), StepOutcome::Waiting);
    fixture.set(|c| c.at_l1(33));
    assert_eq!(runner.step().await.unwrap(), StepOutcome::Settled);
    assert_eq!(runner.landed, Some(end));
    assert_eq!(fixture.lands(), 1);
}

#[tokio::test]
async fn a_landing_seen_in_a_reorganized_snapshot_does_not_settle() {
    let fixture = Fixture::new();
    let end = fixture.request.batch.input.lastHeight.to::<u64>();
    fixture.set(|c| {
        c.landing = Landing::Temporary;
        c.land_to = Some(end);
    });
    let mut runner = fixture.runner();
    assert!(runner.step().await.is_err());
    fixture.set(|c| {
        c.compete(12);
        c.reorg_after_snapshot = true;
    });
    assert!(runner.step().await.unwrap_err().is_retryable());
    assert_eq!(runner.landed, None);
    fixture.set(|c| {
        c.snapshot = c.request.batch.snapshot.clone();
        c.at_l1(20);
        c.landing = Landing::Success;
    });
    assert_eq!(runner.step().await.unwrap(), StepOutcome::Settled);
    assert_eq!(runner.landed, Some(end));
    let control = fixture.control.lock().unwrap();
    assert_eq!((control.proofs, control.lands.len()), (1, 1));
}

#[tokio::test]
async fn a_landing_does_not_settle_on_a_reorganized_head() {
    let fixture = Fixture::new();
    fixture.set(|c| {
        c.confirmations = 3;
        c.fork = 30;
    });
    let mut runner = fixture.runner();
    assert_eq!(runner.step().await.unwrap(), StepOutcome::Waiting);
    fixture.set(|c| {
        c.at_l1(32);
        c.reorg_after_snapshot = true;
    });
    assert!(runner.step().await.unwrap_err().is_retryable());
    assert_eq!(runner.landed, None);
    fixture.set(|c| c.at_l1(31));
    assert_eq!(runner.step().await.unwrap(), StepOutcome::Waiting);
    fixture.set(|c| c.at_l1(32));
    assert_eq!(runner.step().await.unwrap(), StepOutcome::Settled);
    assert_eq!(fixture.lands(), 1);
}

#[tokio::test]
async fn every_cancelled_request_of_a_checkpoint_is_remembered() {
    let fixture = Fixture::new();
    let (a, b, c2) = (B256::repeat_byte(0xa), B256::repeat_byte(0xb), B256::repeat_byte(0xc));
    fixture.set(|c| {
        c.cancel = true;
        c.statement = Some(a);
    });
    let mut runner = fixture.runner();
    assert_eq!(runner.step().await.unwrap(), StepOutcome::Rebuild);
    fixture.set(|c| {
        c.cancel = true;
        c.statement = Some(b);
        c.at_l1(52);
    });
    assert_eq!(runner.step().await.unwrap(), StepOutcome::Rebuild);
    for (statement, l1) in [(a, 84), (b, 116)] {
        fixture.set(|c| {
            c.statement = Some(statement);
            c.at_l1(l1);
        });
        assert_eq!(runner.step().await.unwrap(), StepOutcome::Waiting);
    }
    assert_eq!(fixture.control.lock().unwrap().proofs, 2);
    fixture.set(|c| {
        c.statement = Some(c2);
        c.at_l1(148);
    });
    assert_eq!(runner.step().await.unwrap(), StepOutcome::Settled);
    let control = fixture.control.lock().unwrap();
    assert_eq!((control.proofs, control.lands.len()), (3, 1));
}

/// A checkpoint c inside the interval must recompute the cut leaf at index c - p - 1.
#[test]
fn overlap_recomputes_the_leaf_at_c() {
    let fixture = Fixture::new();
    let batch = &fixture.request.batch;
    for c in 1..12 {
        fixture.set(|control| control.compete(c));
        let current = fixture.control.lock().unwrap().snapshot.clone();
        assert!(super::overlapping_frontier(&current, batch).unwrap(), "c = {c}");
        let mut changed = current.clone();
        changed.checkpoint_comet_hash[31] ^= 1;
        assert!(
            matches!(super::overlapping_frontier(&changed, batch), Err(LanderError::Safety(_))),
            "c = {c}"
        );
    }
    let mut parent = batch.snapshot.clone();
    assert!(super::overlapping_frontier(&parent, batch).unwrap());
    parent.checkpoint_comet_hash[31] ^= 1;
    assert!(matches!(super::overlapping_frontier(&parent, batch), Err(LanderError::Safety(_))));
}
