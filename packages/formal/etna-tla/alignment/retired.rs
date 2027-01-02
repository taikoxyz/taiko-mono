//! Reopen a superseded app after an operator gap with no replacement stores.
//! The local Inbox owner can invalidate a nonce or recover again at the same c.

use alloy_eips::{BlockId, BlockNumberOrTag};

use super::*;
use crate::support::rejoin_record::Authority;

/// Observe the actual directories and chain-specific signing files of node 0,
/// including while the operator is away. The fixture names come from fresh_stores.
pub(super) struct Gap {
    pub(super) action: u64,
    home: PathBuf,
    app: PathBuf,
    g1: PathBuf,
    g2: PathBuf,
}

impl Gap {
    pub(super) fn new(cmd: &Commands, action: u64) -> Result<Self> {
        let key = cmd.key_dir.as_deref().context("original validator")?;
        let domain = |g| abci::rules::chain_id_for(&cmd.params, g);
        let g1 = signing_state_path(key, &domain(1)?);
        let g2 = signing_state_path(key, &domain(2)?);
        ensure!(g1 != g2, "recovery domains must differ");
        Ok(Self {
            action,
            home: cmd.dir.path().join("comet-replacement"),
            app: cmd.dir.path().join("app-replacement"),
            g1,
            g2,
        })
    }

    pub(super) fn sample(&self, row: &mut Vec<u64>) -> Result<()> {
        let home = self.home.try_exists()?;
        ensure!(home || !self.app.try_exists()?, "replacement app before installation");
        // No pre-retirement cancellation here. The first input instead selects
        // what happens on L1 during the operator gap.
        row[0] = self.action;
        row.extend([
            u64::from(home),
            u64::from(self.g1.try_exists()?),
            u64::from(self.g2.try_exists()?),
        ]);
        Ok(())
    }
}

impl Timeline<'_> {
    pub(super) async fn while_absent(
        &mut self,
        first: Authority,
        action: u64,
    ) -> Result<Authority> {
        let f = self.f;
        let cut = f.checkpoint().await?;
        let before = Archive::freeze(
            f,
            0,
            vec![self.old.app.clone(), self.old.home.join("data")],
            vec![self.c.signing_state_path(0)],
        )
        .await?;
        let p = &f.anvil.provider;
        let from = p.get_block_number().await?;
        let authority = match action {
            0 => first,
            1 => rejoin_record::invalidate(f).await?,
            2 => rejoin_record::recover(f, cut.0).await?,
            _ => anyhow::bail!("unknown authority action"),
        };
        mine_l1_blocks(p, 3).await?;
        let finalized =
            p.get_block_by_number(BlockNumberOrTag::Finalized).await?.context("finalized L1")?;
        ensure!(
            finalized.header.number > from &&
                rejoin_record::counters(f, Some(BlockId::number(finalized.header.number)))
                    .await? ==
                    (authority.generation, authority.nonce) &&
                rejoin_record::record(f, first.generation).await? == first.record &&
                rejoin_record::authority(f).await? == authority &&
                f.checkpoint().await? == cut,
            "expected the same checkpoint and the current finalized generation"
        );
        before.check(f).await?;
        let disk = Store::new(self.old.app.clone()).load()?.context("retired app")?;
        self.emit([11, disk.generation, disk.last_height, 0, 0, 0, 0, 0], [0, 0]).await?;
        Ok(authority)
    }
}

async fn run(action: u64, early: u64) -> Result<()> {
    exercise_with_gap(0, early, interrupted::Stops::default(), Some(action)).await
}

#[tokio::test(flavor = "multi_thread")]
#[ignore = "docker"]
async fn unchanged() -> Result<()> {
    run(0, 1).await
}

#[tokio::test(flavor = "multi_thread")]
#[ignore = "docker"]
async fn invalidate() -> Result<()> {
    run(1, 0).await
}

#[tokio::test(flavor = "multi_thread")]
#[ignore = "docker"]
async fn advance() -> Result<()> {
    run(2, 1).await
}

#[tokio::test(flavor = "multi_thread")]
#[ignore = "docker"]
async fn from_model() -> Result<()> {
    let inputs: [u64; 2] = serde_json::from_str(&env::var("ETNA_RETIRED")?)?;
    ensure!(matches!(inputs, [0, 0] | [1, 1] | [2, 0]), "unknown retirement inputs");
    run(inputs[0], inputs[1]).await
}
