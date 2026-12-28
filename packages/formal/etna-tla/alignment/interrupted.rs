//! Real operator stops on the replacement home, before and after the first vote.

use std::os::unix::process::ExitStatusExt;

use super::*;
use crate::support::{process::Process, rejoin_vote::pause};

#[derive(Default)]
pub(super) struct Stops {
    pub(super) genesis: bool,
    pub(super) pending: bool,
}

impl Timeline<'_> {
    // Advance finalized L1 while the operator is away. Neither the replacement
    // nor the retired generation may change, even when a peer is still running.
    async fn away(&self, home: &Installed, file: &Path, archive: &Archive) -> Result<()> {
        let authority = rejoin_record::authority(self.f).await?;
        let checkpoint = self.f.checkpoint().await?;
        let frozen = Archive::freeze(
            self.f,
            authority.generation,
            vec![home.app.clone(), home.home.clone()],
            vec![file.to_owned()],
        )
        .await?;
        mine_l1_blocks(&self.f.anvil.provider, 3).await?;
        ensure!(
            rejoin_record::authority(self.f).await? == authority &&
                self.f.checkpoint().await? == checkpoint,
            "recovery changed during interruption"
        );
        frozen.check(self.f).await?;
        archive.check(self.f).await
    }

    // Commands::start_recovered always starts both processes. Start only ABCI
    // here so that even a fast launcher cannot sign before the interruption.
    pub(super) async fn stop_app(
        &mut self,
        cmd: &Commands,
        home: &Installed,
        file: &Path,
        archive: &Archive,
        start: &RecoveryStart,
    ) -> Result<(abci::GenesisDoc, abci::store::AppState)> {
        let empty = fs::read(file)?;
        let config = home.config()?;
        let proxy = config["proxy_app"].as_str().context("proxy_app")?;
        let args = [
            "abci",
            "--data-dir",
            &home.app.display().to_string(),
            "--l1.http",
            cmd.l1_http.as_str(),
            "--l2.http",
            cmd.l2_http.as_str(),
            "--chain-config",
            &cmd.chain.display().to_string(),
            "--l2.auth",
            cmd.l2_auth.as_str(),
            "--jwt.secret",
            &cmd.jwt.display().to_string(),
            "--abci.addr",
            proxy,
            "--fee-recipient",
            &cmd.params.fee_recipient.to_string(),
        ]
        .map(String::from);
        let mut app = Process::spawn(&args, cmd.dir.path().join("install-app.log"))?;
        let address = proxy.trim_start_matches("tcp://");
        wait(&mut app, "replacement app before Comet launch", 150, || async {
            Ok(tokio::net::TcpStream::connect(address).await.ok())
        })
        .await?;
        let genesis = home.genesis()?;
        let store = Store::new(home.app.clone());
        let disk = store.load()?.context("installed genesis state")?;
        app.running()?;
        ensure!(app.signal(libc::SIGKILL).await?.signal() == Some(libc::SIGKILL), "app exit");
        let signed = last_signed(file)?;
        ensure!(
            disk.recovery.as_ref() == Some(start) &&
                disk.generation == start.generation &&
                disk.last_height == start.height &&
                disk.parent.hash == start.el_hash &&
                disk.chain_id == genesis.chain_id &&
                store.load()?.as_ref() == Some(&disk) &&
                home.genesis()? == genesis &&
                !home.app.join(FATAL_FILE).try_exists()? &&
                !home.home.join("data").try_exists()? &&
                fs::read(file)? == empty &&
                signed == 0,
            "unexpected progress during interrupted installation"
        );
        archive.check(self.f).await?;
        self.emit([8, disk.generation, disk.last_height, 0, 0, 0, signed, 0], [0, 0]).await?;
        self.away(home, file, archive).await?;
        Ok((genesis, disk))
    }

    pub(super) async fn restart_pair(
        &mut self,
        cmd: &Commands,
        home: &Installed,
        file: &Path,
        archive: &Archive,
        local: &mut RecoveredNode,
        partner: &mut RecoveredNode,
    ) -> Result<()> {
        let rpc = &self.c.peers[0];
        let peer = &self.c.peers[1];
        let address = self.f.keys[0].address();
        let before = fs::read(file)?;
        let genesis = home.genesis()?;
        let store = Store::new(home.app.clone());
        let disk = store.load()?.context("before local stop")?;
        let saved = pause(cmd, home, rpc, local, &address, 0).await?;
        let cut = cmd.start_height;
        ensure!(
            disk.last_height == cut &&
                saved.height == cut + 1 &&
                fs::read(file)? == before &&
                last_signed(file)? == saved.height &&
                !home.app.join(FATAL_FILE).try_exists()?,
            "first prevote changed during stop"
        );
        archive.check(self.f).await?;
        self.emit(
            [9, disk.generation, disk.last_height, saved.first[4], 0, 0, saved.height, 0],
            [0, 0],
        )
        .await?;
        self.away(home, file, archive).await?;
        let (height, status) = wait(partner, "peer after local stop", 45, || async {
            Ok(Some((peer.latest_height().await?, peer.abci_status().await?)))
        })
        .await?;
        ensure!(
            saved.untouched()? &&
                height == 0 &&
                status.head == cut &&
                status.generation == disk.generation,
            "progress before local restart"
        );
        *local = cmd.start_recovered(home, "replayed").await?;
        let [_, _, generation, head, comet, key, replayed, target, floor, ready] =
            saved.replay(cmd, home, rpc, &address).await?;
        local.running()?;
        partner.running()?;
        ensure!(
            replayed == 1 &&
                target == cut &&
                floor == 0 &&
                store.load()?.as_ref() == Some(&disk) &&
                home.genesis()? == genesis &&
                fs::read_to_string(home.home.join("data/cs.wal/validator-key"))? == address &&
                !home.app.join(FATAL_FILE).try_exists()?,
            "replay changed the installed start or WAL owner"
        );
        archive.check(self.f).await?;
        self.emit([10, generation, head, comet, ready, key, last_signed(file)?, 0], [0, 0]).await
    }
}

#[tokio::test(flavor = "multi_thread")]
#[ignore = "docker"]
async fn both() -> Result<()> {
    exercise(0, 1, Stops { genesis: true, pending: true }).await
}

#[tokio::test(flavor = "multi_thread")]
#[ignore = "docker"]
async fn pending() -> Result<()> {
    exercise(1, 0, Stops { genesis: false, pending: true }).await
}

#[tokio::test(flavor = "multi_thread")]
#[ignore = "docker"]
async fn from_model() -> Result<()> {
    let inputs: [u64; 4] = serde_json::from_str(&env::var("ETNA_INTERRUPTED")?)?;
    ensure!(matches!(inputs, [0, 0, 1, 0] | [1, 1, 0, 1]), "unknown interruption");
    let [cancel, retry, genesis, pending] = inputs;
    exercise(cancel, retry, Stops { genesis: genesis == 1, pending: pending == 1 }).await
}
