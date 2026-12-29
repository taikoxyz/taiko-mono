//! Let another account land a prefix before or after Runner's post-proof recheck.
//! One validator keeps its EL and signing state over a Comet and ABCI restart.
use super::*;
use crate::join_landing::{check_pin, cut};
use alloy::sol_types::SolError;
use alloy_consensus::Transaction;
use lander::{comet::CometSource, contracts::AlreadySettled, statement::cut_leaf};

#[path = "estimate.rs"]
mod estimate;

const RETURNING: usize = 3;
type Sample = [u64; 17];

// A receipt with status zero also covers an unrelated revert or exhausted gas.
#[derive(Debug, serde::Deserialize)]
struct Execution {
    failed: bool,
    #[serde(rename = "returnValue")]
    output: Bytes,
}

impl Execution {
    fn covered(&self) -> bool {
        self.failed && self.output.as_ref() == AlreadySettled::SELECTOR
    }

    fn exhausted(&self, root: &CallFrame) -> bool {
        self.failed && self.output.is_empty() && root.propagates_exhaustion()
    }
}

#[derive(Debug, serde::Deserialize)]
#[serde(rename_all = "camelCase")]
struct CallFrame {
    error: Option<String>,
    output: Option<Bytes>,
    gas: Option<alloy_primitives::U64>,
    gas_used: Option<alloy_primitives::U64>,
    #[serde(default)]
    calls: Vec<CallFrame>,
}

impl CallFrame {
    // Follow only the last child of an empty revert. An earlier failed
    // subcall could have been handled before execution continued.
    fn propagates_exhaustion(&self) -> bool {
        if self.output.as_ref().is_some_and(|bytes| !bytes.is_empty()) {
            return false;
        }
        match self.error.as_deref() {
            Some("execution reverted") => {
                self.calls.last().is_some_and(Self::propagates_exhaustion)
            }
            Some("out of gas") => {
                self.gas.is_some_and(|gas| !gas.is_zero()) && self.gas == self.gas_used
            }
            _ => false,
        }
    }
}

#[test]
fn requires_propagated_gas_exhaustion() {
    use serde_json::json;

    let leaf = json!({"error":"out of gas","gas":"0x8","gasUsed":"0x8"});
    let frame = |child| json!({"error":"execution reverted","output":"0x","calls":[child]});
    let parse = |value| serde_json::from_value::<CallFrame>(value).unwrap();
    let failed = Execution { failed: true, output: Bytes::new() };
    let tree = parse(frame(frame(leaf.clone())));
    assert!(failed.exhausted(&tree));
    assert!(!Execution { failed: false, output: Bytes::new() }.exhausted(&tree));
    assert!(!Execution { failed: true, output: Bytes::from_static(&[1]) }.exhausted(&tree));
    for unrelated in [
        frame(json!({"error":"invalid opcode"})),
        frame(json!({"error":"out of gas","gas":"0x8","gasUsed":"0x7"})),
        frame(json!({"calls":[leaf]})),
        frame(json!({"error":"execution reverted","output":"0x01","calls":[leaf]})),
        json!({"error":"execution reverted","calls":[leaf,{}]}),
    ] {
        assert!(!failed.exhausted(&parse(unrelated)));
    }
}

#[test]
fn distinguishes_covered_range_from_other_reverts() {
    for (failed, output, covered) in [
        (true, "0x560ff900", true),
        (false, "0x560ff900", false),
        (true, "0x", false),
        (true, "0x12345678", false),
        (true, "0x560ff90000", false),
    ] {
        let trace: Execution =
            serde_json::from_value(serde_json::json!({"failed": failed, "returnValue": output}))
                .unwrap();
        assert_eq!(trace.covered(), covered);
    }
}

// Check the canonical block, RPC transaction and receipt independently of
// the outcome Runner returns. A mined revert still consumes a nonce.
async fn mined_attempt(
    f: &ContractFixture,
    account: &Account,
    batch: &PreparedBatch,
    proof: &Bytes,
    attempt: u64,
    nonce: u64,
    estimated: Option<u64>,
) -> Result<LandingReceipt> {
    ensure!(account.calls() == attempt, "unexpected sender count at attempt {attempt}");
    let sent = {
        let receipts = account.counts.receipts.lock().unwrap();
        ensure!(receipts.len() as u64 == attempt, "unexpected receipt count at attempt {attempt}");
        *receipts.last().context("missing receipt")?
    };
    let (receipt, tx) = mined::evidence(f, sent.transaction_hash, batch, proof).await?;
    ensure!(receipt.from == account.sender() && tx.inner.nonce() == nonce, "landing identity");
    ensure!(
        receipt.block_number == Some(sent.block_number) && receipt.status() == sent.success,
        "sender and RPC receipt disagree"
    );
    if let Some(gas) = estimated {
        eprintln!(
            "landing attempt {attempt} gas limit {} used {}",
            tx.inner.gas_limit(),
            receipt.gas_used
        );
        ensure!(gas == tx.inner.gas_limit(), "transaction did not use its gas estimate");
    }
    let p = &f.anvil.provider;
    let block = p.get_block_by_number(sent.block_number.into()).await?.context("receipt block")?;
    let index = usize::try_from(receipt.transaction_index.context("receipt index")?)?;
    ensure!(
        receipt.block_hash == Some(block.header.hash) &&
            block.transactions.hashes().nth(index) == Some(sent.transaction_hash),
        "noncanonical receipt"
    );
    ensure!(
        p.get_transaction_count(account.sender()).await? == nonce + 1 &&
            p.get_transaction_count(account.sender()).pending().await? == nonce + 1,
        "local nonce consumption"
    );
    Ok(sent)
}

// Reuse the retained job. Only the sender may run again.
async fn retry_current(
    runner: &mut Runner,
    proofs: &mut mpsc::Receiver<Reply>,
    sends: &mut mpsc::Receiver<Reply>,
    full: &PreparedBatch,
    proof: &Bytes,
    mut estimate: oneshot::Receiver<u64>,
) -> Result<(StepOutcome, u64)> {
    tokio::time::timeout(WAIT, async {
        let mut step = Box::pin(runner.step());
        let (batch, bytes, release) = tokio::select! {
            ready = sends.recv() => ready.context("retry sender stopped")?,
            _ = proofs.recv() => bail!("retry requested another proof"),
            result = &mut step => bail!("runner returned before retry: {result:?}"),
        };
        ensure!(&batch == full && &bytes == proof, "retained job changed on retry");
        ensure!(
            matches!(estimate.try_recv(), Err(oneshot::error::TryRecvError::Empty)),
            "unexpected second estimate before retry"
        );
        release.send(()).map_err(|_| anyhow::anyhow!("retry sender gate closed"))?;
        let outcome = tokio::select! {
            result = step => result?,
            _ = proofs.recv() => bail!("retry requested another proof"),
            _ = sends.recv() => bail!("retry requested another send"),
        };
        Ok((outcome, estimate.try_recv().context("retry did not estimate gas")?))
    })
    .await
    .context("retained landing retry timed out")?
}

// Runner has rechecked the job, but the real sender has not estimated gas yet.
struct SenderGate {
    account: Arc<Account>,
    ready: mpsc::Sender<Reply>,
}

#[async_trait]
impl LandingSender for SenderGate {
    fn sender(&self) -> Address {
        self.account.sender()
    }

    async fn land(&self, batch: &PreparedBatch, proof: &Bytes) -> lander::Result<LandingReceipt> {
        let (release, paused) = oneshot::channel();
        self.ready.send((batch.clone(), proof.clone(), release)).await.expect("active test");
        paused.await.expect("scheduled send");
        self.account.land(batch, proof).await
    }
}

struct Overlap<'a> {
    f: &'a ContractFixture,
    nodes: &'a mut ContractConsensus,
    inputs: Inputs,
    account: Arc<Account>,
    rival: Account,
    stopped: Option<Vec<u8>>,
    rows: Vec<Sample>,
}

impl Overlap<'_> {
    fn signed(&self) -> Result<Vec<u8>> {
        Ok(fs::read(self.nodes.signing_state_path(RETURNING))?)
    }

    async fn restart(&mut self) -> Result<()> {
        ensure!(self.stopped.as_ref() == Some(&self.signed()?), "offline FilePV changed");
        self.nodes.restart_node(RETURNING).await?;
        self.stopped = None;
        Ok(())
    }

    // Only wait on running ABCI/Comet peers. All four ELs stay online.
    async fn peers(
        &self,
        checkpoint: u64,
        saved: &IEtnaInbox::Landing,
        full: &PreparedBatch,
    ) -> Result<(u64, u64, u64)> {
        let nodes = &*self.nodes;
        let providers = nodes.execution_providers(&self.f.l2);
        let running = if self.stopped.is_some() { RETURNING } else { nodes.peers.len() };
        let goal = checkpoint + 2;
        let statuses = wait_until("overlap live peers", WAIT, POLL, || async {
            let mut statuses = Vec::with_capacity(running);
            for i in 0..running {
                let peer = &nodes.peers[i];
                let status = peer.abci_status().await?;
                if status.head != goal ||
                    peer.latest_height().await? != goal ||
                    providers[i].get_block_number().await? != goal ||
                    status.last_checkpoint_height != checkpoint ||
                    status.trust_phase != TrustPhase::Ready ||
                    !status.trust_target.as_ref().is_some_and(|t| t.height == checkpoint)
                {
                    return Ok(None);
                }
                statuses.push(status);
            }
            Ok(Some(statuses))
        })
        .await?;
        let mut trusted = 0;
        for (i, provider) in providers.iter().enumerate() {
            let at_two = provider.get_block_by_number(2.into()).await?.context("EL at 2")?;
            ensure!(at_two.header.hash == full.input.lastBlockHash, "validator {i} EL block 2");
            if i >= running {
                ensure!(self.stopped.as_ref() == Some(&self.signed()?), "offline signer moved");
                continue;
            }
            let status = &statuses[i];
            let target = status.trust_target.as_ref().context("ready without a trust target")?;
            check_pin(self.f, target).await?;
            ensure!(status.generation == 0 && target.generation == 0, "unexpected generation");
            let rpc = HttpCometSource::new(nodes.peers[i].url(), Duration::from_secs(10))?;
            let committed = rpc.block(2).await?;
            ensure!(
                committed.comet_hash == full.input.lastCometHash &&
                    committed.execution.header.hash_slow() == at_two.header.hash,
                "validator {i} Comet block 2"
            );
            if checkpoint == 1 {
                let first = rpc.block(1).await?;
                ensure!(
                    first.comet_hash == saved.cometHash &&
                        first.execution.header.hash_slow() == saved.elHash &&
                        full.leaves == [cut_leaf(1, saved.elHash, saved.cometHash)],
                    "validator {i} intermediate commit does not match the original cut"
                );
            }
            if checkpoint != 0 {
                let finalized = provider
                    .get_block_by_number(BlockNumberOrTag::Finalized)
                    .await?
                    .context("EL finalized block")?;
                ensure!(
                    target.hash == saved.elHash &&
                        target.comet_hash == Some(saved.cometHash) &&
                        finalized.header.number == target.height &&
                        finalized.header.hash == target.hash,
                    "validator {i} trust or EL finality at {checkpoint}"
                );
            }
            if i == RETURNING {
                trusted = target.height;
            }
        }
        Ok((statuses[0].head, providers[RETURNING].get_block_number().await?, trusted))
    }

    // Before interval mining resumes Anvil produces one block per receipt
    // and finalizes two blocks behind the tip. Only a retry finalizes the rival.
    async fn confirm_receipts(
        &self,
        local: &[LandingReceipt],
        finalized: u64,
        retried: bool,
    ) -> Result<()> {
        let p = &self.f.anvil.provider;
        let tip = p.get_block_by_number(BlockNumberOrTag::Latest).await?.context("latest L1")?;
        let rival = {
            let receipts = self.rival.counts.receipts.lock().unwrap();
            ensure!(receipts.len() == 1 && receipts[0].success, "missing rival receipt");
            receipts[0].block_number
        };
        ensure!(
            tip.header.number == finalized + 2 &&
                tip.header.number == rival + local.len() as u64 &&
                local.iter().enumerate().all(|(i, r)| r.block_number == rival + 1 + i as u64),
            "L1 tip, receipts and two-block finality disagree"
        );
        if retried {
            ensure!(
                finalized == rival && !local[0].success && local[1].success,
                "expected the rival alone to be finalized after retry"
            );
        } else {
            ensure!(finalized < rival, "rival finalized before retry");
        }
        Ok(())
    }

    async fn sample(&mut self, event: u64, outcome: u64, full: &PreparedBatch) -> Result<()> {
        let p = &self.f.anvil.provider;
        let inbox = IEtnaInbox::new(self.f.inbox, p);
        let (included, _) = self.f.checkpoint().await?;
        let block =
            p.get_block_by_number(BlockNumberOrTag::Finalized).await?.context("final L1")?;
        let pin = BlockId::hash_canonical(block.header.hash);
        let finalized = inbox.lastCheckpoint().block(pin).call().await?;
        let (prefix, early, late) = self.inputs;
        let receipts = self.account.counts.receipts.lock().unwrap().clone();
        let retried = prefix == 1 && late == 2 && receipts.len() == 2;
        let expected = match event {
            4 if retried => 1_u64,
            5 | 6 => 2,
            _ => 0,
        };
        ensure!(
            finalized.height.to::<u64>() == expected,
            "unexpected final checkpoint at event {event}"
        );
        if event == 4 {
            ensure!(
                included == 2 && u64::from(self.stopped.is_none()) == early,
                "inclusion or returning peer at event 4"
            );
            self.confirm_receipts(&receipts, block.header.number, retried).await?;
        }
        let saved = inbox.landings(U256::from(expected)).block(pin).call().await?;
        ensure!(
            saved.elHash == finalized.blockHash && saved.generation.is_zero(),
            "finalized landing differs from checkpoint"
        );
        if expected == 1 {
            ensure!(saved.parentHeight.is_zero(), "intermediate parent");
        } else if expected == 2 {
            ensure!(
                saved.elHash == full.input.lastBlockHash &&
                    saved.cometHash == full.input.lastCometHash,
                "finalized endpoint"
            );
        }
        let (head, el, trusted) = self.peers(finalized.height.to(), &saved, full).await?;
        cut(self.f, self.nodes, included).await?;
        let record = inbox.landings(U256::from(included)).call().await?;
        let parent = record.parentHeight.to::<u64>();
        if event == 7 {
            ensure!(included == 2 && finalized.height.is_zero(), "rival must be included only");
        }
        if prefix == 1 && included > 0 {
            // The first landing remains queryable after the full one advances c.
            let first = inbox.landings(U256::from(1)).call().await?;
            ensure!(
                first.generation.is_zero() &&
                    first.parentHeight.is_zero() &&
                    full.leaves == [cut_leaf(1, first.elHash, first.cometHash)],
                "intermediate checkpoint"
            );
        }
        if included == 2 {
            ensure!(
                parent == u64::from(prefix == 1) &&
                    record.elHash == full.input.lastBlockHash &&
                    record.cometHash == full.input.lastCometHash,
                "landing at 2"
            );
        }
        let online = u64::from(self.stopped.is_none());
        let reverted = receipts.iter().filter(|r| !r.success).count() as u64;
        ensure!(
            reverted == 0 || (late == 2 && reverted == 1 && matches!(event, 4..=6 | 9)),
            "unexpected local revert"
        );
        if event == 9 {
            ensure!(
                prefix == 1 &&
                    included == 1 &&
                    parent == 0 &&
                    finalized.height.is_zero() &&
                    reverted == 1 &&
                    self.account.calls() == 1 &&
                    receipts.len() == 1 &&
                    outcome == 4,
                "reverted landing must leave the rival prefix unchanged"
            );
        }
        self.rows.push([
            prefix,
            early,
            late,
            event,
            full.block_count() as u64,
            included,
            finalized.height.to(),
            parent,
            receipts.len() as u64,
            self.rival.calls(),
            head,
            online,
            el,
            trusted,
            self.account.calls(),
            outcome,
            reverted,
        ]);
        Ok(())
    }

    async fn no_submission(&self, nonce: u64) -> Result<()> {
        let p = &self.f.anvil.provider;
        let sender = self.account.sender();
        ensure!(self.account.counts.receipts.lock().unwrap().is_empty(), "local receipt");
        ensure!(
            p.get_transaction_count(sender).await? == nonce &&
                p.get_transaction_count(sender).pending().await? == nonce,
            "local nonce advanced"
        );
        Ok(())
    }

    async fn race(
        &mut self,
        observed: Arc<Observer>,
        signer: Address,
        estimate: Option<estimate::Ready>,
    ) -> Result<()> {
        let (prefix, early, late) = self.inputs;
        ensure!(estimate.is_some() == (late == 2), "estimate schedule");
        let p = &self.f.anvil.provider;
        let comet = Arc::new(HttpCometSource::new(self.nodes.cmt.url(), Duration::from_secs(10))?);
        let l1 = Arc::new(RpcLandingSource::new(p.clone(), self.f.params.clone()));
        let (ready, mut rx) = mpsc::channel(1);
        let (at_sender, mut sends) = mpsc::channel(1);
        let sender: Arc<dyn LandingSender> = if late != 0 {
            Arc::new(SenderGate { account: self.account.clone(), ready: at_sender })
        } else {
            self.account.clone()
        };
        let mut runner = Runner::new(
            BatchBuilder::new(comet.clone(), l1.clone(), 2),
            l1.clone(),
            sender,
            Arc::new(Gate { provider: observed.clone(), ready }),
            RunnerConfig {
                min_blocks: 2,
                max_wait: WAIT,
                poll_interval: POLL,
                proof_timeout: 3 * WAIT,
            },
        );
        plateau(self.f, self.nodes, 2).await?;
        let mut step = Box::pin(runner.step());
        let (full, proof, release) = tokio::select! {
            ready = rx.recv() => ready.context("native provider stopped")?,
            early = &mut step => bail!("runner returned before proof: {early:?}"),
        };
        ensure!(
            full.snapshot.checkpoint_height == 0 &&
                full.last_height() == 2 &&
                full.block_count() == 2,
            "expected the original two-block range"
        );
        verify_native(self.f, signer, &full, &proof).await?;
        set_interval_mining(p, 0).await?;
        anvil_request::<serde_json::Value>(p, "evm_setAutomine", serde_json::json!([true])).await?;
        let nonce = p.get_transaction_count(self.account.sender()).await?;
        self.sample(1, 0, &full).await?;
        let release = if late != 0 {
            release.send(()).map_err(|_| anyhow::anyhow!("proof gate closed"))?;
            let (batch, bytes, release) = tokio::select! {
                ready = sends.recv() => ready.context("sender stopped")?,
                result = &mut step => bail!("runner returned before estimate: {result:?}"),
            };
            // PreparedBatch equality includes the statement, cut leaves and full sidecar.
            ensure!(batch == full && bytes == proof, "job changed after proof");
            release
        } else {
            release
        };
        let (release, estimates) = if let Some(ready) = estimate {
            release.send(()).map_err(|_| anyhow::anyhow!("sender gate closed"))?;
            let (gas, release) = tokio::select! {
                value = tokio::time::timeout(WAIT, ready.first) =>
                    value.context("no successful gas estimate before deadline")?.context("estimate observer ended")?,
                result = &mut step => bail!("runner returned before estimate: {result:?}"),
            };
            self.no_submission(nonce).await?;
            self.sample(8, 0, &full).await?;
            (release, Some((gas, ready.retry)))
        } else {
            (release, None)
        };
        let rival = self.compete(&observed, signer, &full, &proof, BatchBuilder::new(comet, l1, 2));
        let rival = if late == 2 {
            tokio::select! {
                value = tokio::time::timeout(WAIT, rival) => value.context("rival or restart timed out with estimate held")??,
                result = &mut step => bail!("runner returned while estimate held: {result:?}"),
            }
        } else {
            rival.await?
        };
        self.no_submission(nonce).await?;
        release.send(()).map_err(|_| anyhow::anyhow!("overlap gate closed"))?;
        let result = tokio::time::timeout(WAIT, step).await.context("landing did not return")?;
        let outcome = if let Some((gas, retry_estimate)) = estimates {
            let sent =
                mined_attempt(self.f, &self.account, &full, &proof, 1, nonce, Some(gas)).await?;
            ensure!(
                sent.transaction_hash != rival.transaction_hash &&
                    sent.block_number > rival.block_number,
                "local receipt must follow rival"
            );
            if sent.success {
                ensure!(prefix == 1, "landing succeeded over a fully covered range");
                result?
            } else {
                let execution: Execution = anvil_request(
                    p,
                    "debug_traceTransaction",
                    serde_json::json!([sent.transaction_hash, {"disableStorage": true, "disableStack": true}]),
                )
                .await?;
                if prefix == 2 {
                    ensure!(execution.covered(), "unexpected failed landing: {execution:?}");
                    result?
                } else {
                    let root: CallFrame = anvil_request(
                        p,
                        "debug_traceTransaction",
                        serde_json::json!([sent.transaction_hash, {"tracer":"callTracer"}]),
                    )
                    .await?;
                    ensure!(
                        execution.exhausted(&root),
                        "no propagated gas exhaustion: {execution:?}"
                    );
                    let error = result.err().context("expected a retryable mined revert")?;
                    ensure!(
                        matches!(&error, LanderError::Transaction(msg)
                            if msg == "it reverted in its block") &&
                            error.is_retryable(),
                        "unexpected mined revert: {error:?}"
                    );
                    self.sample(9, 4, &full).await?;
                    let (outcome, limit) = retry_current(
                        &mut runner,
                        &mut rx,
                        &mut sends,
                        &full,
                        &proof,
                        retry_estimate,
                    )
                    .await?;
                    let retry = mined_attempt(
                        self.f,
                        &self.account,
                        &full,
                        &proof,
                        2,
                        nonce + 1,
                        Some(limit),
                    )
                    .await?;
                    ensure!(
                        retry.success &&
                            retry.transaction_hash != sent.transaction_hash &&
                            retry.block_number > sent.block_number,
                        "retry must succeed after mined revert"
                    );
                    outcome
                }
            }
        } else if prefix == 2 && late == 1 {
            let error = result.expect_err("expected AlreadySettled during estimation");
            ensure!(
                matches!(&error, LanderError::Transaction(msg)
                    if msg == "a pending landing already covers the batch") &&
                    error.is_retryable(),
                "unexpected estimate error: {error:?}"
            );
            ensure!(self.account.calls() == 1, "expected one estimate");
            self.no_submission(nonce).await?;
            self.sample(7, 3, &full).await?;
            // Retry the same Runner with its retained job, before advancing L1.
            tokio::select! {
                result = runner.step() => result?,
                _ = rx.recv() => bail!("retry requested a proof"),
                _ = sends.recv() => bail!("retry attempted another send"),
            }
        } else {
            result?
        };
        let code = match (prefix, outcome) {
            (1, StepOutcome::Settled) => {
                if late != 2 {
                    ensure!(self.account.calls() == 1, "expected one send");
                    self.account.check(self.f, &full, &proof).await?;
                }
                1
            }
            (2, StepOutcome::Rebuild) => {
                if late != 2 {
                    ensure!(self.account.calls() == late, "unexpected send count");
                    self.no_submission(nonce).await?;
                }
                2
            }
            (_, outcome) => bail!("unexpected runner outcome {outcome:?} at {prefix}"),
        };
        ensure!(
            observed.jobs.lock().unwrap().len() == if prefix == 1 { 2 } else { 1 } &&
                rx.is_empty() &&
                sends.is_empty(),
            "unexpected proof or send request"
        );
        self.sample(4, code, &full).await?;
        mine_l1_blocks(p, 3).await?;
        set_interval_mining(p, 1).await?;
        self.sample(5, 0, &full).await?;
        if early == 0 {
            self.restart().await?;
            self.sample(6, 0, &full).await?;
        }
        Ok(())
    }

    async fn compete(
        &mut self,
        observed: &Observer,
        signer: Address,
        full: &PreparedBatch,
        proof: &Bytes,
        builder: BatchBuilder,
    ) -> Result<LandingReceipt> {
        let (prefix, early, _) = self.inputs;
        self.nodes.stop_node(RETURNING).await;
        self.stopped = Some(self.signed()?);
        ensure!(self.account.sender() != self.rival.sender(), "same account");
        let (batch, reply) = if prefix == 1 {
            let batch =
                builder.prepare(full.snapshot.clone(), 2, 1).await?.context("prefix batch")?;
            ensure!(
                batch.snapshot == full.snapshot &&
                    batch.last_height() == 1 &&
                    full.leaves ==
                        [cut_leaf(1, batch.input.lastBlockHash, batch.input.lastCometHash)],
                "rival outside original range"
            );
            let reply = observed.prove(&batch).await?;
            verify_native(self.f, signer, &batch, &reply).await?;
            (batch, reply)
        } else {
            (full.clone(), proof.clone())
        };
        let nonce = self.f.anvil.provider.get_transaction_count(self.rival.sender()).await?;
        self.rival.land(&batch, &reply).await?;
        let receipt = mined_attempt(self.f, &self.rival, &batch, &reply, 1, nonce, None).await?;
        ensure!(receipt.success, "rival landing reverted");
        self.sample(2, 0, full).await?;
        if early == 1 {
            self.restart().await?;
            self.sample(3, 0, full).await?;
        }
        Ok(receipt)
    }
}

async fn replay<const MARGIN: bool>(
    inputs: Inputs,
    f: &ContractFixture,
    nodes: &mut ContractConsensus,
) -> Result<Vec<Sample>> {
    ensure!(
        (1..=2).contains(&inputs.0) && inputs.1 <= 1 && inputs.2 <= 2,
        "invalid trust schedule"
    );
    with_worker(f, nodes, 2, None, async |f, nodes, signer, observed, _worker, _host| {
        let refused = inputs.0 == 2 && inputs.2 == 1;
        let (account, gate) = if inputs.2 == 2 || refused {
            let (provider, ready) = estimate::hold(&f.anvil.provider, MARGIN);
            let mut config = TxManagerConfig::default();
            if !refused {
                config.network_timeout = 2 * WAIT;
            }
            (Account::through(&provider, false, config).await?, Some(ready))
        } else {
            (Account::new(f, false).await?, None)
        };
        let mut trace = Overlap {
            f,
            nodes,
            inputs,
            stopped: None,
            rows: vec![],
            account: Arc::new(account),
            rival: Account::new(f, true).await?,
        };
        if refused {
            // The rival has already mined the full range when this estimate starts.
            let mut ready = gate.context("missing estimate observer")?;
            tokio::select! {
                result = trace.race(observed, signer, None) => result?,
                _ = &mut ready.first => bail!("unexpected estimate on a covered batch"),
            }
            ready.check_covered()?;
        } else {
            trace.race(observed, signer, gate).await?;
        }
        Ok(trace.rows)
    })
    .await
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[ignore]
async fn native() -> Result<()> {
    exercise(&[(1, 0, 0), (2, 1, 0), (1, 1, 1), (2, 0, 1), (1, 1, 2), (2, 0, 2)], replay::<false>)
        .await
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[ignore]
async fn driven() -> Result<()> {
    let inputs: Vec<_> = serde_json::from_str(&env::var("ETNA_TRUST_INPUTS")?)?;
    ensure!(!inputs.is_empty(), "missing trust schedule");
    exercise(&inputs, replay::<false>).await
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[ignore]
async fn margin() -> Result<()> {
    exercise(&[(1, 0, 2), (1, 1, 2)], replay::<true>).await
}
