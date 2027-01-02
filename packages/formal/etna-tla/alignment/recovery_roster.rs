//! Rotate the active pair through two owner writes at the unsettled limit.
#[path = "formal_roster_l1.rs"]
mod l1;

use super::*;
use abci::{fallback::FallbackKeys, key::ConsensusKey, store::SignerStatus};

type Sample = [u64; 18];
type Set = [(ConsensusKey, u64)];

// The indices are physical validator slots in logical A, B, C, D order.
// The harness sorts the observed signing set by public key for comparison with the Inbox.
struct Members([usize; 4]);

impl Members {
    fn pair(&self, f: &ContractFixture, a: usize, b: usize) -> Result<FallbackKeys> {
        let mut list = vec![f.keys[self.0[a]].pubkey(), f.keys[self.0[b]].pubkey()];
        list.sort();
        Ok(FallbackKeys::new(list)?)
    }

    fn mask(&self, contains: impl Fn(usize) -> bool) -> u64 {
        self.0
            .iter()
            .enumerate()
            .fold(0, |bits, (i, &slot)| bits | (u64::from(contains(slot)) << i))
    }

    fn members(&self, f: &ContractFixture, set: &Set) -> Result<u64> {
        let mask = self.mask(|i| set.contains(&(f.keys[i].pubkey(), 1)));
        ensure!(set.len() == 2 && mask.count_ones() == 2, "expected two known equal-power keys");
        Ok(mask)
    }

    // Read the emitted delta separately from the app and Comet signing sets.
    // A bit mask alone could hide duplicate, contradictory or unknown updates.
    fn changes(&self, f: &ContractFixture, updates: &Set) -> Result<[u64; 2]> {
        let added = self.mask(|i| updates.contains(&(f.keys[i].pubkey(), 1)));
        let removed = self.mask(|i| updates.contains(&(f.keys[i].pubkey(), 0)));
        ensure!(
            added & removed == 0 && (added | removed).count_ones() as usize == updates.len(),
            "expected distinct known keys with power zero or one"
        );
        Ok([added, removed])
    }

    async fn sample(
        &self,
        f: &ContractFixture,
        n: &ContractConsensus,
        branch: &l1::Branch,
        depth: u64,
        step: usize,
    ) -> Result<Sample> {
        let ([head, settled, blocks, receipts], pin, latest) = branch.sample(f).await?;
        let pending = l1::keys(f, latest).await?;
        let settled_keys = l1::keys(f, pin.1).await?;
        let tip = n.cmt.latest_height().await?;
        ensure!((8..=12).contains(&tip), "unexpected tip {tip}");
        let landed = if tip == 12 { self.pair(f, 0, 1)? } else { f.fallback_keys.clone() };
        let c = checkpoint_as(f, n, pin, &landed.validator_set()).await?;
        let state = Store::new(app_dir(n, 0)).load()?.context("G1 app")?;
        let anchor = &state.anchor;
        let keys = l1::keys(f, anchor.hash).await?;
        ensure!(
            state.last_height == tip &&
                state.generation == 1 &&
                state.chain_id == n.chain_id &&
                c + 4 == tip &&
                anchor.number <= pin.0 &&
                anchor.inbox.last_checkpoint_height == c &&
                anchor.inbox.fallback_keys_hash == keys.hash() &&
                anchor.inbox.min_total_stake == U256::MAX &&
                state.fallback_keys.get(&keys.hash()) == Some(&keys) &&
                state.signers.after == SignerStatus::min_total_stake_max(&keys) &&
                state.next_validators == keys.validator_set(),
            "anchor and selection disagree at {tip}"
        );
        let mut observed = None;
        for (i, peer) in n.peers.iter().enumerate() {
            let disk = Store::new(app_dir(n, i));
            let signing = peer.signing_set(tip).await?;
            let active = peer.signing_set(tip + 1).await?;
            let prior = disk.load_at(tip - 1)?.context("previous app")?;
            ensure!(
                stored(n, i).await? == tip &&
                    disk.load()?.as_ref() == Some(&state) &&
                    disk.load_at(tip - 2)?.context("earlier app")?.next_validators == signing &&
                    prior.next_validators == active &&
                    state.signers.next == Some(prior.signers.after),
                "peer {i} signing pipeline at {tip}"
            );

            // At the tip the local seen commit is all Comet can return.
            // Use LastCommit from its successor for the previous block.
            let signed = peer.call("commit", &[("height", tip.to_string())]).await?;
            let seen = &signed["signed_header"]["commit"];
            ensure!(
                signed["canonical"] == false &&
                    seen["height"] == tip.to_string() &&
                    seen["block_id"]["hash"]
                        .as_str()
                        .context("local block id")?
                        .parse::<B256>()? ==
                        state.last_comet_hash,
                "local commit at {tip}"
            );
            let votes = commit::check_commit(tip, &signing, peer.commit_signers(tip).await?)?;
            let voters = self.mask(|j| votes.contains(&f.keys[j].pubkey().address()));
            let previous = if tip == 8 {
                0
            } else {
                let set = disk.load_at(tip - 3)?.context("prior signing decision")?.next_validators;
                let (id, mask) = bootstrap::confirmed_as(f, n, i, tip - 1, &set).await?;
                let carried = self.mask(|j| mask & (1 << j) != 0);
                ensure!(
                    id == prior.last_comet_hash && carried == self.members(f, &set)?,
                    "prior commit"
                );
                carried
            };
            let current = self.members(f, &signing)?;
            ensure!(voters == current, "missing precommit at {tip}");
            let [added, removed] = self.changes(f, &peer.validator_updates(tip).await?)?;
            let row = [current, self.members(f, &active)?, voters, previous, added, removed];
            ensure!(observed.replace(row).is_none_or(|old| old == row), "inconsistent peer {i}");
        }
        let [signing, active, voters, previous, added, removed] = observed.context("no peers")?;
        Ok([
            depth,
            step as u64,
            head,
            settled,
            blocks,
            receipts,
            self.members(f, &pending.validator_set())?,
            self.members(f, &settled_keys.validator_set())?,
            c,
            tip,
            self.members(f, &keys.validator_set())?,
            signing,
            active,
            self.members(f, &state.next_validators)?,
            voters,
            previous,
            added,
            removed,
        ])
    }

    async fn follow(
        &self,
        f: &ContractFixture,
        n: &ContractConsensus,
        depth: u64,
    ) -> Result<Vec<Sample>> {
        returned::controlled_mining(f).await?;
        let ab = self.pair(f, 0, 1)?;
        l1::write(f, &ab).await?;
        for c in 2..=4 {
            advance(f, n, c, None).await?;
            ready(f, n, c + 4).await?;
        }
        for i in 0..4 {
            let six = Store::new(app_dir(n, i)).load_at(6)?.context("H6 decision")?;
            ensure!(
                six.anchor.inbox.fallback_keys_hash == ab.hash() &&
                    six.next_validators == ab.validator_set() &&
                    n.peers[i].signing_set(8).await? == ab.validator_set(),
                "AB activation"
            );
            for h in [6, 7] {
                bootstrap::confirmed(f, n, i, h).await?;
            }
        }

        let mut branch = l1::Branch::begin(f).await?;
        let mut rows = vec![self.sample(f, n, &branch, depth, 0).await?];
        for pair in [self.pair(f, 0, 2)?, self.pair(f, 2, 3)?] {
            branch.change(f, &pair).await?;
            rows.push(self.sample(f, n, &branch, depth, rows.len()).await?);
        }
        if depth > 0 {
            branch.replace(f, depth).await?;
            rows.push(self.sample(f, n, &branch, depth, rows.len()).await?);
        }
        for c in 5..=8 {
            let landed = if c == 8 { &ab } else { &f.fallback_keys };
            advance_as(f, n, c, None, &landed.validator_set()).await?;
            ready(f, n, c + 4).await?;
            rows.push(self.sample(f, n, &branch, depth, rows.len()).await?);
        }
        branch.finish(f).await?;
        Ok(rows)
    }
}

async fn exercise(depth: u64, slots: [usize; 4]) -> Result<()> {
    ensure!(depth <= 2, "unsupported reorg depth");
    let roles = Members(slots);
    let rows = with_recovery(async |f, g| roles.follow(f, &g.current, depth).await).await?;
    let [a, b, c, d] = slots;
    println!("ETNA-ROSTER {a} {b} {c} {d}");
    println!("ETNA {}", serde_json::to_string(&rows)?);
    Ok(())
}

macro_rules! schedule {
    ($name:ident, $depth:literal) => {
        #[tokio::test(flavor = "multi_thread")]
        #[ignore = "requires a disposable four-validator network"]
        async fn $name() -> Result<()> {
            exercise($depth, [0, 1, 2, 3]).await
        }
    };
}
schedule!(keep, 0);
schedule!(replace_one, 1);
schedule!(replace_two, 2);

#[tokio::test(flavor = "multi_thread")]
#[ignore = "requires ETNA_JOINT_INPUTS and a disposable four-validator network"]
async fn driven() -> Result<()> {
    let [depth]: [u64; 1] = serde_json::from_str(&std::env::var("ETNA_JOINT_INPUTS")?)?;
    exercise(depth, [3, 2, 1, 0]).await
}
