//! A standalone, disposable anvil for actual-contract blob transaction integration tests.

use std::time::Duration;

use alloy_provider::{Provider, RootProvider};
use anyhow::{Result, ensure};
use rpc::client::connect_http_with_timeout;
use url::Url;

use crate::{
    docker::{DockerEnv, host_port},
    wait::wait_until,
};

/// Provider timeout: anvil 1.8.5's cold EIP-7594 verifier setup took 13.8 s, above the 12 s
/// default.
const STANDALONE_HTTP_TIMEOUT: Duration = Duration::from_secs(30);

/// One anvil container on a private Docker network, removed on drop.
#[derive(Debug)]
pub struct StandaloneAnvil {
    /// Host HTTP endpoint.
    pub http: Url,
    /// Public RPC provider.
    pub provider: RootProvider,
    /// The network and its owned container.
    docker: DockerEnv,
    /// Whether explicit cleanup succeeded.
    stopped: bool,
}

impl StandaloneAnvil {
    /// The private network another fixture container can join.
    pub fn docker_network(&self) -> &str {
        self.docker.network()
    }

    /// The anvil container's name.
    pub fn docker_container(&self) -> String {
        format!("{}-anvil", self.docker.network().strip_suffix("-net").unwrap())
    }

    /// Starts an automining Osaka anvil with chain id 31337 (image override:
    /// `LANDER_ANVIL_IMAGE`); this version returns canonical zero-storage proofs.
    pub async fn start() -> Result<Self> {
        let id = tempfile::Builder::new().prefix("lander-").tempdir()?;
        let suffix =
            id.path().file_name().expect("temporary directory has a name").to_string_lossy();
        let name = format!("{suffix}-anvil");
        let mut docker = DockerEnv::create(format!("{suffix}-net")).await?;
        let image = std::env::var("LANDER_ANVIL_IMAGE")
            .unwrap_or_else(|_| "ghcr.io/foundry-rs/foundry:v1.8.5".into());
        docker
            .run(
                &name,
                &[
                    "-p",
                    "127.0.0.1::8545",
                    "--entrypoint",
                    "anvil",
                    &image,
                    "--host",
                    "0.0.0.0",
                    "--hardfork",
                    "osaka",
                    "--chain-id",
                    "31337",
                    "--slots-in-an-epoch",
                    "1",
                    "--gas-limit",
                    "200000000",
                ],
            )
            .await?;
        let http = Url::parse(&format!("http://127.0.0.1:{}", host_port(&name, 8545).await?))?;
        let provider = connect_http_with_timeout(http.clone(), STANDALONE_HTTP_TIMEOUT);
        let chain_id = wait_until(
            "standalone anvil RPC",
            Duration::from_secs(90),
            Duration::from_millis(250),
            || async { Ok(Some(provider.get_chain_id().await?)) },
        )
        .await?;
        ensure!(chain_id == 31337, "unexpected standalone anvil chain id {chain_id}");
        Ok(Self { http, provider, docker, stopped: false })
    }

    /// Prints the owned container's recent logs.
    pub fn dump_logs(&self) {
        self.docker.dump_logs();
    }

    /// Removes the container and network; drop retries a failed cleanup.
    pub async fn stop(mut self) -> Result<()> {
        self.docker.cleanup().await?;
        self.stopped = true;
        Ok(())
    }
}

impl Drop for StandaloneAnvil {
    /// Dumps logs unless stopped; the Docker resources go with the environment.
    fn drop(&mut self) {
        if !self.stopped && !self.docker.logs_dumped() {
            self.docker.dump_logs();
        }
    }
}
