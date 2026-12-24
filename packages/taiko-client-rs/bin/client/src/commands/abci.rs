//! `abci` subcommand: serves the Etna PoS chain's ABCI++ app to CometBFT.

use abci::{AbciMetrics, App, ChainParams, RpcEngine, RpcL1Source, StartError, Store, serve};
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
async fn chain_params(l1: &Url, l2: &Url, config: Option<&Path>) -> Result<ChainParams> {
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
        let common = &self.common_flags;
        let _engine = super::engine_lease(common)?;
        let flags = &self.abci_flags;
        let _ownership = abci::ownership::ComponentLease::standalone(&flags.data_dir)?;
        let store = Store::new(flags.data_dir.clone());
        store.withdraw_start().map_err(StartError::from)?;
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
        // The transport must not cut the longest L1 read (`list_read_timeout`) short.
        let l1 = RpcL1Source::new(connect_http_with_timeout(
            common.l1_http_endpoint.clone(),
            http_timeout_for(opts.list_read_timeout()),
        ));
        let app = App::open(l1, engine, params, store, opts).await?;
        info!(
            chain_id,
            addr = %flags.addr,
            data_dir = %flags.data_dir.display(),
            head = ?app.state().map(|s| s.last_height),
            "serving the ABCI app"
        );
        serve(app, &flags.addr).await?;
        Ok(())
    }
}

#[cfg(test)]
mod endpoint_errors {
    use std::sync::{
        Arc,
        atomic::{AtomicBool, Ordering},
    };

    use super::*;
    use axum::{Router, http::StatusCode};

    /// An endpoint that answers `first` once and a chain id from then on.
    async fn endpoint(first: (StatusCode, &'static str)) -> Url {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let address = listener.local_addr().unwrap();
        let asked = Arc::new(AtomicBool::new(false));
        let router = Router::new().fallback(move || async move {
            if asked.swap(true, Ordering::Relaxed) {
                (StatusCode::OK, r#"{"jsonrpc":"2.0","id":1,"result":"0x28c59"}"#)
            } else {
                first
            }
        });
        tokio::spawn(async move { axum::serve(listener, router).await });
        format!("http://user-secret:pass-secret@{address}/path-secret?key=query-secret")
            .parse()
            .unwrap()
    }

    #[tokio::test]
    async fn a_refused_or_invalid_chain_id_fails_without_exposing_the_endpoint() {
        for first in [
            (StatusCode::UNAUTHORIZED, "body-secret"),
            (StatusCode::OK, r#"{"jsonrpc":"2.0","id":0,"result":"body-secret"}"#),
            (
                StatusCode::OK,
                r#"{"jsonrpc":"2.0","id":0,"error":{"code":-32601,"message":"body-secret"}}"#,
            ),
        ] {
            let error = l2_chain_id(&endpoint(first).await).await.unwrap_err();
            let rendered = format!("{}\n{error:?}", error.report());
            assert!(!rendered.contains("secret"), "{rendered}");
            assert!(rendered.contains("l2.http"), "{rendered}");
        }
    }

    #[tokio::test]
    async fn a_temporary_failure_is_asked_again() {
        let mut reads = tokio::task::JoinSet::new();
        for first in [
            (StatusCode::TOO_MANY_REQUESTS, ""),
            (StatusCode::OK, "<html><body>Bad gateway</body></html>"),
            (
                StatusCode::OK,
                r#"{"jsonrpc":"2.0","id":0,"error":{"code":-32005,"message":"limit exceeded"}}"#,
            ),
            (
                StatusCode::OK,
                r#"{"jsonrpc":"2.0","id":0,"error":{"code":-32603,"message":"internal error"}}"#,
            ),
        ] {
            let url = endpoint(first).await;
            reads.spawn(async move { (first, l2_chain_id(&url).await) });
        }
        for (first, read) in reads.join_all().await {
            assert!(matches!(read, Ok(167_001)), "{first:?}: {read:?}");
        }
    }
}
