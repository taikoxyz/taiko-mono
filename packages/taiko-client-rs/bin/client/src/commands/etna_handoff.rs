//! Stage the complete Unzen driver before serving Etna ABCI on the same execution chain.

use abci::{AbciMetrics, SwitchGenesis};
use clap::Parser;
use driver::{Driver, metrics::DriverMetrics};
use tracing::info;

use super::{
    abci::{AbciSubCommand, chain_params},
    driver::{UnzenArgs, build_config},
    engine_lease, init_logs, init_metrics,
};
use crate::{
    error::{CliError, Result},
    flags::{abci::AbciArgs, common::CommonArgs, driver::DriverArgs},
};

/// Synchronize to the final Unzen block and start Etna without releasing Engine ownership.
#[derive(Parser, Clone, Debug)]
#[command(about = "Derives the finalized Unzen end, then serves Etna ABCI")]
pub struct EtnaHandoffSubCommand {
    /// Own L1/EL endpoints and the shared Engine control directory.
    #[command(flatten)]
    pub common_flags: CommonArgs,
    /// Pre-fork synchronization and blob acquisition settings.
    #[command(flatten)]
    pub driver_flags: DriverArgs,
    /// Existing Unzen Inbox and optional devnet Unzen activation override.
    #[command(flatten)]
    pub unzen_flags: UnzenArgs,
    /// Etna state, listening address, beneficiary and deployment configuration.
    #[command(flatten)]
    pub abci_flags: AbciArgs,
}

impl EtnaHandoffSubCommand {
    /// Hold the Engine lease across both stages.
    pub async fn run(&self) -> Result<()> {
        let common = &self.common_flags;
        init_logs(&common.observability)?;
        DriverMetrics::init();
        AbciMetrics::init();
        init_metrics(&common.observability)?;
        let _engine = engine_lease(common)?;
        let params = chain_params(
            &common.l1_http_endpoint,
            &common.l2_http_endpoint,
            self.abci_flags.chain_config.as_deref(),
        )
        .await?;
        let switch = params.switch.as_ref().ok_or_else(|| {
            CliError::Handoff(
                "etna-handoff requires the chain's switching deployment configuration".into(),
            )
        })?;
        if switch.unzen_inbox != self.unzen_flags.inbox {
            return Err(CliError::Handoff(
                "driver Inbox differs from the configured Unzen Inbox".into(),
            ));
        }
        protocol::shasta::set_devnet_unzen_override(self.unzen_flags.devnet_unzen_timestamp);
        let driver =
            Driver::new(build_config(common, &self.driver_flags, &self.unzen_flags, false)).await?;
        let derived = driver
            .run_until_etna(switch.fork_timestamp, common.engine_control_dir.join("unzen-end.json"))
            .await?;
        let switch_genesis = SwitchGenesis {
            l1_number: derived.finalized_l1_number,
            l1_hash: derived.finalized_l1_hash,
            height: derived.height,
            hash: derived.hash,
        };
        // run_until_etna returns only between completed batches, with no detached Engine writers.
        drop(driver);
        info!(
            height = switch_genesis.height,
            hash = %switch_genesis.hash,
            "Unzen derivation drained; starting Etna once its start is final"
        );
        AbciSubCommand { common_flags: common.clone(), abci_flags: self.abci_flags.clone() }
            .serve_app(Some(switch_genesis))
            .await
    }
}
