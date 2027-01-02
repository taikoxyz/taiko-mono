//! One validator, same execution node and identity, before and after a real recovery.
//! Only the operator's installation is scripted. The old pair must exit by itself.

#[path = "interrupted.rs"]
mod interrupted;
#[path = "retired.rs"]
mod retired;

use abci::genesis::{GenesisConsensusParams, GenesisValidator};
use test_harness::{init_signing_state, signing_state_path};

use super::*;
use crate::{
    signer_progress::{self, Progress},
    support::{process::wait, rejoin_record, rejoin_vote::observe, validator_store::app_dir},
};

type Reading = [u64; 19];

const FATAL_FILE: &str = "fatal-evidence.txt";
const RETIRED: &str = "safety halt: generation 0 superseded by 1 on own finalized L1: \
    move the app data directory and CometBFT's data directory aside, then start again";

fn old_signer(
    c: &ContractConsensus,
    f: &ContractFixture,
    old: &Installed,
    cut: u64,
) -> Result<Progress> {
    let disk = Store::new(old.app.clone()).load()?.context("old app")?;
    ensure!(disk.chain_id == c.chain_id && disk.recovery.is_none(), "wrong original domain");
    signer_progress::sample(
        &c.signing_state_path(0),
        &old.home.join("data/cs.wal/validator-key"),
        &f.keys[0].address(),
        cut + 1,
        disk.last_height,
    )
}

struct Timeline<'a> {
    f: &'a ContractFixture,
    c: &'a ContractConsensus,
    old: Installed,
    signer: Progress,
    cancel: u64,
    retry: u64,
    rows: Vec<Vec<u64>>,
    gap: Option<retired::Gap>,
}

impl Timeline<'_> {
    // Publication is always sampled on the original home, even after the switch.
    async fn emit(
        &mut self,
        [event, domain, local, comet, ready, key, vote, voters]: [u64; 8],
        exits: [u64; 2],
    ) -> Result<()> {
        let a = rejoin_record::authority(self.f).await?;
        let cut = self.f.checkpoint().await?.0;
        let current = old_signer(self.c, self.f, &self.old, cut)?;
        let continuity = current.continues(&self.signer);
        self.signer = current;
        let evidence = self.old.app.join(FATAL_FILE);
        let old_fatal = evidence.try_exists()?;
        ensure!(old_fatal == (event >= 3), "unexpected fatal evidence at event {event}");
        if old_fatal {
            ensure!(
                fs::read(evidence)? == RETIRED.as_bytes(),
                "wrong retired evidence at event {event}"
            );
        }
        let published = self
            .old
            .app
            .join(abci::store::START_DIR)
            .join(abci::app::start::GENESIS_FILE)
            .try_exists()?;
        let reading: Reading = [
            self.cancel,
            self.retry,
            event,
            a.generation,
            a.nonce,
            a.record.start_height,
            cut,
            published.into(),
            domain,
            local,
            comet,
            ready,
            key,
            vote,
            voters,
            exits[0],
            exits[1],
            continuity.is_ok().into(),
            old_fatal.into(),
        ];
        let mut row = reading.to_vec();
        if let Some(gap) = &self.gap {
            gap.sample(&mut row)?;
        }
        self.rows.push(row);
        continuity.context("old signer changed during cutover")
    }

    async fn retire(&mut self, cmd: &Commands, id: B256) -> Result<RecoveryStart> {
        let f = self.f;
        let c = self.c;
        let (cut, root) = f.checkpoint().await?;
        let rpc = &c.peers[0];
        let address = f.keys[0].address();
        let mut live = cmd.start_recovered(&self.old, "active").await?;
        for i in 0..=self.cancel {
            if i == 1 {
                rejoin_record::invalidate(f).await?;
            }
            let p = &f.anvil.provider;
            let after = p.get_block_number().await?;
            mine_l1_blocks(p, 3).await?;
            let (status, target, comet, key) =
                wait(&mut live, "active validator after refresh", 75, || async {
                    let status = rpc.abci_status().await?;
                    let t = status.trust_target.clone().context("no live target")?;
                    let comet = rpc.latest_height().await?;
                    let key = key_loaded(rpc, &address).await?;
                    Ok((t.l1_number >= after &&
                        status.trust_phase == TrustPhase::Ready &&
                        status.head == comet &&
                        key)
                        .then_some((status, t, comet, key)))
                })
                .await?;
            let header =
                p.get_block_by_number(target.l1_number.into()).await?.context("own L1 block")?;
            ensure!(
                target.l1_hash == header.header.hash &&
                    target.inbox == f.inbox &&
                    target.height == cut &&
                    target.hash == root &&
                    target.comet_hash == Some(id) &&
                    target.generation == status.generation &&
                    status.head >= cut + 3 &&
                    rejoin_record::counters(
                        f,
                        Some(alloy_eips::BlockId::number(target.l1_number))
                    )
                    .await? ==
                        (status.generation, i),
                "old validator has not authenticated this checkpoint and nonce"
            );
            live.running()?;
            self.emit(
                [
                    i + 1,
                    status.generation,
                    status.head,
                    comet,
                    (status.trust_phase == TrustPhase::Ready).into(),
                    key.into(),
                    0,
                    0,
                ],
                [0, 0],
            )
            .await?;
        }

        let mut a = rejoin_record::recover(f, cut).await?;
        let exits = live.superseded(0, a.generation).await?;
        let store = Store::new(self.old.app.clone());
        let disk = store.load()?.context("retired app")?;
        self.emit([3, disk.generation, disk.last_height, 0, 0, 0, 0, 0], exits).await?;

        if self.retry == 1 {
            self.retry_old(cmd, "refused").await?;
        }
        if let Some(action) = self.gap.as_ref().map(|gap| gap.action) {
            a = self.while_absent(a, action).await?;
            self.retry_old(cmd, "after-gap").await?;
        }
        Ok(RecoveryStart {
            generation: a.generation,
            height: cut,
            l1_number: a.record.l1_number,
            el_hash: root,
            comet_hash: id,
            fallback_keys_hash: a.record.fallback_keys_hash,
            max_anchor_age: a.record.max_anchor_age,
        })
    }

    async fn retry_old(&mut self, cmd: &Commands, label: &str) -> Result<()> {
        let file = self.c.signing_state_path(0);
        let store = Store::new(self.old.app.clone());
        // The failed startup withdraws its transient publication. Compare every
        // other persistent file before taking the full archive for installation.
        let kept = || -> Result<_> {
            let mut files = archive_files(vec![self.old.home.join("data"), self.old.app.clone()])?;
            files.retain(|(name, _)| !name.starts_with(store.start_dir()));
            Ok((files, fs::read(&file)?))
        };
        let before = kept()?;
        let error = cmd
            .start_recovered(&self.old, label)
            .await
            .err()
            .context("superseded store unexpectedly resumed")?;
        let dir = cmd.dir.path();
        // App::new rejects the recorded halt before the stale-generation
        // check for a clean store can run.
        let reason = format!(
            "Error: safety halt: persisted fatal evidence requires operator repair: {RETIRED}"
        );
        let log = fs::read_to_string(dir.join(format!("{label}-app.log")))?;
        ensure!(
            error.is::<test_harness::Fatal>() &&
                log.lines().any(|line| line == reason) &&
                !dir.join(format!("{label}-comet.log")).try_exists()? &&
                !store.start_dir().try_exists()? &&
                kept()? == before,
            "unexpected result of retry: {error:#}"
        );
        let disk = store.load()?.context("refused app")?;
        self.emit([4, disk.generation, disk.last_height, 0, 0, 0, 0, 0], [0, 0]).await?;
        Ok(())
    }

    async fn replace(
        &mut self,
        commands: &mut [Commands],
        start: RecoveryStart,
        old_suffix: B256,
        stops: interrupted::Stops,
    ) -> Result<()> {
        let f = self.f;
        let c = self.c;
        let cut = start.height;
        let archive = Archive::freeze(
            f,
            0,
            (0..4).flat_map(|i| [c.comet_home(i).join("data"), app_dir(c, i)]).collect(),
            (0..4).map(|i| c.signing_state_path(i)).collect(),
        )
        .await?;
        let homes: Vec<_> = commands
            .iter_mut()
            .map(|cmd| {
                cmd.start_height = cut;
                let home = cmd.fresh_stores("replacement")?;
                ensure!(
                    !home.app.try_exists()? && !home.home.join("data").try_exists()?,
                    "not fresh"
                );
                for path in ["config/config.toml", "config/node_key.json"] {
                    ensure!(
                        fs::read(cmd.old_home.join(path))? == fs::read(home.home.join(path))?,
                        "changed {path}"
                    );
                }
                Ok(home)
            })
            .collect::<Result<_>>()?;
        let chain = abci::rules::chain_id_for(&f.params, start.generation)?;
        let dir = commands[0].key_dir.as_deref().context("validator key")?;
        let file = signing_state_path(dir, &chain);
        ensure!(
            chain != c.chain_id && file != c.signing_state_path(0) && !file.try_exists()?,
            "shared signer domain"
        );
        init_signing_state(dir, &chain)?;
        ensure!(last_signed(&file)? == 0, "nonempty signing state");
        let clean = || -> Result<()> {
            for home in &homes {
                ensure!(
                    !home.app.join(FATAL_FILE).try_exists()?,
                    "fatal evidence in replacement app"
                );
            }
            Ok(())
        };
        clean()?;
        archive.check(f).await?;
        self.emit([5, start.generation, 0, 0, 0, 0, 0, 0], [0, 0]).await?;

        let rpc = &c.peers[0];
        let peer = &c.peers[1];
        let address = f.keys[0].address();
        let installed = if stops.genesis {
            Some(self.stop_app(&commands[0], &homes[0], &file, &archive, &start).await?)
        } else {
            None
        };
        let launch = |i: usize| commands[i].start_recovered(&homes[i], "replacement");
        let mut local = launch(0).await?;
        let mut partner = launch(1).await?;
        let genesis = homes[0].genesis()?;
        let record = rejoin_record::record(f, start.generation).await?;
        let time = tendermint::Time::from_unix_timestamp(i64::try_from(record.l1_timestamp)?, 0)?;
        let validators: Vec<_> =
            f.fallback_keys.keys().iter().map(|k| GenesisValidator::new(*k)).collect();
        ensure!(
            genesis == homes[1].genesis()? &&
                genesis.chain_id == chain &&
                genesis.initial_height == (cut + 1).to_string() &&
                genesis.genesis_time.parse::<tendermint::Time>()? == time &&
                genesis.app_hash == alloy_primitives::hex::encode_upper(start.el_hash) &&
                genesis.consensus_params == GenesisConsensusParams::etna() &&
                genesis.validators == validators,
            "recovered genesis does not match L1"
        );
        // No third validator until the first pending height has been observed.
        let pending = observe(&homes[0], rpc, &file, &address, cut).await?;
        let vote = last_signed(&file)?;
        let disk = Store::new(homes[0].app.clone()).load()?.context("new generation")?;
        ensure!(
            disk.recovery.as_ref() == Some(&start) &&
                disk.chain_id == chain &&
                pending.target == cut &&
                pending.floor == 0 &&
                vote == cut + 1 &&
                fs::read_to_string(homes[0].home.join("data/cs.wal/validator-key"))? == address,
            "wrong first vote or domain"
        );
        if let Some((original, state)) = installed {
            ensure!(genesis == original && disk == state, "changed start after app interruption");
        }
        local.running()?;
        partner.running()?;
        clean()?;
        archive.check(f).await?;
        self.emit(
            [
                6,
                pending.generation,
                pending.head,
                pending.comet,
                pending.ready.into(),
                pending.loaded.into(),
                vote,
                0,
            ],
            [0, 0],
        )
        .await?;

        if stops.pending {
            self.restart_pair(&commands[0], &homes[0], &file, &archive, &mut local, &mut partner)
                .await?;
        }
        let mut third = launch(2).await?;
        wait_committed(rpc, cut + 2, &mut local).await?;
        wait_committed(peer, cut + 2, &mut partner).await?;
        wait_committed(&c.peers[2], cut + 2, &mut third).await?;
        let (generation, at, _) = retained(f, &homes[0], rpc, peer, cut + 1, &start).await?;
        let (_, _, successor) = retained(f, &homes[0], rpc, peer, cut + 2, &start).await?;
        let votes = signers(f, rpc, at).await?;
        ensure!(
            votes == signers(f, peer, at).await? &&
                votes == (0..3).map(|i| f.keys[i].pubkey().address()).collect::<BTreeSet<_>>(),
            "first commit lacks a canonical signature"
        );
        let block = rpc.call("block", &[("height", at.to_string())]).await?;
        let block: tendermint::Block = serde_json::from_value(block["block"].clone())?;
        let env = rpc.envelope(at).await?;
        ensure!(
            block.header.chain_id.as_str() == chain &&
                block.header.time == time &&
                block.header.height.value() == at &&
                block.header.last_block_id.is_none() &&
                block.last_commit.is_none() &&
                env.block.header.parent_hash == start.el_hash &&
                env.block.header.hash_slow() != old_suffix &&
                env.anchor.context("first anchor")?.l1_header.number() >= start.l1_number,
            "wrong recovered Comet or EL lineage"
        );
        let status = rpc.abci_status().await?;
        ensure!(status.generation == generation && status.head >= successor, "wrong active app");
        let key = key_loaded(rpc, &address).await?;
        clean()?;
        self.emit(
            [
                7,
                generation,
                at,
                successor,
                (status.trust_phase == TrustPhase::Ready).into(),
                key.into(),
                at,
                votes.len() as u64,
            ],
            [0, 0],
        )
        .await?;
        third.stop().await?;
        partner.stop().await?;
        local.stop().await?;
        clean()?;
        archive.check(f).await
    }
}

async fn timeline(
    f: &ContractFixture,
    c: &mut ContractConsensus,
    cancel: u64,
    retry: u64,
    stops: interrupted::Stops,
    action: Option<u64>,
) -> Result<Vec<Vec<u64>>> {
    let mut commands: Vec<_> =
        (0..3).map(|i| Commands::for_node(f, c, i)).collect::<Result<_>>()?;
    for cmd in &mut commands {
        cmd.lander = false;
        cmd.start_height = 0;
    }
    c.wait_for_height(6).await?;
    let mut lander = commands[0].start_lander(&c.cmt, &f.l2.http)?;
    wait_checkpoint(f, &mut lander, 6).await?;
    lander.stop().await?;
    mine_l1_blocks(&f.anvil.provider, 3).await?;
    let (cut, root) = f.checkpoint().await?;
    c.wait_for_height(cut + 3).await?;
    wait_until(
        "settlement on every EL",
        Duration::from_secs(45),
        Duration::from_millis(150),
        || async {
            support::rejoin_prefix::check_all(f, c, cut, root).await?;
            Ok(Some(()))
        },
    )
    .await?;
    let id = block_id(&c.cmt, cut).await?;
    let old_suffix = el_hash(f, cut + 1).await?;
    // Switch from the fixture's in-process app to an owned CLI process on
    // the same G0 stores before sampling. One validator cannot advance the tip.
    for i in 0..4 {
        c.stop_node(i).await;
    }
    let old = Installed { home: c.comet_home(0), app: app_dir(c, 0) };
    // The CLI helper can initialize a missing FilePV. Require the original
    // state at the exact path it will select before calling it.
    let dir = commands[0].key_dir.as_deref().context("original validator key")?;
    ensure!(
        c.signing_state_path(0).canonicalize()? ==
            signing_state_path(dir, &c.chain_id).canonicalize()?,
        "wrong original signer path"
    );
    let signer = old_signer(c, f, &old, cut)?;
    let gap = action.map(|n| retired::Gap::new(&commands[0], n)).transpose()?;
    let mut trace = Timeline { f, c, old, signer, cancel, retry, rows: Vec::new(), gap };
    let start = trace.retire(&commands[0], id).await?;
    trace.replace(&mut commands, start, old_suffix, stops).await?;
    Ok(trace.rows)
}

async fn exercise(cancel: u64, retry: u64, stops: interrupted::Stops) -> Result<()> {
    exercise_with_gap(cancel, retry, stops, None).await
}

async fn exercise_with_gap(
    cancel: u64,
    retry: u64,
    stops: interrupted::Stops,
    action: Option<u64>,
) -> Result<()> {
    ensure!(env::current_dir()? == Path::new(env!("CARGO_MANIFEST_DIR")), "wrong staged client");
    test_harness::init_tracing();
    let f = ContractFixture::deploy_config(4, 120).await?;
    set_interval_mining(&f.anvil.provider, 1).await?;
    let mut c = f.start_consensus().await?;
    let result = timeline(&f, &mut c, cancel, retry, stops, action).await;
    c.stop().await?;
    println!("ETNA {}", serde_json::to_string(&result?)?);
    Ok(())
}

#[tokio::test(flavor = "multi_thread")]
#[ignore = "docker"]
async fn retry() -> Result<()> {
    exercise(0, 1, interrupted::Stops::default()).await
}

#[tokio::test(flavor = "multi_thread")]
#[ignore = "docker"]
async fn invalidate() -> Result<()> {
    exercise(1, 0, interrupted::Stops::default()).await
}

#[tokio::test(flavor = "multi_thread")]
#[ignore = "docker"]
async fn from_model() -> Result<()> {
    let [cancel, retry]: [u64; 2] = serde_json::from_str(&env::var("ETNA_CUTOVER")?)?;
    ensure!(cancel == retry && retry <= 1, "unknown cutover");
    exercise(cancel, retry, interrupted::Stops::default()).await
}
