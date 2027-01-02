//! Disposable fixture access to the existing consensus processes and ELs.
use super::*;
use anyhow::ensure;

#[path = "formal_peer.rs"]
mod peer;

async fn app_at(
    i: usize,
    el: &StandaloneReth,
    l1_http: Url,
    params: ChainParams,
    tmp: &TempDir,
    port: u16,
) -> Result<AppNode> {
    AppNode::start(AppConfig {
        index: i,
        reth: RethNode { http: el.http.clone(), auth: el.auth.clone() },
        l1_http,
        params,
        jwt: jwt_path()?,
        store_dir: tmp.path().join(format!("app-{i}")),
        port,
    })
    .await
}

impl ContractConsensus {
    /// G0 remains stopped with its stores intact. Only its extra ELs move to G1.
    pub async fn formal_next(
        &mut self,
        l1_http: Url,
        first: &StandaloneReth,
        params: ChainParams,
        key_dirs: Vec<PathBuf>,
        checkpoint: u64,
    ) -> Result<Self> {
        ensure!(key_dirs.len() == 4 && self.extra_el.len() == 3, "expected four ELs");
        ensure!(self.apps.iter().all(|a| !a.is_running()), "old apps still running");
        let l1 = rpc::client::connect_http_with_timeout(l1_http.clone(), Duration::from_secs(10));
        let genesis = build_genesis(&RpcL1Source::new(l1), &params).await?;
        ensure!(
            genesis.chain_id != self.chain_id &&
                genesis.initial_height == (checkpoint + 1).to_string() &&
                genesis.chain_id == abci::rules::chain_id_for(&params, 1)?,
            "unexpected recovery genesis"
        );
        let tmp = tempfile::Builder::new().prefix("formal-g1-").tempdir()?;
        let mut apps = Vec::new();
        for (i, dir) in key_dirs.iter().enumerate() {
            ensure!(
                self.signing_state_path(i) == crate::signing_state_path(dir, &self.chain_id) &&
                    !crate::signing_state_path(dir, &genesis.chain_id).try_exists()?,
                "unexpected signing domain at peer {i}"
            );
            let el = self.formal_el(first, i);
            apps.push(app_at(i, el, l1_http.clone(), params.clone(), &tmp, free_port()?).await?);
        }
        let (comets, peers) =
            start_validators(tmp.path(), &apps, &key_dirs, &genesis.chain_id, 250)?;
        Ok(Self {
            cmt: peers[0].clone(),
            peers,
            chain_id: genesis.chain_id,
            apps,
            comets,
            extra_el: std::mem::take(&mut self.extra_el),
            tmp,
            stopped: false,
        })
    }

    pub fn formal_el<'a>(&'a self, first: &'a StandaloneReth, i: usize) -> &'a StandaloneReth {
        if i == 0 { first } else { &self.extra_el[i - 1] }
    }

    pub async fn formal_set_el(&mut self, i: usize, replica: StandaloneReth) -> Result<()> {
        ensure!(
            i > 0 && i < self.apps.len() && !self.apps[i].is_running(),
            "expected stopped follower"
        );
        let old = std::mem::replace(&mut self.extra_el[i - 1], replica);
        old.stop().await
    }

    /// Interrupt the disposable validator while its app is waiting on L1.
    /// Leave its execution client, signing state and both stores in place.
    pub async fn formal_interrupt(&mut self, i: usize) {
        self.comets[i].kill();
        self.apps[i].stop().await;
    }

    pub async fn formal_open_app(
        &mut self,
        i: usize,
        replace: Option<(Url, ChainParams)>,
        donor: Option<&StandaloneReth>,
        before_connect: impl AsyncFnOnce(&Self, u64) -> Result<()>,
    ) -> Result<(u16, u64)> {
        let retry = if let Some((l1_http, params)) = replace {
            ensure!(i > 0 && i < self.apps.len(), "expected a follower");
            let port = self.apps[i].port();
            ensure!(
                !self.apps[i].is_running() && self.apps[i].halt().is_none(),
                "expected clean stop"
            );
            let el = &self.extra_el[i - 1];
            let start = app_at(i, el, l1_http, params, &self.tmp, port);
            let (app, height) = if let Some(donor) = donor {
                peer::start_isolated(i, port, el, donor, start, async |height| {
                    before_connect(self, height).await
                })
                .await?
            } else {
                (start.await?, 0)
            };
            self.apps[i] = app;
            height
        } else {
            ensure!(donor.is_none(), "a donor requires an isolated replacement EL");
            self.apps[i].launch().await?;
            0
        };
        Ok((self.apps[i].port(), retry))
    }

    pub fn formal_start_comet(&self, i: usize) -> Result<()> {
        ensure!(self.apps[i].is_running(), "app {i} is down");
        self.comets[i].start()
    }
}
