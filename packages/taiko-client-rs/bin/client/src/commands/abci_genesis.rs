//! `abci-genesis` subcommand: writes the Etna PoS chain's CometBFT `genesis.json` from the
//! Ethereum-final genesis record on L1.

use std::{io::Write, path::PathBuf};

use abci::{RpcL1Source, build_genesis};
use clap::Parser;
use rpc::client::{DEFAULT_HTTP_TIMEOUT, connect_http_with_timeout};
use tracing::info;
use tracing_subscriber::EnvFilter;
use url::Url;

use crate::{
    commands::load_chain_params,
    error::{CliError, Result},
    flags::common::http_url,
};

/// Command-line interface of the genesis builder.
#[derive(Parser, Clone, Debug, PartialEq, Eq)]
#[command(
    about = "Writes the CometBFT genesis.json of the Etna PoS chain from the L1 genesis record"
)]
pub struct AbciGenesisSubCommand {
    /// HTTP RPC endpoint of the L1 node; it must serve `eth_getProof` and `eth_getStorageAt`
    /// at the initialization L1 block, and the fallback key list whose hash generation 0's
    /// generation record holds: `getFallbackKeys()` there, or else the list's
    /// `FallbackKeysUpdated` log at or below it.
    #[clap(
        long = "l1.http",
        required = true,
        value_parser = http_url,
        help = "HTTP RPC endpoint of an L1 node serving eth_getProof and eth_getStorageAt at the \
                initialization L1 block, and the generation key list there \
                (getFallbackKeys() or its FallbackKeysUpdated log)"
    )]
    pub l1_http: Url,
    /// The L2 chain id whose built-in chain parameters apply; no L2 node is contacted.
    #[clap(
        long = "l2.chain-id",
        required = true,
        help = "L2 chain id selecting the built-in chain parameters (no L2 node is contacted)"
    )]
    pub l2_chain_id: u64,
    /// Optional TOML file overriding the built-in chain parameters (devnet only).
    #[clap(
        long = "chain-config",
        help = "Optional TOML file overriding the built-in chain parameters (devnet only)"
    )]
    pub chain_config: Option<PathBuf>,
    /// Where to write `genesis.json`; standard output when absent.
    #[clap(long = "out", help = "Path of the genesis.json to write (default: standard output)")]
    pub out: Option<PathBuf>,
}

impl AbciGenesisSubCommand {
    /// Builds the genesis from L1 and writes it as pretty JSON; logs go to standard error.
    pub async fn run(&self) -> Result<()> {
        let filter = EnvFilter::try_from_default_env().unwrap_or_else(|_| EnvFilter::new("info"));
        let _ = tracing_subscriber::fmt()
            .with_env_filter(filter)
            .with_writer(std::io::stderr)
            .try_init();

        let (mut params, expected_l1) =
            load_chain_params(self.l2_chain_id, self.chain_config.as_deref())?;
        super::bind_l1_chain_id(
            &mut params,
            expected_l1,
            super::rpc_chain_id(&self.l1_http, "l1.http").await?,
        )?;
        let l1 =
            RpcL1Source::new(connect_http_with_timeout(self.l1_http.clone(), DEFAULT_HTTP_TIMEOUT));
        let doc = build_genesis(&l1, &params).await?;
        let mut json = doc.to_json_pretty();
        json.push('\n');
        match &self.out {
            Some(path) => std::fs::write(path, json)
                .map_err(|source| CliError::GenesisWrite { path: path.clone(), source })?,
            None => std::io::stdout().lock().write_all(json.as_bytes())?,
        }
        info!(
            chain_id = %doc.chain_id,
            initial_height = %doc.initial_height,
            genesis_time = %doc.genesis_time,
            validators = doc.validators.len(),
            "genesis built"
        );
        Ok(())
    }
}
