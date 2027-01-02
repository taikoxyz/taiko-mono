//! Keep one Runner send alive across rejected fee bumps, eviction and competing pools.
use std::{collections::BTreeMap, path::Path};

use alloy_consensus::Transaction;
use alloy_provider::RootProvider;
use lander::tx::land_calldata;
use serde_json::json;
use test_harness::{anvil_request, wait_until};

use super::{pools::Pools, three_evidence as evidence, *};

const POLL: Duration = Duration::from_millis(50);
type Sample = [u64; 21];

#[test]
fn checks_replacement() -> Result<()> {
    let old = Version { hash: B256::repeat_byte(1), gas: 200, caps: [10, 20, 30] };
    let next = Version { hash: B256::repeat_byte(2), gas: 200, caps: [20, 40, 60] };
    old.check_replacement(next, 199)?;
    Version { gas: 199, ..old }.check_replacement(next, 200)?;
    assert!(old.check_replacement(next, 201).is_err());
    assert!(old.check_replacement(Version { gas: 199, ..next }, 199).is_err());
    assert!(old.check_replacement(Version { hash: old.hash, ..next }, 200).is_err());
    for i in 0..3 {
        let mut underpriced = next;
        underpriced.caps[i] -= 1;
        assert!(old.check_replacement(underpriced, 200).is_err());
    }
    Ok(())
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
struct Version {
    hash: B256,
    gas: u64,
    caps: [u128; 3],
}

impl Version {
    fn check_replacement(self, next: Self, estimate: u64) -> Result<()> {
        // BlobFeePolicy doubles all three caps as floors. Gas retains its previous floor.
        ensure!(
            next.hash != self.hash &&
                next.gas == self.gas.max(estimate) &&
                self.caps
                    .into_iter()
                    .zip(next.caps)
                    .all(|(old, new)| new > old && new / 2 >= old),
            "wrong replacement for {self:?}: {next:?}, estimate {estimate}"
        );
        Ok(())
    }
}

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
    chain: &'a FixtureChain,
    observer: &'a Observer,
    job: &'a Job,
    case: [u64; 3],
    nonce: u64,
    balance: U256,
    pools: Pools,
    versions: Vec<Version>,
    rows: Vec<Sample>,
}

impl Trace<'_> {
    async fn pending(&self, p: &RootProvider) -> Result<Option<Version>> {
        let pool: Pool = anvil_request(p, "txpool_content", json!([])).await?;
        ensure!(pool.queued.is_empty(), "unexpected queued transaction");
        let sender = self.observer.sender();
        ensure!(
            p.get_transaction_count(sender).pending().await? ==
                p.get_transaction_count(sender).await? + u64::from(!pool.pending.is_empty()),
            "pending nonce does not match the transaction pool"
        );
        if pool.pending.is_empty() {
            return Ok(None);
        }
        let entries = pool.pending.get(&sender).context("missing local sender")?;
        ensure!(pool.pending.len() == 1 && entries.len() == 1, "expected a single pending landing");
        let hash = entries.values().next().context("missing pending hash")?.hash;
        let tx = p.get_transaction_by_hash(hash).await?.context("pending transaction")?;
        let batch = &self.job.batch;
        ensure!(
            tx.block_hash.is_none() &&
                *tx.inner.tx_hash() == hash &&
                tx.inner.signer() == sender &&
                tx.inner.nonce() == self.nonce &&
                tx.inner.to() == Some(self.f.inbox) &&
                tx.inner.value().is_zero() &&
                tx.inner.input().as_ref() == land_calldata(batch, &self.job.proof) &&
                tx.inner.blob_versioned_hashes() ==
                    Some(batch.blobs.versioned_hashes.as_slice()),
            "pending transaction changed the original publication"
        );
        Ok(Some(Version {
            hash,
            gas: tx.inner.gas_limit(),
            caps: [
                tx.inner.max_priority_fee_per_gas().context("priority fee")?,
                tx.inner.max_fee_per_gas(),
                tx.inner.max_fee_per_blob_gas().context("blob fee")?,
            ],
        }))
    }

    async fn sample(
        &mut self,
        gate: &estimate::Ready,
        event: u64,
        quote: Option<u64>,
        outcome: u64,
    ) -> Result<()> {
        let p = &self.f.anvil.provider;
        let sender = self.observer.sender();
        let v = evidence::view(self.f, self.chain).await?;
        let mut selected = (self.pending(p).await?, v.pending);
        let mut peer = (None, 0);
        if let Some(other) = self.pools.peer() {
            peer = (
                self.pending(other).await?,
                self.pools
                    .peer_pending(other, self.f.inbox, self.chain, sender, self.nonce, self.balance)
                    .await?,
            );
            if self.pools.on_peer() {
                std::mem::swap(&mut selected, &mut peer);
            }
        }
        if let Some(gas) = quote {
            let tx = selected.0.context("published transaction is missing")?;
            if let Some(old) = self.versions.first() {
                old.check_replacement(tx, gas)?;
            } else {
                ensure!(tx.gas == gas, "initial gas quote changed");
            }
            self.versions.push(tx);
        }
        let version = |tx: Option<Version>| -> Result<u64> {
            let Some(tx) = tx else { return Ok(0) };
            let i =
                self.versions.iter().position(|v| *v == tx).context("unknown pending version")?;
            Ok(i as u64 + 1)
        };
        let pool = version(selected.0)?;
        let peer_pool = version(peer.0)?;
        let (covered, sends) = gate.counts();
        let estimates = gate.estimates();
        let previous = self.rows.last().map_or(0, |row| row[5]);
        ensure!(
            covered == previous + u64::from(event == 3) &&
                sends == self.versions.len() as u64 &&
                estimates == covered + sends &&
                self.observer.attempts.load(SeqCst) == u64::from(event != 1),
            "unexpected activity at {event}: estimates={estimates}, covered={covered}, sends={sends}"
        );
        ensure!(
            matches!(event, 2 | 3 | 5 | 10) == selected.0.is_some(),
            "wrong pool at event {event}"
        );

        let latest = p.get_transaction_count(sender).await?;
        let nonce = latest.checked_sub(self.nonce).context("nonce regressed")?;
        let sent = self.observer.reads.lock().unwrap().receipt;
        let paid =
            self.balance.checked_sub(p.get_balance(sender).await?).context("balance increased")?;
        let mut receipt = 0;
        for (i, tx) in self.versions.iter().enumerate() {
            if let Some(other) = self.pools.peer() {
                ensure!(
                    other.get_transaction_receipt(tx.hash).await?.is_none(),
                    "peer mined a landing"
                );
            }
            if let Some(actual) = p.get_transaction_receipt(tx.hash).await? {
                let reported = sent.context("unreported receipt")?;
                let fee = u128::from(actual.gas_used) * actual.effective_gas_price +
                    u128::from(actual.blob_gas_used.context("blob gas")?) *
                        actual.blob_gas_price.context("blob gas price")?;
                ensure!(
                    receipt == 0 &&
                        reported.transaction_hash == tx.hash &&
                        actual.transaction_hash == tx.hash &&
                        fee > 0 &&
                        fee == reported.fee &&
                        paid == U256::from(fee),
                    "unaccounted receipt or payment"
                );
                receipt = 1 + i as u64;
            }
        }
        ensure!(
            nonce == u64::from(receipt != 0) &&
                sent.is_some() == (receipt != 0) &&
                paid.is_zero() == (receipt == 0),
            "nonce, receipt or balance mismatch at {event}"
        );
        ensure!(v.final_block + 2 == v.block, "unexpected finality lag at {event}");
        let expected_parent = if receipt == 0 { 0 } else { self.case[0] };
        ensure!(
            v.signals == v.records &&
                v.final_signals == v.final_records &&
                v.parent3 == 0 &&
                v.parent4 == expected_parent,
            "unexpected checkpoint path at {event}: {v:?}"
        );
        let snapshot = evidence::checkpoint_reads(
            std::mem::take(&mut self.observer.reads.lock().unwrap().other_calls),
            self.f.inbox,
            v.hash,
            v.included,
        )?;
        let [prefix, rounds, route] = self.case;
        self.rows.push([
            prefix,
            rounds,
            route,
            event,
            estimates,
            covered,
            sends,
            pool,
            nonce,
            receipt,
            u64::from(!paid.is_zero()),
            v.included,
            selected.1,
            v.finalized,
            v.records,
            v.final_records,
            snapshot,
            outcome,
            peer_pool,
            peer.1,
            self.pools.take_polls(),
        ]);
        Ok(())
    }
}

// The Runner's one send stays live. Poll it only up to the next observable
// transition, then inspect the pool before allowing another bump.
async fn before_mining<T>(
    step: &mut std::pin::Pin<Box<impl Future<Output = lander::Result<StepOutcome>>>>,
    observe: impl Future<Output = Result<T>>,
) -> Result<T> {
    tokio::select! {
        result = observe => result,
        early = step => bail!("Runner returned before mining: {early:?}"),
    }
}

async fn scenario(
    f: &ContractFixture,
    case: [u64; 3],
    peer: Option<&RootProvider>,
    capture: Option<&Path>,
) -> Result<Vec<Sample>> {
    let [prefix, rounds, route] = case;
    let p = &f.anvil.provider;
    let mut chain = FixtureChain::new(f)?;
    chain.extend(f, 4).await?;
    let chain = Arc::new(chain);
    let base = p.get_block_number().await?;
    let (source, reads) = reference_rpc::observe(p);
    let l1 = Arc::new(RpcLandingSource::new(source, f.params.clone()));
    let pools = Pools::new(p, peer);
    let (provider, mut gate) = estimate::hold(&pools.transport(), false);
    let config = TxManagerConfig {
        resubmission_timeout: Duration::from_secs(2),
        receipt_query_interval: POLL,
        ..Default::default()
    };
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
            poll_interval: POLL,
            proof_timeout: WAIT,
        },
    );
    let mut step = Box::pin(runner.step());
    let (job, release) =
        before_mining(&mut step, async { proofs.recv().await.context("proof provider stopped") })
            .await?;
    ensure!(
        job.batch.snapshot.l1_block_number == base &&
            job.batch.snapshot.checkpoint_height == 0 &&
            job.batch.input.parentHeight.is_zero() &&
            job.batch.last_height() == 4 &&
            job.batch.leaves.len() == 3 &&
            !job.batch.blobs.versioned_hashes.is_empty(),
        "expected the original (0,4] publication"
    );
    observer.reads.lock().unwrap().watch(job.reference())?;
    let sender = observer.sender();
    let nonce = p.get_transaction_count(sender).await?;
    let mut trace = Trace {
        f,
        chain: &chain,
        observer: &observer,
        job: &job,
        case,
        nonce,
        balance: p.get_balance(sender).await?,
        pools,
        versions: Vec::new(),
        rows: Vec::new(),
    };
    trace.sample(&gate, 1, None, 0).await?;
    if prefix != 0 {
        let rival = staker(1).address();
        ensure!(rival != sender, "identical accounts");
        let initial = p.get_transaction_count(rival).await?;
        let batch = chain.prepare(f, prefix).await?;
        let sent = land_as(p, staker(1), &batch).await?;
        ensure!(
            evidence::receipt(
                f,
                &batch,
                &Bytes::from_static(&[0]),
                rival,
                initial,
                sent.transaction_hash,
                base + 1,
                0,
                None,
            )
            .await? ==
                1,
            "rival did not extend the origin"
        );
    }
    trace.pools.freeze(route, sender, capture).await?;
    release.send(()).map_err(|_| anyhow::anyhow!("dropped proof gate"))?;
    let (gas, ready) = before_mining(&mut step, async { Ok((&mut gate.first).await?) }).await?;
    ready.send(()).map_err(|_| anyhow::anyhow!("dropped estimate gate"))?;
    let queued = |provider: RootProvider| async move {
        wait_until("pending landing", WAIT, POLL, || async {
            Ok((provider.get_transaction_count(sender).pending().await? == nonce + 1).then_some(()))
        })
        .await
    };
    before_mining(&mut step, queued(trace.pools.selected().clone())).await?;
    trace.sample(&gate, 2, Some(gas), 0).await?;
    for round in 1..=rounds {
        before_mining(
            &mut step,
            wait_until("covered bump", WAIT, POLL, || async {
                let (covered, sends) = gate.counts();
                ensure!(
                    sends == 1 && gate.estimates() <= round + 1,
                    "unexpected bump at {round}: covered={covered}, sends={sends}, estimates={}",
                    gate.estimates()
                );
                Ok((covered >= round).then_some(()))
            }),
        )
        .await?;
        trace.sample(&gate, 3, None, 0).await?;
    }
    if route != 0 {
        let hash = trace.versions[0].hash;
        if route == 1 {
            let removed: B256 = anvil_request(p, "anvil_dropTransaction", json!([hash])).await?;
            ensure!(
                removed == hash && p.get_transaction_by_hash(hash).await?.is_none(),
                "eviction failed"
            );
        } else {
            trace.pools.switch();
        }
        trace.sample(&gate, 4, None, 0).await?;
        let gas = before_mining(&mut step, async { Ok((&mut gate.retry).await?) }).await?;
        before_mining(&mut step, queued(trace.pools.selected().clone())).await?;
        trace.sample(&gate, 5, Some(gas), 0).await?;
        if route >= 2 {
            trace.pools.select_main(route == 4, [hash, trace.versions[1].hash]).await?;
            before_mining(&mut step, trace.pools.wait_for_polls()).await?;
            trace.sample(&gate, 10, None, 0).await?;
        }
    }

    let winner = trace.pending(p).await?.context("no publication on the mining node")?;
    ensure!(
        Some(&winner) == if route == 2 { trace.versions.first() } else { trace.versions.last() },
        "unexpected publication selected for mining"
    );
    let captured = if let Some(dir) = capture {
        let other = trace.pools.peer().context("no import peer")?;
        let held = trace.pending(other).await?.context("empty import peer")?;
        trace.pools.write_sends(dir)?;
        let parent = IEtnaInbox::new(f.inbox, other)
            .lastCheckpoint()
            .block(alloy_eips::BlockNumberOrTag::Latest.into())
            .call()
            .await?;
        Some((dir, held.hash, parent.blockHash))
    } else {
        None
    };
    mine_l1_blocks(p, 1).await?;
    let settled = tokio::select! {
        result = step => result?,
        _ = proofs.recv() => bail!("unexpected second proof"),
    };
    ensure!(matches!(settled, StepOutcome::Settled), "unexpected result: {settled:?}");
    let sent = observer.reads.lock().unwrap().receipt.context("missing receipt")?;
    let block = base + u64::from(prefix != 0) + 1;
    let header = p.get_block_by_number(block.into()).await?.context("missing landing block")?;
    ensure!(
        sent.success &&
            sent.block_number == block &&
            sent.transaction_hash == winner.hash &&
            header.transactions.hashes().eq([winner.hash]) &&
            evidence::receipt(
                f,
                &job.batch,
                &job.proof,
                sender,
                nonce,
                winner.hash,
                block,
                0,
                Some(winner.gas),
            )
            .await? ==
                prefix + 1,
        "expected the sole pending transaction to land on the current checkpoint"
    );
    trace.sample(&gate, 6, None, 3).await?;
    if let Some((dir, peer_hash, prior_checkpoint)) = captured {
        let checkpoint = IEtnaInbox::new(f.inbox, p).lastCheckpoint().call().await?;
        let receipt =
            p.get_transaction_receipt(winner.hash).await?.context("missing capture receipt")?;
        let meta = json!({
            "schedule": case, "chainID": p.get_chain_id().await?, "address": sender, "inbox": f.inbox,
            "priorCheckpoint": prior_checkpoint, "checkpoint": checkpoint.blockHash, "before": block - 1,
            "balance": trace.balance, "nonce": nonce,
            "hashes": trace.versions.iter().map(|v| v.hash).collect::<Vec<_>>(),
            "peerHash": peer_hash, "receipt": receipt
        });
        std::fs::write(dir.join("meta.json"), serde_json::to_vec(&meta)?)?;
        if route == 2 {
            // Reuse this exact decided input when replaying the reads against geth.
            let blocks = chain
                .blocks
                .iter()
                .map(|b| (b.comet_hash, Bytes::from(alloy_rlp::encode(&b.execution))))
                .collect::<Vec<_>>();
            let start = Bytes::from(alloy_rlp::encode(&chain.headers[0]));
            let decided = serde_json::to_vec(&(&chain.chain_id, start, blocks))?;
            std::fs::write(dir.join("decided.json"), decided)?;
        }
    }
    let idle = tokio::select! {
        result = runner.step() => result?,
        _ = proofs.recv() => bail!("unexpected proof after landing"),
    };
    ensure!(matches!(idle, StepOutcome::Waiting), "unexpected follow-up: {idle:?}");
    trace.sample(&gate, 7, None, 1).await?;
    ensure!(
        proofs.is_empty() &&
            observer
                .proved
                .lock()
                .unwrap()
                .as_ref()
                .is_some_and(|saved| Arc::ptr_eq(saved, &job)) &&
            observer.reads.lock().unwrap().numbered_mask(job.reference())? == 1,
        "expected exactly one original proof and one reference lookup"
    );
    for event in [8, 9] {
        mine_l1_blocks(p, 1).await?;
        let height = block + event - 7;
        let header =
            p.get_block_by_number(height.into()).await?.context("missing finality block")?;
        ensure!(header.transactions.hashes().next().is_none(), "nonempty finality block");
        trace.sample(&gate, event, None, 0).await?;
    }
    Ok(trace.rows)
}

async fn replay(cases: &[[u64; 3]], capture: bool) -> Result<()> {
    println!("\nETNA-WORKSPACE {}", env!("CARGO_MANIFEST_DIR"));
    ensure!(!cases.is_empty(), "empty resubmission schedules");
    let root = Path::new(env!("CARGO_MANIFEST_DIR")).join("pool-fixtures");
    if capture {
        std::fs::create_dir(&root)?;
    }
    for &case in cases {
        let [prefix, rounds, route] = case;
        ensure!(
            matches!(prefix, 0 | 2) && rounds <= 2 && route <= 4,
            "invalid resubmission schedule: {case:?}"
        );
        let dir = if capture {
            ensure!(route >= 2 && rounds == 0, "expected two pools and no refused estimates");
            let path = root.join(format!("{prefix}-{route}"));
            std::fs::create_dir(&path)?;
            Some(path)
        } else {
            None
        };
        let mut f = ContractFixture::deploy().await?;
        let peer = if route >= 2 { Some(f.anvil.start_peer().await?) } else { None };
        let result =
            tokio::time::timeout(2 * WAIT, scenario(&f, case, peer.as_ref(), dir.as_deref())).await;
        let l2 = f.l2.stop().await;
        let anvil = f.anvil.stop().await;
        let rows = result
            .context("resubmission timed out")?
            .with_context(|| format!("resubmission {case:?}"))?;
        l2?;
        anvil?;
        println!("ETNA {}", serde_json::to_string(&rows)?);
    }
    Ok(())
}

#[tokio::test]
#[ignore = "landing resubmission on a disposable L1"]
async fn native() -> Result<()> {
    replay(
        &[
            [0, 0, 1],
            [0, 0, 3],
            [0, 1, 0],
            [0, 1, 2],
            [0, 1, 4],
            [0, 2, 1],
            [0, 2, 3],
            [2, 0, 0],
            [2, 0, 2],
            [2, 0, 4],
            [2, 1, 1],
            [2, 1, 3],
            [2, 2, 0],
            [2, 2, 2],
            [2, 2, 4],
        ],
        false,
    )
    .await
}

#[tokio::test]
#[ignore = "export disposable inputs for the geth peer pool test"]
async fn capture() -> Result<()> {
    replay(&[[0, 0, 2], [0, 0, 3], [0, 0, 4], [2, 0, 2], [2, 0, 3], [2, 0, 4]], true).await
}

#[tokio::test]
#[ignore = "requires ETNA_RESUBMIT_INPUTS and disposable Anvil"]
async fn driven() -> Result<()> {
    let cases: Vec<[u64; 3]> = serde_json::from_str(&std::env::var("ETNA_RESUBMIT_INPUTS")?)?;
    replay(&cases, false).await
}
