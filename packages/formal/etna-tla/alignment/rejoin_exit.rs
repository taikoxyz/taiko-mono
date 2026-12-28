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
            checked_exit(
                launcher.code(),
                1,
                &self.consensus.output(),
                "the app closed its connection",
            )?,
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
    Ok(())
}
