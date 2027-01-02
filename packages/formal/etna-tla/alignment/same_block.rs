//! Compare gas estimates before and after a rival enters the pending block.
use super::*;

type BlockRow = [u64; 20];

async fn account(
    f: &ContractFixture,
    rival: bool,
    margin: bool,
) -> Result<(Arc<Account>, estimate::Ready)> {
    let (provider, gate) = estimate::hold(&f.anvil.provider, margin);
    let config = TxManagerConfig { network_timeout: 2 * WAIT, ..Default::default() };
    Ok((Arc::new(Account::through(&provider, rival, config).await?), gate))
}

// Receipt status alone does not establish whether a second execution was
// already covered or ran out of gas after an intervening prefix.
async fn classify(f: &ContractFixture, sent: LandingReceipt) -> Result<u64> {
    if sent.success {
        return Ok(1);
    }
    let p = &f.anvil.provider;
    let execution: Execution = anvil_request(
        p,
        "debug_traceTransaction",
        serde_json::json!([sent.transaction_hash, {"disableStorage":true,"disableStack":true}]),
    )
    .await?;
    if execution.covered() {
        return Ok(2);
    }
    let root: CallFrame = anvil_request(
        p,
        "debug_traceTransaction",
        serde_json::json!([sent.transaction_hash, {"tracer":"callTracer"}]),
    )
    .await?;
    ensure!(execution.exhausted(&root), "unclassified landing revert: {execution:?}");
    Ok(3)
}

struct Pair<'a> {
    f: &'a ContractFixture,
    nodes: &'a ContractConsensus,
    prefix: u64,
    timing: u64,
    local: Arc<Account>,
    rival: Arc<Account>,
    initial: [u64; 2],
    // First transaction, original local receipt, original rival receipt.
    mined: [u64; 3],
    blocks: u64,
    quote: u64,
    rows: Vec<BlockRow>,
}

impl Pair<'_> {
    async fn sample(&mut self, event: u64, outcome: u64, full: &PreparedBatch) -> Result<()> {
        let p = &self.f.anvil.provider;
        let height = match event {
            5 | 6 => 3,
            7 => 4,
            _ => 2,
        };
        let (head, checkpoint) = plateau(self.f, self.nodes, height).await?;
        let blocked = 1;
        let providers = self.nodes.execution_providers(&self.f.l2);
        ensure!(providers.len() == 4, "expected four execution peers");
        let mut canonical = None;
        for (i, provider) in providers.iter().enumerate() {
            let tip =
                provider.get_block_by_number(BlockNumberOrTag::Latest).await?.context("EL tip")?;
            ensure!(
                tip.header.number == head &&
                    canonical.replace(tip.header.hash).is_none_or(|h| h == tip.header.hash),
                "EL {i} disagrees at head {head}"
            );
            let at_two = if head == 2 {
                tip
            } else {
                provider.get_block_by_number(2.into()).await?.context("EL block 2")?
            };
            ensure!(
                at_two.header.number == 2 && at_two.header.hash == full.input.lastBlockHash,
                "EL {i} disagrees with the original batch at height 2"
            );
        }
        // ContractFixture::checkpoint uses Provider::call, whose default is pending.
        // Pin both Inbox reads to the same mined block while transactions wait.
        let inbox = IEtnaInbox::new(self.f.inbox, p);
        let block = p.get_block_by_number(BlockNumberOrTag::Latest).await?.context("L1 tip")?;
        let pin = BlockId::hash_canonical(block.header.hash);
        let last = inbox.lastCheckpoint().block(pin).call().await?;
        let included = last.height.to::<u64>();
        let finalized = inbox
            .lastCheckpoint()
            .block(BlockNumberOrTag::Finalized.into())
            .call()
            .await?
            .height
            .to::<u64>();
        let simulated = inbox
            .lastCheckpoint()
            .block(BlockNumberOrTag::Pending.into())
            .call()
            .await?
            .height
            .to::<u64>();
        let mut pending = [0; 2];
        let mut consumed = [0; 2];
        for (i, sender) in [self.local.sender(), self.rival.sender()].into_iter().enumerate() {
            let latest = p.get_transaction_count(sender).await?;
            let next = p.get_transaction_count(sender).pending().await?;
            pending[i] = next.checked_sub(latest).context("pending nonce behind latest")?;
            consumed[i] = latest.checked_sub(self.initial[i]).context("mined nonce regressed")?;
        }
        if event <= 3 {
            ensure!(
                consumed == [0, 0] &&
                    pending.iter().all(|&n| n <= 1) &&
                    pending[0] + pending[1] == event - 1,
                "unexpected transaction pool at {event}: {pending:?}, mined {consumed:?}"
            );
        }
        if event == 8 {
            ensure!(pending == [0, 1] && consumed == [0, 0], "estimate without pending rival");
        }
        if self.quote == 2 {
            ensure!(
                pending[0] == 0 &&
                    consumed[0] == 0 &&
                    self.local.calls() == 1 &&
                    self.local.counts.receipts.lock().unwrap().is_empty(),
                "covered estimate submitted a transaction"
            );
        }
        if pending == [0, 0] {
            cut(self.f, self.nodes, included).await?;
        } else {
            ensure!(last.blockHash == self.f.parent_header.hash_slow(), "pending changed genesis");
        }
        let saved = inbox.landings(U256::from(included)).block(pin).call().await?;
        ensure!(saved.elHash == last.blockHash && saved.generation.is_zero(), "mined endpoint");
        let parent = saved.parentHeight.to::<u64>();
        let [first, local, rival] = self.mined;
        if included != 0 {
            let middle = inbox.landings(U256::from(1)).block(pin).call().await?;
            let prefix_landed = self.prefix == 1 && rival == 1;
            if prefix_landed {
                ensure!(
                    middle.parentHeight.is_zero() &&
                        middle.generation.is_zero() &&
                        full.leaves == [cut_leaf(1, middle.elHash, middle.cometHash)],
                    "stored prefix differs from original cut"
                );
            } else {
                ensure!(middle.elHash.is_zero() && middle.cometHash.is_zero(), "unexpected prefix");
            }
            if included == 2 {
                ensure!(
                    parent == u64::from(prefix_landed) &&
                        saved.elHash == full.input.lastBlockHash &&
                        saved.cometHash == full.input.lastCometHash,
                    "wrong endpoint or landing parent"
                );
            }
        }
        self.rows.push([
            self.prefix,
            self.timing,
            event,
            pending[0],
            pending[1],
            consumed[0],
            consumed[1],
            first,
            local,
            rival,
            outcome,
            included,
            finalized,
            parent,
            head,
            checkpoint,
            blocked,
            self.blocks,
            simulated,
            self.quote,
        ]);
        Ok(())
    }

    async fn admit(
        &mut self,
        full: &PreparedBatch,
        index: usize,
        release: oneshot::Sender<()>,
        event: u64,
    ) -> Result<()> {
        release.send(()).map_err(|_| anyhow::anyhow!("estimate gate closed"))?;
        let sender = [self.local.sender(), self.rival.sender()][index];
        let expected = self.initial[index] + 1;
        let p = &self.f.anvil.provider;
        wait_until("pending landing nonce", WAIT, POLL, || async {
            let nonce = p.get_transaction_count(sender).pending().await?;
            Ok((nonce == expected).then_some(()))
        })
        .await?;
        self.sample(event, 0, full).await
    }

    async fn queue(
        &mut self,
        full: &PreparedBatch,
        start: oneshot::Sender<()>,
        local: &mut estimate::Ready,
        rival: oneshot::Sender<()>,
    ) -> Result<u64> {
        // Only timing 2 keeps SenderGate closed until the rival is pending.
        let held = if self.timing == 2 {
            ensure!(self.local.calls() == 0, "local estimate already started");
            self.sample(1, 0, full).await?;
            self.admit(full, 1, rival, 2).await?;
            None
        } else {
            Some(rival)
        };
        start.send(()).map_err(|_| anyhow::anyhow!("sender gate closed"))?;
        let (gas, release) = (&mut local.first).await?;
        self.quote = 1;
        if let Some(rival) = held {
            self.sample(1, 0, full).await?;
            let order = if self.timing == 0 {
                [(0, release), (1, rival)]
            } else {
                [(1, rival), (0, release)]
            };
            for (i, (account, gate)) in order.into_iter().enumerate() {
                self.admit(full, account, gate, 2 + i as u64).await?;
            }
        } else {
            ensure!(self.prefix == 1, "local estimate accepted a covered range");
            self.sample(8, 0, full).await?;
            self.admit(full, 0, release, 3).await?;
        }
        Ok(gas)
    }

    async fn receipts(
        &mut self,
        height: u64,
        local: Option<LandingReceipt>,
        rival: LandingReceipt,
    ) -> Result<()> {
        let p = &self.f.anvil.provider;
        let block = p.get_block_by_number(height.into()).await?.context("submission block")?;
        let right =
            p.get_transaction_receipt(rival.transaction_hash).await?.context("rival receipt")?;
        self.blocks = 1 + u64::from(local.is_some_and(|r| r.block_number != rival.block_number));
        ensure!(
            self.blocks == 1 &&
                rival.block_number == height &&
                right.block_hash == Some(block.header.hash) &&
                block.transactions.hashes().count() == 1 + usize::from(local.is_some()),
            "unexpected canonical submission block"
        );
        let (first, status) = if let Some(local) = local {
            let left = p
                .get_transaction_receipt(local.transaction_hash)
                .await?
                .context("local receipt")?;
            ensure!(
                left.block_hash == right.block_hash &&
                    local.transaction_hash != rival.transaction_hash,
                "not two distinct attempts in one canonical block"
            );
            let first = match (left.transaction_index, right.transaction_index) {
                (Some(0), Some(1)) => 1,
                (Some(1), Some(0)) => 2,
                indices => bail!("wrong transaction indices: {indices:?}"),
            };
            (first, classify(self.f, local).await?)
        } else {
            ensure!(right.transaction_index == Some(0), "wrong sole rival index");
            (2, 0)
        };
        ensure!(
            first == 1 + u64::from(self.timing != 0),
            "actual order differs from release order"
        );
        self.mined = [first, status, classify(self.f, rival).await?];
        Ok(())
    }

    async fn race(
        &mut self,
        observed: Arc<Observer>,
        signer: Address,
        mut local_gate: estimate::Ready,
        rival_gate: estimate::Ready,
    ) -> Result<()> {
        let p = &self.f.anvil.provider;
        plateau(self.f, self.nodes, 2).await?;
        set_interval_mining(p, 0).await?;
        anvil_request::<serde_json::Value>(p, "evm_setAutomine", serde_json::json!([false]))
            .await?;
        let base = p.get_block_number().await?;
        let comet = Arc::new(HttpCometSource::new(self.nodes.cmt.url(), Duration::from_secs(10))?);
        let l1 = Arc::new(RpcLandingSource::new(p.clone(), self.f.params.clone()));
        let (ready, mut proofs) = mpsc::channel(1);
        let (sending, mut sends) = mpsc::channel(1);
        let mut runner = Runner::new(
            BatchBuilder::new(comet.clone(), l1.clone(), 2),
            l1.clone(),
            Arc::new(SenderGate { account: self.local.clone(), ready: sending }),
            Arc::new(Gate { provider: observed.clone(), ready }),
            RunnerConfig {
                min_blocks: 2,
                max_wait: WAIT,
                poll_interval: POLL,
                proof_timeout: 3 * WAIT,
            },
        );
        let mut step = Box::pin(runner.step());
        let (full, proof, release) = tokio::select! {
            value = proofs.recv() => value.context("provider stopped")?,
            early = &mut step => bail!("missing full proof: {early:?}"),
        };
        ensure!(full.snapshot.checkpoint_height == 0 && full.last_height() == 2, "full range");
        verify_native(self.f, signer, &full, &proof).await?;
        let (other, bytes) = if self.prefix == 1 {
            let batch = BatchBuilder::new(comet, l1, 2)
                .prepare(full.snapshot.clone(), 2, 1)
                .await?
                .context("prefix batch")?;
            ensure!(
                batch.snapshot == full.snapshot &&
                    batch.last_height() == 1 &&
                    full.leaves ==
                        [cut_leaf(1, batch.input.lastBlockHash, batch.input.lastCometHash)],
                "rival outside the full batch"
            );
            let reply = observed.prove(&batch).await?;
            verify_native(self.f, signer, &batch, &reply).await?;
            (batch, reply)
        } else {
            (full.clone(), proof.clone())
        };
        release.send(()).map_err(|_| anyhow::anyhow!("proof gate closed"))?;
        let (job, answer, start) = tokio::select! {
            value = sends.recv() => value.context("sender stopped")?,
            early = &mut step => bail!("runner returned before estimate: {early:?}"),
        };
        ensure!(job == full && answer == proof, "job changed before estimation");

        let rival = self.rival.clone();
        let mut competing = Box::pin(rival.land(&other, &bytes));
        let (other_gas, release) = tokio::select! {
            ready = rival_gate.first => ready?,
            early = &mut competing => bail!("missing rival estimate: {early:?}"),
        };
        let gas = tokio::select! {
            queued = self.queue(&full, start, &mut local_gate, release) => Some(queued?),
            early = &mut competing => bail!("rival returned before mining: {early:?}"),
            early = &mut step => {
                let error = early.err().context("runner succeeded before mining")?;
                ensure!(
                    (self.prefix, self.timing) == (2, 2) && self.quote == 0 && error.is_retryable() &&
                        matches!(&error, LanderError::Transaction(msg)
                            if msg == "a pending landing already covers the batch"),
                    "unexpected estimate error: {error:?}"
                );
                local_gate.check_covered()?;
                self.quote = 2;
                self.sample(8, 4, &full).await?;
                None
            }
        };
        ensure!(p.get_block_number().await? == base, "L1 advanced before release");
        mine_l1_blocks(p, 1).await?;
        let result = if gas.is_some() {
            let (result, other_result) = tokio::join!(step, competing);
            other_result?;
            result
        } else {
            // The original step already returned a retryable estimate error.
            // Once the rival is mined, reconciliation must discard that job.
            drop(step);
            competing.await?;
            tokio::select! {
                result = runner.step() => result,
                _ = proofs.recv() => bail!("covered job requested another proof"),
                _ = sends.recv() => bail!("covered job attempted another send"),
            }
        };
        let [a, b] = self.initial;
        let local = if let Some(gas) = gas {
            Some(mined_attempt(self.f, &self.local, &full, &proof, 1, a, Some(gas)).await?)
        } else {
            None
        };
        let rival = mined_attempt(self.f, &rival, &other, &bytes, 1, b, Some(other_gas)).await?;
        self.receipts(base + 1, local, rival).await?;
        let outcome = match (self.mined, self.prefix, result) {
            ([1, 1, 2], _, Ok(StepOutcome::Settled)) | ([2, 1, 1], 1, Ok(StepOutcome::Settled)) => {
                1
            }
            ([2, 0 | 2, 1], 2, Ok(StepOutcome::Rebuild)) => 2,
            ([2, 3, 1], 1, Err(error))
                if self.timing == 1 &&
                    error.is_retryable() &&
                    matches!(&error, LanderError::Transaction(msg) if msg == "it reverted in its block") =>
            {
                3
            }
            unexpected => bail!("unexpected paired outcome: {unexpected:?}"),
        };
        if self.quote == 2 {
            local_gate.check_covered()?;
        }
        self.sample(4, outcome, &full).await?;

        if outcome == 3 {
            mine_l1_blocks(p, 3).await?;
            set_interval_mining(p, 1).await?;
            self.sample(5, 0, &full).await?;
            set_interval_mining(p, 0).await?;
            anvil_request::<serde_json::Value>(p, "evm_setAutomine", serde_json::json!([true]))
                .await?;
            let tip = p.get_block_number().await?;
            let (outcome, limit) = retry_current(
                &mut runner,
                &mut proofs,
                &mut sends,
                &full,
                &proof,
                local_gate.retry,
            )
            .await?;
            let sent =
                mined_attempt(self.f, &self.local, &full, &proof, 2, a + 1, Some(limit)).await?;
            ensure!(
                outcome == StepOutcome::Settled && sent.success && sent.block_number == tip + 1,
                "retained job did not settle in the next block"
            );
            self.sample(6, 1, &full).await?;
        }
        let count = if self.prefix == 1 { 2 } else { 1 };
        ensure!(
            observed.jobs.lock().unwrap().len() == count &&
                observed.replies.lock().unwrap().len() == count &&
                proofs.is_empty() &&
                sends.is_empty(),
            "unexpected proof or sender request"
        );
        mine_l1_blocks(p, 3).await?;
        set_interval_mining(p, 1).await?;
        self.sample(7, 0, &full).await
    }
}

async fn replay<const MARGIN: bool>(
    (prefix, timing): (u64, u64),
    f: &ContractFixture,
    nodes: &mut ContractConsensus,
) -> Result<Vec<BlockRow>> {
    ensure!(matches!(prefix, 1 | 2) && timing <= 2, "invalid paired submission schedule");
    with_worker(f, nodes, 2, None, async |f, nodes, signer, observed, _worker, _host| {
        let (local, local_gate) = account(f, false, MARGIN).await?;
        let (rival, rival_gate) = account(f, true, false).await?;
        ensure!(local.sender() != rival.sender(), "same account");
        let p = &f.anvil.provider;
        let initial = [
            p.get_transaction_count(local.sender()).await?,
            p.get_transaction_count(rival.sender()).await?,
        ];
        let mut pair = Pair {
            f,
            nodes,
            prefix,
            timing,
            local,
            rival,
            initial,
            mined: [0; 3],
            blocks: 0,
            quote: 0,
            rows: Vec::new(),
        };
        tokio::time::timeout(4 * WAIT, pair.race(observed, signer, local_gate, rival_gate))
            .await
            .context("paired submissions timed out")??;
        Ok(pair.rows)
    })
    .await
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[ignore]
async fn native() -> Result<()> {
    exercise(&[(1, 0), (2, 1), (2, 2)], replay::<false>).await
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[ignore]
async fn driven() -> Result<()> {
    let cases: Vec<_> = serde_json::from_str(&env::var("ETNA_BLOCK_INPUTS")?)?;
    ensure!(!cases.is_empty(), "missing paired submission schedules");
    exercise(&cases, replay::<false>).await
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[ignore]
async fn margin() -> Result<()> {
    exercise(&[(1, 1)], replay::<true>).await
}
