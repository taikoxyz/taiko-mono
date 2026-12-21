//! `abci` subcommand: serves the Etna PoS chain's ABCI++ app to CometBFT.

use abci::{
    AbciMetrics, App, ChainParams, Engine, RpcEngine, RpcL1Source, Store, SwitchGenesis, serve,
};
use async_trait::async_trait;
use clap::Parser;
use rpc::{
    RpcClientError,
    client::{connect_http_with_timeout, http_timeout_for},
};
use std::path::Path;
use tracing::info;
use url::Url;

use crate::{
    commands::{Subcommand, load_chain_params},
    error::{CliError, Result},
    flags::{abci::AbciArgs, common::CommonArgs},
};

/// Command-line interface of the ABCI app.
#[derive(Parser, Clone, Debug)]
#[command(about = "Runs the ABCI++ application of the Etna PoS chain for CometBFT")]
pub struct AbciSubCommand {
    /// Common CLI arguments shared across all subcommands.
    #[command(flatten)]
    pub common_flags: CommonArgs,
    /// ABCI-specific CLI arguments.
    #[command(flatten)]
    pub abci_flags: AbciArgs,
}

impl AbciSubCommand {
    /// Runs the ABCI app until the server fails (a safety halt exits the process with
    /// [`abci::SAFETY_HALT_EXIT_CODE`]).
    pub async fn run(&self) -> Result<()> {
        <Self as Subcommand>::run(self).await
    }
}

/// `eth_chainId` of the L2 execution engine's public endpoint `url`.
async fn l2_chain_id(url: &Url) -> Result<u64> {
    super::rpc_chain_id(url, "l2.http").await?.try_into().map_err(|_| {
        CliError::from(RpcClientError::RpcMessage(
            "l2.http chain id exceeds the supported uint64 EVM chain range".into(),
        ))
    })
}

/// Loads the deployment selected by the EL and checks the configured L1 identity.
pub(super) async fn chain_params(l1: &Url, l2: &Url, config: Option<&Path>) -> Result<ChainParams> {
    let (mut params, expected_l1) = load_chain_params(l2_chain_id(l2).await?, config)?;
    super::bind_l1_chain_id(&mut params, expected_l1, super::rpc_chain_id(l1, "l1.http").await?)?;
    Ok(params)
}

#[async_trait]
impl Subcommand for AbciSubCommand {
    /// Return a reference to the common CLI arguments.
    fn common_args(&self) -> &CommonArgs {
        &self.common_flags
    }

    /// Register the ABCI app metrics.
    fn register_metrics(&self) -> Result<()> {
        AbciMetrics::init();
        Ok(())
    }

    /// Connects to the EL and L1, loads the app state and serves the app.
    async fn run(&self) -> Result<()> {
        self.init_logs()?;

        self.init_metrics()?;
        let _engine = super::engine_lease(&self.common_flags)?;
        self.serve_app(None).await
    }
}

impl AbciSubCommand {
    /// Start the app after its caller has reserved the shared Engine and initialized logging.
    pub(super) async fn serve_app(&self, switch_genesis: Option<SwitchGenesis>) -> Result<()> {
        let common = &self.common_flags;
        let flags = &self.abci_flags;
        let _ownership = abci::ownership::ComponentLease::standalone(&flags.data_dir)?;
        let mut params = chain_params(
            &common.l1_http_endpoint,
            &common.l2_http_endpoint,
            flags.chain_config.as_deref(),
        )
        .await?;
        let chain_id = params.l2_chain_id;
        params.fee_recipient = flags.fee_recipient;
        let opts = flags.app_options();
        let engine = RpcEngine::new(
            common.l2_http_endpoint.clone(),
            common.l2_auth_endpoint.clone(),
            &common.l2_auth_jwt_secret,
            opts.engine_timeout,
        )?;
        engine.check_capabilities().await?;
        // The transport must not cut the longest L1 read (`list_read_timeout`) short.
        let l1 = RpcL1Source::new(connect_http_with_timeout(
            common.l1_http_endpoint.clone(),
            http_timeout_for(opts.list_read_timeout()),
        ));
        let store = Store::new(flags.data_dir.clone());
        // A launcher must never install an earlier process's start.
        store.withdraw_start().map_err(abci::StartError::from)?;
        let mut app = App::new(l1, engine, params, store, opts)?;
        if let Some(switch_genesis) = switch_genesis {
            app = app.with_switch_genesis(switch_genesis);
        }
        let start = app.decide_start().await?;
        let publication = Store::new(flags.data_dir.clone());
        start.publish(&publication).map_err(abci::StartError::from)?;
        info!(
            dir = %publication.start_dir().display(),
            chain_id = %start.genesis().chain_id,
            trust_root = ?start.trust_root(),
            "published the CometBFT start"
        );
        info!(
            chain_id,
            addr = %flags.addr,
            data_dir = %flags.data_dir.display(),
            head = ?app.status().map(|s| s.head),
            "serving the ABCI app"
        );
        serve(app, &flags.addr).await?;
        Ok(())
    }
}

#[cfg(test)]
mod endpoint_errors {
    use super::*;

    #[tokio::test]
    async fn chain_id_failure_does_not_expose_endpoint_credentials() {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let url = Url::parse(&format!(
            "http://user-secret:pass-secret@{}/path-secret?key=query-secret",
            listener.local_addr().unwrap()
        ))
        .unwrap();
        drop(listener);
        let error = l2_chain_id(&url).await.unwrap_err();
        let rendered = format!("{}\n{error:?}", error.report());
        for credential in ["user-secret", "pass-secret", "path-secret", "query-secret"] {
            assert!(!rendered.contains(credential), "chain-id error exposed {credential}");
        }
        assert!(
            rendered.contains("l2.http"),
            "the failed endpoint flag should remain identifiable"
        );
    }
}
