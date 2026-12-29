//! Stock lander and host on an isolated, four-validator network.
//! Only the remote worker outcome and rival timing are scheduled.
#[path = "formal/included.rs"]
mod mined;
mod support;

use std::{
    env, fs,
    sync::{Arc, Mutex},
    time::Duration,
};

use abci::{app::trust::TrustPhase, rules::decode_extra_data_prefix};
use alloy_eips::{BlockId, BlockNumberOrTag};
use alloy_primitives::{Address, Bytes, U256};
use alloy_provider::Provider;
use anyhow::{Context, Result, bail, ensure};
use async_trait::async_trait;
use lander::{
    LanderError, PreparedBatch, ProofError, ProofProvider,
    batch::BatchBuilder,
    comet::HttpCometSource,
    l1::RpcLandingSource,
    raiko2::{Raiko2Config, Raiko2ProofProvider},
    runner::{Runner, RunnerConfig, StepOutcome},
    tx::{LandingReceipt, LandingSender},
};
use support::{
    ContractFixture,
    contracts::{IEtnaInbox, land_as},
};
use test_harness::{
    ContractConsensus, anvil_request, free_port, mine_l1_blocks, service_worker::Worker,
    set_interval_mining, staker, wait_until,
};
use tokio::process::{Child, Command};

const POLL: Duration = Duration::from_millis(100);
const WAIT: Duration = Duration::from_secs(90);
type Row = [u64; 12];

// Runner prepares against the latest L1 view. Re-read its exact pin,
// including on a retry after L1 has advanced. Only the original switch
// has a self-link and no Comet block in these generation-zero runs.
async fn check_job_parent(f: &ContractFixture, batch: &PreparedBatch) -> Result<()> {
    let snapshot = &batch.snapshot;
    let height = snapshot.checkpoint_height;
    let p = &f.anvil.provider;
    let block = p.get_block_by_number(snapshot.l1_block_number.into()).await?.context("job pin")?;
    ensure!(
        snapshot.inbox == f.inbox &&
            block.header.hash == snapshot.l1_block_hash &&
            snapshot.generation == 0 &&
            batch.input.parentHeight == U256::from(height),
        "wrong job origin"
    );
    let pin = BlockId::hash_canonical(block.header.hash);
    let inbox = IEtnaInbox::new(f.inbox, p);
    let checkpoint = inbox.lastCheckpoint().block(pin).call().await?;
    let record = inbox.landings(batch.input.parentHeight).block(pin).call().await?;
    ensure!(
        checkpoint.height.to::<u64>() == height &&
            checkpoint.blockHash == snapshot.checkpoint_hash &&
            record.generation.is_zero() &&
            record.elHash == snapshot.checkpoint_hash &&
            record.cometHash == snapshot.checkpoint_comet_hash,
        "job parent differs from its pinned checkpoint"
    );
    if height == 0 {
        ensure!(
            record.parentHeight.is_zero() &&
                record.cometHash.is_zero() &&
                record.elHash == f.parent_header.hash_slow(),
            "invalid switch record"
        );
    } else {
        ensure!(
            record.parentHeight.to::<u64>() < height && !record.cometHash.is_zero(),
            "expected an ordinary landing"
        );
    }
    Ok(())
}

struct Observer {
    inner: Raiko2ProofProvider,
    jobs: Mutex<Vec<PreparedBatch>>,
    replies: Mutex<Vec<Result<Bytes, ProofError>>>,
}

#[async_trait]
impl ProofProvider for Observer {
    async fn prove(&self, batch: &PreparedBatch) -> Result<Bytes, ProofError> {
        self.jobs.lock().unwrap().push(batch.clone());
        let reply = self.inner.prove(batch).await;
        self.replies.lock().unwrap().push(reply.clone());
        reply
    }
}

#[async_trait]
impl LandingSender for Observer {
    fn sender(&self) -> Address {
        Address::repeat_byte(0x42)
    }
    async fn land(&self, _: &PreparedBatch, _: &Bytes) -> lander::Result<LandingReceipt> {
        panic!("the worker never issued a proof")
    }
}

async fn wait_service(service: &mut Child, url: &url::Url) -> Result<()> {
    let probe = reqwest::Client::builder().no_proxy().timeout(Duration::from_secs(2)).build()?;
    let deadline = tokio::time::Instant::now() + Duration::from_secs(25);
    loop {
        if let Some(status) = service.try_wait()? {
            bail!("service exited before startup: {status}");
        }
        if probe.get(url.join("health")?).send().await.is_ok_and(|r| r.status().is_success()) {
            break;
        }
        ensure!(tokio::time::Instant::now() < deadline, "service health timeout");
        tokio::time::sleep(POLL).await;
    }
    Ok(())
}

struct Host {
    child: Child,
    url: url::Url,
}

fn spawn_host(dir: &tempfile::TempDir) -> Result<Child> {
    Ok(Command::new(env::var("ETNA_SERVICE_BIN")?)
        .current_dir(dir.path())
        .env_clear()
        .env("RUST_LOG", "warn")
        .env("TOKIO_WORKER_THREADS", "2")
        .args(["--config", "service.toml"])
        .kill_on_drop(true)
        .spawn()?)
}

async fn launch(
    f: &ContractFixture,
    nodes: &ContractConsensus,
    worker: &url::Url,
    verifier: Address,
    dir: &tempfile::TempDir,
) -> Result<(Host, Arc<Observer>)> {
    let genesis = f.anvil.provider.get_block_by_number(0.into()).await?.context("L1 genesis")?;
    let port = free_port()?;
    let config = format!(
        r#"[server]
host = "127.0.0.1"
port = {port}
[[rpc.pairs]]
network = "taiko_dev"
l1_network = "taiko_dev_l1"
l1_rpc = "{}"
l2_rpc = "{}"
[runtime]
environment = "development"
namespace = "formal-service-{port}"
[runtime.store]
backend = "memory"
[prover.risc0]
enabled = false
[prover.sp1]
enabled = false
[prover.native]
enabled = false
[prover.sgx]
enabled = false
[prover.sgxgeth]
enabled = false
[prover.etna]
network = "taiko_dev"
l1_genesis_hash = "{}"
inbox = "{}"
staking = "{}"
unsettled_limit = {}
sgx_verifier = "{}"
sgx_url = "{}"
comet_rpc = "{}"
max_blocks = 2
sgx_timeout_ms = 45000
prepare_timeout_ms = 45000
"#,
        f.anvil.http,
        f.l2.http,
        genesis.header.hash,
        f.inbox,
        f.params.staking,
        f.params.unsettled_limit,
        verifier,
        worker,
        nodes.cmt.url(),
    );
    fs::write(dir.path().join("service.toml"), config)?;
    let url = url::Url::parse(&format!("http://127.0.0.1:{port}"))?;
    let mut service = Host { child: spawn_host(dir)?, url };
    wait_service(&mut service.child, &service.url).await?;
    let inner = Raiko2ProofProvider::new(Raiko2Config {
        url: service.url.clone(),
        api_key: None,
        poll_interval: POLL,
        request_timeout: Duration::from_secs(10),
    })?;
    Ok((service, Arc::new(Observer { inner, jobs: Mutex::default(), replies: Mutex::default() })))
}

struct Trace<'a> {
    f: &'a ContractFixture,
    nodes: &'a ContractConsensus,
    observed: Arc<Observer>,
    inputs: (u64, u64),
    rows: Vec<Row>,
    packets: u64,
}

// A halted proposer is sufficient. The other nodes may only have voted nil.
async fn plateau(
    f: &ContractFixture,
    nodes: &ContractConsensus,
    target: u64,
) -> Result<(u64, u64)> {
    nodes.wait_for_height(target).await?;
    wait_until("pressure at the applied head", WAIT, POLL, || async {
        let mut blocked = false;
        let mut observed = None;
        for peer in &nodes.peers {
            let status = peer.abci_status().await?;
            if status.head != target ||
                peer.latest_height().await? != target ||
                status.trust_phase != TrustPhase::Ready ||
                !status.trust_target.is_some_and(|t| t.height == status.last_checkpoint_height)
            {
                return Ok(None);
            }
            blocked |= status.halt_reason.as_deref() == Some("back_pressure");
            let sample = (status.head, status.last_checkpoint_height);
            ensure!(observed.replace(sample).is_none_or(|last| last == sample), "peer split");
        }
        let el = f.l2.provider.get_block_number().await?;
        Ok(if blocked && el == target { observed } else { None })
    })
    .await
}

async fn pressure(
    f: &ContractFixture,
    nodes: &ContractConsensus,
    stop: u64,
    historical: bool,
) -> Result<[u64; 5]> {
    let p = &f.anvil.provider;
    let inbox = IEtnaInbox::new(f.inbox, p);
    let (tip, applied) = plateau(f, nodes, stop).await?;
    let latest = f.checkpoint().await?.0;
    let final_cut = inbox.lastCheckpoint().block(BlockNumberOrTag::Finalized.into()).call().await?;
    // After release, read H3 from the actual chain. Its successor proves
    // progress there even if the monitor only saw the plateau at H4.
    let (head, checkpoint, blocked) = if historical {
        let block = nodes.cmt.envelope(tip - 1).await?.block;
        let next = nodes.cmt.envelope(tip).await?.block;
        ensure!(next.header.parent_hash == block.header.hash_slow(), "missing successor");
        let extra = decode_extra_data_prefix(&block.header.extra_data)?;
        let anchor = inbox
            .lastCheckpoint()
            .block(BlockNumberOrTag::Number(extra.anchor).into())
            .call()
            .await?;
        (block.header.number, anchor.height.to::<u64>(), 0)
    } else {
        (tip, applied, 1)
    };
    Ok([latest, final_cut.height.to::<u64>(), head, checkpoint, blocked])
}

impl Trace<'_> {
    async fn record(
        &mut self,
        event: u64,
        batch: Option<&PreparedBatch>,
        same: bool,
    ) -> Result<()> {
        let stop =
            if event == 7 || event == 8 || self.rows.iter().any(|r| r[2] == 8) { 4 } else { 2 };
        let [latest, final_height, head, checkpoint, blocked] =
            pressure(self.f, self.nodes, stop, event == 7).await?;
        let (parent, end) =
            batch.map_or((0, 0), |b| (b.snapshot.checkpoint_height, b.last_height()));
        ensure!(self.observed.jobs.lock().unwrap().len() as u64 == self.packets, "unobserved job");
        self.rows.push([
            self.inputs.0,
            self.inputs.1,
            event,
            parent,
            end,
            self.packets,
            u64::from(same),
            latest,
            final_height,
            head,
            checkpoint,
            blocked,
        ]);
        Ok(())
    }

    async fn attempt(
        &mut self,
        runner: &mut Runner,
        worker: &mut Worker,
        code: &'static str,
    ) -> Result<PreparedBatch> {
        let mut step = Box::pin(runner.step());
        let (body, reply) = tokio::select! {
            request = worker.pending.recv() => request.context("worker stopped")?,
            result = &mut step => bail!("step finished before worker received a packet: {result:?}"),
        };
        ensure!(body.starts_with(b"ETN9") && body.len() > 4, "host packet framing");
        self.packets += 1;
        let (batch, reused) = {
            let jobs = self.observed.jobs.lock().unwrap();
            let batch = jobs.last().context("missing submitted batch")?;
            (batch.clone(), jobs.len() > 1 && jobs[jobs.len() - 2] == *batch)
        };
        ensure!(
            self.observed.replies.lock().unwrap().len() as u64 + 1 == self.packets,
            "worker response already recorded"
        );
        check_job_parent(self.f, &batch).await?;
        self.record(2, Some(&batch), reused).await?;
        reply.send(code).map_err(|_| anyhow::anyhow!("host disconnected"))?;
        let outcome = step.await;
        // We schedule the next step explicitly. The stock run loop must
        // also allow this retry before the trace can continue.
        if let Err(error) = &outcome {
            ensure!(error.is_retryable(), "terminal proof failure: {error:?}");
        }
        let event = {
            let replies = self.observed.replies.lock().unwrap();
            ensure!(replies.len() as u64 == self.packets, "missing host response");
            match (replies.last(), outcome) {
                (Some(Err(ProofError::Temporary(reason))), Err(LanderError::Proof(message)))
                    if message == *reason && message.contains("failed") =>
                {
                    3
                }
                (Some(Err(ProofError::ResourceLimit)), Ok(StepOutcome::Rebuild)) => 4,
                other => bail!("unexpected proof outcome: {other:?}"),
            }
        };
        self.record(event, Some(&batch), false).await?;
        Ok(batch)
    }

    fn runner(&self) -> Result<Runner> {
        let comet = Arc::new(HttpCometSource::new(self.nodes.cmt.url(), Duration::from_secs(10))?);
        let l1 =
            Arc::new(RpcLandingSource::new(self.f.anvil.provider.clone(), self.f.params.clone()));
        Ok(Runner::new(
            BatchBuilder::new(comet, l1.clone(), 2),
            l1,
            self.observed.clone(),
            self.observed.clone(),
            RunnerConfig {
                min_blocks: 2,
                max_wait: WAIT,
                poll_interval: POLL,
                proof_timeout: WAIT,
            },
        ))
    }

    async fn run(&mut self, worker: &mut Worker) -> Result<()> {
        let mut runner = self.runner()?;
        self.record(1, None, false).await?;
        if self.inputs.0 == 1 {
            let job = self.attempt(&mut runner, worker, "INVALID_REQUEST").await?;
            // A rebuild from the latest snapshot would now be distinguishable.
            let l1 = &self.f.anvil.provider;
            mine_l1_blocks(l1, 1).await?;
            ensure!(
                l1.get_block_number().await? > job.snapshot.l1_block_number,
                "L1 did not advance"
            );
        }
        let rival = self.attempt(&mut runner, worker, "RESOURCE_LIMIT").await?;
        let active = if self.inputs.1 == 0 {
            self.attempt(&mut runner, worker, "RESOURCE_LIMIT").await?;
            let error = tokio::time::timeout(Duration::from_secs(10), runner.run())
                .await
                .context("lander did not terminate")?
                .expect_err("terminal capacity");
            ensure!(
                matches!(error, LanderError::Capacity(_)) && !error.is_retryable(),
                "unexpected exit: {error:?}"
            );
            drop(runner);
            self.record(5, None, false).await?;
            None
        } else {
            Some(runner)
        };

        // The competing account uses the same prepared public statement
        // through the fixture verifier. Keep it unfinalized for one sample.
        let p = &self.f.anvil.provider;
        set_interval_mining(p, 0).await?;
        anvil_request::<serde_json::Value>(p, "evm_setAutomine", serde_json::json!([true])).await?;
        self.f.expect_statement(rival.statement_hash).await?;
        let receipt = land_as(p, staker(1), &rival).await?;
        mined::included(self.f, receipt.transaction_hash, &rival).await?;
        self.record(6, Some(&rival), false).await?;
        mine_l1_blocks(p, 3).await?;
        set_interval_mining(p, 1).await?;
        self.record(7, None, false).await?;
        self.record(8, None, false).await?;
        let mut runner = match active {
            Some(runner) => runner,
            None => {
                let fresh = self.runner()?;
                self.record(9, None, false).await?;
                fresh
            }
        };
        self.attempt(&mut runner, worker, "RESOURCE_LIMIT").await?;
        ensure!(worker.pending.is_empty(), "extra worker attempts");
        Ok(())
    }
}

async fn replay(
    inputs: (u64, u64),
    f: &ContractFixture,
    nodes: &mut ContractConsensus,
) -> Result<Vec<Row>> {
    ensure!(nodes.peers.len() == 4 && f.params.unsettled_limit == 2, "fixture setup");
    let mut worker = Worker::start().await;
    let dir = tempfile::tempdir()?;
    let (mut service, observed) = launch(f, nodes, &worker.url, f.verifier, &dir).await?;
    let mut trace = Trace { f, nodes, inputs, observed, rows: Vec::new(), packets: 0 };
    let result = trace.run(&mut worker).await;
    let stopped = service.child.kill().await;
    result?;
    stopped?;
    Ok(trace.rows)
}

async fn exercise<const N: usize, I: Copy>(
    cases: &[I],
    replay: impl AsyncFn(I, &ContractFixture, &mut ContractConsensus) -> Result<Vec<[u64; N]>>,
) -> Result<()> {
    println!("\nETNA-WORKSPACE {}", env!("CARGO_MANIFEST_DIR"));
    for &inputs in cases {
        let f = ContractFixture::deploy_config(4, 2).await?;
        let result: Result<_> = async {
            set_interval_mining(&f.anvil.provider, 1).await?;
            let mut nodes = f.start_consensus().await?;
            let result = replay(inputs, &f, &mut nodes).await;
            let stopped = nodes.stop().await;
            let rows = result?;
            stopped?;
            Ok(rows)
        }
        .await;
        let l2 = f.l2.stop().await;
        let anvil = f.anvil.stop().await;
        let rows = result?;
        l2?;
        anvil?;
        println!(
            "ETNA {}",
            serde_json::to_string(&rows.iter().map(|r| r.as_slice()).collect::<Vec<_>>())?
        );
    }
    Ok(())
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[ignore]
async fn native() -> Result<()> {
    exercise(&[(0, 1), (1, 0)], replay).await
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[ignore]
async fn driven() -> Result<()> {
    let cases: Vec<_> = serde_json::from_str(&env::var("ETNA_SERVICE_INPUTS")?)?;
    exercise(&cases, replay).await
}
