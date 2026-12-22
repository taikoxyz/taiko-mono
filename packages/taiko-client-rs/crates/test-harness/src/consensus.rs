//! Real multi-validator consensus over caller-owned deployed contracts and execution genesis.
use crate::{
    CmtClient, StandaloneReth,
    app::{AppConfig, AppNode, free_port},
    boot::{RethNode, jwt_path},
    cleanup,
    comet_node::{CometNode, start_validators},
    wait_until,
};
use abci::{ChainParams, RpcL1Source, build_genesis};
use anyhow::{Context, Result, ensure};
use std::{path::PathBuf, time::Duration};
use tempfile::TempDir;
use url::Url;

/// Consensus resources only; never plants contracts or advances L1 checkpoints.
pub struct ContractConsensus {
    /// The first validator's RPC.
    pub cmt: CmtClient,
    /// Every validator's RPC.
    pub peers: Vec<CmtClient>,
    /// The genesis document shared by all Comet nodes.
    pub genesis_json: String,
    /// The ABCI apps.
    apps: Vec<AppNode>,
    /// The CometBFT nodes, over caller-owned key directories.
    comets: Vec<CometNode>,
    /// The ELs of every validator after the first.
    extra_el: Vec<StandaloneReth>,
    /// Comet homes and app stores.
    tmp: TempDir,
    /// Suppresses failure diagnostics after clean teardown.
    stopped: bool,
}
impl ContractConsensus {
    /// Starts one validator, with its own EL, per key directory.
    pub async fn start(
        l1_http: Url,
        l2: &StandaloneReth,
        params: ChainParams,
        key_dirs: Vec<PathBuf>,
    ) -> Result<Self> {
        ensure!(!key_dirs.is_empty(), "validators required");
        cleanup::install()?;
        let tmp = tempfile::Builder::new().prefix("real-consensus-").tempdir_in("/tmp")?;
        let provider =
            rpc::client::connect_http_with_timeout(l1_http.clone(), Duration::from_secs(10));
        let genesis = build_genesis(&RpcL1Source::new(provider), &params).await?;
        let mut apps = Vec::new();
        let mut extra_el = Vec::new();
        for i in 0..key_dirs.len() {
            if i > 0 {
                extra_el.push(StandaloneReth::start().await?);
            }
            let el = if i == 0 { l2 } else { &extra_el[i - 1] };
            let app = AppNode::start(AppConfig {
                index: i,
                reth: RethNode { http: el.http.clone(), auth: el.auth.clone() },
                l1_http: l1_http.clone(),
                params: params.clone(),
                jwt: jwt_path()?,
                store_dir: tmp.path().join(format!("app-{i}")),
                port: free_port()?,
            })
            .await?;
            apps.push(app);
        }
        let (comets, peers) =
            start_validators(tmp.path(), &apps, &key_dirs, &genesis.chain_id, 250)?;
        let this = Self {
            cmt: peers[0].clone(),
            peers,
            genesis_json: genesis.to_json_pretty(),
            apps,
            comets,
            extra_el,
            tmp,
            stopped: false,
        };
        this.wait_for_height(1).await?;
        Ok(this)
    }

    /// Sends a signed transaction to the pools of every EL after the first.
    pub async fn broadcast_to_peers(&self, raw: &[u8]) -> Result<()> {
        use alloy_provider::Provider;
        for el in &self.extra_el {
            let _ = el.provider.send_raw_transaction(raw).await?;
        }
        Ok(())
    }
    /// Providers of every validator's EL, `first` (validator 0's) first.
    pub fn execution_providers(&self, first: &StandaloneReth) -> Vec<alloy_provider::RootProvider> {
        std::iter::once(first.provider.clone())
            .chain(self.extra_el.iter().map(|el| el.provider.clone()))
            .collect()
    }
    /// Validator `i`'s app store.
    pub fn app_dir(&self, i: usize) -> PathBuf {
        self.tmp.path().join(format!("app-{i}"))
    }
    /// Validator `i`'s Comet home.
    pub fn comet_home(&self, i: usize) -> PathBuf {
        self.tmp.path().join(format!("comet-{i}"))
    }
    /// The `(http, auth)` endpoints of validator `i`'s EL.
    pub fn execution_endpoints(&self, i: usize, first: &StandaloneReth) -> (Url, Url) {
        let el = if i == 0 { first } else { &self.extra_el[i - 1] };
        (el.http.clone(), el.auth.clone())
    }
    /// The last signature validator `i` recorded.
    pub fn signing_state(&self, i: usize) -> Result<serde_json::Value> {
        self.comets[i].state()
    }

    /// The path of validator `i`'s last signature.
    pub fn signing_state_path(&self, i: usize) -> PathBuf {
        self.comets[i].state_path()
    }

    /// The genesis chain ID every validator signs for.
    pub fn chain_id(&self) -> Result<String> {
        let genesis: serde_json::Value = serde_json::from_str(&self.genesis_json)?;
        Ok(genesis["chain_id"].as_str().context("genesis chain_id")?.to_owned())
    }

    /// Stops validator `i`, keeping its state.
    pub async fn stop_node(&mut self, i: usize) {
        self.comets[i].stop();
        self.apps[i].stop().await;
    }
    /// Restarts validator `i`.
    pub async fn restart_node(&mut self, i: usize) -> Result<()> {
        self.apps[i].launch().await?;
        self.comets[i].start()
    }
    /// Fails with a [`Fatal`](crate::Fatal) error when an app halted or stopped on its own.
    pub fn check_apps(&self) -> Result<()> {
        for app in &self.apps {
            check_app_running(app.halt(), app.exited())?;
        }
        Ok(())
    }
    /// Waits until the first validator reaches `height`.
    pub async fn wait_for_height(&self, height: u64) -> Result<()> {
        wait_until(
            "real consensus height",
            Duration::from_secs(120 + height),
            Duration::from_millis(100),
            || async {
                self.check_apps()?;
                Ok((self.cmt.latest_height().await? >= height).then_some(()))
            },
        )
        .await
    }
    /// Stops every node.
    pub async fn stop(mut self) -> Result<()> {
        for i in 0..self.apps.len() {
            self.stop_node(i).await;
        }
        for el in self.extra_el.drain(..) {
            el.stop().await?;
        }
        self.stopped = true;
        Ok(())
    }
}
impl Drop for ContractConsensus {
    /// Prints diagnostics unless stopped.
    fn drop(&mut self) {
        if !self.stopped {
            for (app, comet) in self.apps.iter().zip(&self.comets) {
                eprintln!("real consensus app halt: {:?}", app.halt());
                comet.dump_logs();
            }
        }
    }
}

/// A [`Fatal`](crate::wait::Fatal) error for a halted or exited app, so polling stops at once.
fn check_app_running(halt: Option<String>, exited: bool) -> Result<()> {
    if let Some(reason) = halt {
        return Err(crate::wait::Fatal(anyhow::anyhow!("ABCI halted: {reason}")).into());
    }
    if exited {
        return Err(crate::wait::Fatal(anyhow::anyhow!("ABCI stopped on its own")).into());
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn terminal_consensus_app_state_is_fatal() {
        for (halt, exited) in [(Some("safety halt".to_owned()), false), (None, true)] {
            assert!(check_app_running(halt, exited).unwrap_err().is::<crate::wait::Fatal>());
        }
        assert!(check_app_running(None, false).is_ok());
    }
}
