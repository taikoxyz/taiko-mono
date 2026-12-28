//! A competing account lands a prefix while Runner holds a fixed publication for proving.
#[path = "support/payload.rs"]
mod payload;
mod support;

use alloy_consensus::Transaction;
use alloy_primitives::{Address, B256, Bytes, U256};
use alloy_provider::Provider;
use anyhow::{Context, Result, bail, ensure};
use async_trait::async_trait;
use lander::{
    PreparedBatch, ProofError, ProofProvider,
    batch::BatchBuilder,
    l1::{LandingSource, RpcLandingSource},
    runner::{Runner, RunnerConfig, StepOutcome},
    statement::cut_leaf,
    tx::{LandingReceipt, LandingSender, TxManagerConfig, TxSender, land_calldata},
};
use proptest::{
    prelude::RngCore,
    test_runner::{RngAlgorithm, TestRng},
};
use std::{
    sync::{
        Arc, Mutex, OnceLock,
        atomic::{AtomicU64, Ordering::SeqCst},
    },
    time::Duration,
};
use support::{
    ContractFixture,
    contracts::{IEtnaInbox, land, land_as, receipt},
    fixtures::FixtureChain,
};
use test_harness::{dev_signer, mine_l1_blocks, staker};
use tokio::sync::oneshot;

type Request = (PreparedBatch, oneshot::Sender<()>);

struct Observer {
    tx: TxSender,
    request: Mutex<Option<oneshot::Sender<Request>>>,
    original: OnceLock<PreparedBatch>,
    proved: AtomicU64,
    sends: AtomicU64,
    mined: OnceLock<LandingReceipt>,
}

#[async_trait]
impl ProofProvider for Observer {
    async fn prove(&self, batch: &PreparedBatch) -> Result<Bytes, ProofError> {
        self.proved.fetch_add(1, SeqCst);
        let (release, wait) = oneshot::channel();
        let request = self.request.lock().unwrap().take().expect("one proof request");
        request.send((batch.clone(), release)).expect("waiting for the publication");
        wait.await.expect("rival landing finished");
        Ok(Bytes::from_static(&[0]))
    }
}

#[async_trait]
impl LandingSender for Observer {
    fn sender(&self) -> Address {
        self.tx.sender()
    }

    async fn land(&self, batch: &PreparedBatch, proof: &Bytes) -> lander::Result<LandingReceipt> {
        self.sends.fetch_add(1, SeqCst);
        assert!(self.original.get() == Some(batch), "publication changed after proving");
        assert_eq!(proof.as_ref(), &[0]);
        let mined = self.tx.land(batch, proof).await?;
        self.mined.set(mined).expect("one landing");
        Ok(mined)
    }
}

async fn inspect(
    chain: &FixtureChain,
    l1: &RpcLandingSource,
    batch: &PreparedBatch,
    last: u64,
) -> Result<(u64, u64)> {
    let input = &batch.input;
    ensure!(input.parentHeight == 100 && batch.last_height() == last, "wrong range");
    let sidecar = &batch.blobs.sidecar;
    ensure!(
        sidecar.versioned_hashes().eq(batch.blobs.versioned_hashes.iter().copied()),
        "sidecar hashes"
    );
    let raw = payload::payload_in(&sidecar.blobs);
    ensure!(raw.len() == batch.blobs.payload_bytes, "payload size");
    let blocks = payload::published(&raw);
    ensure!(blocks.len() as u64 == last - 100, "incomplete publication");
    let mut txs = 0;
    let mut parent = chain.headers[100].hash_slow();
    let mut cuts = Vec::new();
    for (block, source) in blocks.iter().zip(&chain.blocks[100..]) {
        ensure!(block == &source.execution && block.transactions.len() == 2, "block contents");
        ensure!(block.header.parent_hash == parent, "parent link");
        txs += block.transactions.len() as u64;
        parent = block.header.hash_slow();
        if block.header.number != last {
            cuts.push(cut_leaf(block.header.number, parent, source.comet_hash));
        }
    }
    ensure!(cuts == batch.leaves && parent == input.lastBlockHash, "cuts or tip");
    ensure!(input.lastCometHash == chain.blocks[last as usize - 1].comet_hash, "Comet tip");
    let header = &chain.headers[last as usize];
    ensure!(input.lastStateRoot == header.state_root, "state root");
    let anchor = abci::rules::decode_extra_data_prefix(&header.extra_data)?.anchor;
    let reference = input.l1ReferenceBlockNumber.to::<u64>();
    ensure!(anchor <= reference && reference <= l1.finalized_number().await?, "reference");
    l1.validate_reference(&batch.snapshot, reference, batch.reference_hash).await?;
    Ok((blocks.len() as u64, txs))
}

async fn included(f: &ContractFixture, hash: B256, batch: &PreparedBatch) -> Result<()> {
    let p = &f.anvil.provider;
    ensure!(receipt(p, hash).await?.status(), "landing reverted");
    let tx = p.get_transaction_by_hash(hash).await?.context("missing transaction")?;
    ensure!(tx.inner.to() == Some(f.inbox), "wrong Inbox");
    ensure!(
        tx.inner.input().as_ref() == land_calldata(batch, &Bytes::from_static(&[0])),
        "calldata"
    );
    ensure!(
        tx.inner.blob_versioned_hashes() == Some(batch.blobs.versioned_hashes.as_slice()),
        "blob order"
    );
    Ok(())
}

async fn parent_of(f: &ContractFixture, chain: &FixtureChain, h: u64) -> Result<u64> {
    let inbox = IEtnaInbox::new(f.inbox, &f.anvil.provider);
    let record = inbox.landings(U256::from(h)).call().await?;
    let block = &chain.blocks[h as usize - 1];
    ensure!(
        record.generation == 0 &&
            record.elHash == block.execution.header.hash_slow() &&
            record.cometHash == block.comet_hash,
        "landing identity at {h}"
    );
    Ok(record.parentHeight.to())
}

type Observation = [u64; 14];

async fn overlap(f: &ContractFixture, c: u64) -> Result<[Observation; 3]> {
    let p = &f.anvil.provider;
    let mut chain = FixtureChain::new(f)?;
    chain.extend(f, 100).await?;
    let initial = chain.prepare(f, 100).await?;
    f.expect_statement(initial.statement_hash).await?;
    ensure!(land(p, &initial).await?.status(), "initial landing");
    let (start, hash) = f.checkpoint().await?;
    ensure!(start == 100 && hash == initial.input.lastBlockHash, "initial checkpoint");

    mine_l1_blocks(p, 3).await?;
    chain.extend(f, 110).await?;
    let mut rng = TestRng::deterministic_rng(RngAlgorithm::ChaCha);
    for block in &mut chain.blocks[100..] {
        for size in [40, 17_000] {
            let mut bytes = vec![0; size];
            rng.fill_bytes(&mut bytes);
            block.execution.transactions.push(bytes.into());
        }
    }
    let chain = Arc::new(chain);
    let l1 = Arc::new(RpcLandingSource::new(p.clone(), f.params.clone()));
    let config =
        TxManagerConfig { receipt_query_interval: Duration::from_millis(50), ..Default::default() };
    let tx = TxSender::new(p.clone(), dev_signer().into(), config, p.get_chain_id().await?).await?;
    let (request, received) = oneshot::channel();
    let observer = Arc::new(Observer {
        tx,
        request: Mutex::new(Some(request)),
        original: OnceLock::new(),
        proved: AtomicU64::new(0),
        sends: AtomicU64::new(0),
        mined: OnceLock::new(),
    });
    let mut runner = Runner::new(
        BatchBuilder::new(chain.clone(), l1.clone(), 10),
        l1.clone(),
        observer.clone(),
        observer.clone(),
        RunnerConfig {
            min_blocks: 1,
            max_wait: Duration::ZERO,
            poll_interval: Duration::from_millis(50),
            proof_timeout: Duration::from_secs(180),
        },
    );
    let step = runner.step();
    tokio::pin!(step);
    let (batch, release) = tokio::select! {
        result = &mut step => bail!("runner finished before proving: {result:?}"),
        publication = received => publication?,
    };
    let (blocks, txs) = inspect(&chain, &l1, &batch, 110).await?;
    ensure!(batch.blobs.sidecar.blobs.len() == 2, "expected a two-blob publication");
    let original = observer.original.get_or_init(|| batch);
    // All three observations describe the original job. Only the runner's
    // calls count towards sends, independently of the competing account.
    let row = |stage: u64, checkpoint: u64, parent: u64, outcome: u64| {
        [
            c,
            stage,
            start,
            original.input.parentHeight.to(),
            original.last_height(),
            blocks,
            txs,
            original.blobs.sidecar.blobs.len() as u64,
            original.leaves.len() as u64,
            checkpoint,
            observer.proved.load(SeqCst),
            observer.sends.load(SeqCst),
            outcome,
            parent,
        ]
    };
    let (before, before_hash) = f.checkpoint().await?;
    ensure!(before == start && before_hash == hash, "checkpoint at proof request");
    let proving = row(1, before, parent_of(f, &chain, before).await?, 0);
    let rival = chain.prepare(f, c).await?;
    inspect(&chain, &l1, &rival, c).await?;
    f.expect_statement(rival.statement_hash).await?;
    let mined = land_as(p, staker(1), &rival).await?;
    included(f, mined.transaction_hash, &rival).await?;
    let (after, hash) = f.checkpoint().await?;
    ensure!(after == c && hash == rival.input.lastBlockHash, "rival checkpoint");
    let competing = row(2, after, parent_of(f, &chain, after).await?, 0);
    f.expect_statement(original.statement_hash).await?;
    release.send(()).map_err(|_| anyhow::anyhow!("proof request dropped"))?;
    let outcome = step.await?;
    let sends = observer.sends.load(SeqCst);
    ensure!(observer.proved.load(SeqCst) == 1, "unexpected proof count");
    let result = match outcome {
        StepOutcome::Rebuild if c == 110 && sends == 0 => 2,
        StepOutcome::Settled if c < 110 && sends == 1 => {
            let receipt = observer.mined.get().context("missing sender receipt")?;
            ensure!(receipt.success, "runner transaction reverted");
            included(f, receipt.transaction_hash, original).await?;
            3
        }
        _ => bail!("unexpected outcome {outcome:?} at {c}, sends {sends}"),
    };
    let (end, hash) = f.checkpoint().await?;
    ensure!(end == 110 && hash == original.input.lastBlockHash, "final checkpoint");
    ensure!(
        parent_of(f, &chain, 100).await? == 0 && parent_of(f, &chain, c).await? == 100,
        "prefix"
    );
    let parent = parent_of(f, &chain, end).await?;
    ensure!(parent == if c == end { 100 } else { c }, "final landing parent");
    Ok([proving, competing, row(3, end, parent, result)])
}

#[tokio::test]
#[ignore = "disposable Anvil with an Inbox and a statement-bound mock verifier"]
async fn native_overlap() -> Result<()> {
    replay(&[101, 105, 109, 110]).await
}

#[tokio::test]
#[ignore = "requires ETNA_OVERLAP and disposable Anvil"]
async fn driven_overlap() -> Result<()> {
    let cases: Vec<u64> = serde_json::from_str(&std::env::var("ETNA_OVERLAP")?)?;
    replay(&cases).await
}

async fn replay(cases: &[u64]) -> Result<()> {
    // With one test thread libtest leaves the test name on the current line.
    println!("\nETNA-WORKSPACE {}", env!("CARGO_MANIFEST_DIR"));
    for &c in cases {
        ensure!((101..=110).contains(&c), "invalid competing height");
        let fixture = ContractFixture::deploy().await?;
        let result = overlap(&fixture, c).await;
        let cleanup = fixture.anvil.stop().await;
        let rows = result?;
        cleanup?;
        println!("ETNA {}", serde_json::to_string(&rows)?);
    }
    Ok(())
}
