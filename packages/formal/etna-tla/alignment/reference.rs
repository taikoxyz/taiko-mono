//! Age the same publication at proof return and between estimation and inclusion.
#[path = "formal/estimate.rs"]
mod estimate;
#[path = "formal/included.rs"]
mod mined;
#[path = "formal/reference_rpc.rs"]
mod reference_rpc;
mod support;

use std::{
    sync::{
        Arc, Mutex,
        atomic::{AtomicU64, Ordering::SeqCst},
    },
    time::Duration,
};

use alloy_primitives::{Address, B256, Bytes, U256};
use alloy_provider::Provider;
use anyhow::{Context, Result, bail, ensure};
use async_trait::async_trait;
use lander::{
    LanderError, PreparedBatch, ProofError, ProofProvider,
    batch::BatchBuilder,
    contracts::AlreadySettled,
    l1::RpcLandingSource,
    runner::{Runner, RunnerConfig, StepOutcome},
    tx::{LandingReceipt, LandingSender, TxManagerConfig, TxSender},
};
use support::{
    ContractFixture,
    contracts::{IEtnaInbox, land_as},
    fixtures::FixtureChain,
};
use test_harness::{dev_signer, mine_l1_blocks, staker};
use tokio::sync::{mpsc, oneshot};

const WAIT: Duration = Duration::from_secs(180);
type Row = [u64; 18];

struct Job {
    batch: PreparedBatch,
    proof: Bytes,
}

impl Job {
    fn reference(&self) -> u64 {
        self.batch.input.l1ReferenceBlockNumber.to()
    }

    fn age(&self, height: u64) -> Result<u64> {
        height.checked_sub(self.reference()).context("future L1 reference")
    }
}

struct Observer {
    tx: TxSender,
    requests: mpsc::Sender<(Arc<Job>, oneshot::Sender<()>)>,
    proved: Mutex<Option<Arc<Job>>>,
    attempts: AtomicU64,
    reads: Arc<Mutex<reference_rpc::Reads>>,
}

#[async_trait]
impl ProofProvider for Observer {
    async fn prove(&self, batch: &PreparedBatch) -> Result<Bytes, ProofError> {
        // The statement-bound verifier accepts opaque bytes. Distinguish rebuilt jobs.
        let job = Arc::new(Job {
            batch: batch.clone(),
            proof: Bytes::copy_from_slice(batch.statement_hash.as_slice()),
        });
        let (release, wait) = oneshot::channel();
        self.requests
            .send((job.clone(), release))
            .await
            .map_err(|_| ProofError::Rejected("observer stopped".into()))?;
        wait.await.map_err(|_| ProofError::Rejected("proof gate closed".into()))?;
        *self.proved.lock().unwrap() = Some(job.clone());
        Ok(job.proof.clone())
    }
}

#[async_trait]
impl LandingSender for Observer {
    fn sender(&self) -> Address {
        self.tx.sender()
    }

    async fn land(&self, batch: &PreparedBatch, proof: &Bytes) -> lander::Result<LandingReceipt> {
        self.attempts.fetch_add(1, SeqCst);
        if !self
            .proved
            .lock()
            .unwrap()
            .as_ref()
            .is_some_and(|job| &job.batch == batch && &job.proof == proof)
        {
            return Err(LanderError::Safety("sender changed the proved publication".into()));
        }
        let sent = self.tx.land(batch, proof).await?;
        self.reads.lock().unwrap().receipt = Some(sent);
        Ok(sent)
    }
}

async fn checkpoint(f: &ContractFixture, chain: &FixtureChain, rival: u64) -> Result<(u64, u64)> {
    let (height, hash) = f.checkpoint().await?;
    let inbox = IEtnaInbox::new(f.inbox, &f.anvil.provider);
    let saved = inbox.landings(U256::from(height)).call().await?;
    let parent = saved.parentHeight.to::<u64>();
    let comet = if height == 0 {
        B256::ZERO
    } else {
        chain.blocks.get(height as usize - 1).context("undecided checkpoint")?.comet_hash
    };
    ensure!(
        hash == chain.headers[height as usize].hash_slow() &&
            saved.elHash == hash &&
            saved.cometHash == comet &&
            saved.generation.is_zero() &&
            parent == if height == 4 && rival == 2 { 2 } else { 0 },
        "incorrect landing at {height} with parent {parent}"
    );
    Ok((height, parent))
}

async fn prepare_reply(
    f: &ContractFixture,
    chain: &FixtureChain,
    job: &Job,
    previous: Option<&Job>,
    age: u64,
    rival: u64,
) -> Result<u64> {
    let p = &f.anvil.provider;
    let batch = &job.batch;
    let (start, _) = checkpoint(f, chain, rival).await?;
    ensure!(
        start == if previous.is_none() { 0 } else { rival } &&
            batch.input.parentHeight == U256::from(start) &&
            batch.last_height() == 4 &&
            batch.snapshot.checkpoint_height == start,
        "unexpected publication"
    );
    if let Some(old) = previous {
        ensure!(
            old.batch.statement_hash != batch.statement_hash && old.reference() < job.reference(),
            "rebuilt job did not refresh its statement and reference"
        );
    } else if rival != 0 {
        let prefix = chain.prepare(f, rival).await?;
        f.expect_statement(prefix.statement_hash).await?;
        let sent = land_as(p, staker(1), &prefix).await?;
        mined::included(f, sent.transaction_hash, &prefix).await?;
        ensure!(checkpoint(f, chain, rival).await? == (rival, 0), "rival checkpoint");
    }
    f.expect_statement(batch.statement_hash).await?;
    if previous.is_none() {
        let elapsed = job.age(p.get_block_number().await?)?;
        let extra = age.checked_sub(elapsed).context("reference already too old")?;
        mine_l1_blocks(p, extra).await?;
    }
    let height = p.get_block_number().await?;
    ensure!(previous.is_some() || job.age(height)? == age, "wrong proof-return height {height}");
    Ok(height)
}

async fn scenario(
    f: &ContractFixture,
    [age, delay, rival]: [u64; 3],
    margin: bool,
) -> Result<Vec<Row>> {
    let p = &f.anvil.provider;
    let mut chain = FixtureChain::new(f)?;
    chain.extend(f, 4).await?;
    let chain = Arc::new(chain);
    let (source, reads) = reference_rpc::observe(p);
    let l1 = Arc::new(RpcLandingSource::new(source, f.params.clone()));
    let (provider, mut gate) = estimate::hold(p, margin);
    let poll = Duration::from_millis(50);
    let config = TxManagerConfig { receipt_query_interval: poll, ..Default::default() };
    let tx = TxSender::new(provider, dev_signer().into(), config, p.get_chain_id().await?).await?;
    let (requests, mut proofs) = mpsc::channel(1);
    let observer = Arc::new(Observer {
        tx,
        requests,
        proved: Mutex::default(),
        attempts: AtomicU64::default(),
        reads,
    });
    let mut runner = Runner::new(
        BatchBuilder::new(chain.clone(), l1.clone(), 4),
        l1,
        observer.clone(),
        observer.clone(),
        RunnerConfig {
            min_blocks: 1,
            max_wait: Duration::ZERO,
            poll_interval: poll,
            proof_timeout: WAIT,
        },
    );
    let mut rows = Vec::new();
    let mut current: Option<Arc<Job>> = None;
    let mut retry = false;
    let mut held = false;
    for step in 1..=4 {
        let account = observer.sender();
        let nonce = p.get_transaction_count(account).await?;
        let balance = p.get_balance(account).await?;
        let mut proved = 0;
        // Keep watching the last reference on the idle poll too. A rebuilt
        // job replaces it only after construction, before proof release.
        if let Some(job) = &current {
            observer.reads.lock().unwrap().watch(job.reference())?;
        }
        let mut checked_at = if retry { Some(p.get_block_number().await?) } else { None };
        let quotes_before = gate.estimates();
        let sent_before = gate.counts().1;
        let mut quote = None;
        let mut poll = Box::pin(runner.step());
        let result = loop {
            tokio::select! {
                result = &mut poll => break result,
                request = proofs.recv() => {
                    ensure!(!retry && proved == 0, "unexpected new proof");
                    let (job, release) = request.context("proof provider stopped")?;
                    checked_at = Some(prepare_reply(f, &chain, &job, current.as_deref(), age, rival).await?);
                    // BatchBuilder has already read the reference to construct the job.
                    // Observe only subsequent checks, starting before Runner resumes.
                    observer.reads.lock().unwrap().watch(job.reference())?;
                    current = Some(job);
                    proved += 1;
                    release.send(()).map_err(|_| anyhow::anyhow!("proof request dropped"))?;
                }
                ready = &mut gate.first, if !held => {
                    let (gas, release) = ready?;
                    held = true;
                    quote = Some(gas);
                    // A skipped first send leaves this gate armed for the rebuilt job.
                    if step == 1 && delay != 0 {
                        mine_l1_blocks(p, delay).await?;
                    }
                    release.send(()).map_err(|_| anyhow::anyhow!("estimate dropped"))?;
                }
            }
        };
        let outcome = match result {
            Ok(StepOutcome::Waiting) => 1,
            Ok(StepOutcome::Rebuild) => 2,
            Ok(StepOutcome::Settled) => 3,
            Err(error @ LanderError::Transaction(_)) if error.is_retryable() => 4,
            Err(error) => return Err(error.into()),
        };
        let reads = std::mem::take(&mut *observer.reads.lock().unwrap());
        let attempts = observer.attempts.swap(0, SeqCst);
        let submissions = gate.counts().1 - sent_before;
        let sent = reads.receipt;
        ensure!(
            attempts == gate.estimates() - quotes_before &&
                attempts == submissions &&
                attempts == u64::from(sent.is_some()),
            "unmatched estimate, send or receipt"
        );
        let paid = p.get_balance(account).await?;
        ensure!(
            p.get_transaction_count(account).await? == nonce + submissions &&
                paid + U256::from(sent.map_or(0, |s| s.fee)) == balance,
            "unaccounted nonce or fee"
        );
        let job = current.as_ref().context("runner skipped the initial job")?;
        let check_age = checked_at.map(|height| job.age(height)).transpose()?.unwrap_or(0);
        let history = reads.mask(p, job.batch.input.l1ReferenceBlockNumber, checked_at).await?;
        let (parent, last) = if proved + attempts == 0 {
            (0, 0)
        } else {
            (job.batch.input.parentHeight.to(), job.batch.last_height())
        };
        let (mined_age, contract_history, receipt) = if let Some(sent) = sent {
            let gas = match quote {
                Some(gas) => gas,
                None => gate.retry.try_recv().context("missing fresh estimate")?,
            };
            let (used, receipt) =
                reference_rpc::execution(f, sent, &job.batch, &job.proof, gas, account, nonce)
                    .await?;
            (job.age(sent.block_number)?, used, receipt)
        } else {
            (0, 0, 0)
        };
        let (end, recorded) = checkpoint(f, &chain, rival).await?;
        ensure!(
            sent.is_some_and(|s| s.success) == (outcome == 3) &&
                end == if matches!(outcome, 1 | 3) { 4 } else { rival },
            "receipt and checkpoint disagree at step {step}"
        );
        rows.push([
            age,
            delay,
            rival,
            step,
            parent,
            last,
            proved,
            check_age,
            history,
            attempts,
            submissions,
            mined_age,
            contract_history,
            receipt,
            outcome,
            end,
            recorded,
            reads.numbered_mask(job.reference())?,
        ]);
        if outcome == 1 {
            return Ok(rows);
        }
        retry = outcome == 4;
    }
    bail!("runner did not reach idle within four steps")
}

async fn replay(cases: &[[u64; 3]], margin: bool) -> Result<()> {
    println!("\nETNA-WORKSPACE {}", env!("CARGO_MANIFEST_DIR"));
    ensure!(!cases.is_empty(), "empty reference schedules");
    for &case in cases {
        let [age, delay, rival] = case;
        ensure!(
            matches!(age, 255..=257 | 8189..=8192) && delay <= 1 && matches!(rival, 0 | 2 | 4),
            "invalid reference schedule {case:?}"
        );
        let f = ContractFixture::deploy().await?;
        let result = tokio::time::timeout(2 * WAIT, scenario(&f, case, margin)).await;
        let l2 = f.l2.stop().await;
        let anvil = f.anvil.stop().await;
        let rows = result.context("reference schedule timed out")??;
        l2?;
        anvil?;
        println!("ETNA {}", serde_json::to_string(&rows)?);
    }
    Ok(())
}

#[tokio::test]
#[ignore = "disposable Inbox and statement-bound mock verifier"]
async fn native_reference() -> Result<()> {
    replay(
        &[
            [255, 0, 0],
            [255, 1, 2],
            [256, 0, 2],
            [256, 1, 0],
            [257, 0, 2],
            [257, 0, 4],
            [257, 1, 0],
            [8189, 0, 0],
            [8189, 0, 4],
            [8190, 0, 0],
            [8190, 1, 2],
            [8191, 0, 0],
            [8191, 0, 4],
            [8192, 0, 2],
            [8192, 0, 4],
        ],
        false,
    )
    .await
}

#[tokio::test]
#[ignore = "requires ETNA_REFERENCE_INPUTS and disposable Anvil"]
async fn driven_reference() -> Result<()> {
    let cases: Vec<[u64; 3]> = serde_json::from_str(&std::env::var("ETNA_REFERENCE_INPUTS")?)?;
    replay(&cases, false).await
}

#[tokio::test]
#[ignore = "controlled first quote at the BLOCKHASH boundary"]
async fn margin_reference() -> Result<()> {
    replay(&[[255, 1, 0], [255, 1, 2]], true).await
}
