//! Time out the lander while a valid worker result is still on its way to the host.
use super::*;

type Sample = [u64; 16];

// One isolated memory-backed host and a single proof type. Sample its queue
// before releasing the held reply, including when the rival will cover the job.
async fn running(host: &url::Url) -> Result<u64> {
    let response = reqwest::Client::builder()
        .no_proxy()
        .redirect(reqwest::redirect::Policy::none())
        .timeout(Duration::from_secs(3))
        .build()?
        .get(host.join("v4/prover/status?proof_type=sgx")?)
        .send()
        .await?
        .error_for_status()?;
    let status: serde_json::Value = serde_json::from_slice(&response.bytes().await?)?;
    let data = &status["data"];
    let tasks = &data["tasks"];
    let active = tasks["running"].as_u64().context("missing host queue")?;
    ensure!(
        status["status"] == "ok" &&
            status["proof_type"] == "sgx" &&
            data["clean"] == (active == 0) &&
            active <= 1 &&
            ["pending", "ready", "retrying", "orphaned"].iter().all(|&key| tasks[key] == 0) &&
            ["invalid_metadata", "unavailable_pipeline", "remote_progress"]
                .iter()
                .all(|&key| data["skipped"][key] == 0),
        "unexpected tasks on isolated host: {status}"
    );
    Ok(active)
}

struct Restart<'a> {
    f: &'a ContractFixture,
    nodes: &'a ContractConsensus,
    url: url::Url,
    signer: Address,
    cold: u64,
    covered: u64,
    observed: Arc<Observer>,
    local: Arc<Account>,
    rival: Account,
    rows: Vec<Sample>,
}

impl Restart<'_> {
    async fn record(&mut self, relay: &Relay, event: u64, outcome: u64) -> Result<()> {
        let height = if event == 8 { 4 } else { 2 };
        let [included, finalized, head, checkpoint, blocked] =
            pressure(self.f, self.nodes, height, false).await?;
        let active = running(&self.url).await?;
        let jobs = self.observed.jobs.lock().unwrap();
        let same = matches!(event, 6 | 7) && matches!(jobs.as_slice(), [a, b] if a == b);
        self.rows.push([
            self.cold,
            self.covered,
            event,
            jobs.len() as u64,
            relay.posts() as u64,
            self.observed.replies.lock().unwrap().len() as u64,
            self.local.calls(),
            self.rival.calls(),
            outcome,
            u64::from(same),
            included,
            finalized,
            head,
            checkpoint,
            blocked,
            active,
        ]);
        Ok(())
    }

    fn pending(&self, calls: usize) -> Result<PreparedBatch> {
        let jobs = self.observed.jobs.lock().unwrap();
        ensure!(
            jobs.len() == calls &&
                jobs.first() == jobs.last() &&
                self.observed.replies.lock().unwrap().is_empty() &&
                self.local.calls() == 0 &&
                self.rival.calls() == 0,
            "changed batch or premature reply or landing"
        );
        Ok(jobs[0].clone())
    }

    async fn run(&mut self, worker: &mut NativeWorker, host: &mut Host) -> Result<()> {
        let relay = worker.relay.as_mut().context("missing worker relay")?;
        let mut runner = proof_runner(
            self.f,
            self.nodes,
            self.local.clone(),
            self.observed.clone(),
            Duration::from_secs(12),
        )?;
        ensure!(self.local.sender() != self.rival.sender(), "same lander account");
        self.record(relay, 1, 0).await?;

        // The provider must still be polling the first task when Runner cancels it.
        let mut step = Box::pin(runner.step());
        let hold = async {
            let (packet, waiter) = relay.packet().await?;
            let batch = self.pending(1)?;
            ensure!(batch.snapshot.checkpoint_height == 0 && batch.last_height() == 2, "first job");
            let result = Relay::prove(&worker.url, packet).await?;
            let proof = worker_proof(self.f, self.signer, &batch, result.body()).await?;
            self.record(relay, 2, 0).await?;
            Ok::<_, anyhow::Error>((batch, proof, result, waiter))
        };
        let (batch, proof, result, waiter) = tokio::select! {
            held = hold => held?,
            early = &mut step => bail!("runner returned before the worker result: {early:?}"),
        };
        let error = tokio::select! {
            result = step => result.err().context("missing lander timeout")?,
            _ = relay.pending.recv() => bail!("extra POST before lander timeout"),
        };
        ensure!(
            matches!(&error, LanderError::Proof(message) if message == "proof provider deadline exceeded") &&
                error.is_retryable(),
            "unexpected lander error: {error:?}"
        );
        ensure!(!waiter.is_closed() && self.pending(1)? == batch, "host stopped waiting");
        self.record(relay, 3, 3).await?;

        // Reuse the service URL and its memory-store settings. Only the
        // process that owns the in-memory task changes on a cold restart.
        let pending = if self.cold == 1 {
            host.child.kill().await?;
            drop(waiter);
            host.child = spawn_host(&worker.dir)?;
            wait_service(&mut host.child, &host.url).await?;
            None
        } else {
            Some((waiter, result))
        };
        let p = &self.f.anvil.provider;
        set_interval_mining(p, 0).await?;
        anvil_request::<serde_json::Value>(p, "evm_setAutomine", serde_json::json!([true])).await?;
        mine_l1_blocks(p, 1).await?;
        ensure!(p.get_block_number().await? > batch.snapshot.l1_block_number, "unchanged L1");
        relay.check_posts(1)?;
        self.record(relay, 4, 0).await?;
        if let Some((waiter, result)) = pending {
            waiter.send(result).map_err(|_| anyhow::anyhow!("host disconnected"))?;
            wait_until("worker queue drained", WAIT, POLL, || async {
                Ok((running(&self.url).await? == 0).then_some(()))
            })
            .await?;
        }
        if self.covered == 1 {
            self.rival.land(&batch, &proof).await?;
            self.rival.check(self.f, &batch, &proof).await?;
            self.record(relay, 5, 0).await?;
        }

        // A cold host has to request a new proof, unless the rival already
        // covered the batch. A warm host can reuse the original result.
        let mut step = Box::pin(runner.step());
        let proof = if self.cold == 1 && self.covered == 0 {
            let restore = async {
                let (packet, reply) = relay.packet().await?;
                ensure!(self.pending(2)? == batch, "runner rebuilt the expired job");
                let result = Relay::prove(&worker.url, packet).await?;
                let proof = worker_proof(self.f, self.signer, &batch, result.body()).await?;
                self.record(relay, 6, 0).await?;
                reply.send(result).map_err(|_| anyhow::anyhow!("new host disconnected"))?;
                Ok::<_, anyhow::Error>(proof)
            };
            tokio::select! {
                result = restore => result?,
                early = &mut step => bail!("missing cold worker submission: {early:?}"),
            }
        } else {
            proof
        };
        let result = tokio::select! {
            result = step => result?,
            _ = relay.pending.recv() => bail!("unexpected worker submission"),
        };
        let outcome = match (self.covered, result) {
            (0, StepOutcome::Settled) => {
                ensure!(
                    matches!(self.observed.jobs.lock().unwrap().as_slice(), [a, b] if a == &batch && a == b) &&
                        matches!(self.observed.replies.lock().unwrap().as_slice(), [Ok(p)] if p == &proof) &&
                        self.local.calls() == 1 &&
                        self.rival.calls() == 0,
                    "wrong retained job, reply or sender"
                );
                self.local.check(self.f, &batch, &proof).await?;
                1
            }
            (1, StepOutcome::Rebuild) => {
                ensure!(
                    self.observed.jobs.lock().unwrap().len() == 1 &&
                        self.observed.replies.lock().unwrap().is_empty() &&
                        self.local.calls() == 0 &&
                        self.rival.calls() == 1,
                    "covered job was proved or sent again"
                );
                2
            }
            other => bail!("unexpected second step: {other:?}"),
        };
        self.record(relay, 7, outcome).await?;
        mine_l1_blocks(p, 3).await?;
        set_interval_mining(p, 1).await?;
        self.record(relay, 8, 0).await
    }
}

async fn replay(
    (cold, covered): (u64, u64),
    f: &ContractFixture,
    nodes: &mut ContractConsensus,
) -> Result<Vec<Sample>> {
    ensure!(cold <= 1 && covered <= 1, "invalid host schedule");
    let posts = 1 + usize::from(cold == 1 && covered == 0);
    with_worker(f, nodes, 2, Some(posts), async |f, nodes, signer, observed, worker, host| {
        let mut trace = Restart {
            f,
            nodes,
            signer,
            url: host.url.clone(),
            cold,
            covered,
            observed,
            local: Arc::new(Account::new(f, false).await?),
            rival: Account::new(f, true).await?,
            rows: Vec::new(),
        };
        tokio::time::timeout(3 * WAIT, trace.run(worker, host))
            .await
            .context("host schedule timed out")??;
        Ok(trace.rows)
    })
    .await
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[ignore]
async fn native() -> Result<()> {
    exercise(&[(0, 1), (1, 0)], replay).await
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[ignore]
async fn driven() -> Result<()> {
    let cases: Vec<_> = serde_json::from_str(&env::var("ETNA_HOST_INPUTS")?)?;
    exercise(&cases, replay).await
}
