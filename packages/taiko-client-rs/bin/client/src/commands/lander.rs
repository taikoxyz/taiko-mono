//! Thin CLI entry point for the permissionless Etna lander.

use std::{future::Future, sync::Arc, time::Duration};

use alloy_primitives::U256;
use alloy_provider::{Provider, network::EthereumWallet};
use clap::Parser;
use lander::{
    DummyProofProvider, LanderError, ProofProvider,
    batch::{BatchBuilder, check_min_blocks},
    comet::HttpCometSource,
    l1::{LandingSource, RpcLandingSource},
    metrics::LanderMetrics,
    raiko2::Raiko2ProofProvider,
    remote_signer::RemoteSigner,
    runner::{MAX_RETRY_DELAY, Runner},
    tx::{LandingSender, TxSender, signer_from_file},
};
use rpc::client::connect_http_with_timeout;
use tracing::{info, warn};

use crate::{
    commands::{init_logs, init_metrics, load_chain_params},
    error::Result,
    flags::{common::ObservabilityArgs, lander::LanderArgs},
};

/// Independent lander.
#[derive(Parser, Clone, Debug)]
pub struct LanderSubCommand {
    /// Shared logging and exporter flags.
    #[command(flatten)]
    pub observability_flags: ObservabilityArgs,
    /// Public endpoints, transaction and proof flags.
    #[command(flatten)]
    pub lander_flags: LanderArgs,
}

impl LanderSubCommand {
    /// Check the chain ids and the Inbox, then drive the runner. Startup outages are retried;
    /// safety and configuration errors stop.
    pub async fn run(&self) -> Result<()> {
        let args = &self.lander_flags;
        let raiko2 = args.raiko2();
        init_logs(&self.observability_flags)?;
        LanderMetrics::init(raiko2.is_none());
        let proof_provider = match &raiko2 {
            Some(config) if config.sgx_only => "raiko2-sgx",
            Some(_) => "raiko2-sgx-sp1",
            None => "dummy",
        };
        let proofs: Arc<dyn ProofProvider> = match raiko2 {
            Some(config) => Arc::new(Raiko2ProofProvider::new(config)?),
            None => Arc::new(DummyProofProvider),
        };
        init_metrics(&self.observability_flags)?;
        let l1 = connect_http_with_timeout(args.l1_http_endpoint.clone(), args.rpc_timeout());
        let l2 = connect_http_with_timeout(args.l2_http_endpoint.clone(), args.rpc_timeout());
        let wallet = match &args.remote_signer {
            Some(remote) => retry_bootstrap(args.poll_interval(), || {
                RemoteSigner::connect(
                    remote.signer_url.clone(),
                    remote.signer_address,
                    remote.tls(),
                )
            })
            .await?
            .into(),
            None => {
                let path = args.signing_key.as_ref().expect("clap requires one signer");
                EthereumWallet::from(signer_from_file(path)?)
            }
        };
        let chain_id = retry_bootstrap(args.poll_interval(), || async {
            l2.get_chain_id()
                .await
                .map_err(|_| LanderError::Temporary("L2 chain id is unavailable".into()))
        })
        .await?;
        let (mut params, expected_l1) = load_chain_params(chain_id, args.chain_config.as_deref())?;
        let l1_chain_id = retry_bootstrap(args.poll_interval(), || async {
            l1.get_chain_id()
                .await
                .map_err(|_| LanderError::Temporary("L1 chain id is unavailable".into()))
        })
        .await?;
        super::bind_l1_chain_id(&mut params, expected_l1, U256::from(l1_chain_id))?;
        let landing = Arc::new(RpcLandingSource::new(l1.clone(), params));
        // Refuses an Inbox this client cannot land on before anything else starts.
        let snapshot = retry_bootstrap(args.poll_interval(), || landing.snapshot()).await?;
        let (max_blocks, max_batch_blocks) = (args.max_blocks(), snapshot.max_batch_blocks);
        check_min_blocks(args.min_blocks, max_blocks, max_batch_blocks)?;
        if max_batch_blocks < max_blocks as u64 {
            info!(max_blocks, max_batch_blocks, "the Inbox maxBatchBlocks caps batches");
        }
        let sender = Arc::new(
            retry_bootstrap(args.poll_interval(), || {
                TxSender::new(l1.clone(), wallet.clone(), args.tx(), l1_chain_id)
            })
            .await?,
        );
        let comet = HttpCometSource::new(args.comet_http_endpoint.clone(), args.rpc_timeout())?;
        let batches = BatchBuilder::new(Arc::new(comet), landing.clone(), max_blocks);
        info!(
            chain_id,
            inbox = %snapshot.inbox,
            sender = %sender.sender(),
            proof_provider,
            "running the permissionless Etna lander"
        );
        Runner::new(batches, landing, sender, proofs, args.runner()).run().await?;
        Ok(())
    }
}

/// Retry retryable startup reads with exponential backoff; fatal errors return at once.
async fn retry_bootstrap<T, F, Fut>(base_delay: Duration, mut read: F) -> lander::Result<T>
where
    F: FnMut() -> Fut,
    Fut: Future<Output = lander::Result<T>>,
{
    let mut retry_delay = base_delay;
    loop {
        match read().await {
            Ok(value) => return Ok(value),
            Err(error) if error.is_retryable() => {
                LanderMetrics::retry(&error);
                warn!(%error, retry_seconds=retry_delay.as_secs_f64(), "lander retrying startup RPC");
                tokio::time::sleep(retry_delay).await;
                retry_delay = (retry_delay * 2).min(MAX_RETRY_DELAY.max(base_delay));
            }
            Err(error) => return Err(error),
        }
    }
}
