//! The EL is aligned with the committed head before the ABCI socket opens.

use std::{collections::BTreeMap, time::Duration};

use alloy_consensus::Header;
use prost::Message;
use tendermint_proto::v0_38::abci as pb;
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::TcpStream,
};

use super::{proposal::step, *};
use crate::{
    server::{ServerError, serve_with},
    store::AppState,
};

/// How long a test waits for the server to open or answer.
const WAIT: Duration = Duration::from_secs(30);

/// A localhost port that was free a moment ago.
fn free_port() -> u16 {
    std::net::TcpListener::bind("127.0.0.1:0").unwrap().local_addr().unwrap().port()
}

/// Commits three blocks, then reopens the app on a peerless EL that lost every block above
/// `keep`; returns the app, its committed state and the lost headers.
async fn lagging_el(
    fx: &Fixture,
    dir: &Path,
    keep: impl FnOnce(&AppState) -> u64,
    opts: AppOptions,
) -> (App<MockL1, MockEngine>, AppState, BTreeMap<u64, Header>) {
    let mut app = initialized(fx, dir).await;
    for _ in 0..3 {
        step(&mut app).await;
    }
    let committed = app.state().unwrap().clone();
    let keep = keep(&committed);
    let engine = app.engine().reopen();
    let lost = {
        let mut state = engine.state();
        let lost = state.chain.split_off(&(keep + 1));
        state.known.retain(|_, header| header.number <= keep);
        let ancestor = state.chain[&keep].hash_slow();
        state.historical_state.insert(ancestor);
        state.require_payload_parent = true;
        assert!(state.backfill.is_empty(), "no peer-provided blocks");
        lost
    };
    drop(app);
    (app_with(fx.l1(), engine, fx.params.clone(), dir, opts), committed, lost)
}

/// Connects to `port` once; `None` while nothing listens.
async fn try_connect(port: u16) -> Option<TcpStream> {
    TcpStream::connect(("127.0.0.1", port)).await.ok()
}

/// The handshake's `Info`, as CometBFT v0.40 sends it, over `stream`.
async fn handshake_info(stream: &mut TcpStream) -> pb::ResponseInfo {
    let request = pb::Request {
        value: Some(pb::request::Value::Info(pb::RequestInfo {
            version: "0.39.0".into(),
            block_version: 11,
            p2p_version: 9,
            abci_version: "2.2.0".into(),
        })),
    };
    stream.write_all(&request.encode_length_delimited_to_vec()).await.unwrap();
    let mut buf = Vec::new();
    loop {
        if let Ok(response) = pb::Response::decode_length_delimited(buf.as_slice()) {
            match response.value {
                Some(pb::response::Value::Info(info)) => return info,
                other => panic!("Info answered {other:?}"),
            }
        }
        let mut chunk = [0u8; 4096];
        let n = tokio::time::timeout(WAIT, stream.read(&mut chunk)).await.unwrap().unwrap();
        assert_ne!(n, 0, "the server closed the connection");
        buf.extend_from_slice(&chunk[..n]);
    }
}

/// An EL that holds no retained state's block syncs from its peers before the socket opens.
#[tokio::test]
async fn startup_waits_for_el_peers_when_no_retained_state_is_held() {
    let fx = Fixture::genesis(1);
    let dir = tempfile::tempdir().unwrap();
    let opts = AppOptions {
        elsync_timeout: Duration::from_millis(500),
        ..crate::test_utils::test_options()
    };
    let (app, committed, lost) = lagging_el(&fx, dir.path(), |s| s.last_height - 2, opts).await;
    app.store.prune_states(committed.last_height).unwrap();
    let engine = Arc::clone(&app.engine);
    let port = free_port();
    let addr = format!("tcp://127.0.0.1:{port}");
    let server = tokio::spawn(async move { serve_with(app, &addr, |_: &str| {}).await });
    tokio::time::sleep(Duration::from_secs(2)).await;
    assert!(try_connect(port).await.is_none(), "an unaligned app must not serve the handshake");
    assert!(!server.is_finished());
    assert!(!dir.path().join("fatal-evidence.txt").exists());

    engine.state().backfill.extend(lost);
    let deadline = tokio::time::Instant::now() + WAIT;
    let mut stream = loop {
        if let Some(stream) = try_connect(port).await {
            break stream;
        }
        assert!(!server.is_finished(), "server stopped: {:?}", server.await);
        assert!(tokio::time::Instant::now() < deadline, "the ABCI socket never opened");
        tokio::time::sleep(Duration::from_millis(50)).await;
    };
    let info = handshake_info(&mut stream).await;
    assert_eq!(u64::try_from(info.last_block_height).unwrap(), committed.last_height);
    assert_eq!(info.last_block_app_hash.as_ref(), crate::app::app_hash(&committed).as_bytes());
    server.abort();
}

/// The process ends, so its supervisor restarts it and CometBFT.
#[tokio::test]
async fn the_server_stops_once_the_el_lost_the_committed_head() {
    let fx = Fixture::genesis(1);
    let dir = tempfile::tempdir().unwrap();
    let (app, ..) =
        lagging_el(&fx, dir.path(), |s| s.last_height, crate::test_utils::test_options()).await;
    let engine = Arc::clone(&app.engine);
    let port = free_port();
    let addr = format!("tcp://127.0.0.1:{port}");
    let server = tokio::spawn(async move { serve_with(app, &addr, |_: &str| {}).await });
    let deadline = tokio::time::Instant::now() + WAIT;
    let mut stream = loop {
        if let Some(stream) = try_connect(port).await {
            break stream;
        }
        assert!(tokio::time::Instant::now() < deadline, "the ABCI socket never opened");
        tokio::time::sleep(Duration::from_millis(20)).await;
    };
    handshake_info(&mut stream).await;
    engine.state().chain.retain(|number, _| *number <= 1);
    let request = pb::Request { value: Some(pb::request::Value::Info(Default::default())) };
    stream.write_all(&request.encode_length_delimited_to_vec()).await.unwrap();
    let result = tokio::time::timeout(WAIT, server).await.unwrap().unwrap();
    assert!(
        matches!(&result, Err(ServerError::WorkerStopped(reason)) if reason.contains("lost")),
        "{result:?}"
    );
    assert!(!dir.path().join("fatal-evidence.txt").exists());
}

#[tokio::test]
async fn startup_stops_on_a_contradicting_el() {
    let fx = Fixture::genesis(1);
    let dir = tempfile::tempdir().unwrap();
    let (app, committed, _) =
        lagging_el(&fx, dir.path(), |s| s.last_height, crate::test_utils::test_options()).await;
    {
        let mut engine = app.engine().state();
        let mut other = engine.chain[&committed.last_height].clone();
        other.timestamp += 1;
        engine.known.insert(other.hash_slow(), other.clone());
        engine.chain.insert(committed.last_height, other);
    }
    let port = free_port();
    let addr = format!("tcp://127.0.0.1:{port}");
    let (tx, mut halts) = tokio::sync::mpsc::unbounded_channel();
    let hook = move |reason: &str| tx.send(reason.to_string()).unwrap();
    let result = tokio::time::timeout(WAIT, serve_with(app, &addr, hook)).await.unwrap();
    let Err(ServerError::Alignment(message)) = result else {
        panic!("startup went on: {result:?}");
    };
    assert!(message.contains("safety halt"), "{message}");
    assert_eq!(halts.try_recv().unwrap(), message, "the halt hook runs once");
    assert!(halts.try_recv().is_err());
    assert!(try_connect(port).await.is_none(), "the ABCI socket never opened");
    let evidence = std::fs::read_to_string(dir.path().join("fatal-evidence.txt")).unwrap();
    assert!(evidence.contains(&committed.last_height.to_string()), "{evidence}");
}
