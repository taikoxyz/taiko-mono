//! The fixture chain's RPC and the lander's arguments for Docker landing scenarios.

use std::{path::Path, sync::Arc};

use crate::contracts_support::{ContractFixture, contracts::L2_CHAIN_ID, fixtures::FixtureChain};
use anyhow::Result;
use axum::{Json, Router, extract::State, routing::post};
use base64::{Engine, prelude::BASE64_STANDARD};
use serde_json::{Value, json};
use tokio::sync::RwLock;
use url::Url;

pub struct FixtureRpc {
    pub url: Url,
    chain: Arc<RwLock<FixtureChain>>,
}

impl FixtureRpc {
    pub async fn start(chain: &FixtureChain) -> Result<Self> {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await?;
        let url = Url::parse(&format!("http://{}/", listener.local_addr()?))?;
        let chain = Arc::new(RwLock::new(chain.clone()));
        let router = Router::new().route("/", post(rpc)).with_state(chain.clone());
        tokio::spawn(async move { axum::serve(listener, router).await });
        Ok(Self { url, chain })
    }

    pub async fn replace(&self, chain: &FixtureChain) {
        *self.chain.write().await = chain.clone();
    }
}

async fn rpc(
    State(chain): State<Arc<RwLock<FixtureChain>>>,
    Json(request): Json<Value>,
) -> Json<Value> {
    let chain = chain.read().await;
    let result = match request["method"].as_str().unwrap() {
        "eth_chainId" => json!(format!("0x{L2_CHAIN_ID:x}")),
        "status" => json!({"node_info":{"network":chain.chain_id},
            "sync_info":{"latest_block_height":chain.blocks.len().to_string()}}),
        "block" => {
            let height: usize = request["params"]["height"].as_str().unwrap().parse().unwrap();
            let block = &chain.blocks[height - 1];
            let envelope =
                abci::EtnaEnvelope { block: block.execution.clone(), anchor: None }.encode();
            json!({"block_id":{"hash":alloy_primitives::hex::encode_upper(block.comet_hash)},
                "block":{"data":{"txs":[BASE64_STANDARD.encode(envelope)]}}})
        }
        method => panic!("unexpected method {method}"),
    };
    Json(json!({"jsonrpc":"2.0","id":request["id"],"result":result}))
}

/// The arguments of a lander that signs with the `signer` flags; writes its chain config to `root`.
pub fn lander_args(
    fixture: &ContractFixture,
    rpc: &FixtureRpc,
    root: &Path,
    signer: Vec<String>,
) -> Result<Vec<String>> {
    let chain_config = root.join("chain.toml");
    std::fs::write(
        &chain_config,
        format!(
            "inbox = \"{}\"\nunsettled_limit = {}\nl1_chain_id = \"{}\"\n",
            fixture.inbox, fixture.params.unsettled_limit, fixture.params.l1_chain_id,
        ),
    )?;
    let mut args = vec![
        "lander".into(),
        format!("--l1.http={}", fixture.anvil.http),
        format!("--l2.http={}", rpc.url),
        format!("--comet.http={}", rpc.url),
        format!("--chain-config={}", chain_config.display()),
        "--min-blocks=1".into(),
        "--max-blocks=24".into(),
        "--poll.interval=50".into(),
        "--rpc.timeout=5".into(),
        "--proof.timeout=10".into(),
        "--tx.resubmission-timeout=1".into(),
    ];
    args.extend(signer);
    Ok(args)
}
