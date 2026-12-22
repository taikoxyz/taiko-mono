//! Owned real processes with retained diagnostics and bounded shutdown.
use anyhow::{Context, Result, ensure};
use std::{
    fs::File,
    path::{Path, PathBuf},
    process::Stdio,
    time::Duration,
};
use tokio::process::{Child, Command};

pub struct Process {
    child: Child,
    log: PathBuf,
}
impl Process {
    pub fn spawn(binary: &Path, args: &[String], log: PathBuf) -> Result<Self> {
        let mut command = std::process::Command::new(binary);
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
    fn signal(&self) -> Result<()> {
        if let Some(id) = self.child.id() {
            // SAFETY: the retained child has not been reaped, so this PID cannot be reused.
            ensure!(unsafe { libc::kill(id as i32, libc::SIGTERM) } == 0, "owned SIGTERM");
        }
        Ok(())
    }
    pub fn running(&mut self) -> Result<()> {
        if let Some(status) = self.child.try_wait()? {
            anyhow::bail!("process exited ({status}): {}", self.output());
        }
        Ok(())
    }
    pub fn output(&self) -> String {
        std::fs::read_to_string(&self.log).unwrap_or_default()
    }
    pub async fn stop(&mut self) -> Result<()> {
        if self.child.id().is_some() {
            self.signal()?;
        }
        let status = tokio::time::timeout(Duration::from_secs(40), self.child.wait()).await??;
        ensure!(status.success(), "unclean exit: {}", self.output());
        Ok(())
    }
    pub async fn completed(&mut self) -> Result<String> {
        let status = tokio::time::timeout(Duration::from_secs(130), self.child.wait())
            .await
            .context("CLI command timeout")??;
        ensure!(status.success(), "CLI failed: {}", self.output());
        Ok(self.output())
    }
}
impl Drop for Process {
    fn drop(&mut self) {
        if self.child.id().is_some() {
            // Leave cleanup time before Tokio's kill-on-drop fallback.
            let _ = self.signal();
            let deadline = std::time::Instant::now() + Duration::from_secs(40);
            while self.child.try_wait().ok().flatten().is_none() &&
                std::time::Instant::now() < deadline
            {
                std::thread::sleep(Duration::from_millis(50));
            }
        }
    }
}
