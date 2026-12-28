//! Successful proofs from the native development worker and real L1 verifiers.
//! Hold the completed response, leaving Runner's checkpoint recheck intact.
use std::{
    path::PathBuf,
    sync::atomic::{AtomicU64, Ordering},
};

use alloy::{
    sol,
    sol_types::{SolCall, SolValue},
};
use lander::tx::{TxManagerConfig, TxSender};
use support::contracts::{transact, view};
use test_harness::dev_signer;
use tokio::sync::{mpsc, oneshot};

use super::*;

sol! {
    interface Verifiers {
        function sgxRethVerifier() external view returns (address);
        function addInstances(address[] calldata instances) external returns (uint256[]);
        function verifyProof(uint256 age, bytes32 statement, bytes calldata proof) external view;
    }
    struct Component {
        uint8 verifierId;
        bytes proof;
    }
}

type Observation = [u64; 16];
type Inputs = (u64, u64, u64);
type Reply = (PreparedBatch, Bytes, oneshot::Sender<()>);

fn native_command(path: PathBuf, dir: &tempfile::TempDir) -> Command {
    let mut cmd = Command::new(path);
    cmd.current_dir(dir.path())
        .env_clear()
        .env("TOKIO_WORKER_THREADS", "2")
        .env("RUST_LOG", "warn")
        .args(["--mode", "native", "--config-dir", "config", "--secret-dir", "secrets"])
        .kill_on_drop(true);
    cmd
}

async fn bootstrap(f: &ContractFixture, dir: &tempfile::TempDir) -> Result<(Address, Address)> {
    let path = PathBuf::from(env::var("ETNA_NATIVE_BIN")?);
    let output = native_command(path.with_file_name("raiko2-sgx-prover"), dir)
        .arg("bootstrap")
        .output()
        .await?;
    ensure!(output.status.success(), "native bootstrap failed: {}", output.status);
    let public: serde_json::Value = serde_json::from_slice(&output.stdout)?;
    let signer: Address = public["new_instance"].as_str().context("native identity")?.parse()?;
    ensure!(!signer.is_zero(), "missing native signer");
    let p = &f.anvil.provider;
    let sgx = view(p, f.verifier, Verifiers::sgxRethVerifierCall {}).await?;
    for address in [sgx, f.verifier] {
        ensure!(!p.get_code_at(address).await?.is_empty(), "missing verifier {address}");
    }
    // The devnet owner admits the bootstrap identity before requesting
    // anything. The response cannot select its own trusted address.
    let call = Verifiers::addInstancesCall { instances: vec![signer] };
    transact(p, dev_signer().address(), sgx, call.abi_encode()).await?;
    Ok((sgx, signer))
}

struct NativeWorker {
    dir: tempfile::TempDir,
    url: url::Url,
    child: Child,
}

impl NativeWorker {
    async fn serve(dir: &tempfile::TempDir, url: &url::Url, limit: u64) -> Result<Child> {
        let path = PathBuf::from(env::var("ETNA_NATIVE_BIN")?);
        let mut child = native_command(path, dir)
            .args([
                "serve",
                "--listen-addr",
                url.authority(),
                "--fork",
                "etna",
                "--instance-id",
                "0",
                "--etna-max-blocks",
                &limit.to_string(),
            ])
            .spawn()?;
        wait_service(&mut child, url).await?;
        Ok(child)
    }

    async fn restore(&mut self) -> Result<()> {
        // Keep the endpoint, bootstrap identity, Raiko2 host and Runner.
        self.stop().await?;
        self.child = Self::serve(&self.dir, &self.url, 2).await?;
        Ok(())
    }

    async fn stop(&mut self) -> Result<()> {
        let worker = &mut self.child;
        // The service drains its IPC stream and reaps the worker on SIGTERM.
        // Both remain in the run_case process group even on a test failure.
        let id = worker.id().context("worker service already stopped")?;
        let sent = Command::new("kill").args(["-TERM", &id.to_string()]).status().await?;
        ensure!(sent.success(), "signal native worker service");
        let status = tokio::time::timeout(Duration::from_secs(15), worker.wait()).await??;
        ensure!(status.success(), "worker service stopped with {status}");
        Ok(())
    }
}

async fn verify_native(
    f: &ContractFixture,
    signer: Address,
    batch: &PreparedBatch,
    proof: &Bytes,
) -> Result<()> {
    check_job_parent(f, batch).await?;
    let parts = Vec::<Component>::abi_decode_validate(proof)?;
    ensure!(parts.len() == 1 && parts[0].verifierId == 4, "expected SGX_RETH");
    let raw = &parts[0].proof;
    ensure!(
        raw.len() == 89 && raw[..4] == [0; 4] && &raw[4..24] == signer.as_slice(),
        "native worker identity"
    );
    view(
        &f.anvil.provider,
        f.verifier,
        Verifiers::verifyProofCall {
            age: Default::default(),
            statement: batch.statement_hash,
            proof: proof.clone(),
        },
    )
    .await?;
    Ok(())
}

struct Gate {
    provider: Arc<Observer>,
    ready: mpsc::Sender<Reply>,
}

#[async_trait]
impl ProofProvider for Gate {
    async fn prove(&self, batch: &PreparedBatch) -> Result<Bytes, ProofError> {
        let proof = self.provider.prove(batch).await?;
        let (release, paused) = oneshot::channel();
        self.ready.send((batch.clone(), proof.clone(), release)).await.expect("active test");
        paused.await.expect("scheduled return");
        Ok(proof)
    }
}

#[derive(Default)]
struct Counts {
    calls: AtomicU64,
    receipts: Mutex<Vec<LandingReceipt>>,
}

struct Account {
    inner: TxSender,
    counts: Counts,
}

impl Account {
    async fn new(f: &ContractFixture, rival: bool) -> Result<Self> {
        Self::through(&f.anvil.provider, rival, TxManagerConfig::default()).await
    }

    async fn through(
        p: &alloy_provider::RootProvider,
        rival: bool,
        mut config: TxManagerConfig,
    ) -> Result<Self> {
        let signer = if rival { staker(1) } else { dev_signer() };
        config.receipt_query_interval = POLL;
        let inner =
            TxSender::new(p.clone(), signer.into(), config, p.get_chain_id().await?).await?;
        Ok(Self { inner, counts: Counts::default() })
    }

    fn calls(&self) -> u64 {
        self.counts.calls.load(Ordering::SeqCst)
    }

    async fn check(&self, f: &ContractFixture, batch: &PreparedBatch, proof: &Bytes) -> Result<()> {
        let receipt = *self.counts.receipts.lock().unwrap().last().context("no receipt")?;
        ensure!(receipt.success, "landing reverted");
        mined::with_proof(f, receipt.transaction_hash, batch, proof).await?;
        let tx = f
            .anvil
            .provider
            .get_transaction_receipt(receipt.transaction_hash)
            .await?
            .context("receipt")?;
        ensure!(tx.from == self.sender(), "transaction sender");
        Ok(())
    }
}

#[async_trait]
impl LandingSender for Account {
    fn sender(&self) -> Address {
        self.inner.sender()
    }

    async fn land(&self, batch: &PreparedBatch, proof: &Bytes) -> lander::Result<LandingReceipt> {
        self.counts.calls.fetch_add(1, Ordering::SeqCst);
        let receipt = self.inner.land(batch, proof).await?;
        self.counts.receipts.lock().unwrap().push(receipt);
        Ok(receipt)
    }
}

struct Successful<'a> {
    f: &'a ContractFixture,
    nodes: &'a ContractConsensus,
    signer: Address,
    account: Arc<Account>,
    rival: Account,
    inputs: Inputs,
    refused: Option<PreparedBatch>,
    rows: Vec<Observation>,
    verified: u64,
}

impl Successful<'_> {
    async fn record(
        &mut self,
        event: u64,
        outcome: u64,
        batch: Option<&PreparedBatch>,
    ) -> Result<()> {
        let stop =
            if event == 5 || event == 6 || self.rows.iter().any(|r| r[3] == 6) { 4 } else { 2 };
        let [included, finalized, head, checkpoint, blocked] =
            pressure(self.f, self.nodes, stop, event == 5).await?;
        let (lo, hi) = batch.map_or((0, 0), |b| (b.snapshot.checkpoint_height, b.last_height()));
        self.rows.push([
            self.inputs.0,
            self.inputs.1,
            self.inputs.2,
            event,
            lo,
            hi,
            self.verified,
            self.account.calls(),
            self.rival.calls(),
            outcome,
            included,
            finalized,
            head,
            checkpoint,
            blocked,
            u64::from(event == 2 && batch.is_some() && batch == self.refused.as_ref()),
        ]);
        Ok(())
    }

    async fn attempt(
        &mut self,
        runner: &mut Runner,
        rx: &mut mpsc::Receiver<Reply>,
        rival: bool,
    ) -> Result<()> {
        let mut step = Box::pin(runner.step());
        let (batch, proof, release) = tokio::select! {
            ready = rx.recv() => ready.context("native provider stopped")?,
            early = &mut step => bail!("runner returned before proof: {early:?}"),
        };
        verify_native(self.f, self.signer, &batch, &proof).await?;
        let p = &self.f.anvil.provider;
        self.verified += 1;
        self.record(2, 0, Some(&batch)).await?;
        set_interval_mining(p, 0).await?;
        anvil_request::<serde_json::Value>(p, "evm_setAutomine", serde_json::json!([true])).await?;
        let before = self.account.calls();
        if rival {
            self.rival.land(&batch, &proof).await?;
            self.rival.check(self.f, &batch, &proof).await?;
            self.record(3, 0, Some(&batch)).await?;
        }
        release.send(()).map_err(|_| anyhow::anyhow!("proof gate closed"))?;
        let outcome = match step.await? {
            StepOutcome::Settled => {
                ensure!(self.account.calls() == before + 1, "missing local publication");
                self.account.check(self.f, &batch, &proof).await?;
                1
            }
            StepOutcome::Rebuild => {
                ensure!(self.account.calls() == before, "sent despite competing settlement");
                2
            }
            StepOutcome::Waiting => bail!("proof lost on return"),
        };
        self.record(4, outcome, Some(&batch)).await?;
        Ok(())
    }

    async fn refuse(
        &mut self,
        runner: &mut Runner,
        observed: &Observer,
        worker: &mut NativeWorker,
    ) -> Result<()> {
        let error = runner.step().await.expect_err("one-block worker accepted two blocks");
        ensure!(error.is_retryable(), "unexpected terminal refusal: {error:?}");
        let batch = {
            let jobs = observed.jobs.lock().unwrap();
            let replies = observed.replies.lock().unwrap();
            let ([batch], [Err(ProofError::Temporary(reason))], LanderError::Proof(message)) =
                (jobs.as_slice(), replies.as_slice(), &error)
            else {
                bail!("unexpected first task result: {error:?}");
            };
            ensure!(
                message == reason && reason.contains("Etna range exceeds configured block budget"),
                "expected the native worker's block budget refusal, got {reason}"
            );
            batch.clone()
        };
        self.record(7, 3, Some(&batch)).await?;
        // A rebuild at the same checkpoint would now use a different L1 snapshot.
        let p = &self.f.anvil.provider;
        mine_l1_blocks(p, 1).await?;
        ensure!(p.get_block_number().await? > batch.snapshot.l1_block_number, "unchanged L1");
        self.refused = Some(batch);
        worker.restore().await
    }

    async fn run(&mut self, observed: Arc<Observer>, worker: &mut NativeWorker) -> Result<()> {
        let (ready, mut rx) = mpsc::channel(1);
        let gate = Arc::new(Gate { provider: observed.clone(), ready });
        let comet = Arc::new(HttpCometSource::new(self.nodes.cmt.url(), Duration::from_secs(10))?);
        let l1 =
            Arc::new(RpcLandingSource::new(self.f.anvil.provider.clone(), self.f.params.clone()));
        let mut runner = Runner::new(
            BatchBuilder::new(comet, l1.clone(), 2),
            l1,
            self.account.clone(),
            gate,
            RunnerConfig {
                min_blocks: 2,
                max_wait: WAIT,
                poll_interval: POLL,
                proof_timeout: WAIT,
            },
        );
        ensure!(self.account.sender() != self.rival.sender(), "same lander account");
        self.record(1, 0, None).await?;
        if self.inputs.2 == 1 {
            self.refuse(&mut runner, &observed, worker).await?;
        }
        self.attempt(&mut runner, &mut rx, self.inputs.0 == 1).await?;
        let p = &self.f.anvil.provider;
        mine_l1_blocks(p, 3).await?;
        set_interval_mining(p, 1).await?;
        self.record(5, 0, None).await?;
        self.record(6, 0, None).await?;
        self.attempt(&mut runner, &mut rx, self.inputs.1 == 1).await?;
        let jobs = observed.jobs.lock().unwrap();
        let start = usize::from(self.refused.is_some());
        let replies = observed.replies.lock().unwrap();
        ensure!(
            jobs.len() == start + 2 &&
                jobs[start].statement_hash != jobs[start + 1].statement_hash &&
                replies.len() == jobs.len() &&
                replies[start..].iter().all(Result::is_ok) &&
                rx.is_empty(),
            "expected two separate completed jobs"
        );
        if let Some(refused) = &self.refused {
            ensure!(refused == &jobs[start], "temporary retry rebuilt the prepared batch");
        }
        Ok(())
    }
}

// Both schedules hold a completed native reply. Always drain the worker
// and reap the host, including when a landing or a restart check fails.
async fn with_worker<const N: usize>(
    f: &ContractFixture,
    nodes: &mut ContractConsensus,
    limit: u64,
    play: impl AsyncFn(
        &ContractFixture,
        &mut ContractConsensus,
        Address,
        Arc<Observer>,
        &mut NativeWorker,
    ) -> Result<Vec<[u64; N]>>,
) -> Result<Vec<[u64; N]>> {
    ensure!(nodes.peers.len() == 4 && f.params.unsettled_limit == 2, "fixture setup");
    let dir = tempfile::tempdir()?;
    let (sgx, signer) = bootstrap(f, &dir).await?;
    let url = url::Url::parse(&format!("http://127.0.0.1:{}", free_port()?))?;
    let child = NativeWorker::serve(&dir, &url, limit).await?;
    let mut worker = NativeWorker { dir, url, child };
    let result: Result<_> = async {
        let (mut service, observed) = launch(f, nodes, &worker.url, sgx, &worker.dir).await?;
        let result = play(f, nodes, signer, observed, &mut worker).await;
        let stopped = service.kill().await;
        let rows = result?;
        stopped?;
        Ok(rows)
    }
    .await;
    let stopped = worker.stop().await;
    let rows = result?;
    stopped?;
    Ok(rows)
}

async fn replay(
    inputs: Inputs,
    f: &ContractFixture,
    nodes: &mut ContractConsensus,
) -> Result<Vec<Observation>> {
    ensure!(inputs.0 <= 1 && inputs.1 <= 1 && inputs.2 <= 1, "invalid worker schedule");
    with_worker(f, nodes, 2 - inputs.2, async |f, nodes, signer, observed, worker| {
        let mut trace = Successful {
            f,
            nodes,
            signer,
            inputs,
            refused: None,
            rows: Vec::new(),
            verified: 0,
            account: Arc::new(Account::new(f, false).await?),
            rival: Account::new(f, true).await?,
        };
        trace.run(observed, worker).await?;
        Ok(trace.rows)
    })
    .await
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[ignore]
async fn native() -> Result<()> {
    exercise(&[(0, 0, 1), (1, 1, 1), (0, 1, 0), (1, 0, 0)], replay).await
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[ignore]
async fn driven() -> Result<()> {
    let cases: Vec<_> = serde_json::from_str(&env::var("ETNA_NATIVE_INPUTS")?)?;
    exercise(&cases, replay).await
}
