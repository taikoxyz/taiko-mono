//! Observe the unmodified app waiting for a missing EL block before peering.
use super::{AppNode, StandaloneReth};
use abci::app::AbciError;
use anyhow::{Context, Result, bail, ensure};
use std::{io::ErrorKind, net::Ipv4Addr, time::Duration};
use tokio::{net::TcpStream, sync::mpsc, time::timeout};
use tracing::field::{Field, Visit};
use tracing_subscriber::prelude::*;

#[derive(Default)]
struct Retry {
    height: Option<u64>,
    alignment: bool,
    reason: String,
}

impl Visit for Retry {
    fn record_u64(&mut self, field: &Field, value: u64) {
        if field.name() == "height" {
            self.height = Some(value);
        }
    }

    fn record_str(&mut self, field: &Field, value: &str) {
        if field.name() == "method" {
            self.alignment = value == "EL alignment";
        }
    }

    fn record_debug(&mut self, field: &Field, value: &dyn std::fmt::Debug) {
        if field.name() == "reason" {
            self.reason = format!("{value:?}");
        }
    }
}

struct Alignment {
    thread: String,
    retries: mpsc::Sender<u64>,
}

impl<S: tracing::Subscriber> tracing_subscriber::Layer<S> for Alignment {
    fn on_event(&self, event: &tracing::Event<'_>, _: tracing_subscriber::layer::Context<'_, S>) {
        let meta = event.metadata();
        if self.retries.is_closed() ||
            meta.target() != "abci::app::finalize" ||
            *meta.level() != tracing::Level::WARN ||
            std::thread::current().name() != Some(self.thread.as_str())
        {
            return;
        }
        let mut retry = Retry::default();
        event.record(&mut retry);
        // Transport failures can also trigger Backoff::wait. Count only
        // reads for which startup still lacks the committed EL block.
        if retry.alignment &&
            let Some(h) = retry.height &&
            retry.reason == AbciError::ElBlockMissing(h).to_string()
        {
            let _ = self.retries.try_send(h);
        }
    }
}

async fn closed(i: usize, port: u16) -> Result<()> {
    match timeout(Duration::from_secs(2), TcpStream::connect((Ipv4Addr::LOCALHOST, port))).await? {
        Err(e) if e.kind() == ErrorKind::ConnectionRefused => Ok(()),
        Err(e) => Err(e.into()),
        Ok(_) => bail!("app {i} already accepting ABCI before peer connection"),
    }
}

pub(super) async fn start_isolated(
    i: usize,
    port: u16,
    el: &StandaloneReth,
    donor: &StandaloneReth,
    start: impl Future<Output = Result<AppNode>>,
    before_connect: impl AsyncFnOnce(u64) -> Result<()>,
) -> Result<(AppNode, u64)> {
    // AppNode owns a separate thread. Install the process's single observer
    // before polling start, then close the receiver once both checks finish.
    let (tx, mut rx) = mpsc::channel(2);
    let layer = Alignment { thread: format!("abci-app-{i}"), retries: tx };
    tracing::subscriber::set_global_default(tracing_subscriber::registry().with(layer))?;
    let connect = async move {
        let mut observed = 0;
        for _ in 0..2 {
            let h = timeout(Duration::from_secs(15), rx.recv())
                .await
                .with_context(|| format!("waiting for app {i} alignment retry"))?
                .context("alignment observer closed")?;
            ensure!(h > 0 && (observed == 0 || observed == h), "inconsistent retry height {h}");
            observed = h;
            closed(i, port).await?;
        }
        drop(rx);
        before_connect(observed).await?;
        closed(i, port).await?;
        el.connect_to(donor).await?;
        Ok(observed)
    };
    tokio::try_join!(start, connect)
}
