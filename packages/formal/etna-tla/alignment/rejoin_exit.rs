//! This module lives under the pinned test fixture's recovery module.
//! It only waits on children that belong to the test. The observer
//! sends no shutdown signal.

use std::time::Duration;

use anyhow::{Context, Result, ensure};

use super::RecoveredNode;
use crate::support::process::Liveness;

fn checked_exit(code: Option<i32>, expected: i32, log: &str, reason: &str) -> Result<u64> {
    let actual = code.context("termination by signal")?;
    ensure!(
        actual == expected && log.contains(reason),
        "expected exit {expected} with {reason}, got {actual}"
    );
    Ok(actual.try_into()?)
}

// These tags preserve which callback exited first. Zero in a trace is
// reserved for rows where the observer did not collect a launcher exit.
fn launcher_stop(code: Option<i32>, log: &str) -> Result<u64> {
    let watcher = log.contains("the app closed its connection");
    let kill_failed = log.contains("Failed to kill this process");
    // A proxy disconnect may be logged even when the Etna watcher exits
    // first. For exit 0 require the signal and node stop in that order.
    let mut lines = log.lines();
    let proxy = lines.any(|s| {
        s.contains("connection terminated. Did the application crash? Please restart CometBFT") &&
            s.contains("module=proxy")
    });
    let trapped = proxy &&
        lines.any(|s| {
            s.contains("signal trapped") && s.contains("captured terminated, exiting...")
        });
    let stopping = trapped && lines.any(|s| s.contains("Stopping Node"));
    match code {
        Some(1) if watcher => Ok(1),
        Some(0) if stopping && !kill_failed => Ok(2),
        _ => {
            let go_failure = log
                .lines()
                .any(|line| line.starts_with("panic:") || line.starts_with("fatal error:"));
            anyhow::bail!(
                "unexpected launcher exit {code:?} (watcher={watcher}, proxy={proxy}, \
                 trapped_after_proxy={trapped}, stopping_after_trap={stopping}, \
                 kill_failed={kill_failed}, go_failure_marker={go_failure})"
            )
        }
    }
}

impl RecoveredNode {
    /// Collect both outcomes. The OS need not reap the ABCI process first.
    pub(crate) async fn superseded(&mut self, old: u64, new: u64) -> Result<[u64; 2]> {
        ensure!(self.lander.is_none(), "untracked lander");
        let (app, launcher) = tokio::time::timeout(Duration::from_secs(60), async {
            tokio::try_join!(self.app.wait_exit(), self.consensus.wait_exit())
        })
        .await
        .context("waiting for the superseded peer to stop")??;
        let reason = format!("generation {old} superseded by {new} on own finalized L1");
        Ok([
            checked_exit(
                app.code(),
                abci::server::SAFETY_HALT_EXIT_CODE,
                &self.app.output(),
                &reason,
            )?,
            launcher_stop(launcher.code(), &self.consensus.output())?,
        ])
    }
}

#[test]
fn requires_expected_exit_and_reason() -> Result<()> {
    assert_eq!(checked_exit(Some(2), 2, "stopping on refresh", "refresh")?, 2);
    for code in [None, Some(0), Some(1)] {
        assert!(checked_exit(code, 2, "stopping on refresh", "refresh").is_err());
    }
    assert!(checked_exit(Some(2), 2, "stopping on startup", "refresh").is_err());

    let direct = "the app closed its connection";
    let proxy = "consensus connection terminated. Did the application crash? Please restart CometBFT module=proxy";
    let signal = "signal trapped module=main msg=\"captured terminated, exiting...\"";
    let stopped = "Stopping Node module=main";
    let trapped = format!("{proxy}\n{signal}\n{stopped}");
    assert_eq!(launcher_stop(Some(1), direct)?, 1);
    assert_eq!(launcher_stop(Some(0), &trapped)?, 2);
    assert_eq!(launcher_stop(Some(1), &format!("{trapped}\n{direct}"))?, 1);
    for code in [None, Some(1), Some(2)] {
        assert!(launcher_stop(code, &trapped).is_err());
    }
    for log in [
        direct.to_owned(),
        format!("{signal}\n{stopped}"),
        format!("{proxy}\n{stopped}"),
        format!("{proxy}\n{signal}"),
        format!("{signal}\n{proxy}\n{stopped}"),
        trapped.replace("terminated, exiting", "interrupt, exiting"),
        trapped.replace("module=proxy", "module=other"),
        format!("{trapped}\nFailed to kill this process"),
    ] {
        assert!(launcher_stop(Some(0), &log).is_err());
    }
    // An unclassified exit must retain enough evidence for a rerun without
    // publishing arbitrary launcher output in the test failure.
    let failed = format!("{trapped}\n{direct}\npanic: sample-payload");
    let error = launcher_stop(Some(2), &failed).unwrap_err().to_string();
    for field in [
        "Some(2)",
        "watcher=true",
        "proxy=true",
        "trapped_after_proxy=true",
        "stopping_after_trap=true",
        "kill_failed=false",
        "go_failure_marker=true",
    ] {
        assert!(error.contains(field), "missing {field} in {error}");
    }
    assert!(!error.contains("sample-payload"));
    let disordered = format!("{signal}\n{proxy}\n{stopped}\nFailed to kill this process");
    let error = launcher_stop(Some(0), &disordered).unwrap_err().to_string();
    for field in [
        "Some(0)",
        "watcher=false",
        "proxy=true",
        "trapped_after_proxy=false",
        "stopping_after_trap=false",
        "kill_failed=true",
        "go_failure_marker=false",
    ] {
        assert!(error.contains(field), "missing {field} in {error}");
    }
    Ok(())
}
