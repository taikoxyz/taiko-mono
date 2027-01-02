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

// Comet reports its stored height even during block sync, but its
// validators RPC only serves H+1 once the consensus reactor is ready.
async fn wait_for_consensus(n: &ContractConsensus, slot: usize, tip: u64) -> Result<()> {
    let expected = tip.to_string();
    let first = std::sync::OnceLock::new();
    let (initial, last) = wait_until("C to leave block sync", LIMIT, POLL, || async {
        n.check_apps()?;
        let status = n.peers[slot].call("status", &[]).await?;
        let sync = &status["sync_info"];
        let catching_up = sync["catching_up"].as_bool();
        let Some(current) = catching_up.filter(|_| sync["latest_block_height"] == expected) else {
            return Err(test_harness::Fatal(anyhow::anyhow!(
                "unexpected sync_info at {tip}: {sync}"
            ))
            .into());
        };
        let initial = *first.get_or_init(|| current);
        Ok((!current).then_some((initial, current)))
    })
    .await?;
    println!("ETNA-SYNC {slot} {tip} {initial} {last}");
    Ok(())
}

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
        self.observe(f, n, branch, depth, step, None).await
    }

    async fn observe(
        &self,
        f: &ContractFixture,
        n: &ContractConsensus,
        branch: &l1::Branch,
        depth: u64,
        step: usize,
        away: Option<usize>,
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
        // When C is needed for H11, L1 can already have finalized C7
        // while the last committed block on every online peer still anchors C6.
        let waiting = away == Some(self.0[2]) && depth < 2 && c == 7 && tip == 10;
        ensure!(
            state.last_height == tip &&
                state.generation == 1 &&
                state.chain_id == n.chain_id &&
                (c + 4 == tip || waiting) &&
                anchor.number <= pin.0 &&
                anchor.inbox.last_checkpoint_height == tip - 4 &&
                anchor.inbox.fallback_keys_hash == keys.hash() &&
                anchor.inbox.min_total_stake == U256::MAX &&
                state.fallback_keys.get(&keys.hash()) == Some(&keys) &&
                state.signers.after == SignerStatus::min_total_stake_max(&keys) &&
                state.next_validators == keys.validator_set(),
            "anchor and selection disagree at {tip}"
        );
        let mut observed = None;
        for (i, peer) in n.peers.iter().enumerate() {
            if away == Some(i) {
                continue;
            }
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

    // Trust can move to a newer checkpoint than the app's saved anchor.
    // H5 through H7 still use the original four-key signing set.
    // A shorter EL changes the state exposed over ABCI, not the newest file.
    async fn open_app(
        &self,
        f: &ContractFixture,
        n: &mut ContractConsensus,
        disk: &AppState,
        aligned: &AppState,
        pin: Pin,
        checkpoint: u64,
    ) -> Result<[u64; 4]> {
        let slot = self.0[2];
        let replacement = (aligned.last_height < disk.last_height)
            .then(|| (f.anvil.http.clone(), f.params.clone()));
        let (port, _) = n.formal_open_app(slot, replacement, None, async |_, _| Ok(())).await?;
        let reply = info(port, std::slice::from_ref(aligned))?;
        let status = wait_until("trust after reopening C", LIMIT, POLL, || async {
            let s = catchup::read_status(port)?;
            Ok((s.trust_phase == TrustPhase::Ready).then_some(s))
        })
        .await?;
        let t = status.trust_target.context("missing target")?;
        let keys = l1::keys(f, aligned.anchor.hash).await?;
        let hash = status.signers.after.fallback_keys_hash.context("missing fallback hash")?;
        let store = Store::new(app_dir(n, slot));
        ensure!(
            store.load()?.as_ref() == Some(disk) &&
                store.load_at(reply)?.as_ref() == Some(aligned) &&
                aligned.signers == status.signers &&
                status.signers.after == SignerStatus::min_total_stake_max(&keys) &&
                hash == aligned.anchor.inbox.fallback_keys_hash &&
                aligned.fallback_keys.get(&hash) == Some(&keys) &&
                aligned.next_validators == keys.validator_set() &&
                status.head == reply &&
                status.generation == 1 &&
                status.anchor == aligned.anchor.number &&
                status.last_checkpoint_height == aligned.anchor.inbox.last_checkpoint_height &&
                t.height == checkpoint &&
                t.generation == 1 &&
                t.inbox == f.inbox &&
                (t.l1_number, t.l1_hash) == pin &&
                t.hash == n.cmt.envelope(checkpoint).await?.block.header.hash_slow() &&
                t.comet_hash == Some(bootstrap::confirmed(f, n, 0, checkpoint).await?.0),
            "C did not reopen the persisted schedule at {reply}"
        );
        Ok([
            reply,
            t.height,
            status.last_checkpoint_height,
            self.members(f, &keys.validator_set())?,
        ])
    }

    // Reopen C's app against its own EL and stores, before Comet can
    // handshake. The controlled L1 keeps all four peers at the same tip.
    async fn reopen(
        &self,
        f: &ContractFixture,
        n: &mut ContractConsensus,
        branch: &l1::Branch,
        before: Sample,
    ) -> Result<()> {
        let [depth, step, _, _, _, _, _, _, checkpoint, tip, _, signing, _, queued, ..] = before;
        let slot = self.0[2];
        ensure!(slot != 0 && matches!(tip, 9 | 10) && signing & 4 == 0, "expected idle C");
        let pin = finalized(f).await?;
        let store = Store::new(app_dir(n, slot));
        let disk = store.load()?.context("pre-restart app")?;
        ensure!(
            disk.last_height == tip && disk.anchor.inbox.last_checkpoint_height == checkpoint,
            "unexpected restart height or checkpoint"
        );
        n.stop_node(slot).await;
        let signed = fs::read(n.signing_state_path(slot))?;
        let [reply, ..] = self.open_app(f, n, &disk, &disk, pin, checkpoint).await?;
        ensure!(self.members(f, &disk.next_validators)? == queued, "saved signing schedule");
        ensure!(
            fs::read(n.signing_state_path(slot))? == signed,
            "signing state changed while stopped"
        );
        let launch = Launch::start(n, slot).await?;
        ensure!(launch.route == 1, "unexpected follower startup");
        wait_for_consensus(n, slot, tip).await?;
        ready(f, n, tip).await?;
        target(n, slot, pin, checkpoint).await?;
        let after = self.sample(f, n, branch, depth, step as usize).await?;
        ensure!(
            after == before && finalized(f).await? == pin,
            "restart changed observation at {tip}"
        );
        launch.verify()?;
        let [_, _, _, _, _, _, _, _, _, _, _, signing, active, queued, ..] = after;
        println!(
            "ETNA-REOPEN {slot} {tip} {reply} {checkpoint} {signing} {active} {queued} {}",
            launch.route
        );
        Ok(())
    }

    async fn prefix(
        &self,
        f: &ContractFixture,
        n: &ContractConsensus,
        depth: u64,
    ) -> Result<(l1::Branch, Vec<Sample>)> {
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
        Ok((branch, rows))
    }

    async fn follow(
        &self,
        f: &ContractFixture,
        n: &mut ContractConsensus,
        depth: u64,
        restart: bool,
    ) -> Result<Vec<Sample>> {
        let (branch, mut rows) = self.prefix(f, n, depth).await?;
        let ab = self.pair(f, 0, 1)?;
        for c in 5..=8 {
            let landed = if c == 8 { &ab } else { &f.fallback_keys };
            advance_as(f, n, c, None, &landed.validator_set()).await?;
            ready(f, n, c + 4).await?;
            let row = self.sample(f, n, &branch, depth, rows.len()).await?;
            if restart && matches!(c, 5 | 6) {
                self.reopen(f, n, &branch, row).await?;
            }
            rows.push(row);
        }
        branch.finish(f).await?;
        Ok(rows)
    }
}

async fn exercise(depth: u64, slots: [usize; 4], restart: bool) -> Result<()> {
    ensure!(depth <= 2, "unsupported reorg depth");
    let roles = Members(slots);
    let rows =
        with_recovery(async |f, g| roles.follow(f, &mut g.current, depth, restart).await).await?;
    let [a, b, c, d] = slots;
    println!("ETNA-ROSTER {a} {b} {c} {d}");
    println!("ETNA {}", serde_json::to_string(&rows)?);
    Ok(())
}

macro_rules! schedule {
    ($name:ident, $depth:literal, $restart:literal) => {
        #[tokio::test(flavor = "multi_thread")]
        #[ignore = "requires a disposable four-validator network"]
        async fn $name() -> Result<()> {
            exercise($depth, [0, 1, 2, 3], $restart).await
        }
    };
}
schedule!(keep, 0, false);
schedule!(replace_one, 1, false);
schedule!(replace_two, 2, false);
schedule!(reopen_keep, 0, true);
schedule!(reopen_replace_one, 1, true);
schedule!(reopen_replace_two, 2, true);

async fn from_input(restart: bool) -> Result<()> {
    let [depth]: [u64; 1] = serde_json::from_str(&std::env::var("ETNA_JOINT_INPUTS")?)?;
    exercise(depth, [3, 2, 1, 0], restart).await
}

#[tokio::test(flavor = "multi_thread")]
#[ignore = "requires ETNA_JOINT_INPUTS and a disposable four-validator network"]
async fn driven() -> Result<()> {
    from_input(false).await
}

#[tokio::test(flavor = "multi_thread")]
#[ignore = "requires ETNA_JOINT_INPUTS and a disposable four-validator network"]
async fn reopen_driven() -> Result<()> {
    from_input(true).await
}
