//! Command implementations.

use std::{io::IsTerminal, net::SocketAddr, path::Path, time::Duration};

use ::abci::{ChainParams, ChainParamsExt, ConfigError, engine::rpc_engine::transport_error};
use alloy_primitives::U256;
use async_trait::async_trait;
use tracing::{info, warn};
use tracing_subscriber::EnvFilter;

use crate::{
    error::{CliError, Result},
    flags::common::{CommonArgs, ObservabilityArgs},
};

pub mod abci;
pub mod driver;
pub mod lander;
pub mod whitelist_preconfirmation_driver;

/// The pause between two reads of a chain identifier.
const CHAIN_ID_RETRY: Duration = Duration::from_secs(3);

/// The chain parameters of `l2_chain_id`: the built-in ones, overridden by the TOML file at
/// `chain_config` when given, validated, plus an explicitly configured L1 identity if present.
pub fn load_chain_params(
    l2_chain_id: u64,
    chain_config: Option<&Path>,
) -> Result<(ChainParams, Option<U256>)> {
    let mut params = ChainParams::builtin(l2_chain_id)?;
    let mut expected_l1 = None;
    if let Some(path) = chain_config {
        let toml = std::fs::read_to_string(path)
            .map_err(|source| CliError::ChainConfigRead { path: path.to_path_buf(), source })?;
        params = params.with_overrides(&toml)?;
        let fields: toml::Table = toml::from_str(&toml).map_err(ConfigError::from)?;
        if fields.contains_key("l1_chain_id") {
            expected_l1 = Some(params.l1_chain_id);
        }
    }
    params.validate().map_err(ConfigError::from)?;
    if params.inbox.is_zero() {
        return Err(ConfigError::MissingInbox { chain_id: l2_chain_id }.into());
    }
    Ok((params, expected_l1))
}

/// Binds parameters to the observed full-width L1 identity, rejecting an explicit mismatch.
pub fn bind_l1_chain_id(
    params: &mut ChainParams,
    expected: Option<U256>,
    actual: U256,
) -> Result<()> {
    if let Some(configured) = expected &&
        configured != actual
    {
        return Err(CliError::L1ChainIdMismatch { configured, actual });
    }
    params.l1_chain_id = actual;
    Ok(())
}

/// Reads the chain identifier from `url`, waiting out the failures that an ordinary EL call
/// retries. Logs and errors name only `flag`, because an RPC error can carry the endpoint's
/// response text.
pub async fn rpc_chain_id(url: &url::Url, flag: &'static str) -> Result<U256> {
    use alloy_provider::Provider;
    let client =
        rpc::client::connect_http_with_timeout(url.clone(), rpc::client::DEFAULT_HTTP_TIMEOUT);
    loop {
        let error = match client.raw_request("eth_chainId".into(), ()).await {
            Ok(id) => return Ok(id),
            Err(error) => error,
        };
        if rpc::client::is_refusal(&error) || !transport_error(flag.into(), error).is_retryable() {
            return Err(CliError::from(rpc::RpcClientError::RpcMessage(format!(
                "{flag} failed to get a full uint256 chain id"
            ))));
        }
        warn!("{flag} gave no chain id; retrying");
        tokio::time::sleep(CHAIN_ID_RETRY).await;
    }
}

/// Shared behaviour for CLI subcommands.
#[async_trait]
pub trait Subcommand {
    /// Access the common CLI arguments.
    fn common_args(&self) -> &CommonArgs;

    /// Initializes the logging system based on shared observability arguments.
    fn init_logs(&self) -> Result<()> {
        init_logs(&self.common_args().observability)
    }

    /// Initialize the Prometheus exporter after registering command metrics.
    fn init_metrics(&self) -> Result<()> {
        if self.common_args().observability.metrics_enabled {
            self.register_metrics()?;
        }
        init_metrics(&self.common_args().observability)
    }

    /// Hook for registering metrics after the exporter has started.
    fn register_metrics(&self) -> Result<()> {
        Ok(())
    }

    /// Execute the subcommand.
    async fn run(&self) -> Result<()>;
}

/// Initialize tracing for a command that does not require Engine API arguments.
pub fn init_logs(args: &ObservabilityArgs) -> Result<()> {
    let env_filter = EnvFilter::try_from_default_env()
        .unwrap_or_else(|_| EnvFilter::new(args.log_level().as_str().to_lowercase()));
    let ansi = match std::env::var("RUST_LOG_STYLE") {
        Ok(value) => match value.to_lowercase().as_str() {
            "always" => true,
            "never" => false,
            _ => std::io::stdout().is_terminal(),
        },
        Err(_) => std::io::stdout().is_terminal(),
    };
    let _ = tracing_subscriber::fmt().with_env_filter(env_filter).with_ansi(ansi).try_init();
    Ok(())
}

/// Start the shared Prometheus exporter when explicitly enabled.
pub fn init_metrics(args: &ObservabilityArgs) -> Result<()> {
    if !args.metrics_enabled {
        return Ok(());
    }
    let metrics_addr = format!("{}:{}", args.metrics_addr, args.metrics_port);
    let socket_addr: SocketAddr = metrics_addr.parse()?;
    crate::metrics::version::VersionInfo::new(env!("CARGO_PKG_VERSION")).register_version_metrics();
    crate::metrics::spawn_server(socket_addr)?;
    info!(target: "metrics", "Prometheus metrics server started at http://{}", metrics_addr);
    Ok(())
}

/// Lock `--engine-control-dir`, if one is given, until the lease drops.
pub(super) fn engine_lease(
    common: &CommonArgs,
) -> Result<Option<::abci::ownership::ComponentLease>> {
    let Some(dir) = &common.engine_control_dir else { return Ok(None) };
    Ok(Some(::abci::ownership::ComponentLease::standalone(&dir.join("writer"))?))
}

#[cfg(test)]
mod tests {
    use super::*;
    use ::abci::config::HOODI_DEVNET_CHAIN_ID;

    #[test]
    fn a_chain_without_a_built_in_inbox_needs_one_in_the_chain_config() {
        let error = load_chain_params(HOODI_DEVNET_CHAIN_ID, None).unwrap_err();
        assert!(matches!(error, CliError::ChainConfig(ConfigError::MissingInbox { .. })));

        let config = tempfile::NamedTempFile::new().unwrap();
        std::fs::write(&config, "inbox = '0x1111111111111111111111111111111111111111'").unwrap();
        let (params, _) = load_chain_params(HOODI_DEVNET_CHAIN_ID, Some(config.path())).unwrap();
        assert_eq!(params.inbox, alloy_primitives::Address::repeat_byte(0x11));
    }
}
