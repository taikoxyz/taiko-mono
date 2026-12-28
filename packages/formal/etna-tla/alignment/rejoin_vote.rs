//! Link a local prevote in the stopped WAL to both live consensus processes.

use std::{
    fs,
    path::{Path, PathBuf},
    process::Command,
    time::Duration,
};

use abci::{Store, app::trust::TrustPhase};
use anyhow::{Context, Result, ensure};
use serde_json::Value;
use test_harness::{CmtClient, signing_state_path, wait_until};

use super::recovery::{Commands, Installed, RecoveredNode};
use crate::Row;

pub fn last_signed(file: &Path) -> Result<u64> {
    signing_height(&fs::read(file)?)
}

fn signing_height(bytes: &[u8]) -> Result<u64> {
    let state: Value = serde_json::from_slice(bytes)?;
    Ok(state["height"].as_str().context("FilePV height")?.parse()?)
}

/// At the second stop the saved height still covers the witnessed vote,
/// and only this home owns the pending round at head + 1.
pub fn stopped_file(
    file: &Path,
    owner: &Path,
    address: &str,
    decided: u64,
    head: u64,
) -> Result<Vec<u8>> {
    let raw = fs::read(file)?;
    let last = signing_height(&raw)?;
    ensure!((decided..=head + 1).contains(&last), "unexpected FilePV height {last} at head {head}");
    ensure!(fs::read_to_string(owner)? == address, "WAL owner changed");
    Ok(raw)
}

#[test]
fn stopped_signer_keeps_history_and_owner() -> Result<()> {
    let dir = tempfile::tempdir()?;
    let file = dir.path().join("state.json");
    let owner = dir.path().join("validator-key");
    let address = "01".repeat(20);
    let observe = || stopped_file(&file, &owner, &address, 8, 12);
    fs::write(&owner, &address)?;
    for (last, valid) in [(0, false), (7, false), (8, true), (12, true), (13, true), (14, false)] {
        fs::write(&file, serde_json::json!({"height":last.to_string()}).to_string())?;
        assert_eq!(observe().is_ok(), valid, "last height {last}");
    }
    fs::write(&file, r#"{"height":"13"}"#)?;
    fs::write(&owner, "02".repeat(20))?;
    assert!(observe().is_err());
    fs::remove_file(&owner)?;
    assert!(observe().is_err());
    Ok(())
}

pub async fn key_loaded(rpc: &CmtClient, address: &str) -> Result<bool> {
    let response = rpc.call("status", &[]).await?;
    let live = response["validator_info"]["address"].as_str().context("live validator address")?;
    ensure!(
        live.len() == address.len() && live.bytes().all(|b| b.is_ascii_hexdigit()),
        "invalid validator address"
    );
    Ok(live == address)
}

pub(crate) struct Pending {
    pub(crate) head: u64,
    pub(crate) comet: u64,
    round: u64,
    vote: String,
    pub(crate) generation: u64,
    pub(crate) loaded: bool,
    pub(crate) target: u64,
    pub(crate) floor: u64,
    pub(crate) ready: bool,
}

pub(crate) async fn observe(
    home: &Installed,
    rpc: &CmtClient,
    file: &Path,
    address: &str,
    cut: u64,
) -> Result<Pending> {
    wait_until(
        "two validators awaiting quorum",
        Duration::from_secs(100),
        Duration::from_millis(200),
        || async {
            let status = rpc.abci_status().await?;
            let target = status.trust_target.as_ref().context("trust target")?;
            ensure!(
                status.trust_phase == TrustPhase::Ready &&
                    target.height == cut &&
                    target.generation == status.generation,
                "not ready at recovery"
            );
            let state: Value = serde_json::from_slice(&fs::read(file)?)?;
            let height = state["height"].as_str().context("signing height")?.parse::<u64>()?;
            let round = state["round"].as_u64().context("signing round")?;
            ensure!(state["step"] == 2 && height == status.head + 1, "no pending prevote");
            // Before the first commit /validators defaults to BlockStore.Height()+1
            // (1), which is below the recovered InitialHeight. Read one round snapshot.
            let data = rpc.call("dump_consensus_state", &[]).await?;
            let rs = &data["round_state"];
            ensure!(
                rs["height"] == height.to_string() && rs["round"] == round && rs["step"] == 4,
                "not at Prevote: {} / {} / {}",
                rs["height"],
                rs["round"],
                rs["step"]
            );
            let votes =
                rs["votes"][round as usize]["prevotes"].as_array().context("live prevotes")?;
            let member = rs["validators"]["validators"]
                .as_array()
                .context("round validators")?
                .iter()
                .position(|v| v["address"] == address)
                .context("validator in active set")?;
            let vote = votes.get(member).and_then(Value::as_str).context("own prevote")?;
            ensure!(vote.starts_with("Vote{"), "own vote not in vote set yet");
            Ok(Some(Pending {
                head: status.head,
                comet: rpc.latest_height().await?,
                round,
                vote: vote.into(),
                generation: status.generation,
                target: target.height,
                floor: crate::floor(home, &status)?,
                ready: status.trust_phase == TrustPhase::Ready,
                loaded: key_loaded(rpc, address).await?,
            }))
        },
    )
    .await
}

/// Keep fewer than three voting peers online until the observer has reported its identity.
pub async fn observer(
    cmd: &Commands,
    home: &Installed,
    rpc: &CmtClient,
    address: &str,
    height: u64,
    mode: u64,
    target: u64,
) -> Result<Row> {
    let reason = format!("the key signed height {height} with other stores");
    let (status, comet, loaded) = wait_until(
        "ready app with key held back",
        Duration::from_secs(60),
        Duration::from_millis(200),
        || async {
            let log = fs::read_to_string(cmd.dir.path().join("observer-comet.log"))?;
            let s = rpc.abci_status().await?;
            if !log.contains(&reason) || s.trust_phase != TrustPhase::Ready {
                return Ok(None)
            }
            Ok(Some((s, rpc.latest_height().await?, key_loaded(rpc, address).await?)))
        },
    )
    .await?;
    let trust = status.trust_target.as_ref().context("observer trust target")?;
    ensure!(
        !loaded &&
            status.head == target &&
            comet == (if target == cmd.start_height { 0 } else { target }) &&
            trust.height == target &&
            trust.generation == status.generation &&
            !home.home.join("data/cs.wal/validator-key").try_exists()?,
        "new home may only observe until the last signed height commits"
    );
    let log = fs::read_to_string(cmd.dir.path().join("observer-comet.log"))?;
    ensure!(
        !log.contains("the node starts with the validator key") &&
            !log.contains("restarting with the validator key"),
        "observer admitted its key early"
    );
    Ok([
        mode,
        3,
        status.generation,
        status.head,
        comet,
        loaded.into(),
        0,
        trust.height,
        crate::floor(home, &status)?,
        u64::from(status.trust_phase == TrustPhase::Ready),
    ])
}

pub async fn promoted(
    cmd: &Commands,
    home: &Installed,
    rpc: &CmtClient,
    address: &str,
    height: u64,
) -> Result<()> {
    wait_until(
        "observer re-executes with the validator key",
        Duration::from_secs(100),
        Duration::from_millis(200),
        || async {
            let log = fs::read_to_string(cmd.dir.path().join("observer-comet.log"))?;
            let (_, after) = log
                .split_once("restarting with the validator key")
                .context("waiting for launcher restart")?;
            let status = rpc.abci_status().await?;
            Ok((after.contains("the node starts with the validator key") &&
                status.head >= height &&
                status.trust_phase == TrustPhase::Ready &&
                key_loaded(rpc, address).await? &&
                fs::read_to_string(home.home.join("data/cs.wal/validator-key"))? == address)
                .then_some(()))
        },
    )
    .await
}

pub struct Saved {
    pub first: Row,
    pub height: u64,
    before: Pending,
    wal: PathBuf,
    file: PathBuf,
    previous: Vec<u8>,
    saved: Vec<u8>,
    nil: bool,
}

/// Compare the live round snapshot with the WAL and the FilePV state after shutdown.
pub async fn pause(
    cmd: &Commands,
    home: &Installed,
    rpc: &CmtClient,
    node: &mut RecoveredNode,
    address: &str,
    mode: u64,
) -> Result<Saved> {
    let chain = home.genesis()?.chain_id;
    let file = signing_state_path(cmd.key_dir.as_deref().context("validator")?, &chain);
    let cut = cmd.start_height;
    let before = observe(home, rpc, &file, address, cut).await?;
    node.stop().await?;
    let height = before.head + 1;
    let data = home.home.join("data/cs.wal");
    let owner = fs::read_to_string(data.join("validator-key"))? == address;
    ensure!(
        fs::read_dir(&data)?
            .all(|e| e.is_ok_and(|f| !f.file_name().to_string_lossy().starts_with("wal."))),
        "rotated WAL"
    );
    let wal = data.join("wal");
    let previous = fs::read(&wal)?;
    let saved = fs::read(&file)?;
    let disk = Store::new(home.app.clone()).load()?.context("committed app")?;
    ensure!(
        disk.last_height == before.head &&
            disk.chain_id == chain &&
            disk.generation == before.generation &&
            disk.trust_root.map(|root| root.height).unwrap_or_default() == before.floor,
        "wrong app or generation"
    );
    let marker = if before.head == cut { 0 } else { before.head };
    ensure!(before.comet == marker && before.loaded && owner, "wrong pending stores");
    let decoder = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../target/formal-pending");
    let output = Command::new(decoder)
        .arg(&wal)
        .arg(&file)
        .arg(&chain)
        .arg(address)
        .arg(height.to_string())
        .arg(marker.to_string())
        .output()?;
    ensure!(output.status.success(), "WAL: {}", String::from_utf8_lossy(&output.stderr));
    let on_disk: Value = serde_json::from_slice(&output.stdout)?;
    ensure!(
        on_disk["height"] == height &&
            on_disk["round"] == before.round &&
            on_disk["rpc"] == before.vote,
        "stopped WAL differs from live prevote"
    );
    let first = [
        mode,
        1,
        disk.generation,
        disk.last_height,
        before.comet,
        owner.into(),
        u64::from(on_disk["rpc"] == before.vote),
        before.target,
        before.floor,
        before.ready.into(),
    ];
    Ok(Saved { first, height, before, wal, file, previous, saved, nil: on_disk["block"] == "" })
}

impl Saved {
    pub fn untouched(&self) -> Result<bool> {
        Ok(fs::read(&self.file)? == self.saved && fs::read(&self.wal)? == self.previous)
    }

    pub async fn replay(
        &self,
        cmd: &Commands,
        home: &Installed,
        rpc: &CmtClient,
        address: &str,
    ) -> Result<Row> {
        let before = &self.before;
        let after = observe(home, rpc, &self.file, address, cmd.start_height).await?;
        ensure!(
            after.head == before.head &&
                after.comet == before.comet &&
                after.round == before.round &&
                after.generation == before.generation &&
                after.floor == before.floor,
            "changed pending round"
        );
        ensure!(
            fs::read(&self.file)? == self.saved && fs::read(&self.wal)?.starts_with(&self.previous),
            "lost sign state or WAL prefix"
        );
        let log = fs::read_to_string(cmd.dir.path().join("replayed-comet.log"))?;
        let replayed =
            log.lines().any(|line| line.contains("Replay: Vote") && line.contains("local")) &&
                log.contains("Replay: Done") &&
                before.vote == after.vote;
        eprintln!(
            "pending mode={} c={} H={} marker={} round={} nil={} replayed={replayed}",
            self.first[0], cmd.start_height, self.height, before.comet, before.round, self.nil
        );
        ensure!(replayed && after.loaded, "missing local replay or validator");
        Ok([
            self.first[0],
            3,
            after.generation,
            after.head,
            after.comet,
            after.loaded.into(),
            replayed.into(),
            after.target,
            after.floor,
            after.ready.into(),
        ])
    }
}
