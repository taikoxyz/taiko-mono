//! Recover finalized publications from the separate HTTP archive in remote_archive.py.
use super::*;
use alloy_primitives::hex;
use std::{fs, path::Path};
use test_harness::{BlobDataError, BlobDataSource};

type Sample = [u64; 16];

// The fixture's three small transactions have one blob each. included() has
// already compared each transaction's actual versioned hashes in order.
// Only the landing metadata and hashes survive in the replay input.
fn publish(dir: &Path, entries: &mut [Archive], gap: u64) -> Result<()> {
    fs::create_dir(dir)?;
    let mut versions = Vec::new();
    for (i, entry) in entries.iter_mut().enumerate() {
        let sidecar = std::mem::take(&mut entry.sidecar);
        ensure!(entry.versions.len() == 1 && sidecar.blobs.len() == 1, "one blob per landing");
        let version = entry.versions[0].to_string();
        let body = serde_json::json!({
            "versioned_hash": version,
            "commitment": hex::encode_prefixed(sidecar.commitments[0].as_slice()),
            "proof": hex::encode_prefixed(sidecar.proofs[0].as_slice()),
            "data": hex::encode_prefixed(sidecar.blobs[0].as_slice()),
        });
        let path = if i as u64 + 1 == gap { dir.join("held") } else { dir.join(&version) };
        fs::write(path, serde_json::to_vec(&body)?)?;
        versions.push(version);
    }
    fs::write(dir.join("versions.json"), serde_json::to_vec(&versions)?)?;
    Ok(())
}

async fn replay(
    el: &StandaloneReth,
    rival: u64,
    gap: u64,
    finalized: u64,
    entries: Vec<Archive>,
    dir: &Path,
    source: BlobDataSource,
) -> Result<Vec<Sample>> {
    let engine = el.engine()?;
    let mut rows = Vec::new();
    let mut requests = 0;
    let mut calls = 0;
    let primer = dir.join(entries[0].versions[0].to_string());
    for (i, mut entry) in entries.into_iter().enumerate() {
        let part = i as u64 + 1;
        let before = engine.latest_header().await?.context("pre-fetch head")?;
        ensure!(before.number == entry.parent, "landing parent");
        let path = dir.join(entry.versions[0].to_string());
        let mut stale = false;
        loop {
            // Blob-server only. The timestamp parameter is used by beacon retrieval.
            let fetched = source.get_blobs(0, &entry.versions).await;
            requests += 1;
            let (status, accepted) = match &fetched {
                Ok(_) => (200, 1),
                Err(BlobDataError::HttpStatus { status: 404 }) => (404, 0),
                Err(BlobDataError::Parse(reason))
                    if stale && reason == "blob hash mismatch from blob server" =>
                {
                    (200, 0)
                }
                Err(err) => anyhow::bail!("archive request {requests}: {err}"),
            };
            let head = engine.latest_header().await?.context("post-fetch head")?;
            ensure!(head == before, "EL moved before recovery");
            rows.push([
                rival,
                gap,
                rows.len() as u64 + 1,
                part,
                requests,
                status,
                entry.start,
                entry.parent,
                entry.end,
                0,
                0,
                calls,
                head.number,
                finalized,
                el.provider.get_balance(RECIPIENT).await?.to::<u64>(),
                accepted,
            ]);
            if accepted == 0 {
                ensure!(part == gap && requests <= part + 1, "unexpected archive retry");
                // Return the first publication on the intermediate retry. It is
                // intact but belongs to an earlier landing. The correct file
                // stays withheld until the reader reports a version mismatch.
                if rival == 3 && status == 404 && !stale {
                    fs::copy(&primer, &path)?;
                    stale = true;
                } else {
                    fs::rename(dir.join("held"), &path)?;
                    stale = false;
                }
                continue;
            }
            ensure!(!stale && (part != gap || !dir.join("held").exists()), "wrong publication");
            let mut sidecars = fetched?;
            ensure!(sidecars.len() == 1, "complete publication");
            entry.sidecar = sidecars.remove(0);
            break;
        }

        let start = entry.parent;
        let mut balances = Vec::new();
        let replayed = reconstruct(&engine, rival, finalized, start, vec![entry], async |_| {
            balances.push(el.provider.get_balance(RECIPIENT).await?.to::<u64>());
            Ok(())
        })
        .await?;
        let prior = calls;
        ensure!(balances.len() == replayed.len(), "one balance per header");
        for (row, balance) in replayed.into_iter().zip(balances) {
            let [_, _, p, c, h, width, at, imports, tip, last] = row;
            calls = prior + imports;
            rows.push([
                rival,
                gap,
                rows.len() as u64 + 1,
                part,
                requests,
                0,
                p,
                c,
                h,
                width,
                at,
                calls,
                tip,
                last,
                balance,
                0,
            ]);
        }
    }
    ensure!(engine.latest_header().await?.context("EL head")?.number == finalized, "final head");
    ensure!(el.provider.get_balance(RECIPIENT).await? == U256::from(123), "one payment");
    Ok(rows)
}

async fn cases(inputs: &[(u64, u64)]) -> Result<()> {
    println!("\nETNA-WORKSPACE {}", env!("CARGO_MANIFEST_DIR"));
    let root = Path::new("formal-archive");
    let endpoint = fs::read_to_string(root.join("endpoint"))?;
    for &(rival, gap) in inputs {
        ensure!(matches!(gap, 2 | 3), "missing publication index");
        let (finalized, mut entries, _) = collect::collect(rival, None).await?;
        let mode = 10 * rival + gap;
        let dir = root.join(mode.to_string());
        publish(&dir, &mut entries, gap)?;
        let source =
            BlobDataSource::new(None, Some(format!("{endpoint}/{mode}").parse()?), true).await?;
        let el = StandaloneReth::start().await?;
        let result = replay(&el, rival, gap, finalized, entries, &dir, source).await;
        let stopped = el.stop().await;
        let rows = result?;
        stopped?;
        println!("ETNA {}", serde_json::to_string(&rows)?);
    }
    Ok(())
}

#[tokio::test(flavor = "multi_thread")]
#[ignore = "requires disposable consensus, Anvil, fresh Reth and an HTTP archive"]
async fn native() -> Result<()> {
    cases(&[(2, 3), (3, 2)]).await
}

#[tokio::test(flavor = "multi_thread")]
#[ignore = "requires ETNA_REMOTE_INPUTS and an HTTP archive"]
async fn driven() -> Result<()> {
    let inputs: Vec<(u64, u64)> = serde_json::from_str(&std::env::var("ETNA_REMOTE_INPUTS")?)?;
    cases(&inputs).await
}
