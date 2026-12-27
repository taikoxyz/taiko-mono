//! The fake lander advances only the settled checkpoint behind the execution head.

use std::{sync::Arc, time::Duration};

use alloy_eips::BlockNumberOrTag;
use alloy_provider::{Provider, RootProvider};
use anyhow::{Context, Result};
use tokio::{sync::Mutex, task::JoinHandle};

use crate::planter::{InboxValues, Planter};

/// How often the lander runs.
const TICK: Duration = Duration::from_millis(500);

/// How far `lastCheckpoint` trails the EL head, in L2 blocks.
const TRAIL: u64 = 2;

/// What the lander reads and writes.
#[derive(Clone, Debug)]
pub(crate) struct LanderCtx {
    /// Writes the Inbox.
    pub planter: Planter,
    /// The EL whose head is landed (node 0).
    pub l2: RootProvider,
    /// Node 0's CometBFT RPC, for the checkpoint's Comet hash.
    pub cmt: crate::CmtClient,
}

/// The running lander task.
#[derive(Debug)]
pub(crate) struct Lander {
    /// While set, ticks write nothing. The task holds the lock for a whole tick.
    paused: Arc<Mutex<bool>>,
    task: JoinHandle<()>,
}

impl Lander {
    /// Spawns the checkpoint-only fake lander.
    pub(crate) fn spawn(ctx: LanderCtx) -> Self {
        let paused = Arc::new(Mutex::new(false));
        let task = tokio::spawn(run(ctx, paused.clone()));
        Self { paused, task }
    }

    /// Pauses landing; returns once a tick in flight has finished.
    pub(crate) async fn pause(&self) {
        *self.paused.lock().await = true;
    }

    /// Resumes landing.
    pub(crate) async fn resume(&self) {
        *self.paused.lock().await = false;
    }

    pub(crate) fn stop(&self) {
        self.task.abort();
    }
}

impl Drop for Lander {
    fn drop(&mut self) {
        self.stop();
    }
}

/// The lander loop: one [`tick`] every [`TICK`] unless paused; errors are logged and retried.
async fn run(ctx: LanderCtx, paused: Arc<Mutex<bool>>) {
    let mut landed = None;
    loop {
        tokio::time::sleep(TICK).await;
        let paused = paused.lock().await;
        if *paused {
            continue;
        }
        if let Err(e) = tick(&ctx, &mut landed).await {
            tracing::debug!(error = format!("{e:#}"), "fake lander tick failed");
        }
    }
}

/// Advances the checkpoint to `head-TRAIL`; `landed` is the last planted height.
async fn tick(ctx: &LanderCtx, landed: &mut Option<u64>) -> Result<()> {
    let head = ctx.l2.get_block_number().await.context("L2 eth_blockNumber")?;
    let target = head.saturating_sub(TRAIL);
    if landed.is_none_or(|h| h < target) {
        let block = ctx
            .l2
            .get_block_by_number(BlockNumberOrTag::Number(target))
            .await?
            .with_context(|| format!("L2 block {target} missing"))?;
        // The start record holds Comet hash 0.
        let comet_hash = if target == 0 {
            alloy_primitives::B256::ZERO
        } else {
            let value = ctx.cmt.call("block", &[("height", target.to_string())]).await?;
            value["block_id"]["hash"].as_str().context("native Comet checkpoint hash")?.parse()?
        };
        let values = InboxValues {
            checkpoint_comet_hash: Some(comet_hash),
            last_checkpoint: Some((target, block.header.hash)),
            ..Default::default()
        };
        ctx.planter.plant_inbox(&values).await?;
        tracing::debug!(height = target, "fake lander: lastCheckpoint planted");
        *landed = Some(target);
    }
    Ok(())
}
