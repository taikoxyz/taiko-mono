//! Replace the branch before recheck, after quotation, or after settlement.
use super::{three_evidence as evidence, *};
use alloy::sol_types::{SolCall, SolError};
use alloy_consensus::Transaction;
use alloy_eips::{BlockId, BlockNumberOrTag};
use lander::contracts::MissingParentLanding;
use serde_json::json;
use test_harness::anvil_request;

alloy::sol! {
    error InvalidRange();

    #[sol(rpc)]
    interface PauseState {
        function pause() external;
        function paused() external view returns (bool);
    }
}

#[tokio::test]
#[ignore = "disposable forks of a statement-bound Inbox"]
async fn native() -> Result<()> {
    replay(
        &[[0, 1], [0, 3], [0, 5], [1, 0], [1, 2], [1, 4], [2, 1], [2, 3], [2, 5]],
        Setup::Original,
    )
    .await
}

#[tokio::test]
#[ignore = "requires ETNA_LANDER_REORG_INPUTS and disposable Anvil"]
async fn driven() -> Result<()> {
    let cases: Vec<[u64; 2]> = serde_json::from_str(&std::env::var("ETNA_LANDER_REORG_INPUTS")?)?;
    replay(&cases, Setup::Original).await
}

#[tokio::test]
#[ignore = "controlled first estimate on two histories with the same current cut"]
async fn margin() -> Result<()> {
    replay(&[[1, 2], [1, 3]], Setup::LargerQuote).await
}

#[tokio::test]
#[ignore = "both L1 proxies paused on the shared prefix before the fork"]
async fn paused() -> Result<()> {
    replay(&[[0, 2], [0, 3], [1, 2], [1, 3], [2, 2], [2, 3]], Setup::Paused).await
}

#[derive(Clone, Copy)]
enum Setup {
    Original,
    LargerQuote,
    Paused,
}

async fn replay(cases: &[[u64; 2]], setup: Setup) -> Result<()> {
    println!("\nETNA-WORKSPACE {}", env!("CARGO_MANIFEST_DIR"));
    ensure!(!cases.is_empty(), "empty schedules");
    for &[phase, path] in cases {
        ensure!(phase <= 2 && path <= 5, "invalid schedule {phase}/{path}");
        let f = ContractFixture::deploy().await?;
        let result = tokio::time::timeout(2 * WAIT, scenario(&f, phase, path, setup)).await;
        let l2 = f.l2.stop().await;
        let anvil = f.anvil.stop().await;
        let rows =
            result.context("fork timed out")?.with_context(|| format!("fork {phase}/{path}"))?;
        l2?;
        anvil?;
        println!("ETNA {}", serde_json::to_string(&rows)?);
    }
    Ok(())
}

async fn rival(f: &ContractFixture, chain: &FixtureChain, h: u64) -> Result<()> {
    let job = chain.prepare(f, h).await?;
    f.expect_statement(job.statement_hash).await?;
    let sent = land_as(&f.anvil.provider, staker(1), &job).await?;
    mined::included(f, sent.transaction_hash, &job).await
}

struct Trace<'a> {
    f: &'a ContractFixture,
    chain: &'a FixtureChain,
    observer: &'a Observer,
    phase: u64,
    path: u64,
    paused: bool,
    saved: Option<U256>,
    nonce: u64,
    balance: U256,
    receipts: u64,
    fees: u128,
    proofs: u64,
    rows: Vec<Row>,
}

impl Trace<'_> {
    // Read every endpoint from one canonical state. Its recorded parent
    // can differ from the publication's parent after an overlapping landing.
    async fn sample(
        &mut self,
        gate: &estimate::Ready,
        event: u64,
        step: u64,
        job: Option<&Job>,
        receipt: u64,
        outcome: u64,
    ) -> Result<()> {
        let p = &self.f.anvil.provider;
        let view = evidence::snapshot(self.f, self.chain, BlockNumberOrTag::Latest).await?;
        let tip = view.height;
        let parent = view.parents[tip as usize];
        let pin = BlockId::hash_canonical(view.hash);
        let signal = IEtnaInbox::new(self.f.inbox, p).signalService().block(pin).call().await?;
        let inbox_paused = PauseState::new(self.f.inbox, p).paused().block(pin).call().await?;
        let signal_paused = PauseState::new(signal, p).paused().block(pin).call().await?;
        ensure!(inbox_paused == self.paused && signal_paused == self.paused, "pause changed");
        if self.paused {
            println!(
                "ETNA-PAUSE {} {} {event} {step} {} {} {}",
                self.phase,
                self.path,
                u64::from(inbox_paused),
                u64::from(signal_paused),
                view.signals
            );
        }
        let sender = self.observer.sender();
        let nonce = p
            .get_transaction_count(sender)
            .await?
            .checked_sub(self.nonce)
            .context("nonce reversed past base")?;
        let paid =
            self.balance.checked_sub(p.get_balance(sender).await?).context("balance rose")?;
        ensure!(
            nonce == self.receipts &&
                p.get_transaction_count(sender).pending().await? == self.nonce + nonce &&
                paid == U256::from(self.fees),
            "nonce or fee mismatch at {event}"
        );
        let (start, end) =
            job.map_or((0, 0), |j| (j.batch.input.parentHeight.to::<u64>(), j.batch.last_height()));
        if event == 1 {
            let batch = &job.context("proof without job")?.batch;
            ensure!(
                start == tip &&
                    end == 4 &&
                    batch.snapshot.checkpoint_height == tip &&
                    batch.snapshot.l1_block_number == view.block &&
                    batch.snapshot.l1_block_hash == view.hash,
                "proof on wrong snapshot"
            );
        }
        ensure!(outcome != 1 || tip == 4, "idle before settlement");
        self.rows.push([
            self.phase,
            self.path,
            event,
            step,
            start,
            end,
            self.proofs,
            self.observer.attempts.load(SeqCst),
            gate.estimates(),
            gate.missing(),
            gate.counts().1,
            receipt,
            outcome,
            tip,
            view.records,
            parent,
            nonce,
            u64::from(!paid.is_zero()),
        ]);
        Ok(())
    }

    // The rival on A mined two blocks after the common snapshot. Anvil's
    // finalized tag puts the first proof's reference exactly at that fork.
    async fn switch(
        &mut self,
        gate: &estimate::Ready,
        job: &Job,
        orphan: Option<B256>,
    ) -> Result<()> {
        let p = &self.f.anvil.provider;
        let base = job.reference();
        let first =
            async || p.get_block_by_number((base + 1).into()).await?.context("missing fork block");
        let old = first().await?.header;
        let reverted: bool =
            anvil_request(p, "evm_revert", json!([self.saved.take().context("duplicate switch")?]))
                .await?;
        let head = p
            .get_block_by_number(BlockNumberOrTag::Latest)
            .await?
            .context("missing common head")?
            .header;
        ensure!(
            reverted &&
                head.number == base &&
                head.hash == job.batch.reference_hash &&
                old.parent_hash == head.hash &&
                self.f.checkpoint().await?.0 == 0,
            "wrong common parent"
        );
        self.receipts = 0;
        self.fees = 0;
        // Restore Anvil's finalized tag to the shared reference before
        // either a rival or the original runner can build on B.
        mine_l1_blocks(p, 2).await?;
        let finalized = p
            .get_block_by_number(BlockNumberOrTag::Finalized)
            .await?
            .context("missing finalized fork parent")?
            .header;
        ensure!(
            finalized.number == base && finalized.hash == head.hash,
            "wrong finalized fork parent"
        );
        let new = first().await?.header;
        ensure!(new.parent_hash == head.hash && new.hash != old.hash, "branches failed to diverge");
        let endpoints: &[u64] = match self.path {
            0 => &[],
            1 => &[2],
            2 => &[3],
            3 => &[2, 3],
            4 => &[4],
            5 => &[2, 4],
            _ => unreachable!(),
        };
        for &h in endpoints {
            rival(self.f, self.chain, h).await?;
        }
        if let Some(hash) = orphan {
            ensure!(p.get_transaction_receipt(hash).await?.is_none(), "orphan still has a receipt");
        }
        self.sample(gate, 3, 1, Some(job), 0, 0).await
    }

    async fn mined(&mut self, sent: LandingReceipt, job: &Job, gas: u64) -> Result<u64> {
        let p = &self.f.anvil.provider;
        let (receipt, tx) =
            mined::evidence(self.f, sent.transaction_hash, &job.batch, &job.proof).await?;
        let block = p
            .get_block_by_number(sent.block_number.into())
            .await?
            .context("missing receipt block")?;
        ensure!(
            receipt.block_hash == Some(block.header.hash) &&
                receipt.transaction_index == Some(0) &&
                block.transactions.hashes().eq([sent.transaction_hash]) &&
                receipt.from == self.observer.sender() &&
                tx.inner.nonce() == self.nonce + self.receipts,
            "wrong canonical transaction"
        );
        ensure!(
            receipt.status() == sent.success &&
                receipt.block_number == Some(sent.block_number) &&
                tx.inner.gas_limit() == gas,
            "receipt or estimate changed"
        );
        let fee = u128::from(receipt.gas_used) * receipt.effective_gas_price +
            u128::from(receipt.blob_gas_used.context("blob gas")?) *
                receipt.blob_gas_price.context("blob price")?;
        ensure!(fee > 0 && fee == sent.fee, "fee mismatch");
        println!("ETNA-GAS {gas} {} {}", receipt.gas_used, u64::from(sent.success));
        self.fees += fee;
        self.receipts += 1;
        let root: estimate::CallFrame = anvil_request(
            p,
            "debug_traceTransaction",
            json!([sent.transaction_hash, {"tracer": "callTracer"}]),
        )
        .await?;
        ensure!(
            root.to == Some(self.f.inbox) && root.input.as_ref() == Some(tx.inner.input()),
            "wrong root call"
        );
        if sent.success {
            ensure!(root.error.is_none(), "failed trace for successful receipt");
            return Ok(1);
        }
        if root.propagates_exhaustion() {
            return Ok(5)
        }
        ensure!(
            root.error.as_deref() == Some("execution reverted"),
            "unexpected trace error {:?}",
            root.error
        );
        let output = root.output.context("missing revert data")?;
        match output.as_ref() {
            data if data == InvalidRange::SELECTOR => Ok(2),
            data if data == MissingParentLanding::SELECTOR => Ok(3),
            data if data == AlreadySettled::SELECTOR => Ok(4),
            _ => bail!("unexpected revert {output:?}"),
        }
    }
}

async fn scenario(f: &ContractFixture, phase: u64, path: u64, setup: Setup) -> Result<Vec<Row>> {
    let p = &f.anvil.provider;
    let paused = matches!(setup, Setup::Paused);
    if paused {
        // The fixture owner also sends landings. Pause on the shared
        // prefix so neither branch inherits a different sender nonce.
        let signal = IEtnaInbox::new(f.inbox, p).signalService().call().await?;
        ensure!(signal != f.inbox, "expected separate proxies");
        for target in [f.inbox, signal] {
            support::contracts::transact(
                p,
                dev_signer().address(),
                target,
                PauseState::pauseCall {}.abi_encode(),
            )
            .await?;
        }
    }
    let mut chain = FixtureChain::new(f)?;
    chain.extend(f, 4).await?;
    let chain = Arc::new(chain);
    let base = p.get_block_number().await?;
    let saved: U256 = anvil_request(p, "evm_snapshot", json!([])).await?;
    rival(f, &chain, 2).await?;
    let (source, reads) = reference_rpc::observe(p);
    let l1 = Arc::new(RpcLandingSource::new(source, f.params.clone()));
    let (provider, mut gate) = estimate::hold(p, matches!(setup, Setup::LargerQuote));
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
    let mut trace = Trace {
        f,
        chain: &chain,
        observer: &observer,
        phase,
        path,
        paused,
        saved: Some(saved),
        nonce: p.get_transaction_count(observer.sender()).await?,
        balance: p.get_balance(observer.sender()).await?,
        receipts: 0,
        fees: 0,
        proofs: 0,
        rows: vec![],
    };
    let mut current: Option<Arc<Job>> = None;
    let mut retry = false;
    let mut held = false;
    for step in 1..=5 {
        let mut active = retry;
        let mut quote = None;
        let sends = gate.counts().1;
        // Sample independently before the first RPC of the poll. A final Waiting
        // result alone would not show whether the Runner actually read B.
        let head = p.get_block_by_number(BlockNumberOrTag::Latest).await?.context("poll head")?;
        let tip = f.checkpoint().await?.0;
        let mut poll = Box::pin(runner.step());
        let result = loop {
            tokio::select! {
                result = &mut poll => break result,
                request = proofs.recv() => {
                    ensure!(!active, "duplicate proof or reproved retained job");
                    let (job, release) = request.context("missing proof request")?;
                    let canonical = p.get_block_by_number(job.reference().into())
                        .await?.context("missing reference")?;
                    ensure!(
                        job.reference() >= base && canonical.header.number == job.reference() &&
                            canonical.header.hash == job.batch.reference_hash,
                        "noncanonical reference or older than the common parent"
                    );
                    if let Some(old) = &current {
                        ensure!(
                            job.batch.snapshot.l1_block_hash != old.batch.snapshot.l1_block_hash &&
                                job.batch.statement_hash != old.batch.statement_hash,
                            "reused displaced snapshot"
                        );
                    } else {
                        ensure!(
                            step == 1 && job.batch.snapshot.checkpoint_height == 2 &&
                                job.reference() == base,
                            "wrong initial job"
                        );
                    }
                    active = true;
                    trace.proofs += 1;
                    trace.sample(&gate, 1, step, Some(&job), 0, 0).await?;
                    if step == 1 && phase == 0 {
                        trace.switch(&gate, &job, None).await?;
                    }
                    f.expect_statement(job.batch.statement_hash).await?;
                    current = Some(job);
                    release.send(()).map_err(|_| anyhow::anyhow!("proof gate dropped"))?;
                }
                ready = &mut gate.first, if !held => {
                    let (gas, release) = ready?;
                    held = true;
                    quote = Some(gas);
                    if step == 1 && phase == 1 {
                        let job = current.as_deref().context("estimate without job")?;
                        trace.sample(&gate, 2, step, Some(job), 0, 0).await?;
                        trace.switch(&gate, job, None).await?;
                        f.expect_statement(job.batch.statement_hash).await?;
                    }
                    release.send(()).map_err(|_| anyhow::anyhow!("estimate gate dropped"))?;
                }
            }
        };
        let outcome = match result {
            Ok(StepOutcome::Waiting) => 1,
            Ok(StepOutcome::Rebuild) => 2,
            Ok(StepOutcome::Settled) => 3,
            Err(ref error @ LanderError::Transaction(ref message))
                if error.is_retryable() && message == "it reverted in its block" =>
            {
                4
            }
            Err(error) => return Err(error.into()),
        };
        let (sent, calls) = {
            let mut reads = observer.reads.lock().unwrap();
            (reads.receipt.take(), std::mem::take(&mut reads.other_calls))
        };
        // RpcLandingSource starts every poll with the five Inbox views. Later
        // rechecks in this same poll may legitimately observe a different pin.
        ensure!(calls.len() >= 5 && (outcome != 1 || calls.len() == 5), "missing or extra views");
        ensure!(
            evidence::checkpoint_reads(
                calls.into_iter().take(5).collect(),
                f.inbox,
                head.header.hash,
                tip
            )? == 1,
            "missing initial checkpoint pair"
        );
        ensure!(
            active == (outcome != 1) &&
                gate.estimates() == observer.attempts.load(SeqCst) &&
                gate.estimates() == gate.missing() + gate.counts().1 &&
                gate.counts().1 == sends + u64::from(sent.is_some()),
            "unmatched attempt, estimate, send or receipt"
        );
        let job = if active { current.as_deref() } else { None };
        let receipt = if let Some(sent) = sent {
            let gas = match quote {
                Some(gas) => gas,
                None => gate.retry.try_recv().context("missing retry quote")?,
            };
            trace.mined(sent, job.context("receipt without job")?, gas).await?
        } else {
            0
        };
        ensure!(
            (outcome == 3) == (receipt == 1) && (outcome != 4 || receipt > 1),
            "outcome without matching receipt"
        );
        trace.sample(&gate, 4, step, job, receipt, outcome).await?;
        if step == 1 && phase == 2 {
            ensure!(outcome == 3, "first step did not settle");
            trace.switch(&gate, job.unwrap(), sent.map(|r| r.transaction_hash)).await?;
        }
        if outcome == 1 {
            ensure!(trace.saved.is_none(), "branch never switched");
            return Ok(trace.rows)
        }
        retry = outcome == 4;
    }
    bail!("no idle step")
}
