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
use test_harness::{dev_signer, service_worker::Relay};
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

type Observation = [u64; 17];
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
    relay: Option<Relay>,
}

impl NativeWorker {
    fn spawn(dir: &tempfile::TempDir, url: &url::Url, limit: u64) -> Result<Child> {
        let path = PathBuf::from(env::var("ETNA_NATIVE_BIN")?);
        let child = native_command(path, dir)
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
        Ok(child)
    }

    async fn restart(&mut self) -> Result<()> {
        // Keep the endpoint, bootstrap identity, Raiko2 host and Runner.
        ensure!(self.child.id().is_none(), "previous worker still running");
        self.child = Self::spawn(&self.dir, &self.url, 2)?;
        wait_service(&mut self.child, &self.url).await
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

// Validate a complete worker reply independently of the waiting provider.
async fn worker_proof(
    f: &ContractFixture,
    signer: Address,
    batch: &PreparedBatch,
    body: &[u8],
) -> Result<Bytes> {
    let envelope: serde_json::Value = serde_json::from_slice(body)?;
    let raw = envelope["result"]["proof"].as_str().context("missing native proof")?;
    let part = Component { verifierId: 4, proof: alloy::hex::decode(raw)?.into() };
    let proof = vec![part].abi_encode().into();
    verify_native(f, signer, batch, &proof).await?;
    Ok(proof)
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

fn proof_runner(
    f: &ContractFixture,
    nodes: &ContractConsensus,
    sender: Arc<Account>,
    provider: Arc<dyn ProofProvider>,
    proof_timeout: Duration,
) -> Result<Runner> {
    let comet = Arc::new(HttpCometSource::new(nodes.cmt.url(), Duration::from_secs(10))?);
    let l1 = Arc::new(RpcLandingSource::new(f.anvil.provider.clone(), f.params.clone()));
    Ok(Runner::new(
        BatchBuilder::new(comet, l1.clone(), 2),
        l1,
        sender,
        provider,
        RunnerConfig { min_blocks: 2, max_wait: WAIT, poll_interval: POLL, proof_timeout },
    ))
}

struct Successful<'a> {
    f: &'a ContractFixture,
    nodes: &'a ContractConsensus,
    signer: Address,
    account: Arc<Account>,
    rival: Account,
    inputs: Inputs,
    observed: Arc<Observer>,
    retry: Option<PreparedBatch>,
    first_packet: Vec<u8>,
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
            u64::from(
                matches!(event, 2 | 9..=11) && batch.is_some() && batch == self.retry.as_ref(),
            ),
            self.observed.jobs.lock().unwrap().len() as u64,
        ]);
        Ok(())
    }

    async fn in_flight(&self, call: usize) -> Result<PreparedBatch> {
        let batch = {
            let jobs = self.observed.jobs.lock().unwrap();
            let replies = self.observed.replies.lock().unwrap();
            ensure!(
                jobs.len() == call &&
                    replies.len() + 1 == call &&
                    self.account.calls() + self.rival.calls() == self.verified,
                "unexpected provider or sender call while holding the host request"
            );
            jobs.last().unwrap().clone()
        };
        check_job_parent(self.f, &batch).await?;
        Ok(batch)
    }

    async fn lose_reply(
        &mut self,
        worker: &mut NativeWorker,
        relay: &mut Relay,
    ) -> Result<Vec<u8>> {
        let (packet, reply) = relay.packet().await?;
        let batch = self.in_flight(2).await?;
        ensure!(packet.as_ref() != self.first_packet.as_slice(), "repeated first job");
        ensure!(batch.snapshot.checkpoint_height == 2 && batch.last_height() == 4, "second job");

        // Lose a complete native result after shutdown. No HTTP response
        // reaches the host, which owns the retry inside this provider call.
        let result = Relay::prove(&worker.url, packet.clone()).await?;
        // Check the discarded result independently. Only a result that
        // reaches the lander increments the trace's verified counter.
        worker_proof(self.f, self.signer, &batch, result.body()).await?;
        worker.stop().await?;
        drop(result);
        drop(reply);
        self.record(8, 0, Some(&batch)).await?;
        self.retry = Some(batch.clone());
        let p = &self.f.anvil.provider;
        mine_l1_blocks(p, 1).await?;
        ensure!(p.get_block_number().await? > batch.snapshot.l1_block_number, "unchanged L1");

        let (repeated, reply) = relay.packet().await?;
        let current = self.in_flight(2).await?;
        ensure!(repeated == packet && current == batch, "host changed the pending request");
        let error = tokio::net::TcpStream::connect(worker.url.authority())
            .await
            .err()
            .context("native service still listening")?;
        ensure!(error.kind() == std::io::ErrorKind::ConnectionRefused, "{error}");
        drop(reply);
        self.record(9, 0, Some(&current)).await?;
        Ok(packet.to_vec())
    }

    // Hold the third POST through the host's own submission deadline.
    // A local Runner timeout would have no corresponding provider reply.
    async fn deadline(
        &mut self,
        runner: &mut Runner,
        rx: &mut mpsc::Receiver<Reply>,
        worker: &mut NativeWorker,
    ) -> Result<()> {
        let mut relay = worker.relay.take().context("missing worker relay")?;
        let mut step = Box::pin(runner.step());
        let waiting = async {
            let original = self.lose_reply(worker, &mut relay).await?;
            let (packet, held) = relay.packet().await?;
            let batch = self.in_flight(2).await?;
            ensure!(
                packet.as_ref() == original.as_slice() && Some(&batch) == self.retry.as_ref(),
                "host changed the pending request"
            );
            Ok::<_, anyhow::Error>((batch, held))
        };
        let (batch, held) = tokio::select! {
            result = tokio::time::timeout(WAIT, waiting) => result.context("missing third POST")??,
            early = &mut step => bail!("runner returned before third POST: {early:?}"),
            _ = rx.recv() => bail!("unexpected early proof"),
        };
        let error = tokio::select! {
            result = tokio::time::timeout(WAIT, step) => {
                result.context("missing host timeout")?.err().context("expected host timeout")?
            }
            _ = relay.pending.recv() => bail!("extra POST while waiting for host timeout"),
            _ = rx.recv() => bail!("proof returned while native worker offline"),
        };
        let failed = self.temporary(&error, "Etna SGX submit deadline elapsed")?;
        ensure!(
            failed == batch && self.account.calls() + self.rival.calls() == 1,
            "changed job or sent early"
        );
        self.record(11, 3, Some(&failed)).await?;
        drop(held);
        worker.restart().await?;
        relay.check_posts(4)?;
        worker.relay = Some(relay);
        Ok(())
    }

    async fn relay(&mut self, worker: &mut NativeWorker, relay: &mut Relay) -> Result<()> {
        // Only within one host call must the encoded ETN9 packet be reused.
        let second = self.verified == 1;
        let original = if second && self.inputs.2 == 2 {
            Some(self.lose_reply(worker, relay).await?)
        } else {
            None
        };
        let (packet, reply) = relay.packet().await?;
        let call = if !second {
            1
        } else if original.is_some() {
            2
        } else {
            3
        };
        let batch = self.in_flight(call).await?;
        if second {
            ensure!(Some(&batch) == self.retry.as_ref(), "changed second batch on restore");
            if let Some(original) = original {
                ensure!(packet.as_ref() == original.as_slice(), "changed ETN9 retry");
                worker.restart().await?;
            }
            self.record(10, 0, Some(&batch)).await?;
        } else {
            self.first_packet = packet.to_vec();
        }
        let result = Relay::prove(&worker.url, packet).await?;
        reply.send(result).map_err(|_| anyhow::anyhow!("host request closed"))
    }

    async fn attempt(
        &mut self,
        runner: &mut Runner,
        rx: &mut mpsc::Receiver<Reply>,
        worker: &mut NativeWorker,
        rival: bool,
    ) -> Result<()> {
        let mut step = Box::pin(runner.step());
        if let Some(mut relay) = worker.relay.take() {
            tokio::select! {
                result = tokio::time::timeout(WAIT, self.relay(worker, &mut relay)) => {
                    result.context("native relay timed out")??;
                }
                early = &mut step => bail!("runner returned during relay: {early:?}"),
                _ = rx.recv() => bail!("provider returned before release"),
            }
            worker.relay = Some(relay);
        }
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

    fn temporary(&self, error: &LanderError, expected: &str) -> Result<PreparedBatch> {
        let jobs = self.observed.jobs.lock().unwrap();
        let replies = self.observed.replies.lock().unwrap();
        let (Some(Err(ProofError::Temporary(reason))), LanderError::Proof(message)) =
            (replies.last(), error)
        else {
            bail!("unexpected task result: {error:?}");
        };
        ensure!(
            error.is_retryable() &&
                reason == message &&
                reason.contains(expected) &&
                jobs.len() == replies.len() &&
                jobs.len() as u64 == self.verified + 1,
            "expected {expected}, got {error:?}"
        );
        Ok(jobs.last().unwrap().clone())
    }

    async fn refuse(&mut self, runner: &mut Runner, worker: &mut NativeWorker) -> Result<()> {
        let error = runner.step().await.expect_err("one-block worker accepted two blocks");
        let batch = self.temporary(&error, "Etna range exceeds configured block budget")?;
        self.record(7, 3, Some(&batch)).await?;
        // A rebuild at the same checkpoint would now use a different L1 snapshot.
        let p = &self.f.anvil.provider;
        mine_l1_blocks(p, 1).await?;
        ensure!(p.get_block_number().await? > batch.snapshot.l1_block_number, "unchanged L1");
        self.retry = Some(batch);
        worker.stop().await?;
        worker.restart().await
    }

    async fn run(&mut self, worker: &mut NativeWorker) -> Result<()> {
        let (ready, mut rx) = mpsc::channel(1);
        let gate = Arc::new(Gate { provider: self.observed.clone(), ready });
        let mut runner = proof_runner(self.f, self.nodes, self.account.clone(), gate, WAIT)?;
        ensure!(self.account.sender() != self.rival.sender(), "same lander account");
        self.record(1, 0, None).await?;
        if self.inputs.2 == 1 {
            self.refuse(&mut runner, worker).await?;
        }
        self.attempt(&mut runner, &mut rx, worker, self.inputs.0 == 1).await?;
        let p = &self.f.anvil.provider;
        mine_l1_blocks(p, 3).await?;
        set_interval_mining(p, 1).await?;
        self.record(5, 0, None).await?;
        self.record(6, 0, None).await?;
        if self.inputs.2 == 3 {
            self.deadline(&mut runner, &mut rx, worker).await?;
        }
        self.attempt(&mut runner, &mut rx, worker, self.inputs.1 == 1).await?;
        let jobs = self.observed.jobs.lock().unwrap();
        let failed = match self.inputs.2 {
            1 => Some(0),
            3 => Some(1),
            _ => None,
        };
        let replies = self.observed.replies.lock().unwrap();
        ensure!(
            jobs.len() == 2 + usize::from(failed.is_some()) &&
                jobs[0].statement_hash != jobs.last().unwrap().statement_hash &&
                replies.len() == jobs.len() &&
                replies.iter().enumerate().all(|(i, r)| r.is_err() == (Some(i) == failed)) &&
                rx.is_empty(),
            "expected two separate completed jobs"
        );
        if let Some(retry) = &self.retry {
            ensure!(
                retry == &jobs[1] && (self.inputs.2 != 3 || retry == &jobs[2]),
                "retry rebuilt the prepared batch"
            );
        }
        Ok(())
    }
}

// All schedules hold a completed native reply. Always drain the worker
// and reap the host, including when a landing or a restart check fails.
async fn with_worker<const N: usize>(
    f: &ContractFixture,
    nodes: &mut ContractConsensus,
    limit: u64,
    expected_posts: Option<usize>,
    play: impl AsyncFn(
        &ContractFixture,
        &mut ContractConsensus,
        Address,
        Arc<Observer>,
        &mut NativeWorker,
        &mut Host,
    ) -> Result<Vec<[u64; N]>>,
) -> Result<Vec<[u64; N]>> {
    ensure!(nodes.peers.len() == 4 && f.params.unsettled_limit == 2, "fixture setup");
    let dir = tempfile::tempdir()?;
    let (sgx, signer) = bootstrap(f, &dir).await?;
    let url = url::Url::parse(&format!("http://127.0.0.1:{}", free_port()?))?;
    let child = NativeWorker::spawn(&dir, &url, limit)?;
    let mut worker = NativeWorker { dir, url, child, relay: None };
    let result: Result<_> = async {
        // Own the child before checking readiness so failed starts also drain.
        wait_service(&mut worker.child, &worker.url).await?;
        if expected_posts.is_some() {
            worker.relay = Some(Relay::relay(&worker.url).await?);
        }
        let endpoint = worker.relay.as_ref().map_or(&worker.url, |relay| &relay.url);
        let (mut service, observed) = launch(f, nodes, endpoint, sgx, &worker.dir).await?;
        let result = play(f, nodes, signer, observed, &mut worker, &mut service).await;
        let stopped = service.child.kill().await;
        let rows = result?;
        stopped?;
        if let Some(expected) = expected_posts {
            worker.relay.as_ref().context("missing worker relay")?.check_posts(expected)?;
        }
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
    ensure!(inputs.0 <= 1 && inputs.1 <= 1 && inputs.2 <= 3, "invalid worker schedule");
    let limit = if inputs.2 == 1 { 1 } else { 2 };
    // One first job, three POSTs for the second and, after timeout,
    // one more POST from a new provider call.
    let posts = match inputs.2 {
        2 => Some(4),
        3 => Some(5),
        _ => None,
    };
    with_worker(f, nodes, limit, posts, async |f, nodes, signer, observed, worker, _host| {
        let mut trace = Successful {
            f,
            nodes,
            signer,
            inputs,
            observed,
            retry: None,
            first_packet: Vec::new(),
            rows: Vec::new(),
            verified: 0,
            account: Arc::new(Account::new(f, false).await?),
            rival: Account::new(f, true).await?,
        };
        trace.run(worker).await?;
        Ok(trace.rows)
    })
    .await
}

#[tokio::test]
async fn detect_concurrent_posts() -> Result<()> {
    let mut relay = Relay::relay(&url::Url::parse("http://127.0.0.1/")?).await?;
    let client = reqwest::Client::builder().no_proxy().timeout(Duration::from_secs(5)).build()?;
    let post = || client.post(relay.url.join("prove/etna").unwrap()).body("ETN9test").send();
    let first = tokio::spawn(post());
    let second = post();
    let (_, held) = tokio::time::timeout(Duration::from_secs(3), relay.packet()).await??;
    relay.check_posts(1)?;
    ensure!(second.await.is_err(), "second request accepted before the first finished");
    drop(held);
    ensure!(first.await?.is_err(), "discarded request received a reply");
    let error = relay.check_posts(2).unwrap_err().to_string();
    ensure!(error.contains("overlapping host requests"), "{error}");
    Ok(())
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[ignore]
async fn native() -> Result<()> {
    exercise(
        &[(0, 0, 1), (1, 1, 1), (0, 1, 0), (1, 0, 0), (0, 1, 2), (1, 0, 2), (0, 0, 3), (1, 1, 3)],
        replay,
    )
    .await
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[ignore]
async fn driven() -> Result<()> {
    let cases: Vec<_> = serde_json::from_str(&env::var("ETNA_NATIVE_INPUTS")?)?;
    exercise(&cases, replay).await
}
