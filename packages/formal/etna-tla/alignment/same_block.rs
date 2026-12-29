//! Two accounts estimate against one empty pool, then publish in a single L1 block.
use super::*;

type BlockRow = [u64; 19];

async fn account(f: &ContractFixture, rival: bool) -> Result<(Arc<Account>, estimate::Ready)> {
    let (provider, gate) = estimate::hold(&f.anvil.provider);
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
    rival_first: u64,
    local: Arc<Account>,
    rival: Arc<Account>,
    initial: [u64; 2],
    // First transaction, original local receipt, original rival receipt.
    mined: [u64; 3],
    blocks: u64,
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
            self.rival_first,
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
        ]);
        Ok(())
    }

    async fn queue(
        &mut self,
        full: &PreparedBatch,
        local: estimate::Ready,
        rival: estimate::Ready,
    ) -> Result<(u64, u64, oneshot::Receiver<u64>)> {
        let ((local_gas, a), (rival_gas, b)) = tokio::try_join!(local.first, rival.first)?;
        self.sample(1, 0, full).await?;
        let order = if self.rival_first == 1 { [(1, b), (0, a)] } else { [(0, a), (1, b)] };
        for (index, (i, release)) in order.into_iter().enumerate() {
            release.send(()).map_err(|_| anyhow::anyhow!("estimate gate closed"))?;
            let sender = [self.local.sender(), self.rival.sender()][i];
            let expected = self.initial[i] + 1;
            let p = &self.f.anvil.provider;
            wait_until("pending landing nonce", WAIT, POLL, || async {
                let nonce = p.get_transaction_count(sender).pending().await?;
                Ok((nonce == expected).then_some(()))
            })
            .await?;
            self.sample(2 + index as u64, 0, full).await?;
        }
        Ok((local_gas, rival_gas, local.retry))
    }

    async fn race(
        &mut self,
        observed: Arc<Observer>,
        signer: Address,
        local_gate: estimate::Ready,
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
        start.send(()).map_err(|_| anyhow::anyhow!("sender gate closed"))?;

        // Drive both senders until the chosen transaction order is visible in the pool.
        let rival = self.rival.clone();
        let mut competing = Box::pin(rival.land(&other, &bytes));
        let (gas, other_gas, retry) = tokio::select! {
            queued = self.queue(&full, local_gate, rival_gate) => queued?,
            early = &mut step => bail!("runner returned before mining: {early:?}"),
            early = &mut competing => bail!("rival returned before mining: {early:?}"),
        };
        ensure!(p.get_block_number().await? == base, "L1 advanced before release");
        mine_l1_blocks(p, 1).await?;
        let (result, other_result) = tokio::join!(step, competing);
        other_result?;
        let [a, b] = self.initial;
        let local = mined_attempt(self.f, &self.local, &full, &proof, 1, a, Some(gas)).await?;
        let rival = mined_attempt(self.f, &rival, &other, &bytes, 1, b, Some(other_gas)).await?;
        // Keep the original pair in the observation even after a retry.
        self.blocks = 1 + u64::from(local.block_number != rival.block_number);
        let block = p.get_block_by_number((base + 1).into()).await?.context("paired block")?;
        let left =
            p.get_transaction_receipt(local.transaction_hash).await?.context("local receipt")?;
        let right =
            p.get_transaction_receipt(rival.transaction_hash).await?.context("rival receipt")?;
        ensure!(
            self.blocks == 1 &&
                local.block_number == base + 1 &&
                left.block_hash == Some(block.header.hash) &&
                right.block_hash == left.block_hash &&
                local.transaction_hash != rival.transaction_hash &&
                block.transactions.hashes().count() == 2,
            "not two distinct attempts in one canonical block"
        );
        let first = match (left.transaction_index, right.transaction_index) {
            (Some(0), Some(1)) => 1,
            (Some(1), Some(0)) => 2,
            indices => bail!("wrong transaction indices: {indices:?}"),
        };
        ensure!(first == self.rival_first + 1, "actual order differs from release order");
        self.mined = [first, classify(self.f, local).await?, classify(self.f, rival).await?];
        let outcome = match (self.mined, self.prefix, result) {
            ([1, 1, 2], _, Ok(StepOutcome::Settled)) | ([2, 1, 1], 1, Ok(StepOutcome::Settled)) => {
                1
            }
            ([2, 2, 1], 2, Ok(StepOutcome::Rebuild)) => 2,
            ([2, 3, 1], 1, Err(error))
                if error.is_retryable() &&
                    matches!(&error, LanderError::Transaction(msg) if msg == "it reverted in its block") =>
            {
                3
            }
            unexpected => bail!("unexpected paired outcome: {unexpected:?}"),
        };
        self.sample(4, outcome, &full).await?;

        if outcome == 3 {
            mine_l1_blocks(p, 3).await?;
            set_interval_mining(p, 1).await?;
            self.sample(5, 0, &full).await?;
            set_interval_mining(p, 0).await?;
            anvil_request::<serde_json::Value>(p, "evm_setAutomine", serde_json::json!([true]))
                .await?;
            let tip = p.get_block_number().await?;
            let (outcome, limit) =
                retry_current(&mut runner, &mut proofs, &mut sends, &full, &proof, retry).await?;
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

async fn replay(
    (prefix, rival_first): (u64, u64),
    f: &ContractFixture,
    nodes: &mut ContractConsensus,
) -> Result<Vec<BlockRow>> {
    ensure!(matches!(prefix, 1 | 2) && rival_first <= 1, "invalid paired submission schedule");
    with_worker(f, nodes, 2, None, async |f, nodes, signer, observed, _worker, _host| {
        let (local, local_gate) = account(f, false).await?;
        let (rival, rival_gate) = account(f, true).await?;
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
            rival_first,
            local,
            rival,
            initial,
            mined: [0; 3],
            blocks: 0,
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
    exercise(&[(1, 0), (2, 1)], replay).await
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[ignore]
async fn driven() -> Result<()> {
    let cases: Vec<_> = serde_json::from_str(&env::var("ETNA_BLOCK_INPUTS")?)?;
    ensure!(!cases.is_empty(), "missing paired submission schedules");
    exercise(&cases, replay).await
}
