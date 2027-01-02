//! One owner update in X or an empty sibling Y at the same unfinalized height.
use super::*;
use alloy_eips::BlockNumberOrTag::Latest;
use test_harness::anvil_request;

pub(super) struct Update {
    base: Pin,
    parent: B256,
    initial: U256,
    pub(super) mode: u64,
    changed: U256,
    original: Option<(B256, B256)>, // X and the owner's transaction
    sibling: Option<B256>,
}

async fn minimum(f: &ContractFixture, hash: B256) -> Result<U256> {
    Ok(IEtnaInbox::new(f.inbox, &f.anvil.provider)
        .minTotalStake()
        .block(BlockId::hash_canonical(hash))
        .call()
        .await?)
}

impl Update {
    pub(super) async fn begin(f: &ContractFixture, base: Pin, mode: u64) -> Result<Self> {
        let head = f.anvil.provider.get_block_by_number(Latest).await?.context("L1 parent")?.header;
        ensure!(head.number == base.0 + 2 && finalized(f).await? == base, "initial L1 pins");
        returned::check_span(f, base).await?;
        let initial = minimum(f, base.1).await?;
        ensure!(initial != U256::MAX && minimum(f, head.hash).await? == initial, "initial minimum");
        ensure!(initial > U256::ZERO && initial < U256::MAX - U256::ONE, "threshold bounds");
        let changed = match mode {
            1 => initial - U256::ONE,
            2 => initial + U256::ONE,
            3 => U256::MAX,
            _ => anyhow::bail!("invalid threshold choice"),
        };
        Ok(Self { base, parent: head.hash, initial, mode, changed, original: None, sibling: None })
    }

    fn label(&self, value: U256) -> Result<u64> {
        ensure!(value == self.initial || value == self.changed, "unexpected minimum");
        Ok(if value == self.initial { 0 } else { self.mode })
    }

    // Check the reason recorded by the app. A forced fallback skips the
    // stake read. An ordinary increase still records the candidate total.
    pub(super) fn selection(&self, state: &abci::AppState) -> Result<[u64; 2]> {
        use abci::FallbackReason;
        let s = state.signers.after;
        let value = state.anchor.inbox.min_total_stake;
        let reason = match s.fallback_reason {
            None => 0,
            Some(FallbackReason::BelowMinTotalStake) => 1,
            Some(FallbackReason::MinTotalStakeMax) => 2,
            _ => anyhow::bail!("unexpected fallback reason at {}", state.last_height),
        };
        ensure!(
            s.size == 4 &&
                s.min_total_stake == Some(value) &&
                s.snapshot_height == (reason == 0).then_some(state.last_height) &&
                s.total_stake == (reason != 2).then_some(self.initial) &&
                s.fallback_keys_hash ==
                    (reason != 0).then_some(state.anchor.inbox.fallback_keys_hash),
            "signer selection at {}",
            state.last_height
        );
        Ok([self.label(value)?, reason])
    }

    pub(super) async fn change(&mut self, f: &ContractFixture) -> Result<()> {
        ensure!(self.sample(f).await? == [2, 0, 0, 0, 0], "expected original parent");
        f.set_min_total_stake(self.changed).await?;
        let p = &f.anvil.provider;
        let x = p.get_block_by_number(Latest).await?.context("owner update")?;
        let tx = x.transactions.hashes().next().context("missing update")?;
        let receipt = p.get_transaction_receipt(tx).await?.context("owner receipt")?;
        ensure!(
            x.transactions.hashes().eq([tx]) &&
                receipt.status() &&
                receipt.transaction_hash == tx &&
                receipt.block_number == Some(self.base.0 + 3) &&
                receipt.block_hash == Some(x.header.hash),
            "unexpected owner inclusion"
        );
        self.original = Some((x.header.hash, tx));
        ensure!(self.sample(f).await? == [3, 1, 1, self.mode, 0], "expected unfinalized update");
        Ok(())
    }

    pub(super) async fn replace(&mut self, f: &ContractFixture) -> Result<()> {
        let p = &f.anvil.provider;
        let pin = finalized(f).await?;
        ensure!(
            self.sample(f).await? == [3, 1, 1, self.mode, 0],
            "only replace unfinalized X at the tip"
        );
        returned::check_span(f, self.base).await?;
        anvil_request::<Value>(p, "anvil_reorg", json!({"depth":1,"tx_block_pairs":[]})).await?;
        self.sibling = Some(p.get_block_by_number(Latest).await?.context("sibling")?.header.hash);
        ensure!(
            finalized(f).await? == pin && self.sample(f).await? == [3, 1, 2, 0, 0],
            "unexpected replacement"
        );
        Ok(())
    }

    pub(super) async fn sample(&self, f: &ContractFixture) -> Result<[u64; 5]> {
        let p = &f.anvil.provider;
        let head = p.get_block_by_number(Latest).await?.context("L1 head")?.header;
        let pin = finalized(f).await?;
        let latest = head.number.checked_sub(self.base.0).context("head behind base")?;
        let settled = pin.0.checked_sub(self.base.0).context("finality behind base")?;
        ensure!(latest == settled + 2, "unexpected L1 finality lag");
        let first = if let Some((original, tx)) = self.original {
            let slot = self.base.0 + 3;
            let block = p.get_block_by_number(slot.into()).await?.context("L1 slot three")?;
            let h = block.header;
            ensure!(
                h.number == slot &&
                    h.hash == h.inner.hash_slow() &&
                    h.parent_hash == self.parent &&
                    (latest > 3 || head.hash == h.hash),
                "changed L1 ancestry"
            );
            if h.hash == original {
                ensure!(self.sibling.is_none() && block.transactions.hashes().eq([tx]), "lost X");
                1
            } else {
                ensure!(
                    self.sibling == Some(h.hash) &&
                        block.transactions.is_empty() &&
                        p.get_transaction_receipt(tx).await?.is_none(),
                    "expected empty sibling without owner receipt"
                );
                2
            }
        } else {
            ensure!(head.hash == self.parent && pin == self.base, "changed initial pins");
            0
        };
        Ok([
            latest,
            settled,
            first,
            self.label(minimum(f, head.hash).await?)?,
            self.label(minimum(f, pin.1).await?)?,
        ])
    }
}
