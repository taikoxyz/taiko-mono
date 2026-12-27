//! Actual recoveries against real contracts, then the operator's start on fresh stores.
pub mod full_node;
use crate::{
    contracts_support::{
        ContractFixture,
        contracts::{IEtnaInbox, transact, view},
    },
    support::process::{Liveness, Process, wait},
};
use abci::ChainParams;
use alloy::{primitives::aliases::U48, sol_types::SolCall};
use alloy_primitives::U256;
use anyhow::{Context, Result, ensure};
use std::{
    fs,
    path::{Path, PathBuf},
};
use test_harness::{CmtClient, ContractConsensus, DEV_KEY, dev_signer, mine_l1_blocks};
use url::Url;

/// The new generation's fresh stores: a Comet home holding only the stopped node's config and
/// node key, and an app directory the app creates.
pub struct Installed {
    pub home: PathBuf,
    pub app: PathBuf,
}
impl Installed {
    /// The Comet config.
    pub fn config(&self) -> Result<toml::Table> {
        Ok(toml::from_str(&fs::read_to_string(self.home.join("config/config.toml"))?)?)
    }
    /// The genesis document the app published at its start.
    pub fn genesis(&self) -> Result<abci::GenesisDoc> {
        let published = self.app.join(abci::store::START_DIR).join(abci::app::start::GENESIS_FILE);
        Ok(serde_json::from_slice(&fs::read(published)?)?)
    }
}

pub struct RecoveredNode {
    app: Process,
    consensus: Process,
    lander: Option<Process>,
}
impl RecoveredNode {
    /// Stops in reverse start order.
    pub async fn stop(&mut self) -> Result<()> {
        if let Some(lander) = &mut self.lander {
            lander.stop().await?;
        }
        self.consensus.stop().await?;
        self.app.stop().await
    }
}
impl Liveness for RecoveredNode {
    fn running(&mut self) -> Result<()> {
        self.app.running()?;
        self.consensus.running()?;
        self.lander.as_mut().map_or(Ok(()), Process::running)
    }
    fn output(&self) -> String {
        [Some(&self.app), Some(&self.consensus), self.lander.as_ref()]
            .into_iter()
            .flatten()
            .map(Process::output)
            .collect::<Vec<_>>()
            .join("\n")
    }
}

/// One node's recovery inputs.
pub struct Commands {
    pub dir: tempfile::TempDir,
    pub chain: PathBuf,
    pub key: PathBuf,
    pub start_height: u64,
    pub params: ChainParams,
    pub l1_http: Url,
    pub l2_http: Url,
    pub l2_auth: Url,
    pub jwt: PathBuf,
    /// The stopped node's Comet home, source of its config and node key.
    pub old_home: PathBuf,
    pub key_dir: Option<PathBuf>,
    pub lander: bool,
}
impl Drop for Commands {
    fn drop(&mut self) {
        if std::thread::panicking() {
            self.diagnostics();
        }
    }
}
impl Commands {
    pub fn new(f: &ContractFixture, c: &ContractConsensus) -> Result<Self> {
        Self::for_node(f, c, 0)
    }
    pub fn for_node(f: &ContractFixture, c: &ContractConsensus, index: usize) -> Result<Self> {
        let dir = tempfile::Builder::new().prefix("rc-").tempdir_in("/tmp")?;
        let base = dir.path().canonicalize()?;
        let chain = base.join("chain.toml");
        fs::write(
            &chain,
            format!(
                "inbox = \"{}\"\nunsettled_limit = {}\nl1_chain_id = \"{}\"\n",
                f.inbox, f.params.unsettled_limit, f.params.l1_chain_id
            ),
        )?;
        let key = base.join("account.hex");
        fs::write(&key, DEV_KEY.to_string())?;
        let (l2_http, l2_auth) = c.execution_endpoints(index, &f.l2);
        Ok(Self {
            dir,
            chain,
            key,
            start_height: 6,
            params: f.params.clone(),
            l1_http: f.anvil.http.clone(),
            l2_http,
            l2_auth,
            jwt: Path::new(env!("CARGO_MANIFEST_DIR")).join("../../tests/docker/jwt.hex"),
            old_home: c.comet_home(index).canonicalize()?,
            key_dir: Some(f.key_storage.path().join(index.to_string()).canonicalize()?),
            lander: true,
        })
    }
    pub fn start_lander(&self, c: &CmtClient, http: &url::Url) -> Result<Process> {
        let args = self.lander_args(c.url().as_str(), http);
        Process::spawn(&args, self.dir.path().join("original-lander.log"))
    }
    fn lander_args(&self, comet: &str, http: &Url) -> Vec<String> {
        let mut args = [
            "lander",
            "--signing-key",
            &self.key.display().to_string(),
            "--min-blocks",
            "1",
            "--max-blocks",
            "6",
            "--poll.interval",
            "100",
            "--tx.resubmission-timeout",
            "1",
        ]
        .map(String::from)
        .to_vec();
        args.extend(self.public_endpoints(http));
        args.extend(["--comet.http", comet].map(String::from));
        args
    }
    fn public_endpoints(&self, l2: &Url) -> [String; 6] {
        [
            "--l1.http".into(),
            self.l1_http.to_string(),
            "--l2.http".into(),
            l2.to_string(),
            "--chain-config".into(),
            self.chain.display().to_string(),
        ]
    }
    /// The runbook's fresh stores for the new generation: the stopped node's app directory and
    /// Comet data stay where they are, and a new home gets only its config and node key.
    pub fn fresh_stores(&self, name: &str) -> Result<Installed> {
        let home = self.dir.path().canonicalize()?.join(format!("comet-{name}"));
        let app = self.dir.path().canonicalize()?.join(format!("app-{name}"));
        for dir in [&home, &home.join("config")] {
            fs::create_dir(dir)?;
        }
        for file in ["config/config.toml", "config/node_key.json"] {
            fs::copy(self.old_home.join(file), home.join(file))?;
        }
        Ok(Installed { home, app })
    }
    pub async fn start_recovered(
        &self,
        installed: &Installed,
        name: &str,
    ) -> Result<RecoveredNode> {
        let config = installed.config()?;
        let proxy = config["proxy_app"].as_str().context("installed proxy_app")?.to_owned();
        let mut args =
            vec!["abci".into(), "--data-dir".into(), installed.app.display().to_string()];
        args.extend(self.public_endpoints(&self.l2_http));
        for (flag, value) in [
            ("--l2.auth", self.l2_auth.to_string()),
            ("--jwt.secret", self.jwt.display().to_string()),
            ("--abci.addr", proxy.clone()),
            ("--fee-recipient", self.params.fee_recipient.to_string()),
        ] {
            args.extend([flag.into(), value]);
        }
        let log = |role: &str| self.dir.path().join(format!("{name}-{role}.log"));
        let mut app = Process::spawn(&args, log("app"))?;
        let address = proxy.trim_start_matches("tcp://").to_owned();
        wait(&mut app, "the recovered app to listen", 150, || async {
            Ok(tokio::net::TcpStream::connect(&address).await.ok())
        })
        .await?;
        let genesis = installed.genesis()?;
        ensure!(
            genesis.initial_height == (self.start_height + 1).to_string(),
            "the app must start at the actual start {}: {genesis:?}",
            self.start_height
        );
        if let Some(key_dir) = &self.key_dir &&
            !test_harness::signing_state_path(key_dir, &genesis.chain_id).exists()
        {
            test_harness::init_signing_state(key_dir, &genesis.chain_id)?;
        }
        let launcher =
            test_harness::comet_command(&installed.home, &installed.app, self.key_dir.as_deref())?;
        let consensus = Process::spawn_command(launcher, log("comet"))?;
        let lander = if self.lander {
            let rpc = config["rpc"]["laddr"].as_str().context("installed rpc.laddr")?;
            let args = self.lander_args(&rpc.replace("tcp://", "http://"), &self.l2_http);
            Some(Process::spawn(&args, log("lander"))?)
        } else {
            None
        };
        Ok(RecoveredNode { app, consensus, lander })
    }
    pub fn diagnostics(&self) {
        eprintln!("recovery logs: {}", self.dir.path().display());
        if let Ok(files) = fs::read_dir(self.dir.path()) {
            for file in files.flatten() {
                if file.path().extension().is_some_and(|ext| ext == "log") {
                    eprintln!(
                        "{}\n{}",
                        file.path().display(),
                        fs::read_to_string(file.path()).unwrap_or_default()
                    );
                }
            }
        }
    }
}

/// Recovers at `c`, waits for finality and returns the L1 block of the recovery.
pub async fn recover_and_finalize(f: &ContractFixture, c: u64) -> Result<u64> {
    let p = &f.anvil.provider;
    let call = IEtnaInbox::recoverCall {
        _expectedC: U256::from(c),
        _expectedRecoveryNonce: view(p, f.inbox, IEtnaInbox::recoveryNonceCall {}).await?,
        _validUntil: U256::MAX,
        _rules: U48::ZERO,
    };
    let receipt = transact(p, dev_signer().address(), f.inbox, call.abi_encode()).await?;
    mine_l1_blocks(p, 3).await?;
    receipt.block_number.context("recover receipt without a block")
}

pub async fn wait_committed(c: &CmtClient, height: u64, node: &mut impl Liveness) -> Result<()> {
    wait(node, &format!("stock Comet height {height}"), 120, || async {
        // Comet publishes the block before the app's Commit and EL FCU.
        let committed = c.latest_height().await? >= height && c.abci_status().await?.head >= height;
        Ok(committed.then_some(()))
    })
    .await
}
