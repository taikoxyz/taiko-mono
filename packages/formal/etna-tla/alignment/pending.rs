//! Retry a retained job while a competing full landing is only pending.
use super::*;
use alloy_primitives::B256;
use lander::tx::land_calldata;
use std::collections::BTreeMap;

type PendingRow = [u64; 19];

#[derive(Debug, serde::Deserialize)]
struct Entry {
    hash: B256,
}

#[derive(Debug, serde::Deserialize)]
struct Pool {
    pending: BTreeMap<Address, BTreeMap<String, Entry>>,
    queued: BTreeMap<Address, serde_json::Value>,
}

struct Trace<'a> {
    f: &'a ContractFixture,
    nodes: &'a ContractConsensus,
    rounds: u64,
    keep: u64,
    observed: Arc<Observer>,
    local: Arc<Account>,
    rival: Arc<Account>,
    initial: [u64; 2],
    gate: estimate::Ready,
    rows: Vec<PendingRow>,
}

impl Trace<'_> {
    async fn sample(&mut self, event: u64, outcome: u64) -> Result<()> {
        let p = &self.f.anvil.provider;
        let (head, checkpoint) =
            plateau(self.f, self.nodes, if event == 8 { 4 } else { 2 }).await?;
        let inbox = IEtnaInbox::new(self.f.inbox, p);
        // Pin the mined checkpoint explicitly. A default call sees pending state.
        let mut heights = [0; 3];
        for (height, tag) in heights.iter_mut().zip([
            BlockNumberOrTag::Latest,
            BlockNumberOrTag::Finalized,
            BlockNumberOrTag::Pending,
        ]) {
            *height = inbox.lastCheckpoint().block(tag.into()).call().await?.height.to::<u64>();
        }
        let [included, finalized, simulated] = heights;
        let mut pending = [0; 2];
        let mut consumed = [0; 2];
        let mut receipts = [0; 2];
        for (i, account) in [&self.local, &self.rival].into_iter().enumerate() {
            let latest = p.get_transaction_count(account.sender()).await?;
            let next = p.get_transaction_count(account.sender()).pending().await?;
            pending[i] = next.checked_sub(latest).context("pending nonce behind latest")?;
            consumed[i] = latest.checked_sub(self.initial[i]).context("nonce regressed")?;
            receipts[i] = account.counts.receipts.lock().unwrap().len() as u64;
        }
        let (covered, sends) = self.gate.counts();
        let attempts = self.local.calls();
        let proofs = self.observed.jobs.lock().unwrap().len() as u64;
        ensure!(proofs == 1 && self.observed.replies.lock().unwrap().len() == 1, "job reproved");
        ensure!(
            attempts == covered + sends && consumed == receipts,
            "unaccounted attempt at {event}"
        );
        let expected = match event {
            2 | 3 => [0, 1],
            5 => [1, 0],
            _ => [0, 0],
        };
        ensure!(pending == expected, "unexpected pool at {event}: {pending:?}");
        self.rows.push([
            self.rounds,
            self.keep,
            event,
            attempts,
            covered,
            sends,
            pending[0],
            pending[1],
            consumed[0],
            consumed[1],
            included,
            finalized,
            simulated,
            head,
            checkpoint,
            receipts[0],
            receipts[1],
            outcome,
            proofs,
        ]);
        Ok(())
    }

    // Identify the exact transaction before deciding whether to mine or remove it.
    async fn queued(
        &self,
        index: usize,
        gas: u64,
        full: &PreparedBatch,
        proof: &Bytes,
    ) -> Result<B256> {
        let p = &self.f.anvil.provider;
        let sender = [&self.local, &self.rival][index].sender();
        wait_until("sole pending landing", WAIT, POLL, || async {
            let nonce = p.get_transaction_count(sender).pending().await?;
            Ok((nonce == self.initial[index] + 1).then_some(()))
        })
        .await?;
        let pool: Pool = anvil_request(p, "txpool_content", serde_json::json!([])).await?;
        ensure!(pool.pending.len() == 1 && pool.queued.is_empty(), "unexpected transaction pool");
        let entries = pool.pending.get(&sender).context("missing pending sender")?;
        ensure!(entries.len() == 1, "expected one pending transaction");
        let hash = entries.values().next().context("pending hash")?.hash;
        let tx = p.get_transaction_by_hash(hash).await?.context("pending transaction")?;
        ensure!(
            tx.block_hash.is_none() &&
                *tx.inner.tx_hash() == hash &&
                tx.inner.signer() == sender &&
                tx.inner.nonce() == self.initial[index] &&
                tx.inner.gas_limit() == gas &&
                tx.inner.to() == Some(self.f.inbox) &&
                tx.inner.input().as_ref() == land_calldata(full, proof) &&
                tx.inner.blob_versioned_hashes() == Some(full.blobs.versioned_hashes.as_slice()),
            "pending transaction differs from the quoted landing"
        );
        Ok(hash)
    }

    async fn winner(
        &self,
        height: u64,
        hash: B256,
        full: &PreparedBatch,
        proof: &Bytes,
    ) -> Result<()> {
        let p = &self.f.anvil.provider;
        let account = if self.keep == 1 { &self.rival } else { &self.local };
        // Failed estimates count as attempts, so only the last attempt has a receipt.
        let sent = *account.counts.receipts.lock().unwrap().first().context("winner receipt")?;
        let (receipt, _) = mined::evidence(self.f, hash, full, proof).await?;
        let block = p.get_block_by_number(height.into()).await?.context("winning block")?;
        ensure!(
            sent.success &&
                sent.transaction_hash == hash &&
                sent.block_number == height &&
                receipt.status() &&
                receipt.from == account.sender() &&
                receipt.block_hash == Some(block.header.hash) &&
                receipt.transaction_index == Some(0) &&
                block.transactions.hashes().eq([hash]),
            "expected the sole pending landing in the next canonical block"
        );
        cut(self.f, self.nodes, 2).await?;
        let inbox = IEtnaInbox::new(self.f.inbox, p);
        let saved = inbox
            .landings(U256::from(2))
            .block(BlockId::hash_canonical(block.header.hash))
            .call()
            .await?;
        ensure!(
            saved.parentHeight.is_zero() &&
                saved.generation.is_zero() &&
                saved.elHash == full.input.lastBlockHash &&
                saved.cometHash == full.input.lastCometHash,
            "winning landing differs from the original range"
        );
        Ok(())
    }

    async fn race(&mut self, signer: Address, rival_gate: estimate::Ready) -> Result<()> {
        let p = &self.f.anvil.provider;
        plateau(self.f, self.nodes, 2).await?;
        set_interval_mining(p, 0).await?;
        anvil_request::<serde_json::Value>(p, "evm_setAutomine", serde_json::json!([false]))
            .await?;
        let base = p.get_block_number().await?;
        let comet = Arc::new(HttpCometSource::new(self.nodes.cmt.url(), Duration::from_secs(10))?);
        let l1 = Arc::new(RpcLandingSource::new(p.clone(), self.f.params.clone()));
        let (ready, mut sends) = mpsc::channel(1);
        let mut runner = Runner::new(
            BatchBuilder::new(comet.clone(), l1.clone(), 2),
            l1,
            Arc::new(SenderGate { account: self.local.clone(), ready }),
            self.observed.clone(),
            RunnerConfig {
                min_blocks: 2,
                max_wait: WAIT,
                poll_interval: POLL,
                proof_timeout: 3 * WAIT,
            },
        );
        let mut step = Box::pin(runner.step());
        let (full, proof, mut start) = tokio::select! {
            value = sends.recv() => value.context("sender stopped")?,
            early = &mut step => bail!("missing first sender call: {early:?}"),
        };
        let first = comet.block(1).await?;
        ensure!(
            full.snapshot.checkpoint_height == 0 &&
                full.last_height() == 2 &&
                full.leaves ==
                    [cut_leaf(1, first.execution.header.hash_slow(), first.comet_hash)],
            "expected the original full range"
        );
        verify_native(self.f, signer, &full, &proof).await?;
        ensure!(self.local.calls() == 0, "premature local send");
        self.sample(1, 0).await?;

        let rival = self.rival.clone();
        let mut competing = Box::pin(rival.land(&full, &proof));
        let (gas, release) = tokio::select! {
            ready = rival_gate.first => ready?,
            early = &mut competing => bail!("missing rival estimate: {early:?}"),
        };
        release.send(()).map_err(|_| anyhow::anyhow!("rival estimate closed"))?;
        let hash = tokio::select! {
            pending = self.queued(1, gas, &full, &proof) => pending?,
            early = &mut competing => bail!("rival returned before mining: {early:?}"),
        };
        self.sample(2, 0).await?;

        let mut round = 1;
        loop {
            start.send(()).map_err(|_| anyhow::anyhow!("sender gate closed"))?;
            let error = tokio::select! {
                result = step => result.err().context("unexpected landing while covered")?,
                _ = &mut self.gate.first => bail!("covered estimate succeeded"),
                early = &mut competing => bail!("rival left the pool: {early:?}"),
            };
            ensure!(
                error.is_retryable() &&
                    matches!(&error, LanderError::Transaction(msg)
                    if msg == "a pending landing already covers the batch") &&
                    self.gate.counts() == (round, 0) &&
                    self.local.calls() == round,
                "unexpected covered attempt {round}: {error:?}"
            );
            self.sample(3, 4).await?;
            if round == self.rounds {
                break;
            }
            round += 1;
            step = Box::pin(runner.step());
            start = retry(&mut sends, &mut step, &full, &proof).await?;
        }

        ensure!(p.get_block_number().await? == base, "L1 advanced with rival pending");
        let outcome = if self.keep == 1 {
            mine_l1_blocks(p, 1).await?;
            competing.await?;
            self.winner(base + 1, hash, &full, &proof).await?;
            self.sample(4, 0).await?;
            tokio::select! {
                result = runner.step() => result?,
                _ = sends.recv() => bail!("mined rival did not supersede the job"),
            }
        } else {
            // Cancel before removal so the transaction manager cannot replace the rival.
            drop(competing);
            let removed: B256 =
                anvil_request(p, "anvil_dropTransaction", serde_json::json!([hash])).await?;
            ensure!(
                removed == hash &&
                    p.get_transaction_by_hash(hash).await?.is_none() &&
                    p.get_transaction_receipt(hash).await?.is_none() &&
                    p.get_transaction_count(rival.sender()).await? == self.initial[1],
                "rival was not removed cleanly"
            );
            self.sample(4, 0).await?;
            let mut landing = Box::pin(runner.step());
            retry(&mut sends, &mut landing, &full, &proof)
                .await?
                .send(())
                .map_err(|_| anyhow::anyhow!("retry sender gate closed"))?;
            let (gas, release) = tokio::select! {
                ready = &mut self.gate.first => ready?,
                early = &mut landing => bail!("no fresh local estimate: {early:?}"),
            };
            release.send(()).map_err(|_| anyhow::anyhow!("local estimate closed"))?;
            let local = tokio::select! {
                pending = self.queued(0, gas, &full, &proof) => pending?,
                early = &mut landing => bail!("local returned before mining: {early:?}"),
            };
            self.sample(5, 0).await?;
            mine_l1_blocks(p, 1).await?;
            let result = landing.await?;
            self.winner(base + 1, local, &full, &proof).await?;
            result
        };
        let code = match (self.keep, outcome) {
            (1, StepOutcome::Rebuild) => 2,
            (0, StepOutcome::Settled) => 1,
            (_, result) => bail!("unexpected reconciliation: {result:?}"),
        };
        ensure!(
            self.gate.counts() == (self.rounds, 1 - self.keep) && sends.is_empty(),
            "extra submission"
        );
        self.sample(6, code).await?;
        // Without new L2 blocks, a stale retained job would rebuild again.
        // Observe the next step before advancing either chain.
        let idle = tokio::select! {
            result = runner.step() => result?,
            _ = sends.recv() => bail!("idle poll attempted another send"),
        };
        ensure!(idle == StepOutcome::Waiting, "expected an idle poll, got {idle:?}");
        self.sample(7, 3).await?;
        mine_l1_blocks(p, 3).await?;
        set_interval_mining(p, 1).await?;
        self.sample(8, 0).await?;
        if self.keep == 0 {
            ensure!(p.get_transaction_receipt(hash).await?.is_none(), "dropped rival mined");
        }
        Ok(())
    }
}

async fn retry(
    sends: &mut mpsc::Receiver<Reply>,
    step: impl Future<Output = lander::Result<StepOutcome>>,
    full: &PreparedBatch,
    proof: &Bytes,
) -> Result<oneshot::Sender<()>> {
    let (job, answer, start) = tokio::select! {
        value = sends.recv() => value.context("retry sender stopped")?,
        early = step => bail!("runner returned before retry: {early:?}"),
    };
    ensure!(&job == full && &answer == proof, "retry changed the original job");
    Ok(start)
}

async fn replay(
    (rounds, keep): (u64, u64),
    f: &ContractFixture,
    nodes: &mut ContractConsensus,
) -> Result<Vec<PendingRow>> {
    ensure!(matches!(rounds, 1 | 2) && keep <= 1, "invalid pending schedule");
    with_worker(f, nodes, 2, None, async |f, nodes, signer, observed, _worker, _host| {
        let p = &f.anvil.provider;
        let account = async |rival| -> Result<_> {
            let (provider, ready) = estimate::hold(p, false);
            let config = TxManagerConfig { network_timeout: 2 * WAIT, ..Default::default() };
            Ok((Arc::new(Account::through(&provider, rival, config).await?), ready))
        };
        let (local, gate) = account(false).await?;
        let (rival, rival_gate) = account(true).await?;
        ensure!(local.sender() != rival.sender(), "same account");
        let initial = [
            p.get_transaction_count(local.sender()).await?,
            p.get_transaction_count(rival.sender()).await?,
        ];
        let mut trace = Trace {
            f,
            nodes,
            rounds,
            keep,
            observed,
            local,
            rival,
            initial,
            gate,
            rows: Vec::new(),
        };
        tokio::time::timeout(4 * WAIT, trace.race(signer, rival_gate))
            .await
            .context("pending schedule timed out")??;
        Ok(trace.rows)
    })
    .await
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[ignore]
async fn native() -> Result<()> {
    exercise(&[(1, 1), (2, 0)], replay).await
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[ignore]
async fn driven() -> Result<()> {
    let cases: Vec<_> = serde_json::from_str(&env::var("ETNA_PENDING_INPUTS")?)?;
    ensure!(!cases.is_empty(), "missing pending schedules");
    exercise(&cases, replay).await
}
