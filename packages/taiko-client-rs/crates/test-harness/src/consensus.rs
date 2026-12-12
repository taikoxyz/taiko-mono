//! Real multi-validator consensus over caller-owned deployed contracts and execution genesis.
use crate::{
    CmtClient, StandaloneReth,
    app::{AppConfig, AppNode, free_port},
    boot::{RethNode, host_user, jwt_path, local_url, make_world_writable},
    cometbft::{HomeConfig, write_home},
    docker::{DockerEnv, docker},
    signer::{CometLaunch, SignerNode, signer_transport_keygen},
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
    /// Supervisors over caller-owned signing files.
    signers: Vec<SignerNode>,
    /// Comet container names.
    names: Vec<String>,
    /// The ELs of every validator after the first.
    extra_el: Vec<StandaloneReth>,
    /// The Comet network and containers.
    docker: DockerEnv,
    /// Comet homes and app stores.
    tmp: TempDir,
    /// Suppresses failure diagnostics after clean teardown.
    stopped: bool,
    /// Whether Comet runs on this host rather than in the `names` containers.
    native: bool,
}
impl ContractConsensus {
    /// Starts one validator, with its own EL, per signer directory.
    pub async fn start(
        l1_http: Url,
        l2: &StandaloneReth,
        params: ChainParams,
        signer_dirs: Vec<PathBuf>,
    ) -> Result<Self> {
        Self::start_mode(l1_http, l2, params, signer_dirs, false).await
    }

    /// Like [`ContractConsensus::start`], with Comet as host processes (`ETNA_COMET_BIN`).
    pub async fn start_native(
        l1_http: Url,
        l2: &StandaloneReth,
        params: ChainParams,
        signer_dirs: Vec<PathBuf>,
    ) -> Result<Self> {
        Self::start_mode(l1_http, l2, params, signer_dirs, true).await
    }

    /// Starts the validators; each signer directory needs a key and a domains log.
    async fn start_mode(
        l1_http: Url,
        l2: &StandaloneReth,
        params: ChainParams,
        signer_dirs: Vec<PathBuf>,
        native: bool,
    ) -> Result<Self> {
        ensure!(!signer_dirs.is_empty(), "validators required");
        let tmp = tempfile::Builder::new().prefix("real-consensus-").tempdir_in("/tmp")?;
        let name = tmp.path().file_name().unwrap().to_string_lossy().into_owned();
        let mut docker = DockerEnv::create(format!("{name}-net")).await?;
        let provider =
            rpc::client::connect_http_with_timeout(l1_http.clone(), Duration::from_secs(10));
        let genesis_doc = build_genesis(&RpcL1Source::new(provider), &params).await?;
        let genesis_json = genesis_doc.to_json_pretty();
        let n = signer_dirs.len();
        let names: Vec<_> = (0..n).map(|i| format!("{name}-{i}")).collect();
        let nodes = crate::node_keys(n);
        let mut apps = Vec::new();
        let mut signers = Vec::new();
        let mut peers = Vec::new();
        let mut extra_el = Vec::new();
        let image = std::env::var("COMETBFT_IMAGE").unwrap_or_else(|_| "cometbft/cometbft:v0.40.1@sha256:3a12f4426315328824661e99eb85dc9e59ee03dd97f4d21b7604766e611146a5".into());
        let user = host_user().await?;
        let native_p2p = (0..n).map(|_| free_port()).collect::<Result<Vec<_>>>()?;
        for i in 0..n {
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
            let home = tmp.path().join(format!("comet-{i}"));
            let persistent_peers = (0..n)
                .filter(|j| *j != i)
                .map(|j| {
                    if native {
                        format!("{}@127.0.0.1:{}", nodes[j].node_id(), native_p2p[j])
                    } else {
                        format!("{}@{}:26656", nodes[j].node_id(), names[j])
                    }
                })
                .collect::<Vec<_>>()
                .join(",");
            let rpc_port = free_port()?;
            let signer_port = free_port()?;
            let proxy = format!(
                "tcp://{}:{}",
                if native { "127.0.0.1" } else { "host.docker.internal" },
                app.port()
            );
            // Native: this marker selects the Unix transport; the supervisor picks the socket.
            let transport_key = tmp.path().join(format!("transport-{i}.json"));
            let (signer_address, listener) = if native {
                ("unix://run/signer.sock".into(), String::new())
            } else {
                let peer = signer_transport_keygen(&transport_key)?;
                (
                    format!("noise://{peer}@127.0.0.1:{signer_port}"),
                    format!("noise://{peer}@0.0.0.0:26659"),
                )
            };
            write_home(
                &home,
                &HomeConfig {
                    moniker: &names[i],
                    proxy_app: &proxy,
                    timeout_commit_ms: 1000,
                    persistent_peers: &persistent_peers,
                    genesis_json: &genesis_json,
                    signer_addr: &signer_address,
                    node: &nodes[i],
                },
            )?;
            crate::signer::init_signer_state(&signer_dirs[i], &genesis_doc.chain_id)?;
            let signer = SignerNode::existing(
                signer_dirs[i].clone(),
                tmp.path().join(format!("app-{i}/checkpoint-trust.sock")),
                genesis_doc.chain_id.clone(),
            )?;
            if native {
                use std::os::unix::fs::PermissionsExt;
                std::fs::set_permissions(
                    home.join("config/node_key.json"),
                    std::fs::Permissions::from_mode(0o600),
                )?;
                let path = home.join("config/config.toml");
                let config = std::fs::read_to_string(&path)?
                    .replace("tcp://0.0.0.0:26657", &format!("tcp://127.0.0.1:{rpc_port}"))
                    .replace("tcp://0.0.0.0:26656", &format!("tcp://127.0.0.1:{}", native_p2p[i]));
                std::fs::write(path, config)?;
                let signer = signer.native(home);
                signer.start()?;
                peers.push(CmtClient::new(local_url(rpc_port)?));
                apps.push(app);
                signers.push(signer);
                continue;
            }
            let signer = signer.supervised(
                home.clone(),
                CometLaunch::Docker { container: names[i].clone(), transport_key },
            );
            make_world_writable(&home)?;
            let mount = format!("{}:/cometbft", home.display());
            let rpc = format!("127.0.0.1:{rpc_port}:26657");
            let pv = format!("127.0.0.1:{signer_port}:26659");
            docker
                .create_container(
                    &names[i],
                    &[
                        "--add-host",
                        "host.docker.internal:host-gateway",
                        "--user",
                        &user,
                        "-p",
                        &rpc,
                        "-p",
                        &pv,
                        "-v",
                        &mount,
                        "--entrypoint",
                        "/usr/bin/cometbft",
                        &image,
                        "start",
                        "--home",
                        "/cometbft",
                        "--priv_validator_laddr",
                        &listener,
                    ],
                )
                .await?;
            signer.start()?;
            peers.push(CmtClient::new(local_url(rpc_port)?));
            apps.push(app);
            signers.push(signer);
        }
        let this = Self {
            cmt: peers[0].clone(),
            peers,
            genesis_json,
            apps,
            signers,
            names,
            extra_el,
            docker,
            tmp,
            stopped: false,
            native,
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
    /// Validator `i`'s HRS state.
    pub fn signing_state(&self, i: usize) -> Result<serde_json::Value> {
        self.signers[i].state()
    }

    /// Validator `i`'s HRS path for this chain.
    pub fn signing_state_path(&self, i: usize) -> PathBuf {
        self.signers[i].state_path()
    }

    /// The genesis chain ID every validator signs for.
    pub fn chain_id(&self) -> Result<String> {
        let genesis: serde_json::Value = serde_json::from_str(&self.genesis_json)?;
        Ok(genesis["chain_id"].as_str().context("genesis chain_id")?.to_owned())
    }

    /// Stops validator `i`, keeping its state. The container is stopped too, as a killed
    /// supervisor can leave it running.
    pub async fn stop_node(&mut self, i: usize) -> Result<()> {
        self.signers[i].stop();
        let stopped = if self.native {
            Ok(())
        } else {
            docker(&["stop", "--time", "10", &self.names[i]]).await.map(drop)
        };
        self.apps[i].stop().await;
        stopped
    }
    /// Restarts the app, then its supervised Comet.
    pub async fn restart_node(&mut self, i: usize) -> Result<()> {
        self.apps[i].launch().await?;
        self.signers[i].start()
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
    /// Stops every node, then removes the Docker resources.
    pub async fn stop(mut self) -> Result<()> {
        for i in 0..self.apps.len() {
            self.stop_node(i).await?;
        }
        self.docker.cleanup().await?;
        for el in self.extra_el.drain(..) {
            el.stop().await?;
        }
        self.stopped = true;
        Ok(())
    }
}
impl Drop for ContractConsensus {
    /// Dumps diagnostics unless stopped, then reaps this fixture's resources.
    fn drop(&mut self) {
        if !self.stopped {
            for app in &self.apps {
                eprintln!("real consensus app halt: {:?}", app.halt());
            }
            for signer in &self.signers {
                signer.dump_logs();
            }
            self.docker.dump_logs();
        }
        for signer in &self.signers {
            signer.stop();
        }
        self.docker.cleanup_blocking();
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
