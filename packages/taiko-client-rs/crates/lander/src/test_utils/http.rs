//! A recording HTTP/1.1 JSON server.

use std::sync::{Arc, Mutex};

use serde_json::Value;
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::TcpListener,
};
use url::Url;

/// One request a client sent.
#[derive(Clone, Debug)]
pub(crate) struct Request {
    pub(crate) method: String,
    pub(crate) path: String,
    /// The `x-api-key` header.
    pub(crate) key: Option<String>,
    pub(crate) body: Vec<u8>,
}

impl Request {
    /// The JSON body.
    pub(crate) fn json(&self) -> Value {
        serde_json::from_slice(&self.body).unwrap()
    }
}

/// Serves `respond`'s status and JSON body on a loopback port and records every request.
pub(crate) async fn serve(
    respond: impl Fn(&Request) -> (u16, Value) + Send + Sync + 'static,
) -> (Url, Arc<Mutex<Vec<Request>>>) {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let url = Url::parse(&format!("http://{}/", listener.local_addr().unwrap())).unwrap();
    let seen = Arc::new(Mutex::new(Vec::new()));
    let log = seen.clone();
    let respond = Arc::new(respond);
    tokio::spawn(async move {
        loop {
            let (mut stream, _) = listener.accept().await.unwrap();
            let (log, respond) = (log.clone(), respond.clone());
            tokio::spawn(async move {
                let mut wire = Vec::new();
                let mut block = [0u8; 65536];
                let (head, body) = loop {
                    let read = stream.read(&mut block).await.unwrap();
                    if read == 0 {
                        return;
                    }
                    wire.extend_from_slice(&block[..read]);
                    let Some(end) = wire.windows(4).position(|w| w == b"\r\n\r\n") else {
                        continue;
                    };
                    let head = String::from_utf8(wire[..end].to_vec()).unwrap();
                    let length =
                        header(&head, "content-length").map_or(0, |value| value.parse().unwrap());
                    if wire.len() >= end + 4 + length {
                        break (head, wire[end + 4..end + 4 + length].to_vec());
                    }
                };
                let mut words = head.split_whitespace().map(str::to_owned);
                let request = Request {
                    method: words.next().unwrap(),
                    path: words.next().unwrap(),
                    key: header(&head, "x-api-key"),
                    body,
                };
                let (status, reply) = respond(&request);
                log.lock().unwrap().push(request);
                let reply = reply.to_string();
                let response = format!(
                    "HTTP/1.1 {status} X\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{reply}",
                    reply.len()
                );
                stream.write_all(response.as_bytes()).await.unwrap();
            });
        }
    });
    (url, seen)
}

/// The value of header `name` in a request head.
fn header(head: &str, name: &str) -> Option<String> {
    head.lines().find_map(|line| {
        let (key, value) = line.split_once(':')?;
        key.eq_ignore_ascii_case(name).then(|| value.trim().to_owned())
    })
}
