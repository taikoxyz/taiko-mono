//! The docker CLI: one private network and the containers started on it, removed on drop.

use std::{
    process::Command,
    sync::atomic::{AtomicBool, Ordering},
};

use anyhow::{Context, Result, bail};

use crate::cleanup;

/// Runs `docker <args>` and returns its trimmed stdout, or an error carrying stderr.
pub(crate) fn docker(args: &[&str]) -> Result<String> {
    let output = Command::new("docker")
        .args(args)
        .output()
        .with_context(|| format!("spawning docker {}", args.join(" ")))?;
    if !output.status.success() {
        bail!(
            "docker {} failed ({}): {}",
            args.join(" "),
            output.status,
            String::from_utf8_lossy(&output.stderr).trim()
        );
    }
    Ok(String::from_utf8_lossy(&output.stdout).trim().to_string())
}

/// Removes `containers`, then `network`; removed containers leave the list, so that a retry
/// skips them.
pub(crate) fn remove(network: &str, containers: &mut Vec<String>) -> Result<()> {
    let mut removed = Ok(String::new());
    if !containers.is_empty() {
        let mut args = vec!["rm", "-f", "-v"];
        args.extend(containers.iter().map(String::as_str));
        removed = docker(&args);
        if removed.is_ok() {
            containers.clear();
        }
    }
    let network = docker(&["network", "rm", network]);
    removed.and(network).map(drop)
}

/// One devnet's docker resources: a private network and the containers started on it, which
/// [`cleanup::resources`] lists until they are removed.
#[derive(Debug)]
pub(crate) struct DockerEnv {
    /// The network name.
    network: String,
    /// Whether [`DockerEnv::dump_logs`] ran.
    logs_dumped: AtomicBool,
}

impl DockerEnv {
    /// Creates the network `name`.
    pub(crate) async fn create(name: String) -> Result<Self> {
        cleanup::install();
        let mut owned = cleanup::resources().lock().unwrap();
        docker(&["network", "create", "--label", &cleanup::run_label(), &name])?;
        owned.insert(name.clone(), Vec::new());
        Ok(Self { network: name, logs_dumped: AtomicBool::new(false) })
    }

    pub(crate) fn network(&self) -> &str {
        &self.network
    }

    /// `docker run -d` on the network; the container is removed with the environment.
    pub(crate) async fn run(&mut self, name: &str, args: &[&str]) -> Result<()> {
        // Registered for removal first, so a failure is cleaned.
        let mut owned = cleanup::resources().lock().unwrap();
        owned.entry(self.network.clone()).or_default().push(name.to_string());
        let label = cleanup::run_label();
        let mut full = vec!["run", "-d", "--label", &label, "--name", name];
        full.extend_from_slice(&["--network", &self.network]);
        full.extend_from_slice(args);
        docker(&full).map(drop)
    }

    /// Whether [`DockerEnv::dump_logs`] already ran.
    pub(crate) fn logs_dumped(&self) -> bool {
        self.logs_dumped.load(Ordering::Relaxed)
    }

    /// Prints `docker logs --tail 200` of every container to stderr.
    pub(crate) fn dump_logs(&self) {
        self.logs_dumped.store(true, Ordering::Relaxed);
        let containers = cleanup::resources().lock().unwrap().get(&self.network).cloned();
        for name in &containers.unwrap_or_default() {
            eprintln!("===== docker logs --tail 200 {name} =====");
            match Command::new("docker").args(["logs", "--tail", "200", name]).output() {
                Ok(out) => {
                    eprintln!("{}", String::from_utf8_lossy(&out.stdout));
                    eprintln!("{}", String::from_utf8_lossy(&out.stderr));
                }
                Err(e) => eprintln!("(cannot read logs: {e})"),
            }
        }
    }

    /// Removes every container, then the network, under the registry lock; what failed stays for a
    /// later retry.
    pub(crate) fn cleanup(&self) -> Result<()> {
        let mut owned = cleanup::resources().lock().unwrap();
        if let Some(containers) = owned.get_mut(&self.network) {
            remove(&self.network, containers)?;
            owned.remove(&self.network);
        }
        Ok(())
    }
}

impl Drop for DockerEnv {
    /// Removes what is left, first dumping logs while panicking.
    fn drop(&mut self) {
        if std::thread::panicking() && !self.logs_dumped() {
            self.dump_logs();
        }
        if let Err(error) = self.cleanup() {
            eprintln!("devnet cleanup: {error:#}");
        }
    }
}
