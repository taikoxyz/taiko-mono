//! Apply the store fixture's five payload and FCU streams to isolated execution
//! clients. Heights 1..6 come from a fresh G0 chain with the same depth limit.
#[path = "support/formal_commit.rs"]
mod commit;
mod support;

use abci::{Engine, ExecutionBlock, PayloadVerdict, l1::verify_anchor_witness, rules};
use alloy_eips::BlockNumberOrTag;
use alloy_primitives::{B256, keccak256};
use alloy_provider::Provider;
use anyhow::{Context, Result, ensure};
use lander::{
    batch::BatchBuilder,
    comet::{CometSource, HttpCometSource},
    l1::{LandingSource, RpcLandingSource},
};
use std::{sync::Arc, time::Duration};
use support::{ContractFixture, contracts::land};
use test_harness::{ContractConsensus, StandaloneReth, set_interval_mining, wait_until};

type Case = [u64; 5];
type Row = [u64; 20];
const STREAMS: [[u64; 4]; 5] =
    [[0, 0, 1, 0], [1, 0, 1, 0], [1, 1, 1, 0], [1, 1, 0, 0], [0, 0, 1, 1]];

fn schedules() -> Vec<Case> {
    STREAMS
        .into_iter()
        .flat_map(|[accepted, live, replay, missing]| {
            [0, 1, 3].map(|restart| [accepted, live, replay, missing, restart])
        })
        .collect()
}

async fn incarnation(node: &StandaloneReth) -> Result<(String, String)> {
    let output = tokio::time::timeout(
        Duration::from_secs(10),
        tokio::process::Command::new("docker")
            .args([
                "inspect",
                "--type",
                "container",
                "--format",
                "{{.Id}} {{.State.StartedAt}}",
                node.docker_container(),
            ])
            .kill_on_drop(true)
            .output(),
    )
    .await
    .context("target container inspection timed out")??;
    ensure!(output.status.success(), "target container inspection failed");
    let info = String::from_utf8(output.stdout)?;
    let (id, started) = info.trim().split_once(' ').context("missing target start time")?;
    ensure!(!id.is_empty() && !started.is_empty(), "incomplete target identity");
    Ok((id.to_owned(), started.to_owned()))
}

struct Chain {
    hashes: Vec<B256>,
    blocks: Vec<ExecutionBlock>,
}

async fn collect(f: &ContractFixture, nodes: &ContractConsensus) -> Result<Chain> {
    let cmt = &nodes.cmt;
    let comet = Arc::new(HttpCometSource::new(cmt.url(), Duration::from_secs(10))?);
    let l1 = Arc::new(RpcLandingSource::new(f.anvil.provider.clone(), f.params.clone()));
    let builder = BatchBuilder::new(comet.clone(), l1.clone(), 1);
    let genesis = f.parent_header.hash_slow();
    ensure!(f.checkpoint().await? == (0, genesis), "initial checkpoint");
    nodes.wait_for_height(4).await?;
    for end in 1..=2 {
        let snapshot = l1.snapshot().await?;
        let tip = builder.tip(&snapshot).await?;
        ensure!(snapshot.checkpoint_height + 1 == end && tip == end + 3, "depth before {end}");
        let batch = builder.prepare(snapshot, tip, 1).await?.context("single block")?;
        ensure!(batch.last_height() == end, "wrong batch end");
        f.expect_statement(batch.statement_hash).await?;
        let receipt = land(&f.anvil.provider, &batch).await?;
        ensure!(
            receipt.status() && f.checkpoint().await? == (end, batch.input.lastBlockHash),
            "landing {end}"
        );
        nodes.wait_for_height(end + 4).await?;
    }
    wait_until("source execution", Duration::from_secs(30), Duration::from_millis(100), || async {
        nodes.check_apps()?;
        Ok((f.l2.provider.get_block_number().await? == 6).then_some(()))
    })
    .await?;

    let mut chain = Chain { hashes: vec![genesis], blocks: Vec::new() };
    for h in 1..=6 {
        let signing = cmt.signing_set(h).await?;
        ensure!(signing == f.fallback_keys.validator_set(), "signing set at {h}");
        commit::check_commit(h, &signing, cmt.commit_signers(h).await?)?;
        let signed = cmt.call("commit", &[("height", h.to_string())]).await?;
        let id: B256 = signed["signed_header"]["commit"]["block_id"]["hash"]
            .as_str()
            .context("signed block ID")?
            .parse()?;
        let decided = comet.block(h).await?;
        let envelope = cmt.envelope(h).await?;
        let block = envelope.block;
        let hash = block.header.hash_slow();
        ensure!(id == decided.comet_hash && block == decided.execution, "signed block at {h}");
        // H1..5 have a successor-confirmed commit. At the tip we can
        // check only the commit seen locally by the source node.
        if h < 6 {
            ensure!(
                signed["canonical"] == true && cmt.header_app_hash(h + 1).await? == hash,
                "successor at {h}"
            );
        }
        let el = f.l2.provider.get_block_by_number(h.into()).await?.context("source block")?;
        ensure!(
            block.header.number == h &&
                chain.hashes.last() == Some(&block.header.parent_hash) &&
                el.header.hash == hash &&
                el.header.inner == block.header &&
                el.transactions.hashes().eq(block.transactions.iter().map(keccak256)),
            "source EL at {h}"
        );
        let extra = rules::decode_extra_data(&block.header.extra_data)?;
        ensure!(extra.generation == 0, "generation at {h}");
        if h > 4 {
            let anchor = verify_anchor_witness(&envelope.anchor.context("new anchor")?, f.inbox)?;
            ensure!(
                extra.anchor == anchor.number &&
                    anchor.inbox.recovery_generation == 0 &&
                    anchor.inbox.last_checkpoint_height == h - 4 &&
                    anchor.inbox.last_checkpoint_hash == chain.hashes[(h - 4) as usize],
                "anchor at {h}"
            );
        }
        chain.hashes.push(hash);
        chain.blocks.push(block);
    }
    Ok(chain)
}

async fn source() -> Result<Chain> {
    let f = ContractFixture::deploy_config(4, 4).await?;
    let result: Result<_> = async {
        set_interval_mining(&f.anvil.provider, 1).await?;
        let nodes = f.start_consensus().await?;
        let result = collect(&f, &nodes).await;
        let stopped = nodes.stop().await;
        let chain = result?;
        stopped?;
        Ok(chain)
    }
    .await;
    let l2 = f.l2.stop().await;
    let anvil = f.anvil.stop().await;
    let chain = result?;
    l2?;
    anvil?;
    Ok(chain)
}

impl Chain {
    async fn submit_payload(&self, engine: &impl Engine, h: u64) -> Result<u64> {
        let block = &self.blocks[(h - 1) as usize];
        ensure!(engine.new_payload(block).await? == PayloadVerdict::Valid, "payload {h}");
        Ok(block.header.number)
    }

    async fn forkchoice(&self, engine: &impl Engine, [h, safe, settled]: [u64; 3]) -> Result<()> {
        let block = &self.blocks[(h - 1) as usize];
        let head = self.hashes[h as usize];
        // Safe zero is the unknown hash. Finalized height zero names genesis.
        let safe = if safe == 0 { B256::ZERO } else { self.hashes[safe as usize] };
        let finalized = self.hashes[settled as usize];
        ensure!(
            engine.forkchoice(head, safe, finalized).await? == PayloadVerdict::Valid,
            "forkchoice {h}"
        );
        ensure!(
            engine.header_by_number(h).await?.as_ref() == Some(&block.header),
            "canonical EL at {h}"
        );
        Ok(())
    }

    async fn tags(&self, node: &StandaloneReth) -> Result<[u64; 3]> {
        use BlockNumberOrTag::{Finalized, Latest, Safe};
        let mut tags = [0; 3];
        for (height, tag) in tags.iter_mut().zip([Latest, Safe, Finalized]) {
            let lookup = || format!("missing or unreadable EL tag {tag:?}");
            let block = node
                .provider
                .get_block_by_number(tag)
                .await
                .with_context(lookup)?
                .with_context(lookup)?;
            let header = block.header;
            let canonical = node
                .provider
                .get_block_by_number(header.number.into())
                .await?
                .context("canonical EL block")?;
            ensure!(
                self.hashes.get(header.number as usize) == Some(&header.hash) &&
                    canonical.header.hash == header.hash &&
                    header.inner.hash_slow() == header.hash,
                "noncanonical tag {tag:?} at {}",
                header.number
            );
            *height = header.number;
        }
        Ok(tags)
    }

    async fn held(&self, engine: &impl Engine) -> Result<u64> {
        let mut mask = 0;
        for (h, bit) in [(4, 1), (5, 2)] {
            if let Some(header) = engine.header_by_number(h).await? {
                let hash = header.hash_slow();
                ensure!(
                    header.number == h && hash == self.hashes[h as usize],
                    "restored header at {h}"
                );
                if engine.historical_state_available(hash).await? {
                    mask |= bit;
                }
            }
        }
        Ok(mask)
    }

    async fn replay(
        &self,
        node: &StandaloneReth,
        [accepted, live, replay, missing, restart]: Case,
    ) -> Result<Vec<Row>> {
        let mut engine = node.engine()?;
        let start = engine.latest_header().await?.context("target genesis")?;
        ensure!(start.number == 0 && start.hash_slow() == self.hashes[0], "wrong target genesis");
        for h in 1..=4 {
            self.submit_payload(&engine, h).await?;
            self.forkchoice(&engine, [h, h, 0]).await?;
        }
        let mut rows = Vec::new();
        for step in 0..=3 {
            // Observe recovery before any payload rebuild can touch forkchoice.
            let ([restored_head, restored_safe, restored_final], held) =
                if restart != 0 && step == restart {
                    let (id, started) = incarnation(node).await?;
                    node.restart().await?;
                    let (same, now) = incarnation(node).await?;
                    ensure!(id == same && started != now, "target did not restart in place");
                    engine = node.engine()?;
                    (self.tags(node).await?, self.held(&engine).await?)
                } else {
                    ([0; 3], 0)
                };
            // ProcessProposal can execute H5 before a cut prevents FinalizeBlock.
            // Cold replay then resubmits H5 even if its payload was already seen.
            let payload = match step {
                0 if accepted == 1 => self.submit_payload(&engine, 5).await?,
                2 if replay == 1 => self.submit_payload(&engine, 5).await?,
                3 => self.submit_payload(&engine, 6).await?,
                _ => 0,
            };
            let [prehead, presafe, prefinal] = self
                .tags(node)
                .await
                .with_context(|| format!("before explicit FCU at step {step}"))?;
            let request = match step {
                0 if live == 1 => [5, 5, 1],
                2 if replay == 1 => [5, if missing == 1 { 0 } else { 5 }, 1],
                3 => [6, 6, 2],
                _ => [0; 3],
            };
            if request[0] != 0 {
                self.forkchoice(&engine, request).await?;
            }
            let [latest, safe, finalized] =
                self.tags(node).await.with_context(|| format!("end of step {step}"))?;
            let [head, requested_safe, settled] = request;
            rows.push([
                accepted,
                live,
                replay,
                missing,
                restart,
                step,
                restored_head,
                restored_safe,
                restored_final,
                held,
                payload,
                prehead,
                presafe,
                prefinal,
                head,
                requested_safe,
                settled,
                latest,
                safe,
                finalized,
            ]);
        }
        Ok(rows)
    }
}

async fn run(cases: &[Case]) -> Result<()> {
    println!("\nETNA-WORKSPACE {}", env!("CARGO_MANIFEST_DIR"));
    let valid = schedules();
    ensure!(!cases.is_empty() && cases.iter().all(|case| valid.contains(case)), "invalid schedule");
    let chain = source().await?;
    for &case in cases {
        let node = StandaloneReth::start().await?;
        let result = chain.replay(&node, case).await;
        let stopped = node.stop().await;
        let rows = result.with_context(|| format!("stream {case:?}"))?;
        stopped?;
        println!("ETNA {}", serde_json::to_string(&rows)?);
    }
    Ok(())
}

#[tokio::test(flavor = "multi_thread")]
#[ignore = "requires disposable consensus, Anvil and fresh Reth"]
async fn native() -> Result<()> {
    run(&schedules()).await
}

#[tokio::test(flavor = "multi_thread")]
#[ignore = "requires ETNA_ENGINE_INPUTS, disposable consensus, Anvil and fresh Reth"]
async fn driven() -> Result<()> {
    let cases: Vec<Case> = serde_json::from_str(&std::env::var("ETNA_ENGINE_INPUTS")?)?;
    run(&cases).await
}
