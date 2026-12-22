//! Bounded RPC fixtures and owned real-client processes for Docker landing scenarios.

use std::{
    fs::File,
    path::{Path, PathBuf},
    process::{ExitStatus, Stdio},
    sync::Arc,
    time::Duration,
};

use anyhow::{Context, Result, bail, ensure};
use axum::{Json, Router, extract::State, routing::post};
use base64::{Engine, prelude::BASE64_STANDARD};
use lander::comet::DecidedBlock;
use serde_json::{Value, json};
use tokio::{
    process::{Child, Command},
    sync::RwLock,
    task::JoinHandle,
    time::timeout,
};
use url::Url;

/// Decided blocks from height 1.
#[derive(Clone)]
pub struct RpcData {
    pub chain_id: String,
    pub blocks: Vec<DecidedBlock>,
}

/// One local endpoint serving both the L2 chain id and the CometBFT read APIs.
pub struct FixtureRpc {
    pub url: Url,
    pub data: Arc<RwLock<RpcData>>,
    task: JoinHandle<()>,
}

impl FixtureRpc {
    pub async fn start(data: RpcData) -> Result<Self> {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await?;
        let url = Url::parse(&format!("http://{}/", listener.local_addr()?))?;
        let data = Arc::new(RwLock::new(data));
        let router = Router::new().route("/", post(rpc)).with_state(data.clone());
        let task = tokio::spawn(async move {
            let _ = axum::serve(listener, router).await;
        });
        Ok(Self { url, data, task })
    }

    pub async fn replace(&self, data: RpcData) {
        *self.data.write().await = data;
    }
}

impl Drop for FixtureRpc {
    fn drop(&mut self) {
        self.task.abort();
    }
}

async fn rpc(State(state): State<Arc<RwLock<RpcData>>>, Json(request): Json<Value>) -> Json<Value> {
    let data = state.read().await;
    let method = request["method"].as_str().unwrap_or_default();
    let params = &request["params"];
    let id = request.get("id").cloned().unwrap_or(Value::Null);
    let result = match method {
        "eth_chainId" => Some(json!(format!("0x{:x}", 167001))),
        "status" => Some(json!({"node_info":{"network":data.chain_id},
            "sync_info":{"latest_block_height":data.blocks.len().to_string()}})),
        "block" => params["height"]
            .as_str()
            .and_then(|height| height.parse::<usize>().ok()?.checked_sub(1))
            .and_then(|index| data.blocks.get(index))
            .map(|block| {
                let envelope =
                    abci::EtnaEnvelope { block: block.execution.clone(), anchor: None }.encode();
                json!({"block_id":{"hash":alloy_primitives::hex::encode_upper(block.comet_hash)},
                    "block":{"data":{"txs":[BASE64_STANDARD.encode(envelope)]}}})
            }),
        _ => None,
    };
    Json(match result {
        Some(result) => json!({"jsonrpc":"2.0","id":id,"result":result}),
        None => {
            json!({"jsonrpc":"2.0","id":id,"error":{"code":-32602,"message":"fixture method or history unavailable"}})
        }
    })
}

/// Paths and endpoints supplied to the actual compiled client executable.
pub struct CliInputs {
    pub l1: Url,
    pub rpc: Url,
    pub key: PathBuf,
    pub chain_config: PathBuf,
    pub max_blocks: u64,
}

impl CliInputs {
    pub fn args(&self) -> Vec<String> {
        vec![
            "lander".into(),
            "--l1.http".into(),
            self.l1.to_string(),
            "--l2.http".into(),
            self.rpc.to_string(),
            "--comet.http".into(),
            self.rpc.to_string(),
            "--signing-key".into(),
            self.key.display().to_string(),
            "--chain-config".into(),
            self.chain_config.display().to_string(),
            "--max-blocks".into(),
            self.max_blocks.to_string(),
            "--poll.interval".into(),
            "50".into(),
            "--rpc.timeout".into(),
            "5".into(),
            "--proof.timeout".into(),
            "10".into(),
            "--tx.resubmission-timeout".into(),
            "1".into(),
            "--confirmations".into(),
            "1".into(),
        ]
    }
}

/// A supervised CLI process; drop kills a remaining child before fixture teardown.
pub struct CliProcess {
    child: Child,
    log: PathBuf,
}

impl CliProcess {
    pub fn spawn(binary: &Path, inputs: &CliInputs, log: PathBuf) -> Result<Self> {
        let stdout = File::create(&log)?;
        let stderr = stdout.try_clone()?;
        let child = Command::new(binary)
            .args(inputs.args())
            .env_remove("L1_HTTP")
            .env_remove("L2_HTTP")
            .env_remove("LANDER_MIN_BLOCKS")
            .env_remove("LANDER_MAX_BATCH_WAIT")
            .env_remove("METRICS_ENABLED")
            .env_remove("METRICS_ADDR")
            .env_remove("METRICS_PORT")
            .env("RUST_LOG", "info")
            .env("RUST_LOG_STYLE", "never")
            .stdout(Stdio::from(stdout))
            .stderr(Stdio::from(stderr))
            .kill_on_drop(true)
            .spawn()
            .context("start actual taiko-client lander")?;
        Ok(Self { child, log })
    }

    pub fn output(&self) -> String {
        std::fs::read_to_string(&self.log).unwrap_or_default()
    }

    pub fn assert_running(&mut self) -> Result<()> {
        if let Some(status) = self.child.try_wait()? {
            bail!("lander exited early with {status}\n{}", self.output());
        }
        Ok(())
    }

    pub async fn signal(&mut self, signal: libc::c_int) -> Result<ExitStatus> {
        let id = self.child.id().context("lander child already exited")?;
        // SAFETY: kill takes no pointers; this PID is the owned child and the signal is supplied
        // by a test as SIGTERM or SIGKILL. We wait for that child immediately afterward.
        let result = unsafe { libc::kill(i32::try_from(id)?, signal) };
        ensure!(result == 0, "send child signal: {}", std::io::Error::last_os_error());
        timeout(Duration::from_secs(20), self.child.wait())
            .await
            .context("lander child did not stop within 20 seconds")?
            .context("wait for lander child")
    }
}

impl Drop for CliProcess {
    fn drop(&mut self) {
        let _ = self.child.start_kill();
    }
}
