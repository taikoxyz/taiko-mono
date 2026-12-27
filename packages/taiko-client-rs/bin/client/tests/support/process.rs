//! Owned real processes with retained diagnostics and bounded shutdown.
use crate::contracts_support::ContractFixture;
use anyhow::{Context, Result, ensure};
use std::{
    fs::File,
    path::PathBuf,
    process::{ExitStatus, Stdio},
    time::Duration,
};
use test_harness::{Fatal, wait_until};
use tokio::process::{Child, Command};

/// A started node whose liveness and logs the waits check.
pub trait Liveness {
    fn running(&mut self) -> Result<()>;
    fn output(&self) -> String;
}

pub struct Process {
    child: Child,
    log: PathBuf,
}
impl Process {
    /// Runs the client with `args`.
    pub fn spawn(args: &[String], log: PathBuf) -> Result<Self> {
        let mut command = std::process::Command::new(env!("CARGO_BIN_EXE_taiko-client"));
        command.args(args);
        Self::spawn_command(command, log)
    }
    /// Runs `command` as is, adding only the log and the shared test environment.
    pub fn spawn_command(command: std::process::Command, log: PathBuf) -> Result<Self> {
        let output = File::create(&log)?;
        let child = Command::from(command)
            .env("RUST_LOG", "info")
            .env("METRICS_ENABLED", "false")
            .stdout(Stdio::from(output.try_clone()?))
            .stderr(Stdio::from(output))
            .stdin(Stdio::null())
            .kill_on_drop(true)
            .spawn()?;
        Ok(Self { child, log })
    }
    /// Sends `signal` and waits for the exit.
    pub async fn signal(&mut self, signal: libc::c_int) -> Result<ExitStatus> {
        if let Some(id) = self.child.id() {
            // SAFETY: the retained child has not been reaped, so this PID cannot be reused.
            ensure!(unsafe { libc::kill(id as i32, signal) } == 0, "owned signal {signal}");
        }
        Ok(tokio::time::timeout(Duration::from_secs(40), self.child.wait()).await??)
    }
    pub async fn stop(&mut self) -> Result<()> {
        let status = self.signal(libc::SIGTERM).await?;
        ensure!(status.success(), "unclean exit: {}", self.output());
        Ok(())
    }
}
impl Liveness for Process {
    fn running(&mut self) -> Result<()> {
        if let Some(status) = self.child.try_wait()? {
            anyhow::bail!("process exited ({status}): {}", self.output());
        }
        Ok(())
    }
    fn output(&self) -> String {
        std::fs::read_to_string(&self.log).unwrap_or_default()
    }
}

/// Polls `check` until it yields a value, for at most `secs` and only while `node` runs.
pub async fn wait<T, F: Future<Output = Result<Option<T>>>>(
    node: &mut impl Liveness,
    what: &str,
    secs: u64,
    mut check: impl FnMut() -> F,
) -> Result<T> {
    wait_until(what, Duration::from_secs(secs), Duration::from_millis(100), || {
        let running = node.running().map_err(Fatal);
        let check = check();
        async move {
            running?;
            check.await
        }
    })
    .await
    .with_context(|| node.output())
}

pub async fn wait_checkpoint(
    f: &ContractFixture,
    node: &mut impl Liveness,
    height: u64,
) -> Result<()> {
    wait(node, &format!("landing {height}"), 120, || async {
        Ok((f.checkpoint().await?.0 >= height).then_some(()))
    })
    .await
}
