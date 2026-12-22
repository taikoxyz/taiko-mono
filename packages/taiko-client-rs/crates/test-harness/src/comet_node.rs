//! Host CometBFT processes behind `etna-comet start`, and the validators' key directories.
//!
//! A key directory holds one key, `key.json`, and its signing states, `states/<chain_id>.json`.

use std::{
    fs,
    os::unix::process::CommandExt,
    path::{Path, PathBuf},
    process::{Child, Command, Stdio},
    sync::Mutex,
};

use anyhow::{Context, Result, ensure};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};

use crate::{
    app::{AppNode, free_port},
    boot::local_url,
    cleanup::{kill_group, processes},
    cometbft::{CmtClient, HomeConfig, write_home},
    keys::{ValidatorKey, full_node_key, node_keys},
};

/// Restarts a command as a service manager does, until SIGTERM.
const SERVICE: &str = r#"trap 'kill -TERM "$pid" 2>/dev/null; wait "$pid"; exit 0' TERM
while :; do "$@" & pid=$!; wait "$pid"; sleep 1; done"#;

/// A path in the package.
fn package(path: &str) -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR")).join("../..").join(path)
}

/// Runs one `etna-comet` command (`just comet` builds it).
fn etna_comet(args: &[&std::ffi::OsStr]) -> Result<()> {
    let binary = package("target/etna-comet/etna-comet");
    let output = Command::new(&binary)
        .args(args)
        .output()
        .with_context(|| format!("{}; run `just comet`", binary.display()))?;
    ensure!(
        output.status.success(),
        "etna-comet {:?}: {}",
        args.first(),
        String::from_utf8_lossy(&output.stderr)
    );
    Ok(())
}

/// Generates a validator key in the new directory `key_dir`.
pub fn create_validator_key(key_dir: &Path) -> Result<ValidatorKey> {
    fs::create_dir_all(key_dir.join("states"))?;
    let key = key_dir.join("key.json");
    etna_comet(&["keygen".as_ref(), "--priv-key".as_ref(), key.as_os_str()])?;
    ValidatorKey::from_file(&key)
}

/// The signing state of `key_dir`'s key on `chain_id`.
pub fn signing_state_path(key_dir: &Path, chain_id: &str) -> PathBuf {
    key_dir.join("states").join(format!("{chain_id}.json"))
}

/// Creates the empty signing state of `key_dir`'s key on `chain_id`.
pub fn init_signing_state(key_dir: &Path, chain_id: &str) -> Result<()> {
    let states = key_dir.join("states");
    etna_comet(&[
        "init-state".as_ref(),
        "--sign-state-dir".as_ref(),
        states.as_os_str(),
        "--chain-id".as_ref(),
        chain_id.as_ref(),
    ])
}

/// `etna-comet start` on `home` for the app at `app_store`, as a validator with `key_dir`'s key or
/// as a full node. A validator accepts its persistent peers and the harness full node inbound. The
/// manifest, written beside `home`, is the shipped one with this host's CometBFT binary and the
/// `timeout_commit` of the home's `config.toml`.
pub fn comet_command(home: &Path, app_store: &Path, key_dir: Option<&Path>) -> Result<Command> {
    let comet = package("target/etna-comet/cometbft");
    let config: toml::Table =
        toml::from_str(&fs::read_to_string(home.join("config/config.toml"))?)?;
    let mut manifest: Value = serde_json::from_slice(&fs::read(package("comet-manifest.json"))?)?;
    let digest = Sha256::digest(
        fs::read(&comet).with_context(|| format!("{}; run `just comet`", comet.display()))?,
    );
    manifest["platforms"] =
        json!({ platform(): { "sha256": alloy_primitives::hex::encode(digest) } });
    manifest["configuration"]["consensus.timeout_commit"] =
        json!(config["consensus"]["timeout_commit"].as_str().context("timeout_commit")?);
    let manifest_path = home.with_extension("comet-manifest.json");
    fs::write(&manifest_path, serde_json::to_vec(&manifest)?)?;

    let mut command = Command::new(package("target/etna-comet/etna-comet"));
    command.arg("start").arg("--home").arg(home).arg("--app-store").arg(app_store);
    command.arg("--comet").arg(comet).arg("--manifest").arg(manifest_path);
    if let Some(key_dir) = key_dir {
        command.arg("--priv-key").arg(key_dir.join("key.json"));
        command.arg("--sign-state-dir").arg(key_dir.join("states"));
        let peers = config["p2p"]["persistent_peers"].as_str().context("persistent_peers")?;
        let mut inbound: Vec<_> = peers.split(',').filter_map(|p| p.split_once('@')).collect();
        let full_node = full_node_key().node_id();
        inbound.push((&full_node, ""));
        let inbound: Vec<_> = inbound.into_iter().map(|(id, _)| id).collect();
        command.arg("--inbound-peers").arg(inbound.join(","));
    }
    Ok(command)
}

/// This host as Go names it, such as `linux/amd64`.
fn platform() -> String {
    let os = std::env::consts::OS.replace("macos", "darwin");
    let arch = std::env::consts::ARCH.replace("x86_64", "amd64").replace("aarch64", "arm64");
    format!("{os}/{arch}")
}

/// Starts one validator per app over the homes `<dir>/comet-<i>`, with app data `<dir>/app-<i>`
/// and the key directories `key_dirs`, whose signing states for `chain_id` it creates.
pub(crate) fn start_validators(
    dir: &Path,
    apps: &[AppNode],
    key_dirs: &[PathBuf],
    chain_id: &str,
    timeout_commit_ms: u64,
) -> Result<(Vec<CometNode>, Vec<CmtClient>)> {
    let nodes = node_keys(apps.len());
    let p2p_ports = apps.iter().map(|_| free_port()).collect::<Result<Vec<_>>>()?;
    let mut comets = Vec::with_capacity(apps.len());
    let mut clients = Vec::with_capacity(apps.len());
    for (i, app) in apps.iter().enumerate() {
        let peers: Vec<_> = (0..apps.len())
            .filter(|j| *j != i)
            .map(|j| format!("{}@127.0.0.1:{}", nodes[j].node_id(), p2p_ports[j]))
            .collect();
        let home = dir.join(format!("comet-{i}"));
        let rpc_port = free_port()?;
        write_home(
            &home,
            &HomeConfig {
                app_port: app.port(),
                rpc_port,
                p2p_port: p2p_ports[i],
                timeout_commit_ms,
                persistent_peers: &peers.join(","),
                node: &nodes[i],
            },
        )?;
        init_signing_state(&key_dirs[i], chain_id)?;
        let comet = CometNode::new(
            home,
            dir.join(format!("app-{i}")),
            key_dirs[i].clone(),
            chain_id.to_owned(),
        );
        comet.start()?;
        comets.push(comet);
        clients.push(CmtClient::new(local_url(rpc_port)?));
    }
    Ok((comets, clients))
}

/// One validator's CometBFT, restarted by [`SERVICE`] until stopped.
#[derive(Debug)]
pub(crate) struct CometNode {
    /// The CometBFT home.
    home: PathBuf,
    /// The app's data directory.
    app_store: PathBuf,
    /// The validator's key directory.
    key_dir: Mutex<PathBuf>,
    /// The chain it signs.
    chain_id: String,
    /// The running service's PID in the cleanup registry.
    pid: Mutex<Option<u32>>,
}

impl CometNode {
    /// A stopped node.
    pub(crate) fn new(
        home: PathBuf,
        app_store: PathBuf,
        key_dir: PathBuf,
        chain_id: String,
    ) -> Self {
        Self { home, app_store, key_dir: Mutex::new(key_dir), chain_id, pid: Mutex::new(None) }
    }

    /// The node's log.
    fn log(&self) -> PathBuf {
        self.home.with_extension("log")
    }

    /// Starts the service, stopping an earlier one.
    pub(crate) fn start(&self) -> Result<()> {
        self.stop();
        let key_dir = self.key_dir.lock().expect("key directory").clone();
        let command = comet_command(&self.home, &self.app_store, Some(&key_dir))?;
        let log = fs::OpenOptions::new().create(true).append(true).open(self.log())?;
        let mut owned = processes().lock().expect("process registry");
        let child = Command::new("/bin/sh")
            .args(["-c", SERVICE, "sh"])
            .arg(command.get_program())
            .args(command.get_args())
            .stdin(Stdio::null())
            .stdout(Stdio::from(log.try_clone()?))
            .stderr(Stdio::from(log))
            .process_group(0)
            .spawn()
            .context("starting CometBFT")?;
        let pid = child.id();
        owned.insert(pid, child);
        *self.pid.lock().expect("service PID") = Some(pid);
        Ok(())
    }

    /// The running service, no longer registered for cleanup.
    fn take(&self) -> Option<Child> {
        let pid = self.pid.lock().expect("service PID").take()?;
        processes().lock().expect("process registry").remove(&pid)
    }

    /// Stops the service and CometBFT, keeping every file; kills them after 30 s.
    pub(crate) fn stop(&self) {
        let Some(mut child) = self.take() else { return };
        let _ = Command::new("kill").args(["-TERM", &child.id().to_string()]).status();
        for _ in 0..600 {
            if child.try_wait().ok().flatten().is_some() {
                return;
            }
            std::thread::sleep(std::time::Duration::from_millis(50));
        }
        kill_group(&mut child);
    }

    /// Kills the service and CometBFT at once, as a machine crash does.
    pub(crate) fn kill(&self) {
        if let Some(mut child) = self.take() {
            kill_group(&mut child);
        }
    }

    /// The path of the last signature FilePV recorded.
    pub(crate) fn state_path(&self) -> PathBuf {
        signing_state_path(&self.key_dir.lock().expect("key directory"), &self.chain_id)
    }

    /// The last signature FilePV recorded.
    pub(crate) fn state(&self) -> Result<Value> {
        Ok(serde_json::from_slice(&fs::read(self.state_path())?)?)
    }

    /// Stops two nodes and swaps their key directories.
    pub(crate) fn swap_keys(&self, other: &Self) {
        self.stop();
        other.stop();
        std::mem::swap(
            &mut *self.key_dir.lock().expect("key directory"),
            &mut *other.key_dir.lock().expect("key directory"),
        );
    }

    /// Prints the end of the log.
    pub(crate) fn dump_logs(&self) {
        if let Ok(text) = fs::read_to_string(self.log()) {
            let lines: Vec<_> = text.lines().collect();
            for line in &lines[lines.len().saturating_sub(30)..] {
                eprintln!("{}: {line}", self.home.display());
            }
        }
    }
}

impl Drop for CometNode {
    fn drop(&mut self) {
        self.stop();
    }
}
