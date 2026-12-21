//! Governance recovery commands `prepare`, `install` and `status`; none manages services.
use crate::{
    commands::abci::chain_params,
    error::Result,
    flags::common::http_url,
    recovery::{
        RecoveryCommandError,
        install::install,
        plan::RecoveryPlan,
        prepare::{own_l1, prepare},
        status::{RecoveryStatus, status},
    },
};
use abci::key::ConsensusKey;
use clap::{Parser, Subcommand};
use std::path::PathBuf;
use url::Url;

/// Recovery actions.
#[derive(Parser, Clone, Debug)]
pub struct AbciRecoverSubCommand {
    /// Exact requested recovery operation.
    #[command(subcommand)]
    pub action: RecoveryAction,
}
/// Each action is one-shot; none starts, stops or signals a service.
#[derive(Subcommand, Clone, Debug)]
pub enum RecoveryAction {
    /// Authenticate a requested generation on own finalized L1 and write its plan file.
    Prepare {
        /// HTTP(S) RPC endpoint of the operator's own L1 node.
        #[arg(long = "l1.http", env = "L1_HTTP", value_parser = http_url)]
        l1_http: Url,
        /// HTTP(S) RPC endpoint of the operator's own alethia-reth.
        #[arg(long = "l2.http", env = "L2_HTTP", value_parser = http_url)]
        l2_http: Url,
        /// Path to a TOML file overriding the built-in chain parameters, as for `abci`.
        #[arg(long = "chain-config")]
        chain_config: Option<PathBuf>,
        /// Explicit nonzero generation; never inferred from the latest node state.
        #[arg(long, value_parser = clap::value_parser!(u64).range(1..=abci::UINT48_MAX))]
        generation: u64,
        /// New plan file; an existing path is never overwritten.
        #[arg(long)]
        out: PathBuf,
        /// Print the plan summary as JSON.
        #[arg(long)]
        json: bool,
    },
    /// Write a fresh Comet home and an empty app directory for a prepared plan.
    Install {
        /// Plan file written by `prepare`.
        #[arg(long)]
        plan: PathBuf,
        /// The node's stock Comet config.toml, used as the template.
        #[arg(long = "comet-config")]
        comet_config: PathBuf,
        /// The node's existing Ed25519 P2P key (config/node_key.json), never a registered key.
        #[arg(long = "node-key")]
        node_key: PathBuf,
        /// New Comet home, absent or empty.
        #[arg(long)]
        home: PathBuf,
        /// New app data directory, absent or empty.
        #[arg(long = "app-dir")]
        app_dir: PathBuf,
    },
    /// Summarize a plan offline and, with a home, whether it is installed there.
    Status {
        /// Plan file written by `prepare`.
        #[arg(long)]
        plan: PathBuf,
        /// Comet home to check for this plan's genesis.
        #[arg(long)]
        home: Option<PathBuf>,
        /// This node's registered consensus public key, the 0x-prefixed compressed key that
        /// `etna-signer keygen` printed, to check whether it is one of the plan's generation keys.
        #[arg(long = "public-key", value_parser = parse_public_key)]
        public_key: Option<ConsensusKey>,
        /// Print the summary as JSON.
        #[arg(long)]
        json: bool,
    },
}

/// Parses a 0x-prefixed compressed SEC1 secp256k1 public key.
fn parse_public_key(value: &str) -> std::result::Result<ConsensusKey, String> {
    value
        .parse::<alloy_primitives::FixedBytes<33>>()
        .ok()
        .and_then(|bytes| ConsensusKey::try_from(bytes).ok())
        .ok_or_else(|| "expected a 0x-prefixed compressed secp256k1 public key".into())
}
impl AbciRecoverSubCommand {
    /// Runs the selected one-shot action.
    pub async fn run(&self) -> Result<()> {
        match &self.action {
            RecoveryAction::Prepare { l1_http, l2_http, chain_config, generation, out, json } => {
                if std::fs::symlink_metadata(out).is_ok() {
                    return Err(RecoveryCommandError::Parse("--out: an existing plan file").into());
                }
                let params = chain_params(l1_http, l2_http, chain_config.as_deref()).await?;
                let l1 = std::sync::Arc::new(own_l1(l1_http.clone()));
                let engine = abci::engine::RpcHistory::new(l2_http.clone());
                let plan = prepare(&params, *generation, l1, &engine).await?;
                plan.write_new(out)?;
                print(&status(&plan, None, None)?, *json)
            }
            RecoveryAction::Install { plan, comet_config, node_key, home, app_dir } => {
                install(&RecoveryPlan::load(plan)?, comet_config, node_key, home, app_dir)?;
                println!("Installed the plan's Comet home and app directory");
                Ok(())
            }
            RecoveryAction::Status { plan, home, public_key, json } => {
                print(&status(&RecoveryPlan::load(plan)?, home.as_deref(), *public_key)?, *json)
            }
        }
    }
}

/// Prints the text report, or the JSON report on one line.
fn print(report: &RecoveryStatus, json: bool) -> Result<()> {
    if json {
        println!(
            "{}",
            serde_json::to_string(report).map_err(|_| RecoveryCommandError::Parse("status"))?
        );
    } else {
        println!("{report}");
    }
    Ok(())
}
