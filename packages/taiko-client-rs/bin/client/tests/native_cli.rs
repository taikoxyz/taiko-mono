//! Actual CLI process coverage of the fresh native deployment interface, without Docker.

use axum::{Json, Router, routing::post};
use serde_json::{Value, json};
use std::{
    path::Path,
    process::Output,
    sync::{Arc, Mutex},
};
use tokio::process::Command;

const FEE_RECIPIENT: [&str; 2] = ["--fee-recipient", "0x7777777777777777777777777777777777777777"];

/// Runs `taiko-client abci` with the required endpoints and directories plus `extra`.
async fn abci(l1: &str, l2: &str, data: &Path, extra: &[&str]) -> Output {
    let workdir = tempfile::tempdir().expect("CLI working directory");
    Command::new(env!("CARGO_BIN_EXE_taiko-client"))
        .env_clear()
        .current_dir(workdir.path())
        .args(["abci", "--l1.http", l1, "--l2.http", l2, "--l2.auth", l2])
        .args(["--jwt.secret", concat!(env!("CARGO_MANIFEST_DIR"), "/../../tests/docker/jwt.hex")])
        .args(["--data-dir", data.to_str().unwrap()])
        .args(extra)
        .output()
        .await
        .expect("CLI process")
}

fn stderr(output: &Output) -> String {
    String::from_utf8(output.stderr.clone()).unwrap()
}

struct Rpc {
    url: String,
    methods: Arc<Mutex<Vec<String>>>,
    task: tokio::task::JoinHandle<()>,
}
impl Drop for Rpc {
    fn drop(&mut self) {
        self.task.abort();
    }
}
async fn rpc(chain_id: &'static str) -> Rpc {
    let methods = Arc::new(Mutex::new(Vec::new()));
    let recorded = methods.clone();
    let app = Router::new().route(
        "/",
        post(move |Json(body): Json<Value>| {
            let recorded = recorded.clone();
            async move {
                let method = body["method"].as_str().unwrap();
                recorded.lock().unwrap().push(method.to_owned());
                Json(json!({"jsonrpc":"2.0", "id":body["id"], "result":
                if method == "eth_chainId" { json!(chain_id) } else { Value::Null }}))
            }
        }),
    );
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let url = format!("http://{}/", listener.local_addr().unwrap());
    let task = tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
    Rpc { url, methods, task }
}

#[tokio::test]
async fn proposer_requires_explicit_beneficiary_and_checks_l2_id_without_truncation() {
    let root = tempfile::tempdir().unwrap();
    let data = root.path().join("app");
    let endpoint = rpc("0x100028c59").await; // 2^32 + 167001, never the builtin devnet.
    let missing = abci(&endpoint.url, &endpoint.url, &data, &[]).await;
    assert!(!missing.status.success());
    assert!(stderr(&missing).contains("--fee-recipient"));
    assert!(endpoint.methods.lock().unwrap().is_empty());
    let result = abci(&endpoint.url, &endpoint.url, &data, &FEE_RECIPIENT).await;
    assert!(!result.status.success());
    assert!(stderr(&result).contains("4295134297"), "{}", stderr(&result));
    assert_eq!(*endpoint.methods.lock().unwrap(), ["eth_chainId"]);

    let huge = rpc("0x10000000000000000").await;
    let result = abci(&huge.url, &huge.url, &data, &FEE_RECIPIENT).await;
    assert!(!result.status.success());
    assert!(stderr(&result).contains("exceeds the supported uint64"), "{}", stderr(&result));

    let websocket = huge.url.replace("http://", "ws://");
    let result = abci(&huge.url, &websocket, &data, &FEE_RECIPIENT).await;
    assert!(!result.status.success());
    assert!(stderr(&result).contains("unsupported URL scheme `ws`"), "{}", stderr(&result));
}

#[tokio::test]
async fn explicit_l1_domain_mismatch_refuses_bootstrap_before_contract_reads() {
    let endpoint = rpc("0x2").await;
    let l2 = rpc("0x28c59").await;
    let dir = tempfile::tempdir().unwrap();
    let config = dir.path().join("chain.toml");
    std::fs::write(&config, "l1_chain_id = '1'\n").unwrap();
    let extra = [&FEE_RECIPIENT[..], &["--chain-config", config.to_str().unwrap()]].concat();
    let result = abci(&endpoint.url, &l2.url, &dir.path().join("app"), &extra).await;
    assert!(!result.status.success());
    assert!(
        stderr(&result).contains("configured L1 chain id 1 differs from RPC chain id 2"),
        "{}",
        stderr(&result)
    );
    assert_eq!(*endpoint.methods.lock().unwrap(), ["eth_chainId"]);
}

#[tokio::test]
async fn recovery_app_refuses_external_owner_before_rpc() {
    let root = tempfile::tempdir().unwrap();
    let directory = root.path().join("app");
    let _owner = abci::ownership::ComponentLease::standalone(&directory).unwrap();
    let closed = "http://127.0.0.1:1";
    let output = abci(closed, closed, &directory, &FEE_RECIPIENT).await;
    assert!(!output.status.success());
    assert!(stderr(&output).contains("ownership is busy"), "{}", stderr(&output));
}

#[tokio::test]
async fn engine_control_dir_admits_one_owner_at_a_time() {
    let root = tempfile::tempdir().unwrap();
    let (data, control) = (root.path().join("app"), root.path().join("engine"));
    let endpoint = rpc("0x100028c59").await;
    let owner = abci::ownership::ComponentLease::standalone(&control.join("writer")).unwrap();
    let extra = [&FEE_RECIPIENT[..], &["--engine-control-dir", control.to_str().unwrap()]].concat();
    let blocked = abci(&endpoint.url, &endpoint.url, &data, &extra).await;
    assert!(!blocked.status.success());
    assert!(stderr(&blocked).contains("ownership is busy"), "{}", stderr(&blocked));
    assert!(endpoint.methods.lock().unwrap().is_empty(), "busy Engine must fail before RPC");
    assert!(!data.exists(), "busy Engine must not acquire app storage");

    drop(owner);
    let released = abci(&endpoint.url, &endpoint.url, &data, &extra).await;
    assert!(!released.status.success());
    assert!(stderr(&released).contains("4295134297"), "{}", stderr(&released));
    assert_eq!(*endpoint.methods.lock().unwrap(), ["eth_chainId"]);
}
