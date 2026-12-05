//! The Etna PoS docker devnet: anvil, alethia-reth and CometBFT containers plus in-process
//! `abci` apps.

use std::{
    fs,
    path::PathBuf,
    sync::atomic::{AtomicU64, Ordering},
    time::{Duration, SystemTime, UNIX_EPOCH},
};

use abci::{AppState, ChainParams, GenesisRecord, Status, store::STATE_FILE};
use alloy_eips::BlockNumberOrTag;
use alloy_primitives::B256;
use alloy_provider::{Provider, RootProvider};
use anyhow::{Context, Result, anyhow, ensure};
use rpc::client::{DEFAULT_HTTP_TIMEOUT, connect_http_with_timeout};
use tempfile::TempDir;
use tracing_subscriber::EnvFilter;
use url::Url;

use crate::{
    app::AppNode,
    boot::{POLL, RPC_TIMEOUT, RethNode, boot},
    cometbft::{CmtClient, CmtStatus},
    docker::{DockerEnv, docker},
    keys::ValidatorKey,
    l1::set_interval_mining,
    lander::Lander,
    planter::Planter,
    signer::SignerNode,
    staking::Staking,
    wait::{Fatal, wait_until},
};

/// Shape of a devnet.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct DevnetSpec {
    /// Validator keys generated (and nodes started); `>= 1`.
    pub validators: usize,
    /// How many of the first keys form the Inbox's fallback key list; `1..=validators`.
    pub fallback_keys: usize,
    /// Direct unsettled block limit U.
    pub unsettled_limit: u64,
    /// CometBFT `timeout_commit`, in milliseconds.
    pub timeout_commit_ms: u64,
    /// `forcedInclusionDelay`, in seconds, planted at Inbox slot 282.
    pub forced_inclusion_delay: u64,
    /// `maxAnchorAge`, in seconds, planted at Inbox slot 282.
    pub max_anchor_age: u64,
}

impl Default for DevnetSpec {
    /// One validator and fallback key, `U = 12`, 1 s commits, 1 h delay, 2 h anchor age.
    fn default() -> Self {
        Self {
            validators: 1,
            fallback_keys: 1,
            unsettled_limit: 12,
            timeout_commit_ms: 1000,
            forced_inclusion_delay: 3_600,
            max_anchor_age: 7_200,
        }
    }
}

impl DevnetSpec {
    /// How long a scenario watches a stalled chain to confirm it stays put.
    pub fn stall_hold(&self) -> Duration {
        Duration::from_millis(3 * self.timeout_commit_ms) + Duration::from_secs(2)
    }

    /// Checks the validator counts and indices.
    fn validate(&self) -> Result<()> {
        ensure!(self.validators >= 1, "a devnet needs at least one validator");
        ensure!(
            (1..=self.validators).contains(&self.fallback_keys),
            "fallback_keys must be in 1..={}",
            self.validators
        );
        Ok(())
    }
}

/// Installs a `tracing` subscriber honouring `RUST_LOG` (default `info`) once per process.
pub fn init_tracing() {
    let filter = EnvFilter::try_from_default_env().unwrap_or_else(|_| EnvFilter::new("info"));
    let _ = tracing_subscriber::fmt().with_env_filter(filter).with_test_writer().try_init();
}

/// A running devnet; see the crate docs.
#[derive(Debug)]
pub struct Devnet {
    /// The unique id in every docker name.
    id: String,
    /// The fake lander (stopped first on teardown).
    lander: Lander,
    /// The apps, by validator index.
    apps: Vec<AppNode>,
    /// The guarded FilePV helpers.
    signers: Vec<SignerNode>,
    /// The CometBFT RPC clients, by validator index.
    cmt: Vec<CmtClient>,
    /// The alethia-reth nodes, by validator index.
    reth: Vec<RethNode>,
    /// anvil provider.
    l1: RootProvider,
    /// The validator keys.
    keys: Vec<ValidatorKey>,
    /// The chain parameters the apps run with.
    params: ChainParams,
    /// The planted genesis record.
    genesis: GenesisRecord,
    /// Writes L1 state.
    planter: Planter,
    /// The containers and the network.
    docker: DockerEnv,
    /// CometBFT homes and app stores, deleted last when the devnet drops.
    _tmp: TempDir,
    /// Whether [`Devnet::stop`] succeeded; otherwise dropping prints the diagnostics.
    stopped: bool,
}

impl Devnet {
    /// Starts a devnet of shape `spec`; on failure prints logs and removes what it created.
    pub async fn start(spec: DevnetSpec) -> Result<Self> {
        init_tracing();
        spec.validate()?;
        let id = unique_id();
        let tmp = tempfile::Builder::new().prefix(&format!("abci-{id}-")).tempdir_in("/tmp")?;
        let mut docker = DockerEnv::create(format!("abci-{id}")).await?;
        match boot(&id, &spec, &mut docker, tmp.path()).await {
            Ok(b) => {
                tracing::info!(id, network = docker.network(), "devnet started");
                Ok(Self {
                    id,
                    lander: b.lander,
                    apps: b.apps,
                    signers: b.signers,
                    cmt: b.cmt,
                    reth: b.reth,
                    l1: b.l1,
                    keys: b.keys,
                    params: b.params,
                    genesis: b.genesis,
                    planter: b.planter,
                    docker,
                    _tmp: tmp,
                    stopped: false,
                })
            }
            Err(e) => {
                eprintln!("devnet {id} failed to start: {e:#}");
                docker.dump_logs();
                if let Err(cleanup) = docker.cleanup().await {
                    eprintln!("devnet {id} cleanup: {cleanup:#}");
                }
                Err(e)
            }
        }
    }

    /// The unique id in every docker name of this devnet (`abci-<id>-…`).
    pub fn id(&self) -> &str {
        &self.id
    }

    /// The app's persisted data directory inside this devnet's temporary workspace.
    pub fn app_data_dir(&self, i: usize) -> PathBuf {
        assert!(i < self.apps.len(), "app index out of range");
        self._tmp.path().join(format!("app-{i}"))
    }

    /// The chain parameters the apps run with.
    pub fn params(&self) -> &ChainParams {
        &self.params
    }

    /// The planted genesis record.
    pub fn genesis(&self) -> &GenesisRecord {
        &self.genesis
    }

    /// The validator keys; the first `fallback_keys` form the Inbox's fallback key list.
    pub fn keys(&self) -> &[ValidatorKey] {
        &self.keys
    }

    /// A provider for anvil.
    pub fn l1(&self) -> &RootProvider {
        &self.l1
    }

    /// The public JSON-RPC URL of alethia-reth `i`.
    pub fn l2_http(&self, i: usize) -> Url {
        self.reth[i].http.clone()
    }

    /// A provider for alethia-reth `i`.
    pub fn l2_provider(&self, i: usize) -> RootProvider {
        connect_http_with_timeout(self.l2_http(i), DEFAULT_HTTP_TIMEOUT)
    }

    /// The staking driver over every EL of this devnet, reading from EL 0 (see [`Staking`]).
    pub async fn staking(&self) -> Result<Staking> {
        let els = (0..self.reth.len()).map(|i| self.l2_provider(i)).collect();
        Staking::new(els, self.params.staking).await
    }

    /// Returns a real Engine client after the validator app has stopped.
    pub fn rpc_engine(&self, i: usize) -> Result<abci::RpcEngine> {
        self.apps[i].rpc_engine()
    }

    /// Builds an isolated app over a test-owned saved parent and Engine adapter.
    pub fn detached_app<E: abci::Engine>(
        &self,
        i: usize,
        store: abci::Store,
        engine: E,
    ) -> Result<abci::App<abci::RpcL1Source, E>> {
        self.apps[i].detached_app(store, engine)
    }

    /// The hashes of blocks `1..=head` of alethia-reth `i`.
    pub async fn l2_block_hashes(&self, i: usize, head: u64) -> Result<Vec<B256>> {
        let l2 = self.l2_provider(i);
        let mut hashes = Vec::new();
        for h in 1..=head {
            let block = l2
                .get_block_by_number(BlockNumberOrTag::Number(h))
                .await?
                .with_context(|| format!("L2 block {h} missing on alethia-reth {i}"))?;
            hashes.push(block.header.hash);
        }
        Ok(hashes)
    }

    /// The docker container name of CometBFT node `i`.
    pub fn cmt_container(&self, i: usize) -> String {
        format!("abci-{}-cmt-{i}", self.id)
    }

    /// Whether CometBFT node `i`'s container is running; an ABCI disconnect alone may not exit it.
    pub async fn cmt_running(&self, i: usize) -> Result<bool> {
        let name = self.cmt_container(i);
        Ok(docker(&["inspect", "-f", "{{.State.Running}}", &name]).await? == "true")
    }

    /// Stops CometBFT before the app, keeping ABCI available while consensus drains.
    /// The 10 s grace bounds a stuck Comet. Callers must not touch the store until this succeeds.
    pub async fn node_stop(&mut self, i: usize) -> Result<()> {
        let name = self.cmt_container(i);
        self.signers[i].stop();
        let stopped = docker(&["stop", "--time", "10", &name]).await;
        self.app_stop(i).await;
        stopped?;
        let exit = docker(&["inspect", "--format", "{{.State.ExitCode}}", &name]).await?;
        if exit == "137" {
            tracing::warn!(node = i, container = %name, "CometBFT stopped with SIGKILL; inspect its shutdown logs");
        }
        Ok(())
    }

    /// Restarts CometBFT node `i` and waits until its RPC answers, i.e. the handshake is done.
    pub async fn cmt_restart(&self, i: usize) -> Result<()> {
        self.cmt_restart_begin(i).await?;
        let name = self.cmt_container(i);
        let client = &self.cmt[i];
        wait_until(&format!("{name} RPC after restart"), RPC_TIMEOUT, POLL, || async move {
            Ok(Some(client.latest_height().await?))
        })
        .await
        .map(drop)
    }

    /// Starts a Comet/helper restart without waiting for the handshake, so failure-path tests
    /// can observe a safety halt. The container is stopped too: a killed supervisor can leave it
    /// running.
    pub async fn cmt_restart_begin(&self, i: usize) -> Result<()> {
        let name = self.cmt_container(i);
        self.signers[i].stop();
        docker(&["stop", "--time", "10", &name]).await?;
        self.signers[i].start()
    }

    /// The actual FilePV anti-double-sign state outside the Comet-mounted home.
    pub fn signer_state(&self, i: usize) -> Result<serde_json::Value> {
        self.signers[i].state()
    }

    /// Swaps test identities between Comet peers, keeping each node's WAL and FilePV state.
    pub fn signer_swap_identity(&self, destination: usize, source: usize) {
        assert_ne!(destination, source);
        self.signers[destination].swap_identity(&self.signers[source]);
    }

    /// Number of requests delegated to FilePV after a fresh Ready check.
    pub fn signer_authorizations(&self, i: usize) -> Result<usize> {
        self.signers[i].authorizations()
    }

    /// Current checkpoint trust through the private control socket; never starts a session.
    pub async fn trust_control(&self, i: usize, session: &str) -> Result<serde_json::Value> {
        use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
        let socket = self.app_data_dir(i).join("checkpoint-trust.sock");
        tokio::time::timeout(Duration::from_secs(2), async {
            let mut stream = tokio::net::UnixStream::connect(socket).await?;
            let request =
                serde_json::json!({"schema_version":2,"op":"check_session","session_id":session});
            stream.write_all(format!("{request}\n").as_bytes()).await?;
            let mut line = String::new();
            BufReader::new(stream).read_line(&mut line).await?;
            Ok::<_, anyhow::Error>(serde_json::from_str(&line)?)
        })
        .await
        .context("trust control timed out")?
    }

    /// The RPC client of CometBFT node `i`.
    pub fn cmt(&self, i: usize) -> &CmtClient {
        &self.cmt[i]
    }

    /// The L1 state planter.
    pub fn planter(&self) -> &Planter {
        &self.planter
    }

    /// Pauses the fake lander; returns once any in-flight landing is mined.
    pub async fn lander_pause(&self) {
        self.lander.pause().await;
    }

    /// Resumes the fake lander.
    pub fn lander_resume(&self) {
        self.lander.resume();
    }

    /// The reason of app `i`'s safety halt, if it halted.
    pub fn app_halt(&self, i: usize) -> Option<String> {
        self.apps[i].halt()
    }

    /// Whether app `i` is running.
    pub fn app_running(&self, i: usize) -> bool {
        self.apps[i].is_running()
    }

    /// Stops app `i`, modelling a crash (CometBFT may stay stuck); see [`Devnet::node_stop`].
    pub async fn app_stop(&mut self, i: usize) {
        self.apps[i].stop().await;
    }

    /// Restarts app `i` on its store and port; returns once it listens.
    pub async fn app_start(&mut self, i: usize) -> Result<()> {
        self.apps[i].launch().await
    }

    /// Crash-replays validator `i` after its app state is lost; returns the persisted and the
    /// rebuilt state. The lander stays paused so `lastCheckpoint` is frozen during the replay.
    pub async fn replay_after_state_loss(&mut self, i: usize) -> Result<(AppState, AppState)> {
        self.lander_pause().await;
        self.app_stop(i).await;
        self.node_stop(i).await?;
        let file = self.app_data_dir(i).join(STATE_FILE);
        let before: AppState = serde_json::from_slice(&fs::read(&file)?)?;
        let old_head = before.last_height;
        let old_hashes = self.l2_block_hashes(i, old_head).await?;
        fs::rename(&file, self.app_data_dir(i).join("abci-state.saved.json"))?;
        ensure!(!file.exists(), "app {i} would start with a state file");

        self.app_start(i).await?;
        self.cmt_restart(i).await?;
        self.wait_for_height(i, old_head, Duration::from_secs(60)).await?;
        let restored: AppState = serde_json::from_slice(&fs::read(&file)?)?;
        ensure!(
            restored.last_height >= old_head,
            "app {i} replayed to {}, below its old head {old_head}",
            restored.last_height
        );
        ensure!(
            self.l2_block_hashes(i, old_head).await? == old_hashes,
            "alethia-reth {i} changed below the old head {old_head}"
        );
        self.lander_resume();
        self.wait_for_height(i, old_head + 3, Duration::from_secs(60)).await?;
        Ok((before, restored))
    }

    /// Suspends the anvil container so L1 requests time out (unlike [`Devnet::l1_pause`]).
    pub async fn l1_rpc_pause(&self) -> Result<()> {
        docker(&["pause", &format!("abci-{}-anvil", self.id)]).await.map(drop)
    }

    /// Resumes the suspended anvil container.
    pub async fn l1_rpc_resume(&self) -> Result<()> {
        docker(&["unpause", &format!("abci-{}-anvil", self.id)]).await.map(drop)
    }

    /// Pauses anvil's interval mining; [`Planter::next_block`] resumes it on commit.
    pub async fn l1_pause(&self) -> Result<()> {
        set_interval_mining(&self.l1, 0).await
    }

    /// Resumes anvil's interval mining at one block per second.
    pub async fn l1_resume(&self) -> Result<()> {
        set_interval_mining(&self.l1, 1).await
    }

    /// Fails with a [`Fatal`] error when an app halted or exited on its own.
    pub fn check_apps(&self) -> Result<()> {
        for (j, app) in self.apps.iter().enumerate() {
            if let Some(reason) = app.halt() {
                return Err(Fatal(anyhow!("app {j} halted: {reason}")).into());
            }
            if app.exited() {
                return Err(Fatal(anyhow!("app {j} stopped on its own")).into());
            }
        }
        Ok(())
    }

    /// Waits until CometBFT node `i` committed height `h`; returns the height reached.
    pub async fn wait_for_height(&self, i: usize, h: u64, timeout: Duration) -> Result<u64> {
        let what = format!("CometBFT node {i} at height {h}");
        wait_until(&what, timeout, POLL, || async move {
            self.check_apps()?;
            let height = self.cmt[i].latest_height().await?;
            Ok((height >= h).then_some(height))
        })
        .await
        .inspect_err(|e| {
            eprintln!("devnet {}: {e:#}", self.id);
            self.print_statuses();
            self.docker.dump_logs();
        })
    }

    /// CometBFT node `i`'s latest height and validator set.
    pub async fn cmt_status(&self, i: usize) -> Result<CmtStatus> {
        self.cmt[i].status().await
    }

    /// App `i`'s `/status`, queried through its CometBFT node.
    pub async fn abci_status(&self, i: usize) -> Result<Status> {
        self.cmt[i].abci_status().await
    }

    /// Prints the tail of every container's log.
    pub fn dump_logs(&self) {
        self.docker.dump_logs();
    }

    /// Stops the devnet; only a successful stop spares the drop's diagnostics.
    pub async fn stop(mut self) -> Result<()> {
        self.lander.stop();
        for i in 0..self.apps.len() {
            self.node_stop(i).await?;
        }
        self.docker.cleanup().await?;
        self.stopped = true;
        Ok(())
    }

    /// Prints signer logs and each app's halt reason.
    fn print_statuses(&self) {
        for signer in &self.signers {
            signer.dump_logs();
        }
        for (i, app) in self.apps.iter().enumerate() {
            if let Some(reason) = app.halt() {
                eprintln!("app {i} safety halt: {reason}");
            }
        }
    }
}

impl Drop for Devnet {
    /// Prints diagnostics unless [`Devnet::stop`] succeeded or logs were already dumped, then
    /// removes the containers.
    fn drop(&mut self) {
        self.lander.stop();
        if !self.stopped && !self.docker.logs_dumped() {
            eprintln!("devnet {} dropped without a successful stop()", self.id);
            self.print_statuses();
            self.docker.dump_logs();
        }
        self.docker.cleanup_blocking();
        for signer in &self.signers {
            signer.stop();
        }
    }
}

/// A process-unique, run-unique id for docker names.
fn unique_id() -> String {
    static NEXT: AtomicU64 = AtomicU64::new(0);
    let nanos = SystemTime::now().duration_since(UNIX_EPOCH).map_or(0, |d| d.subsec_nanos());
    format!("{:08x}{}", nanos ^ std::process::id(), NEXT.fetch_add(1, Ordering::Relaxed))
}
