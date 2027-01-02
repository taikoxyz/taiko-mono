//! Observe the full store at 128 and two threshold changes at the unsettled limit.

use std::{collections::BTreeSet, env, time::Duration};

use abci::{
    FallbackReason, Store,
    app::trust::TrustPhase,
    committee::SignerSource,
    key::ConsensusKey,
    l1::layout::inbox,
    staking::{BASE, StakingWords, snapshot_slots},
};
use alloy_eips::{BlockId, BlockNumberOrTag};
use alloy_primitives::{Address, U256};
use alloy_provider::Provider;
use anyhow::{Context, Result, ensure};
use test_harness::{
    Bond, Devnet, DevnetSpec, InboxValues, Registration, Staking, ValidatorKey, extra_data_of,
    next_full_store, staker, wait_until,
};

use super::{
    POLL, PRESSURE, check_apps, comet_hash, land, land_with_minimum, landing, retained,
    rollback_to_floor,
};

#[path = "commit.rs"]
mod commit;
use commit::check_commit;

#[path = "delivery.rs"]
mod delivery;
#[path = "handover_delay.rs"]
mod handover_delay;
#[path = "penalty.rs"]
mod penalty;
#[path = "turnover.rs"]
mod turnover;

const WAIT: Duration = Duration::from_secs(180);
const SHARED: usize = 2;
type Set = Vec<(ConsensusKey, u64)>;
type Row = [u64; 11];

struct Committees {
    staking: Staking,
    bonds: Vec<Bond>,
    unit: U256,
    fallback: Set,
    candidate: Set,
}

impl Committees {
    async fn register(net: &Devnet) -> Result<Self> {
        let from = net.wait_for_height(0, 3, WAIT).await?;
        let staking = net.staking().await?;
        let params = staking.params().await?;
        let unit = params.min_stake;
        let amount = unit * U256::from(2);
        let pin = net
            .planter()
            .plant_inbox(&InboxValues {
                min_total_stake: Some(unit * U256::from(7)),
                ..Default::default()
            })
            .await?
            .context("initial stake threshold")?;
        // Follow every EL block after the starting point in order. A Comet tip
        // alone is insufficient: read each block only once its successor exists.
        let next = std::cell::Cell::new(from + 1);
        let el = net.l2_provider(0);
        let proved = wait_until("first confirmed threshold anchor", WAIT, POLL, || async {
            check_apps(net)?;
            let tip = net.cmt(0).latest_height().await?;
            while next.get() < tip {
                let h = next.get();
                if extra_data_of(&el, h).await?.anchor >= pin {
                    return Ok(Some(h));
                }
                next.set(h + 1);
            }
            Ok(None)
        })
        .await?;
        let registrations: Vec<_> = net.keys()[2..6]
            .iter()
            .enumerate()
            .map(|(i, key)| Registration { owner: staker(i), key, amount })
            .collect();
        let bonds = staking.register_all(&registrations).await?;
        assert_eq!(bonds.len(), 4);
        assert!(bonds.iter().all(|b| b.block > proved && next_full_store(b.block) == 128));
        let power = params.power(amount)?;
        assert!(power > 1);
        let mut fallback: Set = net.keys()[..4].iter().map(|k| (k.pubkey(), 1)).collect();
        let mut candidate: Set = net.keys()[2..6].iter().map(|k| (k.pubkey(), power)).collect();
        fallback.sort();
        candidate.sort();
        Ok(Self { staking, bonds, unit, fallback, candidate })
    }

    fn tag(&self, set: &Set) -> u64 {
        if set == &self.fallback {
            1
        } else {
            assert_eq!(set, &self.candidate);
            2
        }
    }

    fn seat_record(&self, key: ConsensusKey) -> [U256; 2] {
        let bytes = key.as_bytes();
        // Every candidate in both fixtures stakes two minStakes.
        let power = self.candidate[0].1;
        [U256::from_be_slice(&bytes[1..]), (U256::from(power) << 8usize) | U256::from(bytes[0])]
    }

    // Read every raw seat even when the client can decide from the header alone.
    async fn raw_snapshot(
        &self,
        net: &Devnet,
        node: usize,
        at: BlockId,
    ) -> Result<(StakingWords, u64, u128)> {
        let el = net.l2_provider(node);
        let mut values = Vec::new();
        for key in snapshot_slots() {
            let slot = U256::from_be_bytes(key.0);
            values.push(el.get_storage_at(net.params().staking, slot).block_id(at).await?);
        }
        let words = StakingWords::from_snapshot_values(&values).context("snapshot words")?;
        // As in SnapshotTrace.t.sol, T+398 packs occupied, generation and last full store.
        let slot = U256::from_be_bytes(BASE.0) + U256::from(398);
        let packed = el.get_storage_at(net.params().staking, slot).block_id(at).await?;
        let mask = U256::from((1u64 << 48) - 1);
        assert_eq!((packed >> 128usize) & mask, U256::ZERO);
        let full = u64::try_from((packed >> 176usize) & mask)?;
        Ok((words, full, packed.wrapping_to::<u128>()))
    }

    async fn snapshot(
        &self,
        net: &Devnet,
        node: usize,
        at: BlockId,
        h: u64,
    ) -> Result<(u64, U256, u64)> {
        let (words, full, _) = self.raw_snapshot(net, node, at).await?;
        let height = u64::try_from(words.snapshot_height)?;
        assert_eq!(height, h);
        let total = if h < 128 { U256::ZERO } else { self.unit * U256::from(8) };
        let mut expected = StakingWords::header_only(U256::from(h), total);
        if h >= 128 {
            for (bond, k) in self.bonds.iter().zip(&net.keys()[2..6]) {
                let record = &mut expected.records[usize::from(bond.seat)];
                assert_eq!(*record, [U256::ZERO; 2]);
                *record = self.seat_record(k.pubkey());
            }
        }
        assert_eq!(words, expected);
        assert_eq!(full, if h < 128 { 1 } else { 128 });
        Ok((height, words.total_stake, full))
    }

    async fn sample(
        &self,
        net: &Devnet,
        node: usize,
        h: u64,
        minimum: U256,
        stopped: bool,
    ) -> Result<Row> {
        let store = Store::new(net.app_data_dir(node));
        let state = store.load_at(h)?.context("retained app state")?;
        assert_eq!(state.last_height, h);
        assert_eq!((state.generation, state.start_height()), (0, 0));
        let at = BlockId::hash_canonical(state.parent.hash);
        let (height, total, full) = self.snapshot(net, node, at, h).await?;
        for bond in &self.bonds {
            let live = self.staking.bond(bond.id, at).await?;
            ensure!(
                live.holdsSeat &&
                    live.seat == bond.seat &&
                    live.effStake == self.unit * U256::from(2),
                "bond {} at {h}: stake {}, seat {}, misses {}",
                bond.id,
                live.effStake,
                live.seat,
                self.staking.miss_count(bond.seat, at).await?
            );
        }

        let after = self.tag(&state.next_validators);
        let signing = net.cmt(node).signing_set(h).await?;
        let next = net.cmt(node).signing_set(h + 1).await?;
        for (decision, set) in [(h - 2, &signing), (h - 1, &next)] {
            // Replay starts from 126. Only the first signing decision was pruned.
            if node == SHARED && h == 127 && decision == 125 {
                assert!(store.load_at(decision)?.is_none());
                assert_eq!(set, &self.fallback);
                continue;
            }
            let previous = store.load_at(decision)?.context("signing decision")?;
            assert_eq!(&previous.next_validators, set, "validator update at {decision}");
        }
        let signer = self.tag(&signing);
        let queued = self.tag(&next);
        let min = check_selection(net, &state, minimum, total, queued == 1, after == 1).await?;
        let updates = check_peers(net, node, &state, &signing, &next, stopped).await?;
        let threshold = if min == U256::MAX { 9 } else { u64::try_from(min / self.unit)? };
        // Historical observations keep the checkpoint proven by that block's anchor.
        let checkpoint = if h < 136 {
            0
        } else {
            let height = state.anchor.inbox.last_checkpoint_height;
            assert_eq!(height, h - 12);
            height
        };
        Ok([
            state.last_height,
            height,
            u64::try_from(total / self.unit)?,
            threshold,
            signer,
            queued,
            after,
            updates.len() as u64,
            checkpoint,
            state.start_height(),
            full,
        ])
    }
}

async fn check_selection(
    net: &Devnet,
    state: &abci::AppState,
    minimum: U256,
    total: U256,
    next_fallback: bool,
    fallback: bool,
) -> Result<U256> {
    let min = net
        .l1()
        .get_storage_at(
            net.params().inbox,
            U256::from_be_bytes(inbox::slot(inbox::MIN_TOTAL_STAKE).0),
        )
        .block_id(BlockId::number(state.anchor.number))
        .await?;
    assert_eq!(min, minimum);
    assert_eq!(state.anchor.inbox.min_total_stake, minimum);
    let source = |fallback| if fallback { SignerSource::Fallback } else { SignerSource::Candidate };
    assert_eq!(state.signers.next.context("next source")?.source, source(next_fallback));
    assert_eq!(state.signers.after.source, source(fallback));
    assert_eq!(state.signers.after.min_total_stake, Some(minimum));
    assert_eq!(fallback, total < minimum);
    let reason = if minimum == U256::MAX {
        Some(FallbackReason::MinTotalStakeMax)
    } else if total < minimum {
        Some(FallbackReason::BelowMinTotalStake)
    } else {
        None
    };
    assert_eq!(state.signers.after.fallback_reason, reason);
    assert_eq!(state.signers.after.snapshot_height, (!fallback).then_some(state.last_height));
    assert_eq!(state.signers.after.total_stake, (minimum != U256::MAX).then_some(total));
    assert_eq!(state.signers.after.size, 4);
    assert_eq!(
        state.signers.after.fallback_keys_hash,
        fallback.then_some(state.anchor.inbox.fallback_keys_hash)
    );
    Ok(min)
}

// A reduced stake can change voting power without changing the keys.
// At the tip this checks a local seen commit. For LastCommit read h only
// after h+1 is available on the same node.
async fn weighted_commit(
    net: &Devnet,
    node: usize,
    h: u64,
    signing: &Set,
) -> Result<BTreeSet<Address>> {
    ensure!(
        signing.iter().all(|(key, _)| net.keys().iter().any(|k| k.pubkey() == *key)),
        "unknown validator at {h}"
    );
    check_commit(h, signing, net.cmt(node).commit_signers(h).await?)
}

#[test]
fn commit_requires_distinct_weighted_quorum() {
    let keys = [1, 2, 3, 4, 5].map(|i| ValidatorKey::from_seed([i; 32]));
    let mut set: Set = keys[..4].iter().map(|k| (k.pubkey(), 2)).collect();
    let votes = |ids: &[usize]| ids.iter().map(|&i| keys[i].address()).collect();
    set[3].1 = 3;
    // Three of four signers supply exactly two thirds of the power.
    assert!(check_commit(1, &set, votes(&[0, 1, 2])).is_err());
    assert!(check_commit(1, &set, votes(&[0, 1, 3])).is_ok());
    assert!(check_commit(1, &set, votes(&[0, 1, 3, 3])).is_err());
    assert!(check_commit(1, &set, votes(&[0, 1, 3, 4])).is_err());
    set[3].1 = 7;
    assert!(check_commit(1, &set, votes(&[0, 3])).is_ok());
}

fn expected_updates(net: &Devnet, next: &Set, queued: &Set) -> Set {
    let mut expected = Vec::new();
    for k in net.keys() {
        let key = k.pubkey();
        let power = |set: &Set| set.iter().find(|(id, _)| *id == key).map_or(0, |(_, p)| *p);
        let after = power(queued);
        if power(next) != after {
            expected.push((key, after));
        }
    }
    expected.sort();
    expected
}

async fn check_peers(
    net: &Devnet,
    node: usize,
    state: &abci::AppState,
    signing: &Set,
    next: &Set,
    stopped: bool,
) -> Result<Set> {
    let h = state.last_height;
    assert_eq!(signing.len(), 4);
    let expected = expected_updates(net, next, &state.next_validators);
    let mut updates = net.cmt(node).validator_updates(h).await?;
    updates.sort();
    assert_eq!(updates, expected);
    for i in 0..net.keys().len() {
        let cmt = net.cmt(i);
        let l2 = net.l2_provider(i);
        let block =
            l2.get_block_by_number(BlockNumberOrTag::Number(h)).await?.context("EL block")?;
        assert_eq!(Store::new(net.app_data_dir(i)).load_at(h)?.as_ref(), Some(state));
        assert_eq!(block.header.hash, state.parent.hash);
        assert_eq!(block.header.parent_hash, cmt.header_app_hash(h).await?);
        assert_eq!(comet_hash(net, i, h).await?, state.last_comet_hash);
        assert_eq!(&cmt.signing_set(h).await?, signing);
        assert_eq!(&cmt.signing_set(h + 1).await?, next);
        weighted_commit(net, i, h, signing).await?;
        let mut delta = cmt.validator_updates(h).await?;
        delta.sort();
        assert_eq!(delta, updates);
        if stopped {
            assert_eq!(cmt.latest_height().await?, h);
            assert_eq!(l2.get_block_number().await?, h);
            let status = net.abci_status(i).await?;
            assert_eq!(status.head, h);
            assert_eq!(status.anchor, state.anchor.number);
            assert_eq!(status.last_checkpoint_height, state.anchor.inbox.last_checkpoint_height);
            assert_eq!(status.signers, state.signers);
        }
    }
    Ok(updates)
}

async fn stop_at_limit(net: &Devnet, checkpoint: u64, mined: u64, hold: Duration) -> Result<u64> {
    stop_with_nodes(net, checkpoint, mined, hold, None).await
}

async fn stop_with_nodes(
    net: &Devnet,
    checkpoint: u64,
    mined: u64,
    hold: Duration,
    offline: Option<usize>,
) -> Result<u64> {
    let online = (0..net.keys().len()).filter(|i| Some(*i) != offline);
    let stop = checkpoint + net.params().unsettled_limit;
    let record = landing(net, checkpoint, mined).await?;
    assert_eq!(record.parent_height, checkpoint - 1);
    assert_eq!(record.comet_hash, comet_hash(net, 0, checkpoint).await?);
    wait_until("online nodes at the unsettled limit", WAIT, POLL, || async {
        check_apps(net)?;
        let mut blocked = false;
        for i in online.clone() {
            let status = net.abci_status(i).await?;
            if status.head != stop ||
                status.trust_phase != TrustPhase::Ready ||
                status.last_checkpoint_height != checkpoint ||
                status.anchor < mined ||
                !status.trust_target.is_some_and(|t| {
                    t.height == checkpoint &&
                        t.hash == record.el_hash &&
                        t.comet_hash == Some(record.comet_hash)
                })
            {
                return Ok(None);
            }
            // Only a proposer builds the empty placeholder.
            blocked |= status.halt_reason.as_deref() == Some(PRESSURE);
        }
        Ok(blocked.then_some(()))
    })
    .await?;
    tokio::time::sleep(hold).await;
    check_apps(net)?;
    let state = net.app_state(0)?;
    assert_eq!(state.last_height, stop);
    assert_eq!(extra_data_of(&net.l2_provider(0), stop).await?.anchor, state.anchor.number);
    assert_eq!(state.anchor.inbox.last_checkpoint_hash, record.el_hash);
    eprintln!("{} nodes held at {stop} on checkpoint {checkpoint}", online.count());
    Ok(stop)
}

#[tokio::test(flavor = "multi_thread")]
#[ignore = "docker"]
async fn committee_switch() -> Result<()> {
    let steps = serde_json::from_str(&env::var("ETNA_STAKE_STEPS")?)?;
    check_steps(steps, false).await
}

#[tokio::test(flavor = "multi_thread")]
#[ignore = "docker"]
async fn native_exit() -> Result<()> {
    check_steps([8, 9], true).await
}

#[tokio::test(flavor = "multi_thread")]
#[ignore = "docker"]
async fn native_return() -> Result<()> {
    check_steps([9, 8], true).await
}

// Three peers can commit without this key. Comet's commit RPC serves a
// local seen commit at the tip. Read it only after the successor commits.
async fn confirm_precommit(net: &Devnet, node: usize, heights: BTreeSet<u64>) -> Result<()> {
    let address = net.keys()[node].address();
    let mut tip = net.cmt(0).latest_height().await?;
    for &h in &heights {
        ensure!(h <= tip, "expected to reach {h} before checking precommits at tip {tip}");
        if h == tip {
            land(net, h + 1 - net.params().unsettled_limit).await?;
            tip = net.wait_for_height(0, h + 1, WAIT).await?;
        }
        if net.cmt(0).commit_signers(h).await?.contains(&address) {
            eprintln!("Observed a canonical precommit by node {node} at {h}");
            return Ok(());
        }
    }
    anyhow::bail!("no canonical precommit observed for node {node} at {heights:?}")
}

async fn bridge_checkpoints(net: &mut Devnet, pause: u64) -> Result<()> {
    net.wait_for_height(0, pause, WAIT).await?;
    net.lander_pause().await;
    let slot = inbox::slot(inbox::LAST_CHECKPOINT_HEIGHT);
    let mut prior = u64::try_from(net.planter().inbox_word(slot).await?)?;
    assert!(prior <= pause + 3);
    for bridge in [pause, pause + 3] {
        if prior < bridge {
            land(net, bridge).await?;
            prior = bridge;
        }
    }
    Ok(())
}

// Keep the EL and Comet history intact. Rebuild just this node's ABCI suffix
// while the other validators stay at the same unsettled limit.
async fn replay_at_limit(net: &mut Devnet, node: usize, head: u64, hold: Duration) -> Result<()> {
    let tip = net.app_state(node)?;
    let checkpoint = tip.anchor.inbox.last_checkpoint_height;
    assert_eq!(tip.last_height, head);
    assert_eq!(checkpoint + net.params().unsettled_limit, head);
    let before = retained(net, node, checkpoint, head).await?;
    net.node_stop(node).await;
    rollback_to_floor(net, node, &before.0[0])?;
    net.app_start(node).await?;
    net.cmt_restart(node).await?;
    // During block sync the validator RPC only serves committed heights.
    let next = wait_until("restarted validator at H+1", WAIT, POLL, || async {
        check_apps(net)?;
        Ok(Some(net.cmt(node).signing_set(head + 1).await?))
    })
    .await?;
    assert_eq!(next, net.cmt(0).signing_set(head + 1).await?);
    assert_eq!(stop_at_limit(net, checkpoint, tip.anchor.number, hold).await?, head);
    let restored = retained(net, node, checkpoint, head).await?;
    assert_eq!(restored, before);
    assert_eq!(restored, retained(net, 0, checkpoint, head).await?);
    eprintln!("Node {node} replayed from {checkpoint} through {head} with the same committee");
    Ok(())
}

async fn check_steps(steps: [u64; 2], replay: bool) -> Result<()> {
    assert!(matches!(steps, [8, 9] | [9, 8]));
    let spec = DevnetSpec {
        validators: 6,
        fallback_keys: 4,
        timeout_commit_ms: 400,
        ..Default::default()
    };
    let hold = spec.stall_hold();
    let mut net = Devnet::start(spec).await?;
    let sets = Committees::register(&net).await?;
    bridge_checkpoints(&mut net, 120).await?;
    let thresholds = steps.map(|n| if n == 9 { U256::MAX } else { sets.unit * U256::from(n) });
    let minimum_at = |h| match h {
        ..=136 => sets.unit * U256::from(7),
        137 => thresholds[0],
        _ => thresholds[1],
    };
    let mut rows = Vec::new();
    for checkpoint in 124..=128 {
        let change = match checkpoint {
            125 | 126 => Some(thresholds[checkpoint as usize - 125]),
            _ => None,
        };
        let mined = land_with_minimum(&net, checkpoint, change).await?;
        let head = stop_at_limit(&net, checkpoint, mined, hold).await?;
        let first = if checkpoint == 124 { 127 } else { head };
        for h in first..=head {
            rows.push(sets.sample(&net, 0, h, minimum_at(h), h == head).await?);
        }
        if replay && checkpoint == 126 {
            // Key 2 signs in both committees. Replay through both threshold changes
            // while its peers remain at the same checkpoint.
            assert_eq!(head, 138);
            replay_at_limit(&mut net, SHARED, head, hold).await?;
            for h in checkpoint + 1..=head {
                rows.push(sets.sample(&net, SHARED, h, minimum_at(h), h == head).await?);
            }
            assert_eq!(&rows[..12], &rows[12..]);
        }
    }
    assert_eq!(rows.len(), if replay { 26 } else { 14 });
    if replay {
        confirm_precommit(&net, SHARED, (139..=144).collect()).await?;
    }
    net.stop().await?;
    println!("ETNA {}", serde_json::to_string(&rows)?);
    Ok(())
}
