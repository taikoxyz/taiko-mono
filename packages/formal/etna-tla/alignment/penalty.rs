//! Compare missed votes across a committee change and across automatic seat release.

use abci::{AppState, key::CometPublicKey, rules::decode_extra_data};
use test_harness::StakingParams;

use super::*;

#[path = "charge.rs"]
mod charge;

type MissRow = [u64; 13];

// STOR-B-21. Verify the packed value independently of the client's decoder.
fn seated_word(seat: u8) -> U256 {
    assert!(seat < 128);
    (U256::from(seat) << 8usize) | U256::from(1)
}

// signing_set sorts by key. LastCommit indexes the original RPC order.
fn vote_index(
    result: &serde_json::Value,
    h: u64,
    signing: &Set,
    target: ConsensusKey,
) -> Result<usize> {
    ensure!(result["block_height"] == h.to_string(), "wrong validator height");
    ensure!(result["total"] == signing.len().to_string(), "wrong validator count");
    let mut ordered = Vec::new();
    for member in result["validators"].as_array().context("validators")? {
        let key: CometPublicKey = serde_json::from_value(member["pub_key"].clone())?;
        let power = member["voting_power"].as_str().context("voting power")?.parse::<u64>()?;
        ordered.push((key.0, power));
    }
    let index = ordered.iter().position(|(key, _)| *key == target).context("restored key")?;
    ordered.sort();
    ensure!(&ordered == signing, "wrong validator set at {h}");
    Ok(index)
}

#[test]
fn last_commit_uses_rpc_order() -> Result<()> {
    let mut keys = [1, 2].map(|i| ValidatorKey::from_seed([i; 32]).pubkey());
    keys.sort();
    let signing = vec![(keys[0], 1), (keys[1], 2)];
    let mut result = serde_json::json!({"block_height":"133", "total":"2", "validators":[
        {"pub_key": CometPublicKey(keys[1]), "voting_power":"2"},
        {"pub_key": CometPublicKey(keys[0]), "voting_power":"1"}
    ]});
    assert_eq!(vote_index(&result, 133, &signing, keys[0])?, 1);
    assert!(vote_index(&result, 134, &signing, keys[0]).is_err());
    result["validators"][0]["voting_power"] = "1".into();
    assert!(vote_index(&result, 133, &signing, keys[0]).is_err());
    Ok(())
}

// verify starts from zero consecutive misses at first-1. A later signature
// can reset this counter, so the value at the stop alone is insufficient.
async fn check_prefix(
    first: u64,
    stop: u64,
    target: usize,
    seat: u8,
    mut read: impl AsyncFnMut(u64) -> Result<(bool, bool, u16)>,
) -> Result<()> {
    let mut early = None;
    let mut prior: Option<u64> = None;
    for h in first - 1..=stop {
        let (missed, bit, count) = read(h).await?;
        let count = u64::from(count);
        ensure!(
            missed == bit && bit == (count > 0) && (!bit || prior.is_none_or(|n| count == n + 1)),
            "inconsistent node {target} seat {seat} at {h}: \
             missed={missed}, bit={bit}, count={count}, prior={prior:?}"
        );
        if missed {
            early.get_or_insert((h, count));
        }
        prior = Some(count);
    }
    if let Some((h, count)) = early {
        anyhow::bail!(
            "node {target} seat {seat} missed a vote before the planned stop at {stop}. \
             Miss count {count} at {h} (commit {}). Please rerun with a clean prefix.",
            h - 1
        );
    }
    Ok(())
}

#[tokio::test]
async fn pre_outage_history() -> Result<()> {
    for (first, stop) in [(117, 117), (225, 225), (225, 226)] {
        // A miss at STOP+1 belongs to the outage experiment, including a
        // delayed final precommit. Only inspect the already committed prefix.
        let mut read = Vec::new();
        check_prefix(first, stop, 5, 3, async |h| {
            read.push(h);
            let missed = h == stop + 1;
            Ok((missed, missed, u16::from(missed)))
        })
        .await?;
        assert_eq!(read, (first - 1..=stop).collect::<Vec<_>>());
    }
    for early in 224..=226 {
        let error = check_prefix(225, 226, 5, 3, async |h| {
            // A single miss at H224 or H225 is already reset at H226.
            let missed = h == early;
            Ok((missed, missed, u16::from(missed)))
        })
        .await
        .unwrap_err();
        assert!(error.to_string().contains(&format!("at {early}")));
        assert!(error.to_string().contains("rerun"));
    }
    // An early miss must not mask a later mismatch, including a counter
    // that failed to advance on a second consecutive miss.
    for bad in
        [(true, false, 0), (false, true, 1), (false, false, 1), (true, true, 0), (true, true, 1)]
    {
        let error = check_prefix(225, 226, 5, 3, async |h| {
            Ok(if h == 224 { (true, true, 1) } else { bad })
        })
        .await
        .unwrap_err();
        assert!(error.to_string().contains("inconsistent"));
        assert!(!error.to_string().contains("rerun"));
    }
    Ok(())
}

struct Run {
    sets: Committees,
    params: StakingParams,
    target: usize,
    stop: u64,
    milli: U256,
}

async fn peers(net: &Devnet, first: u64, head: u64) -> Result<()> {
    let store = Store::new(net.app_data_dir(0));
    for h in first..=head {
        let state = store.load_at(h)?.context("retained peer state")?;
        let signing = net.cmt(0).signing_set(h).await?;
        let next = net.cmt(0).signing_set(h + 1).await?;
        check_peers(net, 0, &state, &signing, &next, h == head).await?;
    }
    Ok(())
}

impl Run {
    fn at_first_store(&self) -> bool {
        self.stop == 117
    }

    fn window(&self) -> (u64, u64) {
        if self.at_first_store() { (117, 140) } else { (225, 388) }
    }

    fn restart_height(&self) -> u64 {
        if self.at_first_store() { 132 } else { 260 }
    }

    fn target_bond(&self) -> Bond {
        self.sets.bonds[self.target - 2]
    }

    async fn before_stop(&self, net: &Devnet) -> Result<()> {
        let (first, _) = self.window();
        peers(net, first, self.stop).await?;
        let seat = self.target_bond().seat;
        let store = Store::new(net.app_data_dir(0));
        let state = |h| -> Result<AppState> {
            let state = store.load_at(h)?.with_context(|| format!("pre-outage state {h}"))?;
            assert_eq!((state.last_height, state.parent.number), (h, h));
            Ok(state)
        };
        let el = net.l2_provider(0);
        check_prefix(first, self.stop, self.target, seat, async |h| {
            // H commits the vote for H-1, signed by the set queued at H-3.
            let previous = state(h - 3)?;
            let parent = state(h - 1)?;
            let block =
                el.get_block_by_number(BlockNumberOrTag::Number(h)).await?.context("EL block")?;
            assert_eq!(block.header.hash, state(h)?.parent.hash);
            assert_eq!(block.header.parent_hash, parent.parent.hash);
            let bitmap = decode_extra_data(&block.header.extra_data)?.miss_bitmap;
            let (missed, bit) =
                self.misses(net, &parent, &previous.next_validators, bitmap).await?;
            let at = BlockId::hash_canonical(block.header.hash);
            Ok((missed, bit, self.sets.staking.miss_count(seat, at).await?))
        })
        .await
    }

    async fn drive(&self, net: &mut Devnet, hold: Duration) -> Result<()> {
        self.before_stop(net).await?;
        net.node_stop(self.target).await;
        self.drive_offline(net, hold).await
    }

    async fn drive_offline(&self, net: &mut Devnet, hold: Duration) -> Result<()> {
        let head = self.restart_height();
        let checkpoint = head - 12;
        if self.at_first_store() {
            land(net, 116).await?;
            land(net, 119).await?;
        } else {
            net.lander_resume().await;
            bridge_checkpoints(net, 244).await?;
        }
        let mined = land(net, checkpoint).await?;
        assert_eq!(stop_with_nodes(net, checkpoint, mined, hold, Some(self.target)).await?, head);
        assert_eq!(net.app_state(self.target)?.last_height, self.stop);

        net.app_start(self.target).await?;
        net.cmt_restart(self.target).await?;
        // Comet serves H+1 only after block sync has completed.
        let next = wait_until("rejoined signer at H+1", WAIT, POLL, || async {
            check_apps(net)?;
            Ok(Some(net.cmt(self.target).signing_set(head + 1).await?))
        })
        .await?;
        assert_eq!(next, net.cmt(0).signing_set(head + 1).await?);
        assert_eq!(stop_at_limit(net, checkpoint, mined, hold).await?, head);
        peers(net, checkpoint, head).await?;

        if self.at_first_store() {
            land(net, 123).await?;
            for h in 136..=140 {
                turnover::release(net, h, hold, None).await?;
                peers(net, if h == 136 { 133 } else { h }, h).await?;
            }
            return Ok(());
        }

        // Keep the checkpoint fixed until every EL has the next transaction.
        land(net, 255).await?;
        let mined = land(net, 256).await?;
        assert_eq!(stop_at_limit(net, 256, mined, hold).await?, 268);
        let owner = staker(self.target - 2);
        let nonce = net.l2_provider(0).get_transaction_count(owner.address()).await?;
        let amount = self.milli * U256::from(42);
        let balance = turnover::balance(net, owner.address()).await?;
        let (height, ()) = tokio::try_join!(
            self.sets.staking.top_up(&owner, self.target_bond().id, amount),
            async {
                turnover::release_for(net, 269, hold, Some(nonce + 1), owner.address()).await?;
                turnover::release_for(net, 270, hold, Some(nonce + 2), owner.address()).await
            },
        )?;
        assert_eq!(height, 270);
        assert_eq!(turnover::balance(net, owner.address()).await?, balance - amount);
        peers(net, 269, 270).await?;

        net.lander_resume().await;
        bridge_checkpoints(net, 372).await?;
        let mined = land(net, 376).await?;
        assert_eq!(stop_at_limit(net, 376, mined, hold).await?, 388);
        peers(net, 380, 388).await
    }

    fn units(&self, amount: U256) -> Result<u64> {
        ensure!(amount % self.milli == U256::ZERO, "inexact milli-minStake amount {amount}");
        Ok(u64::try_from(amount / self.milli)?)
    }

    fn tag(&self, key: ConsensusKey, set: &Set) -> Result<u64> {
        if set == &self.sets.fallback {
            return Ok(0);
        }
        let mut expected = self.sets.candidate.clone();
        let power = set.iter().find(|(id, _)| *id == key).context("missing candidate")?.1;
        expected.iter_mut().find(|(id, _)| *id == key).unwrap().1 = power;
        assert_eq!(set, &expected);
        let tag = self.units(U256::from(power) * self.params.vp_unit)?;
        if self.at_first_store() {
            assert!(matches!(tag, 2000 | 1800));
        } else {
            assert!(matches!(tag, 2000 | 1620 | 1500));
        }
        Ok(tag)
    }

    // H-1 has a canonical commit once H is available. Read the seat at the
    // parent's hash even when the system call at H has just released it.
    async fn misses(
        &self,
        net: &Devnet,
        parent: &AppState,
        previous: &Set,
        bitmap: u128,
    ) -> Result<(bool, bool)> {
        let h = parent.last_height;
        assert_eq!(&net.cmt(0).signing_set(h).await?, previous);
        let signed = weighted_commit(net, 0, h, previous).await?;
        let target = net.keys()[self.target].pubkey();
        let eligible = previous.iter().find(|(key, _)| *key == target);
        if self.at_first_store() {
            assert_eq!(eligible.is_some(), self.target == 3 || h >= 130, "eligibility at {h}");
        }
        if self.stop < h && h <= self.restart_height() {
            let offline = eligible.map_or(0, |(_, power)| u128::from(*power));
            let total: u128 = previous.iter().map(|(_, p)| u128::from(*p)).sum();
            assert!(3 * offline < total, "offline power at {h}");
        }
        let at = BlockId::hash_canonical(parent.parent.hash);
        let mut expected = 0u128;
        let mut missed = false;
        for (key, _) in previous {
            if !signed.contains(&key.address()) {
                missed |= *key == target;
                let word = self.sets.staking.key_seat_word(key.address(), at).await?;
                if !word.is_zero() {
                    let seat = word.byte(1);
                    assert_eq!(word, seated_word(seat));
                    expected |= 1u128 << seat;
                }
            }
        }
        // After restart, cross-check the input to the model against
        // the successor block in Comet order, including nil votes.
        if self.at_first_store() && h > self.restart_height() {
            let cmt = net.cmt(0);
            let result = cmt
                .call("validators", &[("height", h.to_string()), ("per_page", "100".into())])
                .await?;
            let index = vote_index(&result, h, previous, target)?;
            let block = cmt.call("block", &[("height", (h + 1).to_string())]).await?;
            let votes = block["block"]["last_commit"]["signatures"].as_array().context("votes")?;
            assert_eq!(votes.len(), previous.len());
            let flag = votes[index]["block_id_flag"].as_u64().context("vote flag")?;
            assert!(matches!(flag, 1..=3));
            assert_eq!(missed, flag != 2, "canonical vote at {h}");
        }
        assert_eq!(bitmap, expected, "miss bitmap after commit {h}");
        let bit = bitmap & (1u128 << self.target_bond().seat) != 0;
        Ok((missed, bit))
    }

    async fn bond(
        &self,
        net: &Devnet,
        at: BlockId,
        h: u64,
        stake: U256,
        count: u64,
        held: bool,
    ) -> Result<[u64; 3]> {
        let bond = self.target_bond();
        let key = net.keys()[self.target].pubkey();
        let staking = &self.sets.staking;
        let live = staking.bond(bond.id, at).await?;
        assert_eq!(live.owner, staker(self.target - 2).address());
        assert_eq!(live.ckPrefix, key.as_bytes()[0]);
        assert_eq!(live.ckX.as_slice(), &key.as_bytes()[1..]);
        assert_eq!(live.exitHeight.to::<u64>(), abci::UINT48_MAX);
        assert_eq!(live.holdsSeat, held, "live seat at {h}");
        assert_eq!(live.seat, if held { bond.seat } else { 0 });
        let word = staking.key_seat_word(key.address(), at).await?;
        assert_eq!(word, if held { seated_word(bond.seat) } else { U256::ZERO });
        let observed = u64::from(staking.miss_count(bond.seat, at).await?);
        assert_eq!(observed, count, "miss count at {h}");
        assert_eq!(live.effStake, stake, "effective stake at {h}");
        Ok([observed, self.units(live.effStake)?, u64::from(live.holdsSeat)])
    }

    async fn snapshot(
        &self,
        net: &Devnet,
        at: BlockId,
        h: u64,
        frozen: U256,
        held: bool,
    ) -> Result<(u64, u64, U256)> {
        let (words, full, occupied) = self.sets.raw_snapshot(net, 0, at).await?;
        assert_eq!(full, (h / 128 * 128).max(1));
        // The bonds are live before H128. The H1 snapshot still has no records.
        let total = if h < 128 { U256::ZERO } else { self.sets.unit * U256::from(6) + frozen };
        let mut expected = StakingWords::header_only(U256::from(h), total);
        let mut mask = 0u128;
        for (i, b) in (2..6).zip(&self.sets.bonds) {
            let key = net.keys()[i].pubkey();
            if i != self.target || held {
                mask |= 1u128 << b.seat;
            }
            if h < 128 {
                continue;
            }
            let record = &mut expected.records[usize::from(b.seat)];
            if i != self.target {
                *record = self.sets.seat_record(key);
            } else if !frozen.is_zero() {
                let bytes = key.as_bytes();
                *record = [
                    U256::from_be_slice(&bytes[1..]),
                    (U256::from(self.params.power(frozen)?) << 8usize) | U256::from(bytes[0]),
                ];
            }
        }
        assert_eq!(mask, occupied, "occupied seats at {h}");
        assert_eq!(words, expected, "snapshot at {h}");
        Ok((u64::try_from(words.snapshot_height)?, full, words.total_stake))
    }

    // A signed precommit may be absent from the successor. The last counted
    // height can then precede the actual stop by one block.
    async fn verify(
        &self,
        net: &Devnet,
        history: &[AppState],
        effective_stop: u64,
    ) -> Result<Vec<MissRow>> {
        assert!(effective_stop == self.stop || (self.stop == 226 && effective_stop == 225));
        let (first, end) = self.window();
        assert_eq!(history.len() as u64, end - first + 4);
        let mut rows = Vec::new();
        let cmt = net.cmt(0);
        let el = net.l2_provider(0);
        let key = net.keys()[self.target].pubkey();
        let mut stake = self.sets.unit * U256::from(2);
        let mut frozen = if first < 128 { U256::ZERO } else { stake };
        let mut held = true;
        let mut count = 0;
        let initial = &history[2];
        assert_eq!(initial.last_height, first - 1);
        self.bond(net, BlockId::hash_canonical(initial.parent.hash), first - 1, stake, count, held)
            .await?;
        for (h, window) in (first..=end).zip(history.windows(4)) {
            let [previous, signing, parent, state] = window else { unreachable!() };
            assert_eq!((state.last_height, state.parent.number, state.generation), (h, h, 0));
            let block =
                el.get_block_by_number(BlockNumberOrTag::Number(h)).await?.context("EL block")?;
            assert_eq!(block.header.hash, state.parent.hash);
            assert_eq!(block.header.parent_hash, parent.parent.hash);
            assert_eq!(cmt.header_app_hash(h).await?, parent.parent.hash);
            assert_eq!(comet_hash(net, 0, h).await?, state.last_comet_hash);
            let extra = decode_extra_data(&block.header.extra_data)?;
            assert_eq!((extra.anchor, extra.generation), (state.anchor.number, 0));
            assert_eq!(&block.header.extra_data[13..], &extra.miss_bitmap.to_be_bytes());
            let (missed, bit) =
                self.misses(net, parent, &previous.next_validators, extra.miss_bitmap).await?;
            let sample = matches!(h, 117..=140 | 225..=260 | 269 | 270 | 380..=386);
            // An online signer may still vote nil or be absent from LastCommit.
            // Feed its canonical flags into the model after the H132 restart.
            if sample && !(self.at_first_store() && h > self.restart_height() + 1) {
                let eligible = previous.next_validators.iter().any(|(id, _)| *id == key);
                assert_eq!(
                    missed,
                    eligible && h > effective_stop + 1 && h <= self.restart_height() + 1,
                    "target miss at {h}"
                );
            }

            count = if bit { count + 1 } else { 0 };
            if self.params.penalizes(count) {
                stake -= self.params.miss_penalty(stake);
            }
            if count >= self.params.miss_release_limit {
                assert_eq!(h, effective_stop + 31);
                held = false;
                count = 0;
            }
            if h == 270 {
                assert!(!held);
                stake += self.milli * U256::from(42);
                held = true;
            }
            let at = BlockId::hash_canonical(state.parent.hash);
            let [counter, eff, seated] = self.bond(net, at, h, stake, count, held).await?;
            if h % 128 == 0 {
                frozen = if held { stake } else { U256::ZERO };
            }
            let (height, full, total) = self.snapshot(net, at, h, frozen, held).await?;

            let active = cmt.signing_set(h).await?;
            let next = cmt.signing_set(h + 1).await?;
            assert_eq!(active, signing.next_validators);
            assert_eq!(next, parent.next_validators);
            assert_eq!(state.signers.next, Some(parent.signers.after));
            let queued = &state.next_validators;
            let tags = [self.tag(key, &active)?, self.tag(key, &next)?, self.tag(key, queued)?];
            assert_eq!(tags[2], self.units(frozen)?);
            check_selection(
                net,
                state,
                self.sets.unit * U256::from(7),
                total,
                tags[1] == 0,
                tags[2] == 0,
            )
            .await?;
            let mut updates = cmt.validator_updates(h).await?;
            updates.sort();
            assert_eq!(updates, expected_updates(net, &next, queued), "validator updates at {h}");
            if sample {
                rows.push([
                    state.last_height,
                    u64::from(missed),
                    u64::from(bit),
                    counter,
                    eff,
                    seated,
                    height,
                    full,
                    self.units(total)?,
                    tags[0],
                    tags[1],
                    tags[2],
                    updates.len() as u64,
                ]);
            }
        }
        assert_eq!(rows.len(), if self.at_first_store() { 24 } else { 45 });
        Ok(rows)
    }
}

async fn setup(stop: u64, target: usize) -> Result<(Run, Devnet, Duration)> {
    let spec = DevnetSpec {
        validators: 6,
        fallback_keys: 4,
        timeout_commit_ms: 350,
        ..Default::default()
    };
    let hold = spec.stall_hold();
    let net = Devnet::start(spec).await?;
    let sets = Committees::register(&net).await?;
    let params = sets.staking.params().await?;
    assert_eq!((params.miss_limit, params.miss_release_limit), (10, 30));
    assert_eq!(params.miss_slash_bps, U256::from(1000));
    let milli = sets.unit / U256::from(1000);
    assert_eq!(milli * U256::from(1000), sets.unit);
    let run = Run { sets, params, target, stop, milli };
    Ok((run, net, hold))
}

// Keep every decision before checkpoint pruning, including the H-3
// decision behind the first LastCommit we inspect.
async fn capture(store: Store, (first, end): (u64, u64)) -> Result<Vec<AppState>> {
    let mut history = Vec::new();
    for h in first - 3..=end {
        let state = wait_until("committed state", WAIT, POLL, || async { Ok(store.load_at(h)?) })
            .await
            .with_context(|| format!("state {h}"))?;
        history.push(state);
    }
    Ok(history)
}

async fn check(stop: u64, target: usize) -> Result<()> {
    assert!(matches!((stop, target), (117, 3 | 5) | (225 | 226, 5)));
    let (run, mut net, hold) = setup(stop, target).await?;
    bridge_checkpoints(&mut net, stop - 16).await?;
    let pin = land(&net, stop - 12).await?;
    assert_eq!(stop_at_limit(&net, stop - 12, pin, hold).await?, stop);

    let store = Store::new(net.app_data_dir(0));
    let ((), history) = tokio::try_join!(run.drive(&mut net, hold), capture(store, run.window()))?;
    let rows = run.verify(&net, &history, stop).await?;
    let votes = if run.at_first_store() { 133..=139 } else { 386..=388 };
    confirm_precommit(&net, target, votes.collect()).await?;
    net.stop().await?;
    if run.at_first_store() {
        let tagged: Vec<_> = rows
            .into_iter()
            .map(|row| {
                let mut fields = [0; 14];
                fields[0] = target as u64;
                fields[1..].copy_from_slice(&row);
                fields
            })
            .collect();
        println!("ETNA {}", serde_json::to_string(&tagged)?);
    } else {
        println!("ETNA {}", serde_json::to_string(&rows)?);
    }
    Ok(())
}

#[tokio::test(flavor = "multi_thread")]
#[ignore = "docker"]
async fn driven() -> Result<()> {
    let stop = env::var("ETNA_MISS_STOP")?.parse()?;
    assert!(matches!(stop, 225 | 226));
    check(stop, 5).await
}

#[tokio::test(flavor = "multi_thread")]
#[ignore = "docker"]
async fn at_store() -> Result<()> {
    check(225, 5).await
}

#[tokio::test(flavor = "multi_thread")]
#[ignore = "docker"]
async fn after_store() -> Result<()> {
    check(226, 5).await
}

#[tokio::test(flavor = "multi_thread")]
#[ignore = "docker"]
async fn eligible_driven() -> Result<()> {
    check(117, env::var("ETNA_OFFLINE_NODE")?.parse()?).await
}

#[tokio::test(flavor = "multi_thread")]
#[ignore = "docker"]
async fn shared_key() -> Result<()> {
    check(117, 3).await
}

#[tokio::test(flavor = "multi_thread")]
#[ignore = "docker"]
async fn candidate_key() -> Result<()> {
    check(117, 5).await
}
