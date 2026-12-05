//! The ABCI socket server.
//!
//! All of CometBFT's connections feed one sequential app worker, so the app needs no
//! consensus-state locking. Each accepted connection bumps [`ConnectionEpoch`] so a reconnecting
//! CometBFT's handshake reconciles the EL again.
//!
//! The ABCI listener opens only after [`AbciHandler::align_before_serving`], so CometBFT never
//! sees a misaligned app (CONS-3.1-9). A safety halt runs the [`HaltHook`] and stops the worker.
//! The pinned CometBFT socket client can hang if a request races with EOF, so process
//! supervision must bound CometBFT's stop separately.

use std::{
    future::Future,
    path::{Path, PathBuf},
    pin::Pin,
    sync::{
        Arc,
        atomic::{AtomicU64, Ordering},
    },
    task::{Context, Poll},
};

use crate::wire::{Request, Response};
use tokio::{
    sync::{mpsc, oneshot},
    task::JoinHandle,
};
use tower::Service;
use tower_abci::BoxError;

use crate::{
    app::{AbciError, App},
    engine::Engine,
    l1::L1Source,
    metrics::AbciMetrics,
};

/// Independent private Unix session control.
mod trust_control;

/// The process exit code after a safety halt.
pub const SAFETY_HALT_EXIT_CODE: i32 = 2;

/// The default ABCI listen address (CometBFT's default `proxy_app`).
pub const DEFAULT_ADDR: &str = "tcp://127.0.0.1:26658";

/// How long [`remove_stale_socket`] waits for its probe connection to an existing socket file.
const SOCKET_PROBE_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(1);

/// Errors of [`serve`]. The server only returns when it fails.
#[derive(Debug, thiserror::Error)]
pub enum ServerError {
    /// The listen address is neither `tcp://<host>:<port>` nor `unix://<path>`.
    #[error("invalid ABCI address {0:?}: expected tcp://<host>:<port> or unix://<path>")]
    InvalidAddr(String),
    /// The listener could not bind or stopped accepting connections.
    #[error("ABCI listener on {addr} failed: {source}")]
    Listen {
        /// The configured listen address.
        addr: String,
        /// The listener's error.
        source: BoxError,
    },
    /// The `unix://` socket path holds something not known to be a stale socket.
    #[error("ABCI socket path {}: {reason}", path.display())]
    SocketPath {
        /// The configured socket path.
        path: PathBuf,
        /// Why the path cannot be used.
        reason: String,
    },
    /// The app worker stopped (a safety halt whose hook returned, or a panic); the value says why.
    #[error("ABCI app worker stopped: {0}")]
    WorkerStopped(String),
    /// [`AbciHandler::align_before_serving`] failed; the ABCI listener never opened.
    #[error("ABCI startup alignment failed: {0}")]
    Alignment(String),
}

/// A parsed ABCI listen address.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum ListenAddr {
    /// `tcp://<host>:<port>`; the value is `<host>:<port>`.
    Tcp(String),
    /// `unix://<path>`; the value is the socket path.
    Unix(PathBuf),
}

impl ListenAddr {
    /// Parses `tcp://<host>:<port>` or `unix://<path>`.
    pub fn parse(addr: &str) -> Result<Self, ServerError> {
        let invalid = || ServerError::InvalidAddr(addr.to_string());
        if let Some(host_port) = addr.strip_prefix("tcp://") {
            match host_port.rsplit_once(':') {
                Some((host, port)) if !host.is_empty() && port.parse::<u16>().is_ok() => {
                    Ok(Self::Tcp(host_port.to_string()))
                }
                _ => Err(invalid()),
            }
        } else if let Some(path) = addr.strip_prefix("unix://") {
            if path.is_empty() { Err(invalid()) } else { Ok(Self::Unix(PathBuf::from(path))) }
        } else {
            Err(invalid())
        }
    }
}

/// Runs once after a request ends in an [`AbciError::SafetyHalt`]; the worker then stops.
pub trait HaltHook: Send + 'static {
    /// Reacts to the safety halt described by `reason`.
    fn halt(&self, reason: &str);
}

/// The production [`HaltHook`]: exits the process with [`SAFETY_HALT_EXIT_CODE`].
#[derive(Clone, Copy, Debug, Default)]
pub struct ExitProcess;

impl HaltHook for ExitProcess {
    /// Exits the process; state is durable since `Commit` persists before it answers.
    fn halt(&self, _reason: &str) {
        std::process::exit(SAFETY_HALT_EXIT_CODE)
    }
}

impl<F: Fn(&str) + Send + 'static> HaltHook for F {
    /// Calls the closure with `reason`.
    fn halt(&self, reason: &str) {
        self(reason)
    }
}

/// The number of ABCI connections the server accepted, shared with the [`App`].
///
/// A change since the last EL reconciliation tells the app the next `Info` is a new handshake
/// (CONS-3.1-9); RPC `/abci_info` reuses a connection and does not change it.
#[derive(Clone, Debug, Default)]
pub struct ConnectionEpoch(Arc<AtomicU64>);

impl ConnectionEpoch {
    /// Counts one more accepted ABCI connection.
    pub fn bump(&self) {
        self.0.fetch_add(1, Ordering::SeqCst);
    }

    /// The number of ABCI connections accepted so far.
    pub fn current(&self) -> u64 {
        self.0.load(Ordering::SeqCst)
    }
}

/// Something that answers ABCI requests one at a time: the [`App`], or a test double.
pub trait AbciHandler: Send + 'static {
    /// The connection count the server bumps for every accepted ABCI connection.
    fn connection_epoch(&self) -> Option<ConnectionEpoch> {
        None
    }

    /// Optional checkpoint control handle/path; test handlers need not expose trust.
    fn checkpoint_control(&self) -> Option<(crate::app::trust::TrustHandle, PathBuf)> {
        None
    }

    /// Performs one bounded local checkpoint retry between consensus requests.
    fn retry_checkpoint(&mut self) -> impl Future<Output = Result<(), AbciError>> + Send {
        async { Ok(()) }
    }

    /// Establishes the committed boundary the handler reports, before the ABCI listener opens.
    fn align_before_serving(&mut self) -> impl Future<Output = Result<(), AbciError>> + Send {
        async { Ok(()) }
    }

    /// Answers `req`.
    fn handle_request(
        &mut self,
        req: Request,
    ) -> impl Future<Output = Result<Response, AbciError>> + Send;
}

impl<L: L1Source, E: Engine> AbciHandler for App<L, E> {
    /// Shares the app's connection count, so that a new handshake reconciles the EL again.
    fn connection_epoch(&self) -> Option<ConnectionEpoch> {
        Some(self.connections().clone())
    }

    /// Shares the private control capability without sharing mutable consensus state.
    fn checkpoint_control(&self) -> Option<(crate::app::trust::TrustHandle, PathBuf)> {
        Some((self.trust_handle(), self.trust_control_path()))
    }

    /// Retries authentication even when a closed signer cannot produce any new blocks.
    fn retry_checkpoint(&mut self) -> impl Future<Output = Result<(), AbciError>> + Send {
        self.refresh_trust()
    }

    /// Forwards to [`App::align_startup`].
    fn align_before_serving(&mut self) -> impl Future<Output = Result<(), AbciError>> + Send {
        self.align_startup()
    }

    /// Forwards to [`App::handle`].
    fn handle_request(
        &mut self,
        req: Request,
    ) -> impl Future<Output = Result<Response, AbciError>> + Send {
        self.handle(req)
    }
}

/// One queued request and where its answer goes.
type Job = (Request, oneshot::Sender<Result<Response, BoxError>>);

/// A cloneable [`Service`] queueing requests for the single app worker, in call order.
#[derive(Clone, Debug)]
pub struct AppService {
    /// The worker's request queue.
    requests: mpsc::UnboundedSender<Job>,
}

impl AppService {
    /// Spawns the worker owning `handler`; its handle resolves with why it stopped.
    pub fn spawn<H: AbciHandler, K: HaltHook>(handler: H, halt: K) -> (Self, JoinHandle<String>) {
        let (requests, queue) = mpsc::unbounded_channel();
        (Self { requests }, tokio::spawn(run_worker(handler, queue, halt)))
    }
}

/// The app worker is gone; requests can no longer be answered.
#[derive(Debug, thiserror::Error)]
#[error("the ABCI app worker has stopped")]
struct WorkerGone;

impl Service<Request> for AppService {
    /// The app's answer.
    type Response = Response;
    /// The app's error, or [`WorkerGone`].
    type Error = BoxError;
    /// Resolves when the worker answered.
    type Future = Pin<Box<dyn Future<Output = Result<Response, BoxError>> + Send>>;

    /// Ready while the worker runs.
    fn poll_ready(&mut self, _cx: &mut Context<'_>) -> Poll<Result<(), BoxError>> {
        Poll::Ready(if self.requests.is_closed() { Err(WorkerGone.into()) } else { Ok(()) })
    }

    /// Queues `req` at once (fixing its place in the order) and returns the answer's future.
    fn call(&mut self, req: Request) -> Self::Future {
        let (reply, answer) = oneshot::channel();
        let queued = self.requests.send((req, reply)).is_ok();
        Box::pin(async move {
            if !queued {
                return Err(WorkerGone.into());
            }
            answer.await.map_err(|_| BoxError::from(WorkerGone))?
        })
    }
}

/// Serves `app` on `addr` until the listener fails; a safety halt exits the process.
pub async fn serve<L: L1Source, E: Engine>(app: App<L, E>, addr: &str) -> Result<(), ServerError> {
    serve_with(app, addr, ExitProcess).await
}

/// [`serve`] for any [`AbciHandler`], running `halt` on a safety halt.
///
/// Order: clear a stale unix socket, bind the trust socket, align, then bind ABCI.
pub async fn serve_with<H: AbciHandler, K: HaltHook>(
    mut handler: H,
    addr: &str,
    halt: K,
) -> Result<(), ServerError> {
    let listen_addr = ListenAddr::parse(addr)?;
    if let ListenAddr::Unix(path) = &listen_addr {
        remove_stale_socket(addr, path).await?;
    }
    let control = handler.checkpoint_control();
    let epoch = handler.connection_epoch().unwrap_or_default();
    let control_task = if let Some((trust, path)) = &control {
        let listener = trust_control::bind(path).await?;
        let trust = trust.clone();
        Some(tokio::spawn(async move {
            let result = trust_control::run(listener, trust.clone()).await;
            trust.revoke("checkpoint control listener stopped");
            result
        }))
    } else {
        None
    };
    let mut lifecycle =
        ServerTasks { tasks: vec![], trust: control.as_ref().map(|(trust, _)| trust.clone()) };
    if let Some(task) = &control_task {
        lifecycle.tasks.push(task.abort_handle());
    }
    if let Err(error) = handler.align_before_serving().await {
        let message = format!("before opening the ABCI socket: {error}");
        if matches!(error, AbciError::SafetyHalt(_)) {
            tracing::error!(
                %message,
                "safety halt: stopping the node before serving; an operator must investigate"
            );
            AbciMetrics::halted().set(1);
            halt.halt(&message);
        }
        return Err(ServerError::Alignment(message));
    }
    let (service, worker) = AppService::spawn(handler, halt);
    lifecycle.tasks.push(worker.abort_handle());
    let listen = listen_native(listen_addr, service, epoch);
    let control_watch = async move {
        match control_task {
            Some(task) => {
                let _ = task.await;
            }
            None => std::future::pending::<()>().await,
        }
    };
    tokio::select! {
        _ = control_watch => Err(ServerError::WorkerStopped("checkpoint control listener stopped".into())),
        result = listen => Err(ServerError::Listen {
            addr: addr.to_string(),
            source: result.err().unwrap_or_else(|| "the listener returned".into()),
        }),
        stopped = worker => Err(ServerError::WorkerStopped(
            stopped.unwrap_or_else(|e| format!("the worker task failed: {e}")),
        )),
    }
}

/// Cancels child tasks and revokes authorization when the server future is dropped.
struct ServerTasks {
    /// Children owned exclusively by this server invocation.
    tasks: Vec<tokio::task::AbortHandle>,
    /// Local readiness shared with outstanding signer connections.
    trust: Option<crate::app::trust::TrustHandle>,
}

impl Drop for ServerTasks {
    /// Revoke synchronously before cancellation can leave any detached worker running.
    fn drop(&mut self) {
        if let Some(trust) = &self.trust {
            trust.revoke("ABCI server stopped");
        }
        for task in &self.tasks {
            task.abort();
        }
    }
}

/// Removes a stale unix socket an earlier run left at `path`, since exiting skips cleanup.
///
/// Only a socket whose probe is refused (`ECONNREFUSED`) is removed; anything else is left in
/// place. On macOS a live listener with a full backlog also refuses, so it looks stale there.
async fn remove_stale_socket(addr: &str, path: &Path) -> Result<(), ServerError> {
    use std::{io::ErrorKind, os::unix::fs::FileTypeExt};

    let listen_error = |source: std::io::Error| ServerError::Listen {
        addr: addr.to_string(),
        source: source.into(),
    };
    let refuse = |reason: String| ServerError::SocketPath { path: path.to_path_buf(), reason };
    let meta = match std::fs::symlink_metadata(path) {
        Ok(meta) => meta,
        Err(e) if e.kind() == ErrorKind::NotFound => return Ok(()),
        Err(e) => return Err(listen_error(e)),
    };
    if !meta.file_type().is_socket() {
        return Err(refuse("the path exists and is not a socket".into()));
    }
    let live = "another process listens on the socket";
    match tokio::time::timeout(SOCKET_PROBE_TIMEOUT, tokio::net::UnixStream::connect(path)).await {
        Ok(Err(e)) if e.kind() == ErrorKind::ConnectionRefused => {}
        Ok(Ok(_)) => return Err(refuse(live.into())),
        Ok(Err(e)) if e.kind() == ErrorKind::WouldBlock => {
            return Err(refuse(format!("{live} (its backlog is full)")));
        }
        Ok(Err(e)) => {
            return Err(refuse(format!("probing the socket failed ({e}); it is left in place")));
        }
        Err(_) => {
            return Err(refuse(format!(
                "the socket did not answer a probe within {SOCKET_PROBE_TIMEOUT:?}; it is left in \
                 place"
            )));
        }
    }
    tracing::info!(path = %path.display(), "removing the stale ABCI socket");
    std::fs::remove_file(path).map_err(listen_error)
}

/// The app worker: answers `queue` one request at a time; returns why it stopped.
async fn run_worker<H: AbciHandler, K: HaltHook>(
    mut handler: H,
    mut queue: mpsc::UnboundedReceiver<Job>,
    halt: K,
) -> String {
    let control = handler.checkpoint_control().map(|(trust, _)| trust);
    let mut retry = tokio::time::interval(std::time::Duration::from_secs(1));
    retry.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
    loop {
        // Trust wake-ups run before the next queued request (SYNC-9-12, SYNC-9-6a).
        let job = tokio::select! {
            biased;
            _ = async { if let Some(trust) = &control { trust.notified().await; } }, if control.is_some() => {
                if let Err(error) = handler.retry_checkpoint().await {
                    if let Some(trust) = &control { trust.revoke(error.to_string()); }
                    let message = format!("checkpoint trust failed: {error}");
                    halt.halt(&message);
                    return message;
                }
                continue;
            }
            job = queue.recv() => job,
            _ = retry.tick(), if control.is_some() => {
                if let Err(error) = handler.retry_checkpoint().await {
                    if let Some(trust) = &control { trust.revoke(error.to_string()); }
                    let message = format!("checkpoint trust failed: {error}");
                    halt.halt(&message);
                    return message;
                }
                continue;
            }
        };
        let Some((req, reply)) = job else { break };
        let method = method_name(&req);
        // A dropped `reply` means the connection is gone: there is nobody to answer.
        match handler.handle_request(req).await {
            Ok(response) => {
                let _ = reply.send(Ok(response));
            }
            Err(AbciError::SafetyHalt(reason)) => {
                tracing::error!(
                    method,
                    %reason,
                    "safety halt: stopping the node; an operator must investigate"
                );
                AbciMetrics::halted().set(1);
                let message = format!("safety halt in {method}: {reason}");
                let _ = reply.send(Err(message.clone().into()));
                halt.halt(&message);
                return message;
            }
            Err(error) => {
                tracing::error!(method, %error, "ABCI request failed");
                let _ = reply.send(Err(Box::new(error)));
            }
        }
    }
    "the request queue closed".to_string()
}

/// The ABCI method name of `req`, for logs.
const fn method_name(req: &Request) -> &'static str {
    match req {
        Request::Echo(_) => "Echo",
        Request::Flush => "Flush",
        Request::Info(_) => "Info",
        Request::InitChain(_) => "InitChain",
        Request::Query(_) => "Query",
        Request::CheckTx(_) => "CheckTx",
        Request::Commit => "Commit",
        Request::ListSnapshots => "ListSnapshots",
        Request::OfferSnapshot(_) => "OfferSnapshot",
        Request::LoadSnapshotChunk(_) => "LoadSnapshotChunk",
        Request::ApplySnapshotChunk(_) => "ApplySnapshotChunk",
        Request::PrepareProposal(_) => "PrepareProposal",
        Request::ProcessProposal(_) => "ProcessProposal",
        Request::ExtendVote(_) => "ExtendVote",
        Request::VerifyVoteExtension(_) => "VerifyVoteExtension",
        Request::FinalizeBlock(_) => "FinalizeBlock",
    }
}

#[cfg(test)]
mod tests;

/// Maximum stock ABCI message size; checked before allocation.
const MAX_ABCI_MESSAGE_BYTES: usize = 100 * 1024 * 1024;

/// Accepts independent Comet connections and cancels every connection on listener shutdown.
/// Each accepted connection bumps `epoch` before its first request can reach the worker.
async fn listen_native(
    addr: ListenAddr,
    service: AppService,
    epoch: ConnectionEpoch,
) -> Result<(), BoxError> {
    let mut connections = tokio::task::JoinSet::new();
    match addr {
        ListenAddr::Tcp(addr) => {
            let listener = tokio::net::TcpListener::bind(addr).await?;
            loop {
                tokio::select! {
                    accepted = listener.accept() => {
                        let (socket, _) = accepted?;
                        epoch.bump();
                        connections.spawn(native_connection(socket, service.clone()));
                    }
                    _ = connections.join_next(), if !connections.is_empty() => {}
                }
            }
        }
        ListenAddr::Unix(path) => {
            let listener = tokio::net::UnixListener::bind(path)?;
            loop {
                tokio::select! {
                    accepted = listener.accept() => {
                        let (socket, _) = accepted?;
                        epoch.bump();
                        connections.spawn(native_connection(socket, service.clone()));
                    }
                    _ = connections.join_next(), if !connections.is_empty() => {}
                }
            }
        }
    }
}

/// Serves stock unsigned-varint-delimited protobuf messages in connection order.
async fn native_connection<S>(mut socket: S, mut service: AppService) -> Result<(), BoxError>
where
    S: tokio::io::AsyncRead + tokio::io::AsyncWrite + Unpin + Send + 'static,
{
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    loop {
        let mut size = 0u64;
        for shift in (0..70).step_by(7) {
            let byte = match socket.read_u8().await {
                Ok(byte) => byte,
                Err(e) if e.kind() == std::io::ErrorKind::UnexpectedEof && shift == 0 => {
                    return Ok(())
                }
                Err(e) => return Err(e.into()),
            };
            if shift == 63 && byte > 1 {
                return Err("ABCI frame length overflow".into());
            }
            size |= u64::from(byte & 0x7f) << shift;
            if byte & 0x80 == 0 {
                if shift != 0 && byte == 0 {
                    return Err("noncanonical ABCI frame length".into());
                }
                break;
            }
        }
        let size = usize::try_from(size)
            .ok()
            .filter(|size| *size <= MAX_ABCI_MESSAGE_BYTES)
            .ok_or("ABCI frame exceeds limit")?;
        let mut bytes = vec![0; size];
        socket.read_exact(&mut bytes).await?;
        let request = Request::decode(&bytes)?;
        let response = service.call(request).await?.encode();
        let mut framed = Vec::with_capacity(response.len() + 10);
        prost::encoding::encode_varint(response.len() as u64, &mut framed);
        framed.extend(response);
        socket.write_all(&framed).await?;
        socket.flush().await?;
    }
}
