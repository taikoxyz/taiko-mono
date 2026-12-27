//! Install a fresh generation, hold a prevote and optionally retire it at that height.

use std::{fs, path::PathBuf, time::Duration};

use abci::{
    Store,
    app::trust::TrustPhase,
    generation::RecoveryStart,
    genesis::{GenesisConsensusParams, GenesisValidator},
};
use alloy_primitives::B256;
use alloy_provider::Provider;
use anyhow::{Context, Result, ensure};
use test_harness::{CmtClient, ContractConsensus, mine_l1_blocks, signing_state_path, wait_until};

use super::{
    process::{Liveness, wait_checkpoint},
    recovery::{Commands, Installed, RecoveredNode, wait_committed},
    rejoin_prefix,
    rejoin_record::{authority, counters, invalidate, record, recover},
    rejoin_vote::{Saved, key_loaded, pause},
};
use crate::{Row, archive_files, block_id, contracts_support::ContractFixture, el_hash};

// Client fields, then Inbox generation, nonce, start and the two observed exit codes.
pub type Observed = [u64; 15];

/// Bind the client sample to the actual Inbox counters and fixed generation start.
pub async fn sample(f: &ContractFixture, row: Row) -> Result<Observed> {
    capture(f, row, [0, 0]).await
}

async fn capture(f: &ContractFixture, row: Row, codes: [u64; 2]) -> Result<Observed> {
    let a = authority(f).await?;
    ensure!(
        a.generation == row[2] + u64::from(row[1] == 10) && f.checkpoint().await?.0 == row[7],
        "L1 differs from the sampled generation or checkpoint at event {}",
        row[1]
    );
    let mut result = [0; 15];
    result[..10].copy_from_slice(&row);
    result[10..].copy_from_slice(&[
        a.generation,
        a.nonce,
        a.record.start_height,
        codes[0],
        codes[1],
    ]);
    Ok(result)
}

/// Every active home in this generation is stopped before the next one starts.
pub struct Held {
    pub homes: Vec<Installed>,
    pub partner: RecoveredNode,
    pub saved: Saved,
    pub chain: String,
    pub file: PathBuf,
    pub start: RecoveryStart,
    timestamp: tendermint::Time,
}

pub async fn hold(
    f: &ContractFixture,
    c: &ContractConsensus,
    commands: &mut [Commands],
    mode: u64,
    prefix: u64,
    cut_id: B256,
    label: &str,
) -> Result<Held> {
    let (cut, root) = f.checkpoint().await?;
    ensure!(root == el_hash(f, cut).await?, "EL and L1 at cut {cut}");
    let a = authority(f).await?;
    ensure!(a.record.start_height == cut, "checkpoint changed before launch");
    let start = RecoveryStart {
        generation: a.generation,
        height: cut,
        l1_number: a.record.l1_number,
        el_hash: root,
        comet_hash: cut_id,
        fallback_keys_hash: a.record.fallback_keys_hash,
        max_anchor_age: a.record.max_anchor_age,
    };
    let homes: Vec<_> = commands
        .iter_mut()
        .map(|cmd| {
            cmd.start_height = cut;
            cmd.lander = false;
            cmd.fresh_stores(label)
        })
        .collect::<Result<_>>()?;
    let launch = |i: usize| commands[i].start_recovered(&homes[i], label);
    let mut local = launch(0).await?;
    let partner = launch(1).await?;
    let genesis = homes[0].genesis()?;
    let timestamp =
        tendermint::Time::from_unix_timestamp(i64::try_from(a.record.l1_timestamp)?, 0)?;
    let chain = abci::rules::chain_id_for(&f.params, a.generation)?;
    let file = signing_state_path(commands[0].key_dir.as_deref().context("validator")?, &chain);
    let validators: Vec<_> =
        f.fallback_keys.keys().iter().map(|k| GenesisValidator::new(*k)).collect();
    ensure!(
        genesis == homes[1].genesis()? &&
            genesis.chain_id == chain &&
            genesis.initial_height == (cut + 1).to_string() &&
            genesis.genesis_time.parse::<tendermint::Time>()? == timestamp &&
            genesis.app_hash == alloy_primitives::hex::encode_upper(root) &&
            genesis.consensus_params == GenesisConsensusParams::etna() &&
            genesis.validators == validators,
        "genesis differs from L1 record or deployment domain"
    );
    if prefix > 0 {
        let mut third = launch(2).await?;
        // Leave the fourth EL on generation 0 in both moving-cut cases.
        let mut fourth = if matches!(mode, 6 | 8) { None } else { Some(launch(3).await?) };
        wait_committed(&c.peers[0], cut + prefix, &mut local).await?;
        if let Some(node) = &mut fourth {
            node.stop().await?;
        }
        third.stop().await?;
    }
    let saved =
        pause(&commands[0], &homes[0], &c.peers[0], &mut local, &f.keys[0].address(), mode).await?;
    let disk = Store::new(homes[0].app.clone()).load()?.context("generation start")?;
    ensure!(
        disk.recovery.as_ref() == Some(&start) &&
            (if prefix == 0 {
                saved.height == cut + 1
            } else {
                saved.height >= cut + prefix + 1
            }),
        "wrong recovery boundary at H={}",
        saved.height
    );
    Ok(Held { homes, partner, saved, chain, file, start, timestamp })
}

impl Held {
    /// At a generation boundary the EL parent survives. Comet links to its new genesis.
    pub async fn check_first(&self, source: &CmtClient, old_suffix: Option<B256>) -> Result<()> {
        let h = self.start.height + 1;
        let first = source.call("block", &[("height", h.to_string())]).await?;
        let first: tendermint::Block = serde_json::from_value(first["block"].clone())?;
        ensure!(
            first.header.chain_id.as_str() == self.chain &&
                first.header.height.value() == h &&
                first.header.time == self.timestamp &&
                first.header.last_block_id.is_none() &&
                first.last_commit.is_none(),
            "first recovered block links to the new genesis"
        );
        let env = source.envelope(h).await?;
        ensure!(
            env.block.header.parent_hash == self.start.el_hash &&
                Some(env.block.header.hash_slow()) != old_suffix &&
                env.anchor.context("first anchor")?.l1_header.number() >= self.start.l1_number,
            "recovered EL suffix and anchor floor"
        );
        Ok(())
    }
}

/// Freeze app data, Comet data and each signer's chain-specific state file.
pub struct Archive {
    dirs: Vec<PathBuf>,
    stores: Vec<(PathBuf, Vec<u8>)>,
    files: Vec<(PathBuf, Vec<u8>)>,
    generation: u64,
    record: abci::types::GenerationRecord,
}

impl Archive {
    pub async fn freeze(
        f: &ContractFixture,
        generation: u64,
        dirs: Vec<PathBuf>,
        files: Vec<PathBuf>,
    ) -> Result<Self> {
        let stores = archive_files(dirs.clone())?;
        let files = files
            .into_iter()
            .map(|path| Ok((path.clone(), fs::read(path)?)))
            .collect::<Result<_>>()?;
        Ok(Self { dirs, stores, files, generation, record: record(f, generation).await? })
    }

    pub async fn check(&self, f: &ContractFixture) -> Result<()> {
        ensure!(
            self.stores == archive_files(self.dirs.clone())? &&
                self.record == record(f, self.generation).await?,
            "generation {} stores or L1 record changed",
            self.generation
        );
        for (file, frozen) in &self.files {
            ensure!(
                fs::read(file)? == *frozen,
                "generation {} signing state changed",
                self.generation
            );
        }
        Ok(())
    }
}

/// A nonce invalidation is meaningful only after the old peer has
/// authenticated an L1 block from at least that operation. Require the same
/// height, hashes, active generation and validator identity on both polls.
async fn live_peer(
    f: &ContractFixture,
    peer: &CmtClient,
    held: &mut Held,
    event: u64,
    id: B256,
) -> Result<Observed> {
    let (tip, hash) = f.checkpoint().await?;
    let p = &f.anvil.provider;
    let after = p.get_block_number().await?;
    mine_l1_blocks(p, 3).await?;
    let (status, target) = wait_until(
        "peer has authenticated the latest checkpoint on its own L1",
        Duration::from_secs(45),
        Duration::from_millis(200),
        || async {
            let status = peer.abci_status().await?;
            let target = status.trust_target.clone().context("no trust target")?;
            Ok((target.l1_number >= after && status.trust_phase == TrustPhase::Ready)
                .then_some((status, target)))
        },
    )
    .await?;
    let header = p.get_block_by_number(target.l1_number.into()).await?.context("peer L1 block")?;
    let a = authority(f).await?;
    let key = key_loaded(peer, &f.keys[1].address()).await?;
    held.partner.running()?;
    ensure!(
        held.saved.untouched()? &&
            key &&
            target.l1_hash == header.header.hash &&
            target.height == tip &&
            target.hash == hash &&
            target.comet_hash == Some(id) &&
            target.inbox == f.inbox &&
            target.generation == held.start.generation &&
            status.generation == target.generation &&
            status.head == tip &&
            counters(f, Some(alloy_eips::BlockId::number(target.l1_number))).await? ==
                (a.generation, a.nonce),
        "old peer did not preserve its trust target or key at event {event}"
    );
    sample(
        f,
        [
            held.saved.first[0],
            event,
            status.generation,
            status.head,
            peer.latest_height().await?,
            key.into(),
            0,
            target.height,
            crate::floor(&held.homes[1], &status)?,
            u64::from(status.trust_phase == TrustPhase::Ready),
        ],
    )
    .await
}

/// Read from the stopped peer's stores after both owned processes have exited.
async fn closed_peer(f: &ContractFixture, held: &mut Held, new: u64) -> Result<Observed> {
    let codes = held.partner.superseded(held.start.generation, new).await?;
    let disk = Store::new(held.homes[1].app.clone()).load()?.context("retired peer")?;
    ensure!(
        held.saved.untouched()? &&
            disk.last_height + 1 == held.saved.height &&
            disk.recovery.as_ref() == Some(&held.start) &&
            disk.chain_id == held.chain,
        "retired peer or pending vote changed"
    );
    capture(
        f,
        [
            held.saved.first[0],
            10,
            disk.generation,
            disk.last_height,
            0,
            0,
            0,
            f.checkpoint().await?.0,
            disk.trust_root.map(|r| r.height).unwrap_or_default(),
            0,
        ],
        codes,
    )
    .await
}

/// Settle the whole committed prefix if there is one. The next generation
/// must issue its first vote at precisely the previous undecided height.
pub async fn repeat(
    f: &ContractFixture,
    c: &ContractConsensus,
    commands: &mut [Commands],
    held: &mut Held,
    old_suffix: B256,
    cancel: bool,
    rows: &mut Vec<Observed>,
) -> Result<Archive> {
    let tip = held.saved.height - 1;
    let mode = held.saved.first[0];
    let later = tip > held.start.height;
    let peer = &c.peers[1];
    let id = if later {
        wait_committed(peer, tip, &mut held.partner).await?;
        ensure!(peer.latest_height().await? == tip, "unexpected peer prefix");
        held.check_first(peer, Some(old_suffix)).await?;
        for h in held.start.height + 1..=tip {
            crate::stored(f, &held.homes[0], peer, h, &held.start).await?;
        }
        let mut lander = commands[1].start_lander(peer, &commands[1].l2_http)?;
        wait_checkpoint(f, &mut lander, tip).await?;
        lander.stop().await?;
        mine_l1_blocks(&f.anvil.provider, 3).await?;
        block_id(peer, tip).await?
    } else {
        held.start.comet_hash
    };
    let hash = el_hash(f, tip).await?;
    ensure!(f.checkpoint().await? == (tip, hash), "wrong second checkpoint");
    if later {
        rejoin_prefix::prepare(f, c, commands, peer, &held.start, tip, hash).await?;
    }
    rejoin_prefix::check_all(f, c, tip, hash).await?;
    rows.push(live_peer(f, peer, held, 8, id).await?);
    if cancel {
        invalidate(f).await?;
        rows.push(live_peer(f, peer, held, 9, id).await?);
    }
    let second = recover(f, tip).await?;
    rows.push(closed_peer(f, held, second.generation).await?);
    let mut dirs = Vec::new();
    let mut files = Vec::new();
    for (cmd, home) in commands.iter().zip(&held.homes).take(if later { 3 } else { 2 }) {
        dirs.extend([home.app.clone(), home.home.join("data")]);
        let keys = cmd.key_dir.as_deref().context("validator")?;
        files.push(signing_state_path(keys, &held.chain));
    }
    let archived = Archive::freeze(f, held.start.generation, dirs, files).await?;
    let next = hold(f, c, commands, mode, 0, id, "second").await?;
    ensure!(
        next.start.generation == held.start.generation + 1 &&
            next.saved.height == held.saved.height &&
            next.file != held.file &&
            next.chain != held.chain &&
            held.saved.untouched()? &&
            fs::read(&next.file)? != fs::read(&held.file)?,
        "previous generation or pending height changed"
    );
    archived.check(f).await?;
    rows.push(sample(f, next.saved.first).await?);
    eprintln!(
        "second mode={mode} cut={} tip={tip} H={} invalidated={cancel}",
        held.start.height, held.saved.height
    );
    *held = next;
    Ok(archived)
}
