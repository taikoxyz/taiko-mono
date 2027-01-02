//! Observe both owner writes separately, including the original receipts.
use super::*;
use alloy_eips::BlockNumberOrTag::Latest;
use test_harness::anvil_request;

pub(super) async fn keys(f: &ContractFixture, hash: B256) -> Result<FallbackKeys> {
    let inbox = IEtnaInbox::new(f.inbox, &f.anvil.provider);
    let at = BlockId::hash_canonical(hash);
    let raw = inbox.getFallbackKeys().block(at).call().await?;
    let mut members = Vec::new();
    for k in raw {
        let mut bytes = [k.ckPrefix; 33];
        bytes[1..].copy_from_slice(k.ckX.as_slice());
        members.push(ConsensusKey::from_slice(&bytes)?);
    }
    let keys = FallbackKeys::new(members)?;
    ensure!(
        keys.hash() == inbox.fallbackKeysHash().block(at).call().await? &&
            inbox.minTotalStake().block(at).call().await? == U256::MAX,
        "fallback list or minimum at {hash}"
    );
    Ok(keys)
}

pub(super) async fn write(f: &ContractFixture, list: &FallbackKeys) -> Result<(B256, B256)> {
    let p = &f.anvil.provider;
    let parent = p.get_block_by_number(Latest).await?.context("owner parent")?.header;
    f.set_fallback_keys(list).await?;
    let block = p.get_block_by_number(Latest).await?.context("owner block")?;
    let h = block.header;
    let tx = block.transactions.hashes().next().context("missing owner update")?;
    let r = p.get_transaction_receipt(tx).await?.context("owner receipt")?;
    ensure!(
        h.parent_hash == parent.hash &&
            h.number == parent.number + 1 &&
            h.timestamp > parent.timestamp &&
            h.hash == h.inner.hash_slow() &&
            block.transactions.hashes().eq([tx]) &&
            r.status() &&
            r.transaction_hash == tx &&
            r.block_hash == Some(h.hash) &&
            r.block_number == Some(h.number) &&
            keys(f, h.hash).await? == *list,
        "owner update at {}",
        h.number
    );
    Ok((h.hash, tx))
}

pub(super) struct Branch {
    base: Pin,
    parent: B256,
    original: Vec<(B256, B256)>,
    replaced: [Option<B256>; 2],
}

impl Branch {
    pub(super) async fn begin(f: &ContractFixture) -> Result<Self> {
        let base = finalized(f).await?;
        let parent =
            f.anvil.provider.get_block_by_number(Latest).await?.context("L1 parent")?.header;
        ensure!(parent.number == base.0 + 2, "unexpected initial finality");
        returned::check_span(f, base).await?;
        Ok(Self { base, parent: parent.hash, original: vec![], replaced: [None; 2] })
    }

    pub(super) async fn change(&mut self, f: &ContractFixture, list: &FallbackKeys) -> Result<()> {
        self.original.push(write(f, list).await?);
        let head = f.anvil.provider.get_block_number().await?;
        ensure!(head == self.base.0 + 2 + self.original.len() as u64, "owner slot");
        Ok(())
    }

    pub(super) async fn replace(&mut self, f: &ContractFixture, depth: u64) -> Result<()> {
        let p = &f.anvil.provider;
        let pin = finalized(f).await?;
        ensure!(
            matches!(depth, 1 | 2) &&
                pin == (self.base.0 + 2, self.parent) &&
                self.sample(f).await?.0 == [4, 2, 3, 3],
            "only replace the unfinalized suffix"
        );
        returned::check_span(f, self.base).await?;
        anvil_request::<Value>(p, "anvil_reorg", json!({"depth":depth,"tx_block_pairs":[]}))
            .await?;
        ensure!(
            finalized(f).await? == pin && p.get_block_number().await? == self.base.0 + 4,
            "reorg moved the head height or finality"
        );
        for offset in 5 - depth..=4 {
            let number = self.base.0 + offset;
            let block = p.get_block_by_number(number.into()).await?.context("empty sibling")?;
            self.replaced[(offset - 3) as usize] = Some(block.header.hash);
        }
        returned::check_span(f, self.base).await
    }

    // Keep the masks independent: one comes from canonical headers, the
    // other from receipt lookups, even after the next owner transaction.
    pub(super) async fn sample(&self, f: &ContractFixture) -> Result<([u64; 4], Pin, B256)> {
        let p = &f.anvil.provider;
        let head = p.get_block_by_number(Latest).await?.context("latest")?.header;
        let pin = finalized(f).await?;
        let latest = head.number.checked_sub(self.base.0).context("latest behind base")?;
        let settled = pin.0.checked_sub(self.base.0).context("finality behind base")?;
        ensure!(latest == settled + 2, "unexpected finality lag");
        let mut parent = self.parent;
        let mut blocks = 0;
        let mut receipts = 0;
        for (i, &(original, tx)) in self.original.iter().enumerate() {
            let number = self.base.0 + 3 + i as u64;
            let block = p.get_block_by_number(number.into()).await?.context("owner slot")?;
            let h = block.header;
            ensure!(
                h.number == number && h.hash == h.inner.hash_slow() && h.parent_hash == parent,
                "changed ancestry at {number}"
            );
            parent = h.hash;
            if h.hash == original {
                ensure!(block.transactions.hashes().eq([tx]), "owner transaction changed");
                blocks |= 1 << i;
            } else {
                ensure!(block.transactions.is_empty(), "nonempty replacement");
            }
            if let Some(r) = p.get_transaction_receipt(tx).await? {
                ensure!(
                    r.status() &&
                        r.block_number == Some(number) &&
                        r.block_hash == Some(h.hash) &&
                        r.transaction_hash == tx,
                    "stale receipt"
                );
                receipts |= 1 << i;
            }
            if let Some(sibling) = self.replaced[i] {
                ensure!(sibling == h.hash && h.hash != original, "lost empty replacement");
            } else {
                ensure!(h.hash == original, "lost retained owner block");
            }
        }
        ensure!(blocks == receipts, "owner receipts disagree with surviving blocks");
        Ok(([latest, settled, blocks, receipts], pin, head.hash))
    }

    pub(super) async fn finish(&self, f: &ContractFixture) -> Result<()> {
        returned::check_span(f, self.base).await
    }
}
