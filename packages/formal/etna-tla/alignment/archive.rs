//! Rebuild the settled EL on an isolated Reth after stopping the producing network.
#[path = "formal/collect.rs"]
mod collect;
#[path = "formal/included.rs"]
mod mined;
#[path = "support/payload.rs"]
mod payload;
mod support;

use abci::{Engine, PayloadVerdict};
use alloy_eips::eip4844::{BlobTransactionSidecar, env_settings::EnvKzgSettings};
use alloy_primitives::{Address, B256, U256};
use alloy_provider::Provider;
use anyhow::{Context, Result, ensure};
use mined::included;
use test_harness::StandaloneReth;

// Keep the public fields of the mined call and finalized records alongside
// the retained sidecar and versioned hashes. The producing network stops here.
struct Archive {
    parent: u64,
    start: u64,
    end: u64,
    parent_hash: B256,
    hash: B256,
    root: B256,
    sidecar: BlobTransactionSidecar,
    versions: Vec<B256>,
}

const RECIPIENT: Address = Address::repeat_byte(0x91);
type Row = [u64; 10];

async fn reconstruct(
    engine: &impl Engine,
    c: u64,
    finalized: u64,
    initial: u64,
    landings: Vec<Archive>,
    mut at_head: impl AsyncFnMut(u64) -> Result<()>,
) -> Result<Vec<Row>> {
    let mut rows = Vec::new();
    let mut calls = 0;
    ensure!(engine.latest_header().await?.context("EL head")?.number == initial, "initial height");
    for entry in landings {
        let Archive { parent, start, end, parent_hash, hash, root, sidecar, versions } = entry;
        ensure!(end <= finalized, "landing above final checkpoint");
        let before = engine.latest_header().await?.context("landing parent")?;
        ensure!(start <= parent && parent == before.number && parent < end, "landing order");
        let base = engine.header_by_number(start).await?.context("publication parent")?;
        ensure!(base.hash_slow() == parent_hash, "publication parent hash");
        sidecar.validate(&versions, EnvKzgSettings::Default.get())?;
        let blocks = payload::published(&payload::payload_in(&sidecar.blobs));
        let count = blocks.len() as u64;
        ensure!(count == end - start, "full publication");
        let mut previous = parent_hash;
        for (height, block) in (start + 1..=end).zip(blocks) {
            let header = &block.header;
            ensure!(header.number == height && header.parent_hash == previous, "link at {height}");
            previous = header.hash_slow();
            if height > parent {
                calls += 1;
                ensure!(
                    engine.new_payload(&block).await? == PayloadVerdict::Valid,
                    "import at {height}"
                );
                ensure!(
                    engine.forkchoice(previous, previous, B256::ZERO).await? ==
                        PayloadVerdict::Valid,
                    "forkchoice at {height}"
                );
            }
            // Re-read every prefix header too. A repeated height must agree with the
            // canonical block imported from the earlier landing, including at c.
            let stored = engine.header_by_number(height).await?.context("canonical block")?;
            ensure!(stored == *header, "canonical header at {height}");
            let tip = engine.latest_header().await?.context("EL head")?;
            at_head(tip.number).await?;
            rows.push([
                c,
                rows.len() as u64 + 1,
                start,
                parent,
                end,
                count,
                stored.number,
                calls,
                tip.number,
                finalized,
            ]);
        }
        let at = engine.latest_header().await?.context("settled tip")?;
        ensure!(
            at.number == end && at.hash_slow() == hash && at.state_root == root,
            "tip at {end}"
        );
    }
    Ok(rows)
}

async fn replay(cases: &[u64]) -> Result<()> {
    println!("\nETNA-WORKSPACE {}", env!("CARGO_MANIFEST_DIR"));
    for &c in cases {
        let (finalized, landings, _) = collect::collect(c, None).await?;
        let fresh = StandaloneReth::start().await?;
        let result: Result<_> = async {
            let before = fresh.provider.get_balance(RECIPIENT).await?;
            let rows =
                reconstruct(&fresh.engine()?, c, finalized, 0, landings, async |_| Ok(())).await?;
            ensure!(
                fresh.provider.get_balance(RECIPIENT).await? == before + U256::from(123),
                "reconstructed transfer"
            );
            Ok(rows)
        }
        .await;
        let cleanup = fresh.stop().await;
        let rows = result?;
        cleanup?;
        println!("ETNA {}", serde_json::to_string(&rows)?);
    }
    Ok(())
}

#[tokio::test(flavor = "multi_thread")]
#[ignore = "requires disposable consensus, Anvil and fresh Reth"]
async fn native_archive() -> Result<()> {
    replay(&[3, 2]).await
}

#[tokio::test(flavor = "multi_thread")]
#[ignore = "requires ETNA_OVERLAP and disposable consensus, Anvil and fresh Reth"]
async fn driven_archive() -> Result<()> {
    let cases: Vec<u64> = serde_json::from_str(&std::env::var("ETNA_OVERLAP")?)?;
    replay(&cases).await
}
