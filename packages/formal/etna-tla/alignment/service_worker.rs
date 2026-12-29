//! Loopback gates for controlled refusals or a relay to the native worker.
use std::sync::{
    Arc,
    atomic::{AtomicBool, AtomicUsize, Ordering},
};

use anyhow::{Context, Result, ensure};
use http_body_util::{BodyExt, Full};
use hyper::{
    Method, Request, Response,
    body::{Bytes, Incoming},
    header::{ALLOW, CONTENT_TYPE},
    server::conn::http1,
    service::service_fn,
};
use hyper_util::rt::TokioIo;
use serde_json::json;
use tokio::{
    net::TcpListener,
    sync::{Mutex, mpsc, oneshot},
    task::{JoinHandle, JoinSet},
};
use url::Url;

type Reply = Response<Bytes>;
pub type Attempt<T = &'static str> = (Bytes, oneshot::Sender<T>);
pub type Relay = Worker<Reply>;

// Record arrivals before reading the body or waiting for the harness.
// Dequeue order alone cannot distinguish a retry from concurrent POSTs.
#[derive(Default)]
struct Posts {
    count: AtomicUsize,
    active: Mutex<()>,
    overlap: AtomicBool,
}

pub struct Worker<T = &'static str> {
    pub url: Url,
    pub pending: mpsc::Receiver<Attempt<T>>,
    task: JoinHandle<()>,
    posts: Arc<Posts>,
}

impl<T> Drop for Worker<T> {
    fn drop(&mut self) {
        self.task.abort();
    }
}

async fn respond<T>(
    request: Request<Incoming>,
    tx: mpsc::Sender<Attempt<T>>,
    native: Option<Url>,
    respond: fn(T) -> Reply,
    posts: Arc<Posts>,
) -> Result<Response<Full<Bytes>>> {
    let response = Response::builder();
    Ok(match (request.method(), request.uri().path()) {
        (&Method::GET, path @ ("/health" | "/prove/etna")) if native.is_some() => {
            forward(native.as_ref().unwrap(), path, None).await?
        }
        (&Method::GET, "/health") => response.body(Bytes::from_static(b"ok"))?,
        (&Method::GET, "/prove/etna") => {
            response.status(405).header("allow", "POST").body(Bytes::default())?
        }
        (&Method::POST, "/prove/etna") => {
            posts.count.fetch_add(1, Ordering::SeqCst);
            let _guard = posts.active.try_lock().map_err(|err| {
                posts.overlap.store(true, Ordering::SeqCst);
                err
            })?;
            let body = request.into_body().collect().await?.to_bytes();
            let (reply, answer) = oneshot::channel();
            tx.send((body, reply)).await.map_err(|_| anyhow::anyhow!("gate closed"))?;
            // Dropping the reply sender closes the connection without an HTTP response.
            respond(answer.await?)
        }
        _ => response.status(404).body(Bytes::default())?,
    }
    .map(Full::new))
}

impl<T: Send + 'static> Worker<T> {
    async fn listen(native: Option<Url>, reply: fn(T) -> Reply) -> Result<Self> {
        let socket = TcpListener::bind(("127.0.0.1", 0)).await?;
        let url = Url::parse(&format!("http://{}", socket.local_addr()?))?;
        let (tx, pending) = mpsc::channel(1);
        let posts = Arc::new(Posts::default());
        let arrivals = posts.clone();
        let task = tokio::spawn(async move {
            let mut handlers = JoinSet::new();
            loop {
                let (conn, _) = socket.accept().await.unwrap();
                let tx = tx.clone();
                let native = native.clone();
                let posts = arrivals.clone();
                handlers.spawn(async move {
                    let service = service_fn(move |req| {
                        respond(req, tx.clone(), native.clone(), reply, posts.clone())
                    });
                    http1::Builder::new().serve_connection(TokioIo::new(conn), service).await
                });
            }
        });
        Ok(Self { url, pending, task, posts })
    }
}

impl Worker {
    pub async fn start() -> Self {
        Self::listen(None, |code| {
            let message = json!({
                "schema": "raiko2-proof-v1",
                "status": "error",
                "error": { "code": code, "message": "controlled worker refusal" }
            });
            Response::builder()
                .status(413)
                .header("content-type", "application/json")
                .body(Bytes::from(message.to_string()))
                .unwrap()
        })
        .await
        .unwrap()
    }
}

impl Relay {
    pub async fn relay(native: &Url) -> Result<Self> {
        Self::listen(Some(native.clone()), std::convert::identity).await
    }

    pub fn posts(&self) -> usize {
        self.posts.count.load(Ordering::SeqCst)
    }

    pub fn check_posts(&self, expected: usize) -> Result<()> {
        ensure!(!self.posts.overlap.load(Ordering::SeqCst), "overlapping host requests");
        let total = self.posts();
        ensure!(
            total == expected && self.pending.is_empty(),
            "expected {expected} POSTs, got {total}"
        );
        Ok(())
    }

    pub async fn packet(&mut self) -> Result<Attempt<Reply>> {
        let request = self.pending.recv().await.context("native relay stopped")?;
        ensure!(request.0.starts_with(b"ETN9") && request.0.len() > 4, "host packet framing");
        Ok(request)
    }

    pub async fn prove(native: &Url, packet: Bytes) -> Result<Reply> {
        forward(native, "/prove/etna", Some(packet)).await
    }
}

// Forward the real capability checks as well as proof requests. Buffer the
// complete reply so a discarded result cannot leak a partial response.
async fn forward(native: &Url, path: &str, packet: Option<Bytes>) -> Result<Reply> {
    let client = reqwest::Client::builder()
        .no_proxy()
        .redirect(reqwest::redirect::Policy::none())
        .build()?;
    let url = native.join(path)?;
    let proving = packet.is_some();
    let response = match packet {
        Some(bytes) => {
            client.post(url).header(CONTENT_TYPE, "application/octet-stream").body(bytes)
        }
        None => client.get(url),
    }
    .send()
    .await?;
    let status = response.status();
    let mut reply = Response::builder().status(status);
    for name in [ALLOW, CONTENT_TYPE] {
        if let Some(value) = response.headers().get(&name) {
            reply = reply.header(name, value);
        }
    }
    let body = response.bytes().await?;
    if proving {
        ensure!(status == 200, "native service returned {status}");
        let result: serde_json::Value = serde_json::from_slice(&body)?;
        ensure!(
            result["schema"] == "raiko2-proof-v1" &&
                result["status"] == "ok" &&
                result["error"].is_null() &&
                result["result"]["input"].is_string() &&
                result["result"]["proof"].as_str().is_some_and(|p| !p.is_empty()),
            "missing successful native result"
        );
    }
    Ok(reply.body(body)?)
}
