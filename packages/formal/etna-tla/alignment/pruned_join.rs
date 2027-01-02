//! Join at a landed checkpoint with one live, explicitly pruned validator.
use super::*;
use std::process::Command;

type Sample = [u64; 11];
const PEER: usize = 3;

// Run only in a scratch child of the stopped disposable validator. Copy
// regular LevelDB files only. No launcher, signing or app files are moved.
fn copy_db(from: &Path, to: &Path) -> Result<()> {
    ensure!(from.symlink_metadata()?.is_dir(), "expected fixture database");
    fs::create_dir(to)?;
    for entry in fs::read_dir(from)? {
        let entry = entry?;
        ensure!(entry.file_type()?.is_file(), "unexpected LevelDB entry");
        fs::copy(entry.path(), to.join(entry.file_name()))?;
    }
    Ok(())
}

async fn prune(c: &mut ContractConsensus, base: u64, tip: u64) -> Result<[u64; 3]> {
    let hash = block_id(&c.peers[PEER], tip).await?;
    c.stop_node(PEER).await;
    let data = c.comet_home(PEER).join("data");
    ensure!(data.canonicalize()? == data, "unexpected Comet data path");
    let tmp = tempfile::Builder::new().prefix("pruned-join-").tempdir_in(&data)?;
    let dir = tmp.path();
    let original = data.join("blockstore.db");
    let copy = dir.join("copy-blocks.db");
    copy_db(&original, &copy)?;
    copy_db(&data.join("state.db"), &dir.join("copy-state.db"))?;
    fs::write(
        dir.join("fixture.json"),
        serde_json::to_vec(&serde_json::json!({
            "Owner": env::var("TAIKO_CLIENT_RS_TEST_RUN")?,
            "Chain": c.chain_id, "Tip": tip, "Hash": hex::encode(hash), "Base": base,
        }))?,
    )?;
    let status = Command::new(Path::new(env!("CARGO_MANIFEST_DIR")).join("formal-prune.test"))
        .current_dir(dir)
        .args(["-test.run=^TestPrunedJoinCopy$", "-test.timeout=20s"])
        .status()?;
    ensure!(status.success(), "failed to prune the copied block store");
    let report: [u64; 3] = serde_json::from_slice(&fs::read(dir.join("observed.json"))?)?;
    ensure!(report == [base, base - 1, base - 1], "unexpected retained evidence");
    // Leave the original intact until ContractConsensus tears down this home.
    let backup = data.join("original-blocks.db");
    ensure!(!backup.try_exists()?, "unexpected previous prune");
    fs::rename(&original, &backup)?;
    if let Err(err) = fs::rename(copy, &original) {
        fs::rename(backup, original)?;
        return Err(err.into());
    }
    c.restart_node(PEER).await?;
    Ok(report)
}

async fn held(c: &ContractConsensus, tip: u64) -> Result<()> {
    wait_until(
        "all four peers at pressure hold",
        Duration::from_secs(90),
        Duration::from_millis(150),
        || async {
            c.check_apps()?;
            for peer in &c.peers {
                let status = peer.call("status", &[]).await?;
                if peer.latest_height().await? != tip ||
                    peer.abci_status().await?.head != tip ||
                    status["validator_info"]["voting_power"] == "0"
                {
                    return Ok(None);
                }
            }
            Ok(Some(()))
        },
    )
    .await
}

// A timeout, disconnected RPC or other failure is not evidence of pruning.
// The three complete validators must agree, including at the missing height.
async fn availability(c: &ContractConsensus, height: u64) -> Result<(u64, u64)> {
    let status = c.peers[PEER].call("status", &[]).await?;
    let base = status["sync_info"]["earliest_block_height"]
        .as_str()
        .context("RPC base")?
        .parse::<u64>()?;
    let id = block_id(&c.cmt, height).await?;
    let mut mask = 0;
    for (i, peer) in c.peers.iter().enumerate() {
        if i == PEER && height < base {
            let err = peer
                .call("block", &[("height", height.to_string())])
                .await
                .err()
                .context("unexpected pruned block")?;
            ensure!(
                err.to_string().contains(&format!(
                    "height {height} is not available, lowest height is {base}"
                )),
                "unexpected RPC error: {err}"
            );
        } else {
            ensure!(block_id(peer, height).await? == id, "peer {i} block {height}");
            mask |= 1 << i;
        }
    }
    Ok((base, mask))
}

async fn join(f: &ContractFixture, c: &mut ContractConsensus, [s, offset]: [u64; 2]) -> Result<()> {
    let tip = s + LIMIT;
    let boundary = s + offset - 1;
    held(c, LIMIT).await?;
    land(f, c, 0, s).await?;
    mine_l1_blocks(&f.anvil.provider, 3).await?;
    held(c, tip).await?;
    let (before, all) = availability(c, boundary).await?;
    let [base, meta, commit] = prune(c, boundary + 1, tip).await?;
    held(c, tip).await?;
    let (after, mask) = availability(c, boundary).await?;
    ensure!(before == 1 && all == 15 && after == base && mask == 7, "unexpected peer ranges");
    let mut rows: Vec<Sample> = vec![
        [s, offset, 1, boundary, before, all, 0, 0, 0, 0, 0],
        [
            s,
            offset,
            2,
            boundary,
            base,
            0,
            u64::from(meta == boundary),
            u64::from(commit == boundary),
            0,
            0,
            0,
        ],
        [s, offset, 3, boundary, after, mask, 0, 0, 0, 0, 0],
    ];
    let mut blocks = vec![];
    for h in 1..=s {
        blocks.push(c.cmt.envelope(h).await?.block);
    }
    let mut full = FullNode::prepare(f, c, &blocks).await?;
    full.commands.start_height = 0;
    let result = async {
        ensure!(full.commands.key_dir.is_none(), "full node must be nonvoting");
        let home = full.commands.fresh_stores("full")?;
        let mut node = full.commands.start_recovered(&home, "join").await?;
        let root = published(&home)?.context("missing checkpoint root")?;
        ensure!(
            root.height + 2 == s &&
                root.trust_height == s &&
                root.app_hash == el_hash(&full.el, root.height).await? &&
                root.trust_hash == block_id(&c.cmt, s).await?,
            "incorrect published root"
        );
        rows.push([s, offset, 4, root.height, 0, 0, 0, 0, 0, 0, root.trust_height]);
        let mut run = Run { f, c, full: &full, home, key: [s, 0, 0], root, rows: vec![] };
        run.hold(&mut node, 1, s, s).await?;
        let [_, _, _, _, head, _, _, matched, first, floor, _, _] = run.rows[0];
        held_tip(f, c, &full, tip).await?;
        // Pair the terminal commit log with a fresh read of the peer ranges.
        // These are availability checks, not attribution of a delivery path.
        let log = fs::read_to_string(full.commands.dir.path().join("join-app.log"))?;
        for (h, hash) in terminal(&log, first, tip)? {
            let (base, mask) = availability(c, h).await?;
            ensure!(hash == el_hash(&full.el, h).await?, "wrong EL block at {h}");
            rows.push([s, offset, 5, h, base, mask, 0, 0, 0, 0, 0]);
        }
        let (base, mask) = availability(c, head).await?;
        rows.push([s, offset, 6, head, base, mask, 0, 0, first, floor, matched]);
        node.stop().await?;
        ensure!(run.disk()?.last_height == tip, "lost full-node head");
        println!("ETNA {}", serde_json::to_string(&rows)?);
        Ok(())
    }
    .await;
    full.finish(result).await
}

async fn check_join(key: [u64; 2]) -> Result<()> {
    ensure!(env::current_dir()? == Path::new(env!("CARGO_MANIFEST_DIR")), "wrong staged client");
    ensure!(matches!(key, [3..=4, 1..=2]), "unexpected schedule");
    test_harness::init_tracing();
    let f = ContractFixture::deploy_config(4, LIMIT).await?;
    set_interval_mining(&f.anvil.provider, 1).await?;
    let mut c = f.start_consensus().await?;
    let result = join(&f, &mut c, key).await;
    c.stop().await?;
    result
}

#[tokio::test(flavor = "multi_thread")]
#[ignore = "docker"]
async fn driven() -> Result<()> {
    check_join(serde_json::from_str(&env::var("ETNA_JOIN")?)?).await
}

#[tokio::test(flavor = "multi_thread")]
#[ignore = "docker"]
async fn below_successor() -> Result<()> {
    check_join([3, 2]).await
}

#[tokio::test(flavor = "multi_thread")]
#[ignore = "docker"]
async fn below_checkpoint() -> Result<()> {
    check_join([4, 1]).await
}
