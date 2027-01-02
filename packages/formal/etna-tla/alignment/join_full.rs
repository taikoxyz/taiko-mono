//! Observe publication, retained Comet blocks and authenticated progress.
//! This file is a child of the pinned client's full-node test module.

use std::{fs, time::Duration};

use abci::{
    AppState, GenesisDoc, Store, TrustRoot,
    app::{
        start::{GENESIS_FILE, TRUST_ROOT_FILE},
        trust::CheckpointTarget,
    },
    store::START_DIR,
};
use alloy_eips::BlockNumberOrTag::{Finalized, Latest};
use alloy_primitives::{B256, hex};
use alloy_provider::Provider;
use anyhow::{Context, Result, ensure};
use test_harness::{
    CmtClient, ContractConsensus, StandaloneReth, anvil_request, mine_l1_blocks,
    set_interval_mining, wait_until,
};

use super::{FullNode, Installed, RecoveredNode};
use crate::{
    contracts_support::ContractFixture,
    support::{
        join_commits::{terminal, through},
        join_landing::{check_pin, checkpoint_at, cut, land},
        recovery::wait_committed,
        validator_store::app_dir,
    },
};

type Row = [u64; 9];

fn check_genesis(published: &GenesisDoc, validators: &GenesisDoc, el: B256) -> Result<()> {
    ensure!(
        published.initial_height == "1" &&
            published == validators &&
            published.app_hash == hex::encode_upper(el),
        "published genesis differs from validators or EL block zero"
    );
    Ok(())
}

#[test]
fn checks_both_genesis_inputs() {
    let el = B256::repeat_byte(3);
    let doc = GenesisDoc {
        genesis_time: "2026-01-01T00:00:00Z".into(),
        chain_id: "fixture".into(),
        initial_height: "1".into(),
        consensus_params: abci::genesis::GenesisConsensusParams::etna(),
        validators: vec![],
        app_hash: hex::encode_upper(el),
    };
    check_genesis(&doc, &doc, el).unwrap();
    let other = GenesisDoc { genesis_time: "2026-01-01T00:00:01Z".into(), ..doc.clone() };
    assert!(check_genesis(&doc, &other, el).is_err());
    assert!(check_genesis(&doc, &doc, B256::ZERO).is_err());
    let later = GenesisDoc { initial_height: "2".into(), ..doc };
    assert!(check_genesis(&later, &later, el).is_err());
}

async fn el_hash(el: &StandaloneReth, h: u64) -> Result<B256> {
    let block = el.provider.get_block_by_number(h.into()).await?.context("EL header")?;
    ensure!(block.header.number == h, "wrong EL block at {h}");
    Ok(block.header.hash)
}

async fn block_id(rpc: &CmtClient, h: u64) -> Result<B256> {
    if h == 0 {
        return Ok(B256::ZERO);
    }
    let block = rpc.call("block", &[("height", h.to_string())]).await?;
    ensure!(block["block"]["header"]["height"] == h.to_string(), "wrong Comet height");
    Ok(block["block_id"]["hash"].as_str().context("Comet ID")?.parse()?)
}

fn published(home: &Installed) -> Result<Option<TrustRoot>> {
    let file = home.app.join(START_DIR).join(TRUST_ROOT_FILE);
    if !file.try_exists()? {
        return Ok(None);
    }
    Ok(Some(serde_json::from_slice(&fs::read(file)?)?))
}

/// A retained ancestor can lead directly to publication. Release an
/// external input only if the app actually logs the corresponding wait.
async fn waiting(full: &FullNode, home: &Installed, reason: &str, count: usize) -> Result<bool> {
    wait_until(
        "app waiting or publishing a start",
        Duration::from_secs(35),
        Duration::from_millis(100),
        || async {
            let log = fs::read_to_string(full.commands.dir.path().join("join-app.log"))?;
            if log.matches(reason).count() < count {
                return Ok(home
                    .app
                    .join(START_DIR)
                    .join(GENESIS_FILE)
                    .try_exists()?
                    .then_some(false));
            }
            ensure!(
                !home.app.join(START_DIR).join(GENESIS_FILE).try_exists()? &&
                    published(home)?.is_none() &&
                    !full.commands.dir.path().join("join-comet.log").try_exists()? &&
                    Store::new(home.app.clone()).load()?.is_none(),
                "installed or published before the external input"
            );
            Ok(Some(true))
        },
    )
    .await
}

/// Switch this disposable Anvil to transaction-only mining. Once the
/// landing is included, hold both L1 views stable across a fresh poll.
async fn advance_l1(
    f: &ContractFixture,
    c: &ContractConsensus,
    full: &FullNode,
    home: &Installed,
    [head, parent, target]: [u64; 3],
    rows: &mut Vec<Row>,
) -> Result<()> {
    let p = &f.anvil.provider;
    let old = (target, el_hash(&f.l2, target).await?);
    let new = (head, el_hash(&f.l2, head).await?);
    let reason = format!(
        "the EL head {head} is above the latest checkpoint {target} landed on own finalized L1"
    );
    ensure!(waiting(full, home, &reason, 1).await?, "published before landing");
    checkpoint_at(f, Finalized, old).await?;
    rows.push([head, parent, target, 8, 0, 0, 0, 0, 0]);

    set_interval_mining(p, 0).await?;
    anvil_request::<serde_json::Value>(p, "evm_setAutomine", serde_json::json!([true])).await?;
    land(f, c, target, head).await?;
    let included = checkpoint_at(f, Latest, new).await?;
    let finalized = checkpoint_at(f, Finalized, old).await?;
    ensure!(finalized.0 < included.0, "landing already finalized");
    // A retry already in flight could have read L1 before inclusion.
    // The next two logged waits guarantee a full new iteration.
    let log = fs::read_to_string(full.commands.dir.path().join("join-app.log"))?;
    ensure!(
        waiting(full, home, &reason, log.matches(reason.as_str()).count() + 2).await?,
        "published before finality"
    );
    let el = full.el.provider.get_block_by_number(Latest).await?.context("waiting EL")?;
    ensure!(
        (el.header.number, el.header.hash) == new &&
            checkpoint_at(f, Latest, new).await? == included &&
            checkpoint_at(f, Finalized, old).await? == finalized,
        "EL or L1 moved while finality was held"
    );
    rows.push([el.header.number, parent, target, 9, 0, 0, 0, 0, 0]);

    mine_l1_blocks(p, 3).await?;
    ensure!(
        checkpoint_at(f, Finalized, new).await?.0 >= included.0 &&
            checkpoint_at(f, included.0.into(), new).await? == included,
        "the same landing did not finalize"
    );
    set_interval_mining(p, 1).await
}

/// Let the app decide whether it needs backfill. Keep the EL isolated
/// until this process has actually requested the target from its peers.
async fn start(
    f: &ContractFixture,
    c: &ContractConsensus,
    full: &FullNode,
    home: &Installed,
    inputs @ [head, parent, target]: [u64; 3],
    rows: &mut Vec<Row>,
) -> Result<RecoveredNode> {
    let el = full.el.provider.get_block_by_number(Latest).await?.context("imported head")?;
    ensure!(
        el.header.number == head && el.header.hash == el_hash(&f.l2, head).await?,
        "initial EL differs from the import"
    );
    let release = async {
        if head > target {
            advance_l1(f, c, full, home, inputs, rows).await?;
        } else if head < target {
            let reason = format!("the EL, at block {head}, syncs to block {target} from its peers");
            if waiting(full, home, &reason, 1).await? {
                rows.push([el.header.number, parent, target, 1, 0, 0, 0, 0, 0]);
                full.el.connect_to(&f.l2).await?;
            }
        }
        Ok::<_, anyhow::Error>(())
    };
    let (node, ()) = tokio::try_join!(full.commands.start_recovered(home, "join"), release)?;
    Ok(node)
}

/// A stalled round need not agree across peers. Compare the stored validators
/// at the last decided height, including their proposer priorities.
async fn held_tip(
    f: &ContractFixture,
    c: &ContractConsensus,
    full: &FullNode,
    target: u64,
) -> Result<()> {
    let rpc = &full.comet;
    let query = [("height", target.to_string())];
    let validators = rpc.call("validators", &query).await?;
    let id = block_id(rpc, target).await?;
    let el = full.el.provider.get_block_by_number(Latest).await?.context("full EL tip")?;
    ensure!(
        rpc.latest_height().await? == target &&
            el.header.number == target &&
            validators["block_height"] == target.to_string() &&
            validators["validators"].as_array().is_some_and(|v| v.len() == 4),
        "wrong full node tip or validator set at {target}"
    );
    for (i, provider) in c.execution_providers(&f.l2).iter().take(2).enumerate() {
        let peer = &c.peers[i];
        let last = provider.get_block_by_number(Latest).await?.context("peer EL tip")?;
        ensure!(
            peer.latest_height().await? == target &&
                peer.abci_status().await?.head == target &&
                last.header.number == target &&
                last.header.hash == el.header.hash &&
                block_id(peer, target).await? == id &&
                peer.call("validators", &query).await? == validators,
            "peer {i} and full node differ at {target}"
        );
    }
    Ok(())
}

/// The checkpoint may be identical. The L1 view must be from after the stop.
fn check_reopen_pin(stopped: u64, barrier: u64, reopened: u64) -> Result<()> {
    ensure!(stopped < barrier && barrier <= reopened, "restart used a stale L1 block");
    Ok(())
}

#[test]
fn requires_a_new_session_pin() {
    check_reopen_pin(7, 10, 10).unwrap();
    check_reopen_pin(7, 10, 11).unwrap();
    for (before, cut, after) in [(7, 10, 7), (7, 10, 9), (7, 7, 10), (7, 6, 8)] {
        assert!(check_reopen_pin(before, cut, after).is_err());
    }
}

/// Catch up, sample a live target and then compare the stopped app on disk.
/// The retained bootstrap root can differ from the newer trust target.
async fn ready(
    f: &ContractFixture,
    c: &ContractConsensus,
    full: &FullNode,
    home: &Installed,
    mut node: RecoveredNode,
    target: u64,
    root: Option<TrustRoot>,
    held: bool,
) -> Result<(CheckpointTarget, u64, AppState)> {
    let rpc = &full.comet;
    let goal = if held { target } else { target + 2 };
    wait_committed(rpc, goal, &mut node).await?;
    let status = full.wait_ready(&mut node).await?;
    // Bind the persisted bootstrap to this response even if the node keeps advancing.
    let at_ready = Store::new(home.app.clone()).load_at(status.head)?.context("ready app state")?;
    let matched = status.trust_target.context("missing ready target")?;
    check_pin(f, &matched).await?;
    ensure!(
        status.head >= goal &&
            status.generation == 0 &&
            at_ready.last_height == status.head &&
            at_ready.generation == status.generation &&
            at_ready.chain_id == c.chain_id &&
            at_ready.trust_root == root &&
            matched.height == target &&
            matched.hash == el_hash(&full.el, target).await? &&
            matched.comet_hash == Some(block_id(rpc, target).await?) &&
            f.checkpoint().await? == (target, matched.hash),
        "incorrect ready state at {target}"
    );
    if held {
        held_tip(f, c, full, target).await?;
    } else {
        super::same_round(&c.cmt, rpc).await?;
    }
    let info = rpc.call("status", &[]).await?;
    let earliest =
        info["sync_info"]["earliest_block_height"].as_str().context("earliest")?.parse::<u64>()?;
    ensure!(
        info["node_info"]["network"] == c.chain_id &&
            info["validator_info"]["voting_power"] == "0" &&
            earliest == at_ready.trust_root.map_or(0, |r| r.height) + 1,
        "unexpected full node identity, power or Comet base"
    );
    // For every local block in the observed interval compare both chains,
    // including the previous EL hash recorded as Comet's app hash.
    for h in earliest..=target {
        let header = rpc.envelope(h).await?.block.header;
        let observed = rpc.call("block", &[("height", h.to_string())]).await?;
        let prev: B256 =
            observed["block"]["header"]["app_hash"].as_str().context("app hash")?.parse()?;
        ensure!(
            header.number == h &&
                header.hash_slow() == el_hash(&full.el, h).await? &&
                header.parent_hash == prev &&
                prev == el_hash(&full.el, h - 1).await? &&
                block_id(rpc, h).await? == block_id(&c.cmt, h).await?,
            "inconsistent retained block {h}"
        );
    }
    node.stop().await?;
    let state = Store::new(home.app.clone()).load()?.context("stopped app state")?;
    let head = state.last_height;
    if held {
        ensure!(head == target && status.head == target, "advanced beyond held tip");
        for i in 0..2 {
            let mut peer = Store::new(app_dir(c, i)).load()?.context("peer app state")?;
            // The validators ran from genesis. Only the full node has a local trust root.
            ensure!(peer.trust_root.is_none(), "unexpected validator bootstrap");
            peer.trust_root = root;
            ensure!(peer == state, "peer {i} app state differs at {head}");
        }
    } else {
        c.wait_for_height(head).await?;
    }
    ensure!(
        state.chain_id == home.genesis()?.chain_id &&
            state.generation == 0 &&
            state.trust_root == root &&
            head >= status.head &&
            state.parent.hash == el_hash(&full.el, head).await? &&
            state.parent.hash == el_hash(&f.l2, head).await? &&
            state.last_comet_hash == block_id(&c.cmt, head).await?,
        "durable state differs at {head}"
    );
    Ok((matched, earliest, state))
}

async fn run(
    f: &ContractFixture,
    c: &ContractConsensus,
    full: &FullNode,
    inputs @ [head, parent, target]: [u64; 3],
    rows: &mut Vec<Row>,
    held: bool,
) -> Result<()> {
    let home = full.commands.fresh_stores("full")?;
    let node = start(f, c, full, &home, inputs, rows).await?;
    let genesis = home.genesis()?;
    let validator = Store::new(app_dir(c, 0)).start_dir().join(GENESIS_FILE);
    check_genesis(
        &genesis,
        &serde_json::from_slice(&fs::read(validator)?)?,
        f.parent_header.hash_slow(),
    )?;
    let root = published(&home)?;
    let (floor, trust) = match root {
        Some(r) => {
            ensure!(
                r.app_hash == el_hash(&full.el, r.height).await? &&
                    r.trust_hash == block_id(&c.cmt, r.trust_height).await?,
                "published root differs from the EL or Comet history"
            );
            (r.height, r.trust_height)
        }
        None => (0, 0),
    };
    if held {
        // The bootstrap height can be a landed ancestor. The ready
        // target below must still be the newest finalized checkpoint.
        let expected = match inputs {
            [1, 0, 1] | [2, 0, 2] => (0, 0),
            [8, 8, 10] => (6, 8),
            _ => (target - 2, target),
        };
        ensure!((floor, trust) == expected, "wrong held bootstrap interval");
    }
    rows.push([head, parent, target, 2, floor, trust, floor, 0, trust]);
    let current = f.checkpoint().await?.0;
    ensure!(current == head.max(target), "unexpected first landing");
    let (first, earliest, stopped) = ready(f, c, full, &home, node, current, root, held).await?;
    let matched = first.height;
    let before = stopped.last_height;
    ensure!(published(&home)? == root, "publication changed during catch-up");
    let log = fs::read_to_string(full.commands.dir.path().join("join-app.log"))?;
    let commits = if held { terminal } else { through };
    for (h, id) in commits(&log, earliest, matched)? {
        ensure!(id == el_hash(&full.el, h).await?, "join Commit differs at {h}");
        rows.push([head, parent, target, 3, floor, trust, h, 0, trust]);
    }
    rows.push([head, parent, target, 4, floor, trust, matched, earliest, trust]);

    let (later, barrier) = if held {
        cut(f, c, matched).await?;
        let expected = (matched, first.hash);
        let stopped_at = checkpoint_at(f, Latest, expected).await?.0;
        mine_l1_blocks(&f.anvil.provider, 3).await?;
        let pin = checkpoint_at(f, Finalized, expected).await?.0;
        ensure!(pin > stopped_at, "finality did not advance after the stop");
        (matched, Some(pin))
    } else {
        // Move the finalized checkpoint past the stopped node. Keep room
        // for successors even if a slow join met the unsettled limit.
        let mut previous = matched;
        let later = before + 2;
        if later + 2 > matched + f.params.unsettled_limit {
            land(f, c, matched, before).await?;
            mine_l1_blocks(&f.anvil.provider, 3).await?;
            previous = before;
        }
        c.wait_for_height(later + 2).await?;
        land(f, c, previous, later).await?;
        mine_l1_blocks(&f.anvil.provider, 3).await?;
        (later, None)
    };
    full.el.restart().await?;
    let saved = Store::new(home.app.clone()).load()?.context("missing app state at restart")?;
    ensure!(saved == stopped, "stopped state changed");
    let floor = saved.trust_root.map_or(0, |r| r.height);
    let trust = saved.trust_root.map_or(0, |r| r.trust_height);
    let again = full.commands.start_recovered(&home, "resume").await?;
    let offered = published(&home)?;
    ensure!(
        home.genesis()? == genesis && offered.is_none(),
        "restart replaced genesis or republished an obsolete bootstrap root"
    );
    let offered = offered.map_or(0, |r| r.trust_height);
    // In the second window only the progress column changes coordinates.
    // Zero denotes the app height on disk immediately before this launch.
    let resume = |event, h, base| [head, parent, target, event, floor, trust, h, base, offered];
    rows.push(resume(5, 0, 0));
    let (second, base, resumed) = ready(f, c, full, &home, again, later, root, held).await?;
    let next = second.height;
    let after = resumed.last_height;
    ensure!(published(&home)?.is_none(), "obsolete bootstrap file after resume");
    let log = fs::read_to_string(full.commands.dir.path().join("resume-app.log"))?;
    for (h, id) in commits(&log, before + 1, next)? {
        ensure!(id == el_hash(&full.el, h).await?, "resume Commit differs at {h}");
        rows.push(resume(6, h - before, 0));
    }
    ensure!(base == earliest, "Comet base changed across restart");
    if let Some(pin) = barrier {
        check_reopen_pin(first.l1_number, pin, second.l1_number)?;
        ensure!(resumed == stopped && next == before, "held restart changed state");
    } else {
        ensure!(before < next && after > next, "restart did not advance");
    }
    rows.push(resume(7, next - before, base));
    println!(
        "joined {inputs:?} floor={floor} root={trust} base={base} head={before} next={next} \
         resumed={after} pins={}/{}",
        first.l1_number, second.l1_number
    );
    Ok(())
}

async fn settle(
    f: &ContractFixture,
    c: &ContractConsensus,
    [head, parent, target]: [u64; 3],
) -> Result<()> {
    cut(f, c, 0).await?;
    let mut previous = 0;
    if head > 0 && head < parent {
        // The imported EL includes a checkpoint on the active parent path.
        land(f, c, 0, head).await?;
        mine_l1_blocks(&f.anvil.provider, 3).await?;
        previous = head;
    }
    if parent > 0 {
        land(f, c, previous, parent).await?;
        mine_l1_blocks(&f.anvil.provider, 3).await?;
    }
    if target > 0 {
        land(f, c, parent, target).await?;
        mine_l1_blocks(&f.anvil.provider, 3).await?;
    }
    Ok(())
}

pub async fn observe(
    f: &ContractFixture,
    c: &mut ContractConsensus,
    inputs @ [head, parent, target]: [u64; 3],
    held: bool,
) -> Result<Vec<Row>> {
    ensure!(head.max(target) <= 12 && (parent < target || parent == 0), "unexpected join inputs");
    if held {
        // The unsettled limit keeps all four validators at the exact tip
        // until both voters are stopped and the first landing can proceed.
        wait_until(
            "all four validators committed the held tip",
            Duration::from_secs(90),
            Duration::from_millis(100),
            || async {
                c.check_apps()?;
                for peer in &c.peers {
                    if peer.latest_height().await? != target ||
                        peer.abci_status().await?.head != target
                    {
                        return Ok(None);
                    }
                }
                Ok(Some(()))
            },
        )
        .await?;
        let hash = el_hash(&f.l2, target).await?;
        let id = block_id(&c.cmt, target).await?;
        for (i, peer) in c.peers.iter().enumerate() {
            let state = Store::new(app_dir(c, i)).load()?.context("validator state")?;
            ensure!(
                state.last_height == target &&
                    state.parent.hash == hash &&
                    state.last_comet_hash == id &&
                    block_id(peer, target).await? == id,
                "validator {i} differs at held tip {target}"
            );
        }
    } else {
        c.wait_for_height(head.max(target) + 2).await?;
        settle(f, c, inputs).await?;
    }
    let mut blocks = vec![];
    for h in 1..=head {
        blocks.push(c.cmt.envelope(h).await?.block);
    }
    let mut full = FullNode::prepare(f, c, &blocks).await?;
    full.commands.start_height = 0;
    let mut rows = vec![];
    let result = async {
        if held {
            ensure!(full.commands.key_dir.is_none(), "expected a nonvoting full node");
            c.stop_node(3).await;
            c.stop_node(2).await;
            settle(f, c, inputs).await?;
        }
        run(f, c, &full, inputs, &mut rows, held).await
    }
    .await;
    full.finish(result).await?;
    Ok(rows)
}
