use std::{process::Stdio, time::Duration};

use anyhow::{Context, Result, ensure};
use tokio::{io::AsyncReadExt, net::TcpListener};

#[tokio::test]
async fn a_signal_stops_the_lander_cleanly() -> Result<()> {
    let files = tempfile::tempdir()?;
    let key = files.path().join("lander.key");
    std::fs::write(&key, format!("0x{}", "11".repeat(32)))?;
    {
        let listener = TcpListener::bind("127.0.0.1:0").await?;
        let endpoint = format!("http://{}", listener.local_addr()?);
        let endpoint = endpoint.as_str();
        let mut process = tokio::process::Command::new(env!("CARGO_BIN_EXE_taiko-client"));
        process.env("METRICS_ENABLED", "false").arg("lander");
        for (flag, value) in [
            ("--l1.http", endpoint),
            ("--l2.http", endpoint),
            ("--comet.http", endpoint),
            ("--signing-key", key.to_str().context("key path")?),
            ("--min-blocks", "1"),
            ("--max-blocks", "6"),
        ] {
            process.args([flag, value]);
        }
        let mut child =
            process.stdout(Stdio::piped()).stderr(Stdio::piped()).kill_on_drop(true).spawn()?;
        let Ok(accepted) = tokio::time::timeout(Duration::from_secs(10), listener.accept()).await
        else {
            child.start_kill()?;
            let output = child.wait_with_output().await?;
            anyhow::bail!(
                "the lander never reached its first RPC: {}{}",
                String::from_utf8_lossy(&output.stdout),
                String::from_utf8_lossy(&output.stderr)
            );
        };
        let (mut connection, _) = accepted?;
        let mut request = [0u8; 4096];
        ensure!(connection.read(&mut request).await? > 0, "lander should be waiting on RPC");
        let sent = tokio::process::Command::new("kill")
            .args(["-TERM", &child.id().context("live child pid")?.to_string()])
            .status()
            .await?;
        ensure!(sent.success(), "shutdown signal should be delivered");
        let output =
            tokio::time::timeout(Duration::from_secs(15), child.wait_with_output()).await??;
        let stderr = String::from_utf8_lossy(&output.stderr);
        ensure!(output.status.success(), "exited {} after SIGTERM: {stderr}", output.status);
    }
    Ok(())
}
