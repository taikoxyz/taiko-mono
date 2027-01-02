//! Delay the finalized tag of a local Anvil node. The test only advances
//! to blocks it has already read as finalized on that same node.
use std::{sync::Arc, time::Duration};

use alloy_primitives::B256;
use anyhow::{Context, Result, ensure};
use http_body_util::{BodyExt, Full};
use hyper::{
    Request, Response,
    body::{Bytes, Incoming},
    server::conn::http1,
    service::service_fn,
};
use hyper_util::rt::TokioIo;
use serde_json::{Value, json};
use tokio::{
    net::TcpListener,
    sync::Mutex,
    task::{JoinHandle, JoinSet},
};
use url::Url;

type Pin = (u64, B256);

#[derive(Default)]
struct Observed {
    pin: Pin,
    tags: u64,
    headers: u64,
    failed: bool,
}

pub struct View {
    pub url: Url,
    state: Arc<Mutex<Observed>>,
    task: JoinHandle<Result<()>>,
}

impl View {
    pub async fn start(upstream: Url, pin: Pin) -> Result<Self> {
        ensure!(
            upstream.scheme() == "http" && upstream.host_str() == Some("127.0.0.1"),
            "expected local Anvil"
        );
        let socket = TcpListener::bind("127.0.0.1:0").await?;
        let url = Url::parse(&format!("http://{}/", socket.local_addr()?))?;
        let client =
            reqwest::Client::builder().no_proxy().timeout(Duration::from_secs(5)).build()?;
        let state = Arc::new(Mutex::new(Observed { pin, ..Default::default() }));
        let shared = state.clone();
        let task = tokio::spawn(async move {
            let mut tasks = JoinSet::new();
            loop {
                let (stream, _) = socket.accept().await?;
                while let Some(result) = tasks.try_join_next() {
                    result?;
                }
                let (http, target, state) = (client.clone(), upstream.clone(), shared.clone());
                tasks.spawn(async move {
                    let service = service_fn(move |request| {
                        forward(http.clone(), target.clone(), state.clone(), request)
                    });
                    let _ =
                        http1::Builder::new().serve_connection(TokioIo::new(stream), service).await;
                });
            }
        });
        Ok(Self { url, state, task })
    }

    pub async fn advance(&self, next: Pin) -> Result<()> {
        let mut s = self.state.lock().await;
        ensure!(s.pin.0 < next.0 && s.tags > 0, "reversed or unread finalized pin");
        s.pin = next;
        s.tags = 0;
        s.headers = 0;
        Ok(())
    }

    pub async fn counts(&self, expected: Pin) -> Result<(u64, u64)> {
        let s = self.state.lock().await;
        ensure!(!s.failed && !self.task.is_finished() && s.pin == expected, "L1 view");
        Ok((s.tags, s.headers))
    }
}

impl Drop for View {
    fn drop(&mut self) {
        self.task.abort();
    }
}

async fn forward(
    client: reqwest::Client,
    target: Url,
    state: Arc<Mutex<Observed>>,
    request: Request<Incoming>,
) -> Result<Response<Full<Bytes>>> {
    let body = request.into_body().collect().await?.to_bytes();
    // Serialize a pin change with in-flight reads. Count only successful
    // finalized replies and raw-header probes at that exact pin.
    let mut s = state.lock().await;
    let result = relay(&client, target, &mut s, body).await;
    s.failed |= result.is_err();
    result
}

async fn relay(
    client: &reqwest::Client,
    target: Url,
    s: &mut Observed,
    body: Bytes,
) -> Result<Response<Full<Bytes>>> {
    let mut rpc: Value = serde_json::from_slice(&body)?;
    let method = rpc["method"].as_str().context("expected an individual L1 RPC")?;
    let tag = method == "eth_getBlockByNumber" && rpc["params"][0] == "finalized";
    let number = format!("{:#x}", s.pin.0);
    let header = method == "debug_getRawHeader" && rpc["params"][0] == number;
    let send = client.post(target).header("content-type", "application/json");
    let req = if tag {
        ensure!(rpc["params"] == json!(["finalized", false]), "finalized request shape");
        rpc["params"][0] = json!(number);
        send.json(&rpc)
    } else {
        send.body(body)
    };
    let bytes = req.send().await?.error_for_status()?.bytes().await?;
    if tag {
        let reply: Value = serde_json::from_slice(&bytes)?;
        ensure!(
            reply["id"] == rpc["id"] &&
                reply["result"]["number"] == number &&
                reply["result"]["hash"] == json!(s.pin.1),
            "finalized RPC pin"
        );
        s.tags += 1;
    }
    // Anvil may reply "method unavailable". The caller then checks the
    // numbered JSON header. This is evidence of a probe, not raw RLP support.
    if header {
        s.headers += 1;
    }
    Ok(Response::builder().header("content-type", "application/json").body(Full::new(bytes))?)
}
