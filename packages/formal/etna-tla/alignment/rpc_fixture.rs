//! Disposable HTTP endpoint. Pass every request to the test before answering it.
use std::convert::Infallible;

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
    sync::{mpsc, oneshot},
    task::JoinHandle,
};
use url::Url;

type Exchange = (Value, oneshot::Sender<Value>);

pub struct Endpoint {
    pub url: Url,
    pub requests: mpsc::Receiver<Exchange>,
    task: JoinHandle<()>,
}

impl Drop for Endpoint {
    fn drop(&mut self) {
        self.task.abort();
    }
}

impl Endpoint {
    pub async fn start() -> Self {
        let socket = TcpListener::bind(("127.0.0.1", 0)).await.unwrap();
        let url = Url::parse(&format!("http://{}", socket.local_addr().unwrap())).unwrap();
        let (tx, requests) = mpsc::channel::<Exchange>(1);
        let task = tokio::spawn(async move {
            loop {
                let (conn, _) = socket.accept().await.unwrap();
                let serve = service_fn(|request: Request<Incoming>| async {
                    let bytes = request.into_body().collect().await.unwrap().to_bytes();
                    let call: Value = serde_json::from_slice(&bytes).unwrap();
                    assert_eq!(call["jsonrpc"], "2.0");
                    let id = call["id"].clone();
                    let (reply, response) = oneshot::channel();
                    tx.send((call, reply)).await.unwrap();
                    let mut answer = response.await.unwrap();
                    answer["jsonrpc"] = json!("2.0");
                    answer["id"] = id;
                    let body = Full::new(Bytes::from(serde_json::to_vec(&answer).unwrap()));
                    Ok::<_, Infallible>(
                        Response::builder()
                            .header("content-type", "application/json")
                            .body(body)
                            .unwrap(),
                    )
                });
                http1::Builder::new()
                    .keep_alive(false)
                    .serve_connection(TokioIo::new(conn), serve)
                    .await
                    .unwrap();
            }
        });
        Self { url, requests, task }
    }
}
