//! C stops at H8 or H9 while the other peers reach H10. Only the short
//! EL case retains a local H9 decision that the app must replay from H8.
use super::*;
use alloy_eips::BlockNumberOrTag::Latest;

type Record = [u64; 23];
type Witness = [[u64; 5]; 3];

// Vote slots follow the validators RPC order, not the harness's sorted
// signing set. A signed vote for nil is present. "nil-Vote" is absence.
fn vote_masks(
    f: &ContractFixture,
    roles: &Members,
    roster: &Value,
    round: &Value,
) -> Result<[u64; 3]> {
    ensure!(roster["block_height"] == "11", "unexpected validator height");
    let number = round["round"].as_u64().context("vote round")?;
    let list = roster["validators"].as_array().context("validators")?;
    let pv = round["prevotes"].as_array().context("prevotes")?;
    let pc = round["precommits"].as_array().context("precommits")?;
    ensure!(list.len() == 2 && pv.len() == 2 && pc.len() == 2, "expected two vote slots");
    let mut masks = [0; 3];
    for (i, validator) in list.iter().enumerate() {
        let addr = validator["address"].as_str().context("validator address")?;
        let bit = roles.mask(|j| f.keys[j].address() == addr);
        ensure!(
            bit.count_ones() == 1 && masks[0] & bit == 0 && validator["voting_power"] == "1",
            "unexpected H11 member"
        );
        masks[0] |= bit;
        for (column, vote, kind) in [(1, &pv[i], "(Prevote)"), (2, &pc[i], "(Precommit)")] {
            let value = vote.as_str().context("vote slot")?;
            if value != "nil-Vote" {
                ensure!(
                    value.starts_with(&format!("Vote{{{i}:{} 11/{number:02}/", &addr[..12])) &&
                        value.contains(kind),
                    "unexpected vote at index {i}"
                );
                masks[column] |= bit;
            }
        }
    }
    Ok(masks)
}

// With one of two equal-power members absent, a single prevote cannot
// start the two-thirds prevote timer. Observe the same round twice.
async fn waiting(
    f: &ContractFixture,
    n: &ContractConsensus,
    roles: &Members,
    pin: Pin,
    checkpoint: u64,
) -> Result<()> {
    let slot = roles.0[2];
    let read = async || -> Result<Witness> {
        n.check_apps()?;
        let mut out = [[0; 5]; 3];
        for (row, i) in out.iter_mut().zip((0..4).filter(|i| *i != slot)) {
            let peer = &n.peers[i];
            let state = peer.call("consensus_state", &[]).await?;
            let view = &state["round_state"];
            let hrs = view["height/round/step"].as_str().context("height/round/step")?;
            let mut fields = hrs.split('/');
            let height: u64 = fields.next().context("height")?.parse()?;
            let round: u64 = fields.next().context("round")?.parse()?;
            ensure!(
                height == 11 && fields.next() == Some("4") && fields.next().is_none(),
                "expected H11 prevote on {i}, got {hrs}"
            );
            let votes = view["height_vote_set"]
                .as_array()
                .context("vote sets")?
                .iter()
                .find(|r| r["round"] == round)
                .context("current round")?;
            let list = peer.call("validators", &[("height", height.to_string())]).await?;
            let [members, prevotes, precommits] = vote_masks(f, roles, &list, votes)?;
            ensure!(
                members & 4 != 0 &&
                    prevotes == members ^ 4 &&
                    precommits == 0 &&
                    peer.latest_height().await? == 10,
                "peer {i} did not wait for C"
            );
            *row = [i as u64, height, round, prevotes, precommits];
        }
        ensure!(out.iter().all(|r| r[2..] == out[0][2..]), "different H11 votes");
        Ok(out)
    };
    for i in (0..4).filter(|i| *i != slot) {
        target(n, i, pin, checkpoint).await?;
    }
    let first =
        wait_until("C absent at H11", LIMIT, POLL, || async { Ok(Some(read().await?)) }).await?;
    tokio::time::sleep(Duration::from_secs(2)).await;
    let last = read().await?;
    ensure!(first == last && finalized(f).await? == pin, "H11 wait changed");
    println!("ETNA-WAIT {}", serde_json::to_string(&[first, last])?);
    Ok(())
}

struct Trial {
    depth: u64,
    timing: u64,
    roles: Members,
    branch: l1::Branch,
    saved: Window,
    rows: Vec<Record>,
}

impl Trial {
    // Preserve H9 in Comet and on disk. Only the execution client is replaced.
    async fn short_el(&self, f: &ContractFixture, g: &mut Generations) -> Result<()> {
        let slot = self.roles.0[2];
        let mut prefix = vec![g.prefix.clone()];
        for h in 2..=8 {
            prefix.push(g.current.cmt.envelope(h).await?.block);
        }
        g.current.formal_set_el(slot, replica(f, &prefix).await?).await?;
        let node = g.current.formal_el(&f.l2, slot);
        el::restart(node).await?;
        ensure!(
            self.saved.execution(node, &f.l2).await? == [8, 8, 4, 15] &&
                node.engine()?.header_by_number(9).await?.is_none(),
            "expected the H8 prefix without H9"
        );
        Ok(())
    }

    // Only phase 4 can read the reopened ABCI port before Comet starts.
    async fn record(
        &mut self,
        f: &ContractFixture,
        g: &mut Generations,
        phase: u64,
        route: u64,
    ) -> Result<(u64, B256)> {
        let slot = self.roles.0[2];
        let down = (1..=4).contains(&phase);
        let [
            depth,
            step,
            head,
            settled,
            _,
            receipts,
            _,
            _,
            checkpoint,
            tip,
            _,
            signing,
            active,
            queued,
            voters,
            prior,
            ..,
        ] = self
            .roles
            .observe(f, &g.current, &self.branch, self.depth, self.rows.len(), down.then_some(slot))
            .await?;
        let pin = finalized(f).await?;
        let live;
        let window = if down {
            &self.saved
        } else {
            live = Window::capture(g, tip)?;
            &live
        };
        let (disk, files) = window.files(app_dir(&g.current, slot))?;
        ensure!(files == 31, "C's retained application window");
        let aligned = if phase == 4 && self.timing == 2 {
            window.saved.iter().find(|s| s.last_height == 8).context("missing H8")?
        } else {
            &disk
        };
        let [reply, trusted, reopened_anchor, reopened_selection] = if phase == 4 {
            self.roles.open_app(f, &mut g.current, &disk, aligned, pin, checkpoint).await?
        } else if down {
            [0; 4]
        } else {
            let n = &g.current;
            target(n, slot, pin, checkpoint).await?;
            let identity = n.peers[slot].call("status", &[]).await?;
            let status = n.peers[slot].abci_status().await?;
            let t = status.trust_target.context("C trust target")?;
            ensure!(
                identity["validator_info"]["address"] == f.keys[slot].address() &&
                    status.head == tip &&
                    status.signers == disk.signers &&
                    status.trust_phase == TrustPhase::Ready &&
                    (t.l1_number, t.l1_hash) == pin &&
                    t.height == checkpoint &&
                    t.generation == 1 &&
                    t.inbox == f.inbox &&
                    t.hash == window.checkpoint().parent.hash &&
                    t.comet_hash == Some(window.checkpoint().last_comet_hash),
                "C identity or trust at {tip}"
            );
            [0, t.height, 0, 0]
        };
        let el = &g.current.formal_el(&f.l2, slot).provider;
        let latest = el.get_block_by_number(Latest).await?.context("C EL head")?.header;
        ensure!(
            latest.number == aligned.last_height &&
                latest.hash == aligned.parent.hash &&
                latest.inner.hash_slow() == latest.hash,
            "C EL differs from aligned app"
        );
        self.rows.push([
            depth,
            self.timing,
            step,
            phase,
            head,
            settled,
            receipts,
            checkpoint,
            tip,
            signing,
            active,
            queued,
            voters,
            prior,
            disk.last_height,
            disk.anchor.inbox.last_checkpoint_height,
            self.roles.members(f, &disk.next_validators)?,
            latest.number,
            reply,
            trusted,
            route,
            reopened_anchor,
            reopened_selection,
        ]);
        Ok((reply, latest.hash))
    }

    async fn follow(mut self, f: &ContractFixture, g: &mut Generations) -> Result<Vec<Record>> {
        let slot = self.roles.0[2];
        self.record(f, g, 0, 0).await?;
        g.current.stop_node(slot).await;
        let signed = fs::read(g.current.signing_state_path(slot))?;
        let wal = g.current.comet_home(slot).join("data/cs.wal/wal");
        let prefix = fs::read(&wal)?;
        ensure!(!prefix.is_empty(), "empty WAL");
        if self.timing == 3 {
            advance(f, &g.current, 5, Some(slot)).await?;
            bootstrap::depth_except(f, &g.current, 9, Some(slot)).await?;
            trust_at(&g.current, 9, Some(slot)).await?;
        }
        self.record(f, g, 1, 0).await?;
        let nine = Store::new(app_dir(&g.current, 0)).load_at(9)?.context("online H9")?;
        let mut pin = advance(f, &g.current, 6, Some(slot)).await?;
        bootstrap::depth_except(f, &g.current, 10, Some(slot)).await?;
        trust_at(&g.current, 10, Some(slot)).await?;
        self.record(f, g, 2, 0).await?;
        if self.timing != 0 {
            pin = advance(f, &g.current, 7, Some(slot)).await?;
            if self.depth == 2 {
                bootstrap::depth_except(f, &g.current, 11, Some(slot)).await?;
                trust_at(&g.current, 11, Some(slot)).await?;
            } else {
                waiting(f, &g.current, &self.roles, pin, 7).await?;
            }
            self.record(f, g, 3, 0).await?;
            if self.timing == 2 {
                self.short_el(f, g).await?;
            }
        }

        let (reply, before) = self.record(f, g, 4, 0).await?;
        let n = &g.current;
        let saved = self.saved.tip();
        if self.timing == 3 {
            let el = n.formal_el(&f.l2, slot).engine()?;
            ensure!(
                Store::new(app_dir(n, slot)).load_at(9)?.is_none() &&
                    el.header_by_number(9).await?.is_none() &&
                    !el.historical_state_available(nine.parent.hash).await?,
                "C already has H9 before launch"
            );
        }
        ensure!(
            saved.last_height == if self.timing == 3 { 8 } else { 9 } &&
                finalized(f).await? == pin &&
                fs::read(n.signing_state_path(slot))? == signed &&
                fs::read(&wal)? == prefix,
            "moved finalized pin, WAL or stopped signing state"
        );
        let log = replay::CometLog::new(n, slot)?;
        let launch = Launch::start(n, slot).await?;
        ensure!(launch.route == 1, "expected direct validator launch");
        let tip = 10 + u64::from(self.timing != 0);
        // Allow C to catch up before asking for H+1 validators.
        ready(f, n, tip).await?;
        wait_for_consensus(n, slot, tip).await?;
        let [info, store, state, applied] = log.saved(
            reply,
            saved.last_height,
            &alloy_primitives::hex::encode_upper(before),
            &alloy_primitives::hex::encode_upper(saved.parent.hash),
        )?;
        println!("ETNA-HANDSHAKE {slot} {info} {store} {state} {applied}");
        ensure!(
            Store::new(app_dir(n, slot)).load_at(9)?.as_ref() == Some(&nine) &&
                n.peers[slot].signing_set(11).await? == nine.next_validators,
            "C did not retain the H9 application state and H11 signing set"
        );
        let engine = n.formal_el(&f.l2, slot).engine()?;
        for h in 9..=tip {
            let copy = n.peers[slot].envelope(h).await?;
            let original = n.cmt.envelope(h).await?;
            let header = engine.header_by_number(h).await?.context("missing recovered EL block")?;
            ensure!(
                copy == original && header.hash_slow() == original.block.header.hash_slow(),
                "different recovered block at {h}"
            );
        }
        self.record(f, g, 5, launch.route).await?;
        if self.timing == 0 {
            advance(f, &g.current, 7, None).await?;
            ready(f, &g.current, 11).await?;
            self.record(f, g, 6, 0).await?;
        }
        let ab = self.roles.pair(f, 0, 1)?;
        advance_as(f, &g.current, 8, None, &ab.validator_set()).await?;
        ready(f, &g.current, 12).await?;
        self.record(f, g, 7, 0).await?;
        self.branch.finish(f).await?;
        launch.verify()?;
        Ok(self.rows)
    }
}

async fn exercise(depth: u64, timing: u64, slots: [usize; 4]) -> Result<()> {
    ensure!(depth <= 2 && timing <= 3 && slots[2] != 0, "offline inputs");
    let rows = with_recovery(async |f, g| {
        let roles = Members(slots);
        let (branch, _) = roles.prefix(f, &g.current, depth).await?;
        if timing != 3 {
            advance(f, &g.current, 5, None).await?;
            ready(f, &g.current, 9).await?;
        }
        let saved = Window::capture(g, if timing == 3 { 8 } else { 9 })?;
        Trial { depth, timing, roles, branch, saved, rows: vec![] }.follow(f, g).await
    })
    .await?;
    let [a, b, c, d] = slots;
    println!("ETNA-ROSTER {a} {b} {c} {d}");
    println!("ETNA {}", serde_json::to_string(&rows)?);
    Ok(())
}

macro_rules! schedule {
    ($name:ident, $depth:literal, $timing:literal) => {
        #[tokio::test(flavor = "multi_thread")]
        #[ignore = "requires a disposable four-validator network"]
        async fn $name() -> Result<()> {
            exercise($depth, $timing, [0, 1, 2, 3]).await
        }
    };
}
schedule!(early_keep, 0, 0);
schedule!(early_replace_one, 1, 0);
schedule!(early_replace_two, 2, 0);
schedule!(late_keep, 0, 1);
schedule!(late_replace_one, 1, 1);
schedule!(late_replace_two, 2, 1);
schedule!(short_keep, 0, 2);
schedule!(short_replace_one, 1, 2);
schedule!(short_replace_two, 2, 2);
schedule!(miss_keep, 0, 3);
schedule!(miss_replace_one, 1, 3);
schedule!(miss_replace_two, 2, 3);

#[tokio::test(flavor = "multi_thread")]
#[ignore = "requires ETNA_JOINT_INPUTS and a disposable four-validator network"]
async fn driven() -> Result<()> {
    let [depth, timing]: [u64; 2] = serde_json::from_str(&std::env::var("ETNA_JOINT_INPUTS")?)?;
    exercise(depth, timing, [3, 2, 1, 0]).await
}
