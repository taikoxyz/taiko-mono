//! Resume from copied EL storage using only publications after that checkpoint.
use super::*;
use abci::{L1Source, RpcL1Source, l1::verify_account_witness};
use alloy_eips::{BlockId, eip2935::HISTORY_STORAGE_ADDRESS};
use alloy_primitives::keccak256;
use std::time::Duration;
use test_harness::wait_until;

type Sample = [u64; 14];

struct Checkpoint {
    parent: u64,
    height: u64,
    hash: B256,
    root: B256,
}

// Check real state at the observed head. The EIP-2935 history contract
// changes at every block, including blocks without user transactions.
// This samples one account, its code and one slot, not the entire database.
async fn inspect(el: &StandaloneReth, height: u64) -> Result<u64> {
    let tip = el.engine()?.latest_header().await?.context("copied head")?;
    ensure!(tip.number == height && height > 0, "unexpected EL height");
    let at = BlockId::hash_canonical(tip.hash_slow());
    let address = HISTORY_STORAGE_ADDRESS;
    let slot = B256::from(U256::from(height - 1));
    // Reuse the EIP-1186 RPC decoder on the local EL. A restarted node
    // may still be opening the proof index when its public API is ready.
    let rpc = RpcL1Source::new(el.provider.clone());
    let witness = wait_until(
        "local EL history proof",
        Duration::from_secs(20),
        Duration::from_millis(200),
        || async { Ok(Some(rpc.account_witness(address, &[slot], height).await?)) },
    )
    .await?;
    let storage = verify_account_witness(tip.state_root, &witness, &[slot])?;
    ensure!(
        storage.get(slot) == Some(U256::from_be_bytes(tip.parent_hash.0)),
        "history at {height}"
    );
    let code = el.provider.get_code_at(address).block_id(at).await?;
    ensure!(!code.is_empty() && keccak256(code) == witness.code_hash, "history code");
    let balance = el.provider.get_balance(RECIPIENT).block_id(at).await?;
    ensure!(balance == U256::from(if height == 4 { 123u64 } else { 0 }), "payment at {height}");
    Ok(balance.to::<u64>())
}

async fn resume(
    el: &StandaloneReth,
    point: Checkpoint,
    rival: u64,
    finalized: u64,
    suffix: Vec<Archive>,
    probes: Vec<collect::Probe>,
) -> Result<Vec<Sample>> {
    let engine = el.engine()?;
    let s = point.height;
    let head = engine.latest_header().await?.context("installed checkpoint")?;
    ensure!(
        head.number == s &&
            s <= finalized &&
            head.hash_slow() == point.hash &&
            head.state_root == point.root,
        "installed checkpoint at {s}"
    );
    let mut parent = head.parent_hash;
    for height in (0..s).rev() {
        let header = engine.header_by_number(height).await?.context("missing ancestor")?;
        ensure!(header.hash_slow() == parent, "ancestor at {height}");
        parent = header.parent_hash;
    }
    let mode = 10 * s + rival;
    let mut rows = Vec::new();
    for [p, c, h, at, cut, outcome] in probes {
        rows.push([mode, rows.len() as u64 + 1, s, rival, p, c, h, 0, at, 0, 0, cut, 0, outcome]);
    }
    rows.push([
        mode,
        rows.len() as u64 + 1,
        s,
        rival,
        point.parent,
        point.parent,
        s,
        0,
        head.number,
        0,
        head.number,
        finalized,
        inspect(el, s).await?,
        0,
    ]);
    let mut balances = Vec::new();
    let replayed = reconstruct(&engine, rival, finalized, s, suffix, async |height| {
        balances.push(inspect(el, height).await?);
        Ok(())
    })
    .await?;
    ensure!(balances.len() == replayed.len(), "one state sample per header");
    for (row, balance) in replayed.into_iter().zip(balances) {
        let [_, _, p, c, h, width, at, calls, tip, last] = row;
        rows.push([
            mode,
            rows.len() as u64 + 1,
            s,
            rival,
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
    Ok(rows)
}

async fn run(s: u64, rival: u64) -> Result<Vec<Sample>> {
    let (finalized, mut entries, probes) = collect::collect(rival, Some(s)).await?;
    let [_, _, _, candidate, cut, outcome] = *probes.last().context("snapshot probe")?;
    ensure!(candidate == s && cut == finalized && outcome == collect::READY, "unverified seed");
    let split = entries.iter().position(|e| e.end == s).context("no landing at snapshot")?;
    let suffix = entries.split_off(split + 1);
    let record = &entries[split];
    let point = Checkpoint {
        parent: record.parent,
        height: record.end,
        hash: record.hash,
        root: record.root,
    };

    // The writer builds its own DB from the finalized prefix. Those blobs
    // are consumed and dropped before we install the copy on a second EL.
    let writer = StandaloneReth::local_snapshot(None).await?;
    let result: Result<_> = async {
        let engine = writer.engine()?;
        reconstruct(&engine, rival, finalized, 0, entries, async |_| Ok(())).await?;
        ensure!(
            engine.forkchoice(point.hash, point.hash, point.hash).await? == PayloadVerdict::Valid,
            "writer at {s}"
        );
        let reader = StandaloneReth::local_snapshot(Some(&writer)).await?;
        let result = resume(&reader, point, rival, finalized, suffix, probes).await;
        let stopped = reader.stop().await;
        let rows = result?;
        stopped?;
        Ok(rows)
    }
    .await;
    let stopped = writer.stop().await;
    let rows = result?;
    stopped?;
    Ok(rows)
}

async fn cases(inputs: &[(u64, u64)]) -> Result<()> {
    println!("\nETNA-WORKSPACE {}", env!("CARGO_MANIFEST_DIR"));
    for &(s, rival) in inputs {
        println!("ETNA {}", serde_json::to_string(&run(s, rival).await?)?);
    }
    Ok(())
}

#[tokio::test(flavor = "multi_thread")]
#[ignore = "requires disposable consensus, Anvil and copied Reth"]
async fn native() -> Result<()> {
    cases(&[(3, 3), (1, 2)]).await
}

#[tokio::test(flavor = "multi_thread")]
#[ignore = "requires ETNA_SNAPSHOT_INPUTS and disposable consensus, Anvil and copied Reth"]
async fn driven() -> Result<()> {
    let inputs: Vec<(u64, u64)> = serde_json::from_str(&std::env::var("ETNA_SNAPSHOT_INPUTS")?)?;
    cases(&inputs).await
}
