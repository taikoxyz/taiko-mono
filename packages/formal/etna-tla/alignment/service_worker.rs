//! Loopback worker. Hold each real host packet until the test samples the chain.
//! The only possible proof responses are errors.
use std::convert::Infallible;

use http_body_util::{BodyExt, Full};
use hyper::{
    Method, Request, Response,
    body::{Bytes, Incoming},
    server::conn::http1,
    service::service_fn,
};
use hyper_util::rt::TokioIo;
use serde_json::json;
use tokio::{
    net::TcpListener,
    sync::{mpsc, oneshot},
    task::{JoinHandle, JoinSet},
};
use url::Url;

pub type Attempt = (Bytes, oneshot::Sender<&'static str>);

pub struct Worker {
    pub url: Url,
    pub pending: mpsc::Receiver<Attempt>,
    task: JoinHandle<()>,
}

impl Drop for Worker {
    fn drop(&mut self) {
        self.task.abort();
    }
}

async fn respond(
    request: Request<Incoming>,
    tx: mpsc::Sender<Attempt>,
) -> Result<Response<Full<Bytes>>, Infallible> {
    let response = Response::builder();
    let response = match (request.method(), request.uri().path()) {
        (&Method::GET, "/health") => response.body(Full::new(Bytes::from_static(b"ok"))),
        (&Method::GET, "/prove/etna") => {
            response.status(405).header("allow", "POST").body(Full::default())
        }
        (&Method::POST, "/prove/etna") => {
            let body = request.into_body().collect().await.unwrap().to_bytes();
            let (reply, answer) = oneshot::channel();
            tx.send((body, reply)).await.unwrap();
            let code = answer.await.unwrap();
            let message = json!({
                "schema": "raiko2-proof-v1",
                "status": "error",
                "error": { "code": code, "message": "controlled worker refusal" }
            });
            response
                .status(413)
                .header("content-type", "application/json")
                .body(Full::new(Bytes::from(message.to_string())))
        }
        _ => response.status(404).body(Full::default()),
    };
    Ok(response.unwrap())
}

impl Worker {
    pub async fn start() -> Self {
        let socket = TcpListener::bind(("127.0.0.1", 0)).await.unwrap();
        let url = Url::parse(&format!("http://{}", socket.local_addr().unwrap())).unwrap();
        let (tx, pending) = mpsc::channel(1);
        let task = tokio::spawn(async move {
            let mut handlers = JoinSet::new();
            loop {
                let (conn, _) = socket.accept().await.unwrap();
                let tx = tx.clone();
                handlers.spawn(async move {
                    let service = service_fn(move |request| respond(request, tx.clone()));
                    http1::Builder::new().serve_connection(TokioIo::new(conn), service).await
                });
            }
        });
        Self { url, pending, task }
    }
}
