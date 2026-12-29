//! Three real senders, two consecutive L1 blocks, one held Runner proof.
use std::{fmt::Debug, future::Future, pin::Pin};

use test_harness::{anvil_request, wait_until};

use super::{three_evidence as evidence, *};

const POLL: Duration = Duration::from_millis(50);
type Sample = [u64; 25];

#[derive(Clone, Copy)]
struct Account {
    address: Address,
    nonce: u64,
    balance: U256,
}

impl Account {
    async fn new(f: &ContractFixture, address: Address) -> Result<Self> {
        let p = &f.anvil.provider;
        Ok(Self {
            address,
            nonce: p.get_transaction_count(address).await?,
            balance: p.get_balance(address).await?,
        })
    }

    // Advance this future only until its transaction is in the pending block.
    async fn queue<T: Debug>(
        &self,
        f: &ContractFixture,
        send: &mut Pin<Box<impl Future<Output = T>>>,
        release: oneshot::Sender<()>,
    ) -> Result<()> {
        resume(release)?;
        let p = &f.anvil.provider;
        tokio::select! {
            ready = wait_until("pending nonce", WAIT, POLL, || async {
                let nonce = p.get_transaction_count(self.address).pending().await?;
                Ok((nonce == self.nonce + 1).then_some(()))
            }) => ready?,
            early = send => bail!("sender returned before mining: {early:?}"),
        }
        Ok(())
    }
}

fn resume(gate: oneshot::Sender<()>) -> Result<()> {
    gate.send(()).map_err(|_| anyhow::anyhow!("dropped proof or estimate gate"))
}

struct Race<'a> {
    f: &'a ContractFixture,
    chain: &'a FixtureChain,
    case: [u64; 4],
    base: u64,
    accounts: [Account; 2],
    reads: Arc<Mutex<reference_rpc::Reads>>,
    fees: [u128; 2],
    receipts: [u64; 2],
    first: u64,
    rows: Vec<Sample>,
}

impl Race<'_> {
    async fn sample(&mut self, gate: &estimate::Ready, event: u64, outcome: u64) -> Result<()> {
        let v = evidence::view(self.f, self.chain).await?;
        ensure!(v.final_block + 2 == v.block, "unexpected finality lag at {event}: {v:?}");
        let p = &self.f.anvil.provider;
        let mut pool = [0; 2];
        let mut used = [0; 2];
        for (i, a) in self.accounts.iter().enumerate() {
            let latest = p.get_transaction_count(a.address).await?;
            let pending = p.get_transaction_count(a.address).pending().await?;
            pool[i] = pending.checked_sub(latest).context("pending nonce regressed")?;
            used[i] = latest.checked_sub(a.nonce).context("mined nonce regressed")?;
            ensure!(
                p.get_balance(a.address).await? + U256::from(self.fees[i]) == a.balance &&
                    used[i] == u64::from(self.receipts[i] != 0),
                "unaccounted nonce or fee for sender {i} at event {event}"
            );
        }
        let (covered, sends) = gate.counts();
        ensure!(sends == pool[0] + used[0], "unaccounted local send");
        let quote = match (gate.estimates(), covered) {
            (0, 0) => 0,
            (1, 0) => 1,
            (1, 1) => 2,
            other => bail!("unexpected estimate counts {other:?}"),
        };
        let [a, b, parent, timing] = self.case;
        self.rows.push([
            a,
            b,
            parent,
            timing,
            event,
            v.block.checked_sub(self.base).context("L1 regressed")?,
            pool[0],
            pool[1],
            used[0],
            used[1],
            quote,
            self.first,
            self.receipts[0],
            self.receipts[1],
            outcome,
            v.included,
            v.pending,
            v.finalized,
            v.records,
            v.final_records,
            v.parent3,
            v.parent4,
            evidence::checkpoint_reads(
                std::mem::take(&mut self.reads.lock().unwrap().other_calls),
                self.f.inbox,
                v.hash,
                v.included,
            )?,
            v.signals,
            v.final_signals,
        ]);
        Ok(())
    }

    async fn mined(
        &mut self,
        jobs: [&Job; 2],
        receipts: [Option<LandingReceipt>; 2],
        gas: [Option<u64>; 2],
    ) -> Result<()> {
        let block = self.base + 2;
        let header = self
            .f
            .anvil
            .provider
            .get_block_by_number(block.into())
            .await?
            .context("missing second L1 block")?;
        let hashes = header.transactions.hashes().collect::<Vec<_>>();
        ensure!(hashes.len() == receipts.iter().flatten().count(), "extra or missing transactions");
        for (i, sent) in receipts.into_iter().enumerate() {
            let Some(sent) = sent else {
                ensure!(gas[i].is_none(), "lost a submitted transaction");
                continue;
            };
            let index = hashes
                .iter()
                .position(|&h| h == sent.transaction_hash)
                .context("missing sender transaction")? as u64;
            if index == 0 {
                self.first = 1 + i as u64;
            }
            let a = self.accounts[i];
            let actual = evidence::receipt(
                self.f,
                &jobs[i].batch,
                &jobs[i].proof,
                a.address,
                a.nonce,
                sent.transaction_hash,
                block,
                index,
                Some(gas[i].context("missing gas quote")?),
            )
            .await?;
            ensure!(
                sent.success == (actual > 1) && sent.block_number == block && sent.fee > 0,
                "reported status, fee or block mismatch"
            );
            self.fees[i] = sent.fee;
            self.receipts[i] = actual.max(1);
        }
        Ok(())
    }
}

fn range(batch: &PreparedBatch, parent: u64, end: u64, pinned: u64) -> Result<()> {
    ensure!(
        batch.snapshot.l1_block_number == pinned &&
            batch.snapshot.checkpoint_height == parent &&
            batch.input.parentHeight == U256::from(parent) &&
            batch.last_height() == end &&
            batch.leaves.len() as u64 == end - parent - 1,
        "wrong publication or snapshot for ({parent},{end}]"
    );
    Ok(())
}

async fn scenario(f: &ContractFixture, case: [u64; 4]) -> Result<Vec<Sample>> {
    let [prefix, target, parent, timing] = case;
    let p = &f.anvil.provider;
    let mut chain = FixtureChain::new(f)?;
    chain.extend(f, 4).await?;
    let chain = Arc::new(chain);
    let base = p.get_block_number().await?;
    let (source, reads) = reference_rpc::observe(p);
    let l1 = Arc::new(RpcLandingSource::new(source, f.params.clone()));
    let (provider, mut gate) = estimate::hold(p, false);
    let (other, mut peer_gate) = estimate::hold(p, false);
    let config = || TxManagerConfig { receipt_query_interval: POLL, ..Default::default() };
    let id = p.get_chain_id().await?;
    let tx = TxSender::new(provider, dev_signer().into(), config(), id).await?;
    let peer = TxSender::new(other, staker(2).into(), config(), id).await?;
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
            poll_interval: POLL,
            proof_timeout: WAIT,
        },
    );
    let mut step = Box::pin(runner.step());
    let (job, release) = tokio::select! {
        value = proofs.recv() => value.context("proof provider stopped")?,
        early = &mut step => bail!("missing initial proof: {early:?}"),
    };
    range(&job.batch, 0, 4, base)?;
    observer.reads.lock().unwrap().watch(job.reference())?;
    let local = Account::new(f, observer.sender()).await?;
    let rival = Account::new(f, peer.sender()).await?;
    let initial = Account::new(f, staker(1).address()).await?;
    ensure!(
        local.address != rival.address &&
            local.address != initial.address &&
            rival.address != initial.address,
        "expected three different senders"
    );
    let mut race = Race {
        f,
        chain: &chain,
        case,
        base,
        accounts: [local, rival],
        reads: observer.reads.clone(),
        receipts: [0; 2],
        fees: [0; 2],
        first: 0,
        rows: Vec::new(),
    };
    let first = chain.prepare(f, prefix).await?;
    range(&first, 0, prefix, base)?;
    let saved = if parent == 0 { Some(chain.prepare(f, target).await?) } else { None };
    race.sample(&gate, 1, 0).await?;
    let sent = land_as(p, staker(1), &first).await?;
    ensure!(
        evidence::receipt(
            f,
            &first,
            &Bytes::from_static(&[0]),
            initial.address,
            initial.nonce,
            sent.transaction_hash,
            base + 1,
            0,
            None,
        )
        .await? ==
            1,
        "first landing did not extend the origin"
    );
    race.sample(&gate, 2, 0).await?;
    let batch = match saved {
        Some(before) => before,
        None => chain.prepare(f, target).await?,
    };
    range(&batch, parent, target, base + u64::from(parent != 0))?;
    let other_job = Job { proof: Bytes::copy_from_slice(batch.statement_hash.as_slice()), batch };
    anvil_request::<serde_json::Value>(p, "evm_setAutomine", serde_json::json!([false])).await?;
    let mut competing = Box::pin(peer.land(&other_job.batch, &other_job.proof));
    let (other_gas, peer_ready) = tokio::select! {
        ready = &mut peer_gate.first => ready?,
        early = &mut competing => bail!("peer returned before quoting: {early:?}"),
    };

    // Orders 0 and 1 obtain both quotes against the same empty pool.
    // In 2 the peer is already pending when the proof returns. In 3 it
    // has already mined, so the runner needs no estimate at all.
    let mut held = Some(peer_ready);
    if timing >= 2 {
        rival.queue(f, &mut competing, held.take().context("peer estimate")?).await?;
        race.sample(&gate, 3, 0).await?;
        if timing == 3 {
            mine_l1_blocks(p, 1).await?;
        }
    }
    resume(release)?;
    let mut gas = None;
    let mut declined = false;
    if timing != 3 {
        let quote = tokio::select! {
            ready = &mut gate.first => Some(ready?),
            early = &mut step => {
                let error = early.err().context("local success before mining")?;
                ensure!(error.is_retryable() && matches!(&error, LanderError::Transaction(msg)
                    if msg == "a pending landing already covers the batch"),
                    "unexpected early response: {error:?}");
                gate.check_covered()?;
                declined = true;
                None
            },
        };
        if let Some((limit, ready)) = quote {
            gas = Some(limit);
            if timing == 1 {
                rival.queue(f, &mut competing, held.take().context("peer estimate")?).await?;
                race.sample(&gate, 3, 0).await?;
            }
            local.queue(f, &mut step, ready).await?;
            if timing == 0 {
                race.sample(&gate, 3, 0).await?;
                rival.queue(f, &mut competing, held.take().context("peer estimate")?).await?;
            }
        }
        ensure!(held.is_none(), "peer was not admitted");
        race.sample(&gate, 4, if declined { 4 } else { 0 }).await?;
        mine_l1_blocks(p, 1).await?;
    }
    let peer_sent = competing.await?;
    let outcome = if declined {
        drop(step);
        0
    } else {
        match step.await? {
            StepOutcome::Settled => 3,
            StepOutcome::Rebuild => 2,
            other => bail!("unexpected first poll: {other:?}"),
        }
    };
    let sent = observer.reads.lock().unwrap().receipt;
    race.mined([&job, &other_job], [sent, Some(peer_sent)], [gas, Some(other_gas)]).await?;
    race.sample(&gate, 5, outcome).await?;
    // A refused estimate leaves a job to reconcile. Neither that poll
    // nor the idle poll may start a second proof or pay for another send.
    for event in (if declined { 6 } else { 7 })..=7 {
        let poll = tokio::select! {
            result = runner.step() => result?,
            _ = proofs.recv() => bail!("unexpected replacement proof"),
        };
        let outcome = match poll {
            StepOutcome::Waiting => 1,
            StepOutcome::Rebuild => 2,
            other => bail!("unexpected follow-up: {other:?}"),
        };
        race.sample(&gate, event, outcome).await?;
    }
    let calls = observer.attempts.load(SeqCst);
    let reads = std::mem::take(&mut *observer.reads.lock().unwrap());
    ensure!(
        calls == gate.estimates() &&
            calls == u64::from(sent.is_some()) + u64::from(declined) &&
            calls == reads.numbered_mask(job.reference())? &&
            proofs.is_empty() &&
            peer_gate.estimates() == 1 &&
            peer_gate.counts() == (0, 1),
        "extra or missing lookup, quote, proof or send"
    );
    for event in [8, 9] {
        mine_l1_blocks(p, 1).await?;
        race.sample(&gate, event, 0).await?;
    }
    Ok(race.rows)
}

async fn replay(cases: &[[u64; 4]]) -> Result<()> {
    println!("\nETNA-WORKSPACE {}", env!("CARGO_MANIFEST_DIR"));
    ensure!(!cases.is_empty(), "empty three-lander schedules");
    for &case in cases {
        let [a, b, parent, timing] = case;
        ensure!(
            matches!(a, 1..=2) &&
                matches!(b, 3..=4) &&
                (parent == 0 || parent == a) &&
                (timing < 3 || (timing == 3 && b == 4)),
            "invalid three-lander schedule: {case:?}"
        );
        let f = ContractFixture::deploy().await?;
        let result = tokio::time::timeout(2 * WAIT, scenario(&f, case)).await;
        let l2 = f.l2.stop().await;
        let anvil = f.anvil.stop().await;
        let rows = result
            .context("three-lander schedule timed out")?
            .with_context(|| format!("three-lander schedule {case:?}"))?;
        l2?;
        anvil?;
        println!("ETNA {}", serde_json::to_string(&rows)?);
    }
    Ok(())
}

#[tokio::test]
#[ignore = "three independent senders on a disposable L1"]
async fn native() -> Result<()> {
    replay(&[
        [1, 3, 0, 0],
        [1, 3, 0, 2],
        [1, 3, 1, 1],
        [1, 4, 0, 1],
        [1, 4, 0, 3],
        [1, 4, 1, 0],
        [1, 4, 1, 2],
        [2, 3, 0, 1],
        [2, 3, 2, 0],
        [2, 3, 2, 2],
        [2, 4, 0, 0],
        [2, 4, 0, 2],
        [2, 4, 2, 1],
        [2, 4, 2, 3],
    ])
    .await
}

#[tokio::test]
#[ignore = "requires ETNA_THREE_INPUTS and disposable Anvil"]
async fn driven() -> Result<()> {
    let cases: Vec<[u64; 4]> = serde_json::from_str(&std::env::var("ETNA_THREE_INPUTS")?)?;
    replay(&cases).await
}
