//! Real ABCI CLI termination while the start decision waits for own finalized L1.

use std::{process::Stdio, time::Duration};

use anyhow::{Context, Result, ensure};
use axum::{Json, Router, routing::post};
use serde_json::{Value, json};
use tokio::{
    net::{TcpListener, TcpStream},
    process::Command,
};

async fn rpc(Json(request): Json<Value>) -> Json<Value> {
    let result = match request["method"].as_str() {
        Some("eth_chainId") => json!(format!("{:#x}", 167001)),
        // No finalized L1 block yet: the start decision waits.
        Some("eth_getBlockByNumber") => Value::Null,
        Some("engine_exchangeCapabilities") => json!(rpc::auth::REQUIRED_ENGINE_METHODS),
        other => panic!("unexpected startup RPC: {other:?}"),
    };
    Json(json!({"jsonrpc":"2.0", "id":request["id"], "result":result}))
}

/// Until the start is decided the ABCI socket stays closed and an earlier start is withdrawn;
/// SIGTERM still ends the CLI at once.
#[tokio::test]
async fn abci_sigterm_ends_the_start_decision_wait_before_serving() -> Result<()> {
    let rpc_listener = TcpListener::bind("127.0.0.1:0").await?;
    let endpoint = format!("http://{}", rpc_listener.local_addr()?);
    let rpc_address = rpc_listener.local_addr()?;
    drop(rpc_listener);
    let mut rpc_task = None;
    let reservation = TcpListener::bind("127.0.0.1:0").await?;
    let address = reservation.local_addr()?;
    drop(reservation);
    let dir = tempfile::tempdir()?;
    let jwt = dir.path().join("jwt.hex");
    std::fs::write(&jwt, "11".repeat(32))?;
    let stale = dir.path().join("state/comet");
    std::fs::create_dir_all(&stale)?;
    std::fs::write(stale.join("genesis.json"), "{}\n")?;
    let log = dir.path().join("abci.log");
    let output = std::fs::File::create(&log)?;
    let mut child = Command::new(env!("CARGO_BIN_EXE_taiko-client"))
        .args([
            "abci",
            "--fee-recipient",
            "0x7777777777777777777777777777777777777777",
            "--l1.http",
            &endpoint,
            "--l2.http",
            &endpoint,
            "--l2.auth",
            &endpoint,
            "--jwt.secret",
            &jwt.display().to_string(),
            "--abci.addr",
            &format!("tcp://{address}"),
            "--data-dir",
            &dir.path().join("state").display().to_string(),
        ])
        .env_remove("METRICS_ENABLED")
        .env_remove("METRICS_ADDR")
        .env_remove("METRICS_PORT")
        .env("RUST_LOG", "info")
        .env("RUST_LOG_STYLE", "never")
        .stdout(Stdio::from(output.try_clone()?))
        .stderr(Stdio::from(output))
        .kill_on_drop(true)
        .spawn()?;
    tokio::time::timeout(Duration::from_secs(20), async {
        loop {
            ensure!(
                child.try_wait()?.is_none(),
                "ABCI exited during the start decision: {}",
                std::fs::read_to_string(&log)?
            );
            let logged = std::fs::read_to_string(&log)?;
            if rpc_task.is_none() && logged.contains("l2.http gave no chain id") {
                ensure!(!stale.exists(), "the earlier start remained published during the wait");
                let listener = TcpListener::bind(rpc_address).await?;
                let router = Router::new().route("/", post(rpc));
                rpc_task = Some(tokio::spawn(async move { axum::serve(listener, router).await }));
            }
            if logged.contains("retrying the start decision") {
                return anyhow::Ok(());
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
    })
    .await
    .context("ABCI CLI did not wait for own finalized L1")??;
    ensure!(TcpStream::connect(address).await.is_err(), "ABCI listened before the start decision");
    ensure!(!stale.exists(), "an earlier start stayed published during the decision");
    let pid = child.id().context("live ABCI child")?.to_string();
    ensure!(Command::new("kill").args(["-TERM", &pid]).status().await?.success(), "send SIGTERM");
    let status = tokio::time::timeout(Duration::from_secs(15), child.wait()).await.with_context(
        || {
            format!(
                "Rust ABCI shutdown hung: {}",
                std::fs::read_to_string(&log).unwrap_or_default()
            )
        },
    )??;
    ensure!(status.success(), "ABCI shutdown failed: {}", std::fs::read_to_string(&log)?);
    ensure!(TcpStream::connect(address).await.is_err(), "ABCI listener remained live");
    rpc_task.context("the app never waited for its EL")?.abort();
    Ok(())
}
