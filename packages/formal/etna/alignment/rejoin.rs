//! Exercise the pinned governance CLI on four isolated validators and their own ELs.

#[path = "../../../crates/lander/tests/support/mod.rs"]
mod contracts_support;
mod support {
    pub mod formal_commit;
    pub mod process;
    #[allow(dead_code)] // Shared CLI support also defines unrelated full-node joins.
    pub mod recovery;
    pub mod rejoin_generation;
    pub mod rejoin_prefix;
    pub mod rejoin_record;
    pub mod rejoin_vote;
    pub mod validator_store;
}

use std::{
    collections::BTreeSet,
    env, fs,
    path::{Path, PathBuf},
    time::Duration,
};

use abci::{Store, app::trust::TrustPhase, generation::RecoveryStart};
use alloy_primitives::{Address, B256};
use alloy_provider::Provider;
use anyhow::{Context, Result, ensure};
use contracts_support::ContractFixture;
use support::{
    formal_commit::check_commit,
    process::{Liveness, wait_checkpoint},
    recovery::{Commands, Installed, RecoveredNode, wait_committed},
    rejoin_generation::{Archive, Observed, hold, repeat, sample},
    rejoin_vote::{Saved, key_loaded, last_signed, observer, promoted, stopped_file},
};
use test_harness::{CmtClient, ContractConsensus, mine_l1_blocks, set_interval_mining, wait_until};

// mode, event, generation, local, comet, key, vote, settled, execution floor, ready
type Row = [u64; 10];

// Read the app that answered /status at precisely its committed height.
fn floor(home: &Installed, status: &abci::Status) -> Result<u64> {
    let disk =
        Store::new(home.app.clone()).load_at(status.head)?.context("missing status state")?;
    ensure!(
        disk.last_height == status.head &&
            disk.generation == status.generation &&
            disk.chain_id == home.genesis()?.chain_id &&
            disk.anchor.number == status.anchor &&
            disk.anchor.inbox.last_checkpoint_height == status.last_checkpoint_height,
        "app store and status disagree"
    );
    Ok(disk.trust_root.map_or(0, |root| root.height))
}

// Compare every regular file in the stopped app and Comet directories by path and bytes.
fn archive_files(mut dirs: Vec<PathBuf>) -> Result<Vec<(PathBuf, Vec<u8>)>> {
    let mut files = Vec::new();
    while let Some(dir) = dirs.pop() {
        for entry in fs::read_dir(dir)? {
            let entry = entry?;
            let kind = entry.file_type()?;
            if kind.is_dir() {
                dirs.push(entry.path());
            } else if kind.is_file() {
                files.push((entry.path(), fs::read(entry.path())?));
            }
        }
    }
    files.sort_unstable();
    Ok(files)
}

async fn block_id(rpc: &CmtClient, h: u64) -> Result<B256> {
    let result = rpc.call("block", &[("height", h.to_string())]).await?;
    Ok(result["block_id"]["hash"].as_str().context("Comet block ID")?.parse()?)
}

async fn el_hash(f: &ContractFixture, h: u64) -> Result<B256> {
    Ok(f.l2.provider.get_block_by_number(h.into()).await?.context("EL header")?.header.hash)
}

/// Require a canonical commit, including the successor on this same peer. At the tip
/// Comet may only have a locally seen commit, with a different signer subset.
async fn signers(f: &ContractFixture, rpc: &CmtClient, h: u64) -> Result<BTreeSet<Address>> {
    ensure!(rpc.latest_height().await? > h, "unconfirmed height {h}");
    let signing = rpc.signing_set(h).await?;
    ensure!(signing == f.fallback_keys.validator_set(), "unexpected signing set at {h}");
    check_commit(h, &signing, rpc.commit_signers(h).await?)
}

async fn signed(f: &ContractFixture, rpc: &CmtClient, h: u64) -> Result<bool> {
    Ok(signers(f, rpc, h).await?.contains(&f.keys[0].pubkey().address()))
}

async fn stored(
    f: &ContractFixture,
    home: &Installed,
    rpc: &CmtClient,
    h: u64,
    start: &RecoveryStart,
) -> Result<(u64, u64, u64)> {
    let state = Store::new(home.app.clone()).load_at(h)?.context("retained app state")?;
    let block = rpc.envelope(h).await?.block.header;
    let id = block_id(rpc, h).await?;
    ensure!(
        state.chain_id == home.genesis()?.chain_id &&
            state.generation == start.generation &&
            state.recovery.as_ref() == Some(start) &&
            abci::rules::decode_extra_data_prefix(&block.extra_data)?.generation ==
                start.generation &&
            block.number == h &&
            state.last_height == h &&
            state.last_comet_hash == id,
        "local app and peer must agree at {h}"
    );
    ensure!(
        state.parent.number == h &&
            state.parent.hash == block.hash_slow() &&
            state.parent.hash == el_hash(f, h).await?,
        "canonical EL at {h}"
    );
    Ok((state.generation, state.last_height, block.number))
}

async fn retained(
    f: &ContractFixture,
    home: &Installed,
    rpc: &CmtClient,
    peer: &CmtClient,
    h: u64,
    start: &RecoveryStart,
) -> Result<(u64, u64, u64)> {
    ensure!(block_id(rpc, h).await? == block_id(peer, h).await?, "peer block ID differs at {h}");
    stored(f, home, rpc, h, start).await
}

/// Keep the startup running while the lander catches up to the retained EL.
/// The fixture adds two bootstrap RPCs to this new home's test configuration.
async fn land_prefix(
    f: &ContractFixture,
    cmd: &Commands,
    new: &Installed,
    partners: [&CmtClient; 2],
    saved: &Saved,
) -> Result<(RecoveredNode, Observed)> {
    let [peer, witness] = partners;
    let mut config = new.config()?;
    let servers = format!("{},{}", peer.url(), witness.url());
    config
        .entry("statesync")
        .or_insert_with(|| toml::Table::new().into())
        .as_table_mut()
        .context("statesync")?
        .insert("rpc_servers".into(), servers.into());
    fs::write(new.home.join("config/config.toml"), toml::to_string(&config)?)?;
    let tip = saved.height - 1;
    let head =
        f.l2.provider
            .get_block_by_number(alloy_eips::BlockNumberOrTag::Latest)
            .await?
            .context("retained EL head")?
            .header;
    let generation = abci::rules::decode_extra_data_prefix(&head.extra_data)?.generation;
    let cut = f.checkpoint().await?.0;
    ensure!(
        head.number == tip && tip >= cut + 4 && cut == cmd.start_height,
        "expected current EL suffix"
    );
    let reason = format!(
        "the EL head {tip} is above the latest checkpoint {cut} landed on own finalized L1"
    );
    let release = async {
        wait_until(
            "fresh app waits for own finalized L1",
            Duration::from_secs(35),
            Duration::from_millis(100),
            || async {
                let log = fs::read_to_string(cmd.dir.path().join("observer-app.log"))?;
                Ok(log.contains(&reason).then_some(()))
            },
        )
        .await?;
        let start = new.app.join(abci::store::START_DIR);
        ensure!(
            !start.join(abci::app::start::GENESIS_FILE).try_exists()? &&
                !start.join(abci::app::start::TRUST_ROOT_FILE).try_exists()? &&
                !cmd.dir.path().join("observer-comet.log").try_exists()? &&
                saved.untouched()?,
            "published a start before the new checkpoint"
        );
        eprintln!("observer waiting for EL tip {tip} at c={cut}");
        let waiting = sample(f, [saved.first[0], 2, generation, 0, 0, 0, 0, cut, 0, 0]).await?;
        let mut lander = cmd.start_lander(peer, &cmd.l2_http)?;
        wait_checkpoint(f, &mut lander, tip).await?;
        lander.stop().await?;
        mine_l1_blocks(&f.anvil.provider, 3).await?;
        ensure!(f.checkpoint().await? == (tip, head.hash), "landing missed retained EL tip");
        Ok::<_, anyhow::Error>(waiting)
    };
    let (node, waiting) = tokio::try_join!(cmd.start_recovered(new, "observer"), release)?;
    let root: abci::TrustRoot = serde_json::from_slice(&fs::read(
        new.app.join(abci::store::START_DIR).join(abci::app::start::TRUST_ROOT_FILE),
    )?)?;
    ensure!(
        root.height == tip - 2 &&
            root.trust_height == tip &&
            root.app_hash == el_hash(f, tip - 2).await? &&
            root.trust_hash == block_id(peer, tip).await?,
        "checkpoint bootstrap is not tied to the landed block and the EL two blocks below it"
    );
    Ok((node, waiting))
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum Action {
    Retain,
    Rebuild,
    Recover,
    Invalidate,
}

async fn scenario(
    f: &ContractFixture,
    c: &mut ContractConsensus,
    prefix: u64,
    action: Action,
) -> Result<Vec<Observed>> {
    let later = prefix > 0;
    let rebuild = action == Action::Rebuild;
    let mode = match action {
        Action::Retain => 1,
        Action::Rebuild => 3,
        Action::Recover => 5,
        Action::Invalidate => 7,
    } + u64::from(later);
    let mut commands: Vec<_> =
        (0..4).map(|i| Commands::for_node(f, c, i)).collect::<Result<_>>()?;
    c.wait_for_height(6).await?;
    let mut original = commands[0].start_lander(&c.cmt, &f.l2.http)?;
    wait_checkpoint(f, &mut original, 6).await?;
    original.stop().await?;
    mine_l1_blocks(&f.anvil.provider, 3).await?;
    let (cut, root) = f.checkpoint().await?;
    c.wait_for_height(cut + 3).await?;
    wait_until(
        "every EL retains the first cut",
        Duration::from_secs(45),
        Duration::from_millis(150),
        || async {
            support::rejoin_prefix::check_all(f, c, cut, root).await?;
            Ok(Some(()))
        },
    )
    .await?;
    let old_chain = c.chain_id.clone();
    let cut_id = block_id(&c.cmt, cut).await?;
    let old_suffix = el_hash(f, cut + 1).await?;
    for i in 0..4 {
        c.stop_node(i).await;
    }
    let old_state = c.signing_state_path(0);
    ensure!(
        last_signed(&old_state)? > cut && el_hash(f, cut).await? == root,
        "expected an old suffix beyond the settlement"
    );
    let old = Archive::freeze(
        f,
        0,
        (0..4)
            .flat_map(|i| [c.comet_home(i).join("data"), support::validator_store::app_dir(c, i)])
            .collect(),
        (0..4).map(|i| c.signing_state_path(i)).collect(),
    )
    .await?;
    support::rejoin_record::recover(f, cut).await?;
    let mut held = hold(f, c, &mut commands, mode, prefix, cut_id, "recovered").await?;
    ensure!(held.chain != old_chain && held.file != old_state, "separate signing domains");
    let mut rows = vec![sample(f, held.saved.first).await?];
    let previous = if matches!(action, Action::Recover | Action::Invalidate) {
        Some(
            repeat(
                f,
                c,
                &mut commands,
                &mut held,
                old_suffix,
                action == Action::Invalidate,
                &mut rows,
            )
            .await?,
        )
    } else {
        None
    };
    if previous.is_some() {
        ensure!(
            held.chain != old_chain && held.file != old_state,
            "reused original signing domain"
        );
    }
    let origin = &held.start;
    let homes = &held.homes;
    let saved = &held.saved;
    let file = held.file.as_path();
    let rpc = &c.peers[0];
    let peer = &c.peers[1];
    let address = f.keys[0].address();
    let start = |i: usize, label| commands[i].start_recovered(&homes[i], label);
    let mut local;
    let fresh = rebuild.then(|| commands[0].fresh_stores("rebuilt")).transpose()?;
    let home = fresh.as_ref().unwrap_or(&homes[0]);
    let cmd = &commands[0];
    let kept = homes[0].home.join("data");
    let previous_home = || archive_files(vec![kept.clone(), homes[0].app.clone()]);
    let retired = rebuild.then(previous_home).transpose()?;
    let pending = saved.height;

    // Keep a quorum unavailable until we have the new identity or a replayed vote.
    let mut extra = None;
    if let Some(new) = &fresh {
        if later {
            let mut witness = start(2, "quorum").await?;
            wait_committed(peer, pending - 1, &mut held.partner).await?;
            wait_committed(&c.peers[2], pending - 1, &mut witness).await?;
            let (node, waiting) = land_prefix(f, cmd, new, [peer, &c.peers[2]], saved).await?;
            local = node;
            extra = Some(witness);
            rows.push(waiting);
        } else {
            held.partner.stop().await?;
            local = cmd.start_recovered(new, "observer").await?;
        }
        let settled = f.checkpoint().await?.0;
        rows.push(
            sample(f, observer(cmd, new, rpc, &address, pending, mode, settled).await?).await?,
        );
        ensure!(
            new.genesis()? == homes[0].genesis()? && saved.untouched()?,
            "replacement must keep the genesis and signing state"
        );
        eprintln!("observer mode={mode} c={cut} H={pending} target={settled} ready without key");
        if !later {
            held.partner = start(1, "continue").await?;
        }
    } else {
        local = cmd.start_recovered(home, "replayed").await?;
        rows.push(sample(f, saved.replay(cmd, home, rpc, &address).await?).await?);
    }
    local.running()?;
    ensure!(home.genesis()?.chain_id == held.chain, "changed chain after restart");
    let mut third = match extra {
        Some(node) => node,
        None => start(2, "quorum").await?,
    };
    let fourth = if rebuild { Some(start(3, "quorum").await?) } else { None };
    let decided = if rebuild { pending } else { pending + 1 };
    wait_committed(peer, decided + 1, &mut held.partner).await?;
    wait_committed(rpc, decided + 1, &mut local).await?;
    wait_committed(&c.peers[2], decided + 1, &mut third).await?;
    if rebuild {
        promoted(&commands[0], home, rpc, &address, pending).await?;
    }
    // A checkpoint bootstrap at s - 2 does not have Comet blocks at or below that floor.
    let original = if rebuild && later { &homes[1] } else { home };
    let source = if rebuild && later { peer } else { rpc };
    held.check_first(source, (cut == origin.height).then_some(old_suffix)).await?;
    retained(f, original, source, &c.peers[2], origin.height + 1, origin).await?;
    let store = Store::new(home.app.clone());
    // Check the pending height as well. Only after that round is resolved
    // do all votes for the following height come from the restarted group.
    if !rebuild {
        retained(f, home, rpc, peer, pending, origin).await?;
        ensure!(
            signed(f, peer, pending).await? == signed(f, rpc, pending).await?,
            "different signer inclusion for pending height {pending}"
        );
    }
    let (generation, applied, confirmed) = retained(f, home, rpc, peer, decided, origin).await?;
    let voted = signed(f, peer, decided).await?;
    ensure!(
        voted != rebuild && signed(f, rpc, decided).await? == voted,
        "unexpected precommit at {decided}"
    );
    let status = rpc.abci_status().await?;
    rows.push(
        sample(
            f,
            [
                mode,
                4,
                generation,
                applied,
                confirmed,
                key_loaded(rpc, &address).await?.into(),
                2 * u64::from(voted),
                f.checkpoint().await?.0,
                floor(home, &status)?,
                u64::from(status.trust_phase == TrustPhase::Ready),
            ],
        )
        .await?,
    );

    let mut fourth = match fourth {
        Some(node) => node,
        None => start(3, "quorum").await?,
    };
    let boundary = rpc.latest_height().await? + 2;
    wait_committed(&c.peers[3], boundary, &mut fourth).await?;
    wait_committed(rpc, boundary, &mut local).await?;
    local.stop().await?;
    let offline = store.load()?.context("stopped state")?;
    let owner = home.home.join("data/cs.wal/validator-key");
    let stopped = || stopped_file(file, &owner, &address, decided, offline.last_height);
    let frozen = stopped()?;
    let gap = offline.last_height + 2;
    wait_committed(peer, gap + 2, &mut held.partner).await?;
    let missed = !signed(f, peer, gap).await?;
    ensure!(
        missed &&
            !signed(f, peer, gap + 1).await? &&
            stopped()? == frozen &&
            store.load()?.context("offline")?.last_height == offline.last_height,
        "committed heights above the stopped file require the other three votes"
    );
    rows.push(
        sample(
            f,
            [
                mode,
                5,
                offline.generation,
                offline.last_height,
                gap,
                0,
                2 * u64::from(!missed),
                f.checkpoint().await?.0,
                offline.trust_root.map(|root| root.height).unwrap_or_default(),
                0,
            ],
        )
        .await?,
    );

    f.l2.restart().await?;
    let resume_at = peer.latest_height().await? + 1;
    local = commands[0].start_recovered(home, "catchup").await?;
    let returned = wait_until(
        "peer-confirmed returning signature",
        Duration::from_secs(120),
        Duration::from_millis(300),
        || async {
            let latest = peer.latest_height().await?;
            for h in resume_at..latest {
                if signed(f, peer, h).await? {
                    return Ok(Some(h))
                }
            }
            Ok(None)
        },
    )
    .await?;
    wait_committed(rpc, returned + 1, &mut local).await?;
    // Re-read every intervening height, including the gap witnessed while
    // the target was offline. Equality at the returned head alone is weaker.
    for h in offline.last_height + 1..returned {
        retained(f, home, rpc, peer, h, origin).await?;
        let included = signed(f, rpc, h).await?;
        ensure!(signed(f, peer, h).await? == included, "different vote at {h}");
        if h >= gap && h < resume_at {
            ensure!(!included, "stopped validator in commit {h}");
        }
    }
    let status = rpc.abci_status().await?;
    let (generation, applied, confirmed) = retained(f, home, rpc, peer, returned, origin).await?;
    let voted = signed(f, rpc, returned).await?;
    ensure!(
        voted && last_signed(file)? >= returned && status.trust_phase == TrustPhase::Ready,
        "caught up without a confirmed local precommit"
    );
    rows.push(
        sample(
            f,
            [
                mode,
                6,
                generation,
                applied,
                confirmed,
                key_loaded(rpc, &address).await?.into(),
                2 * u64::from(voted),
                f.checkpoint().await?.0,
                floor(home, &status)?,
                u64::from(status.trust_phase == TrustPhase::Ready),
            ],
        )
        .await?,
    );

    let mut lander = commands[0].start_lander(rpc, &f.l2.http)?;
    wait_checkpoint(f, &mut lander, returned).await?;
    lander.stop().await?;
    mine_l1_blocks(&f.anvil.provider, 3).await?;
    let (landed, hash) = f.checkpoint().await?;
    ensure!(landed >= returned && el_hash(f, landed).await? == hash, "resumed checkpoint");
    let status = wait_until(
        "authenticated resumed checkpoint",
        Duration::from_secs(100),
        Duration::from_millis(300),
        || async {
            let s = rpc.abci_status().await?;
            Ok((s.trust_phase == TrustPhase::Ready &&
                s.trust_target.as_ref().is_some_and(|t| {
                    t.generation == origin.generation && t.height == landed && t.hash == hash
                }))
            .then_some(s))
        },
    )
    .await?;
    ensure!(
        status.trust_target.as_ref().context("target")?.comet_hash ==
            Some(block_id(peer, landed).await?),
        "matched checkpoint has another Comet block ID"
    );
    rows.push(
        sample(
            f,
            [
                mode,
                7,
                status.generation,
                status.head,
                peer.latest_height().await?,
                key_loaded(rpc, &address).await?.into(),
                2 * u64::from(signed(f, peer, returned).await?),
                landed,
                floor(home, &status)?,
                u64::from(status.trust_phase == TrustPhase::Ready),
            ],
        )
        .await?,
    );
    local.stop().await?;
    fourth.stop().await?;
    third.stop().await?;
    held.partner.stop().await?;
    old.check(f).await?;
    if let Some(previous) = previous {
        previous.check(f).await?;
    }
    if let Some(initial) = retired {
        ensure!(initial == previous_home()?, "replaced recovery stores changed");
    }
    eprintln!(
        "rejoined mode={mode} c={cut} H={pending} decided={decided} stopped={} gap={gap} signed={returned} landed={landed}",
        offline.last_height
    );
    Ok(rows)
}

async fn run(prefix: u64, action: Action) -> Result<()> {
    ensure!(env::current_dir()? == Path::new(env!("CARGO_MANIFEST_DIR")), "wrong staged client");
    test_harness::init_tracing();
    let f = ContractFixture::deploy_config(4, 120).await?;
    set_interval_mining(&f.anvil.provider, 1).await?;
    let mut c = f.start_consensus().await?;
    let result = scenario(&f, &mut c, prefix, action).await;
    c.stop().await?;
    println!("ETNA {}", serde_json::to_string(&result?)?);
    Ok(())
}

#[tokio::test(flavor = "multi_thread")]
#[ignore = "docker"]
async fn native_first() -> Result<()> {
    run(0, Action::Retain).await
}

#[tokio::test(flavor = "multi_thread")]
#[ignore = "docker"]
async fn native_later() -> Result<()> {
    run(5, Action::Retain).await
}

#[tokio::test(flavor = "multi_thread")]
#[ignore = "docker"]
async fn rebuilt_first() -> Result<()> {
    run(0, Action::Rebuild).await
}

#[tokio::test(flavor = "multi_thread")]
#[ignore = "docker"]
async fn rebuilt_later() -> Result<()> {
    run(5, Action::Rebuild).await
}

#[tokio::test(flavor = "multi_thread")]
#[ignore = "docker"]
async fn second_first() -> Result<()> {
    run(0, Action::Recover).await
}

#[tokio::test(flavor = "multi_thread")]
#[ignore = "docker"]
async fn second_later() -> Result<()> {
    run(5, Action::Recover).await
}

#[tokio::test(flavor = "multi_thread")]
#[ignore = "docker"]
async fn invalidate_first() -> Result<()> {
    run(0, Action::Invalidate).await
}

#[tokio::test(flavor = "multi_thread")]
#[ignore = "docker"]
async fn invalidate_later() -> Result<()> {
    run(5, Action::Invalidate).await
}

#[tokio::test(flavor = "multi_thread")]
#[ignore = "docker"]
async fn from_model() -> Result<()> {
    let (prefix, action): (u64, String) = serde_json::from_str(&env::var("ETNA_REJOIN")?)?;
    ensure!(matches!(prefix, 0 | 4), "unexpected recovery prefix");
    let action = match action.as_str() {
        "retain" => Action::Retain,
        "rebuild" => Action::Rebuild,
        "recover" => Action::Recover,
        "invalidate" => Action::Invalidate,
        _ => anyhow::bail!("unknown recovery action {action}"),
    };
    run(prefix, action).await
}
