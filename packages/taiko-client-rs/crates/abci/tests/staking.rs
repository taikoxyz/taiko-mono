//! Docker scenarios of the per-block signing sets on a six-validator devnet: keys 0 to 3 are the
//! fallback keys, keys 2 to 5 bond two minStakes each, and `minTotalStake` is seven minStakes.
//! The expected update lists are written out, not computed by the client's own rule.

use std::{
    collections::BTreeSet,
    ops::Range,
    time::{Duration, Instant},
};

use abci::{FallbackReason, key::ConsensusKey, rules::ExtraData};
use alloy_eips::BlockId;
use alloy_primitives::U256;
use anyhow::{Context, Result, ensure};
use test_harness::{
    Bond, Devnet, DevnetSpec, InboxValues, Registration, Staking, StakingParams, extra_data_of,
    first_anchored_at, next_full_store, staker, wait_until,
};

const VALIDATORS: usize = 6;
/// The keys of the Inbox's fallback key list.
const FALLBACK_KEYS: Range<usize> = 0..4;
/// Key `CANDIDATE_KEYS.start + i` is owned by staker `i`.
const CANDIDATE_KEYS: Range<usize> = 2..6;
/// Four bonds reach it, three do not, and four still do after one bond's three 10 % penalties.
const MIN_TOTAL_STAKE_IN_MIN_STAKES: u64 = 7;
const WAIT: Duration = Duration::from_secs(120);
const POLL: Duration = Duration::from_millis(250);
/// A run with one offline signer includes retries on missed proposals.
const RUN_WAIT: Duration = Duration::from_secs(240);

/// A devnet on which the candidate took over from the fallback keys.
struct Takeover {
    devnet: Devnet,
    staking: Staking,
    params: StakingParams,
    bonds: Vec<Bond>,
    stake: U256,
    minimum: U256,
    fallback: Vec<(ConsensusKey, u64)>,
    candidate: Vec<(ConsensusKey, u64)>,
    /// First full store after all four registrations.
    f: u64,
}

#[tokio::test(flavor = "multi_thread")]
#[ignore = "docker"]
async fn fallback_keys_sign_from_genesis_then_candidate_takes_over_at_h_plus_2() -> Result<()> {
    let started = Instant::now();
    let t = take_over().await?;
    t.devnet.wait_for_height(0, t.f + 4, WAIT).await?;
    assert_eq!(
        t.devnet.cmt(0).signing_set(t.f + 3).await?,
        t.candidate,
        "the set that signs F + 3"
    );
    let signers = t.devnet.cmt(0).abci_signers().await?;
    assert_eq!(signers.after.source, abci::committee::SignerSource::Candidate, "{signers:?}");
    assert_eq!(signers.after.total_stake, Some(t.stake * U256::from(4)), "{signers:?}");
    assert_eq!(signers.after.min_total_stake, Some(t.minimum), "{signers:?}");
    t.devnet.stop().await?;
    eprintln!("candidate takeover scenario done after {:?}", started.elapsed());
    Ok(())
}

/// An offline member is slashed every `missLimit` misses and released at `missReleaseLimit` (R),
/// while the signing set changes two heights after the full store that observes the release.
#[tokio::test(flavor = "multi_thread")]
#[ignore = "docker"]
async fn misses_penalize_at_every_miss_limit_then_release_the_seat_until_a_top_up() -> Result<()> {
    let started = Instant::now();
    let mut t = take_over().await?;
    let offline = CANDIDATE_KEYS.end - 1;
    let owner = staker(offline - CANDIDATE_KEYS.start);
    let bond = t.bonds[offline - CANDIDATE_KEYS.start];
    let key = t.devnet.keys()[offline].pubkey();
    let release = t.params.miss_release_limit;
    // Leave two release windows before the next full store to limit missed proposer rounds.
    let stop_at = next_full_store(t.f).saturating_sub(2 * release);
    t.devnet.wait_for_height(0, stop_at, WAIT).await?;
    let before = t.staking.bond(bond.id, BlockId::latest()).await?.effStake;
    assert_eq!(before, t.stake, "the offline member's stake before it stops");

    t.devnet.node_stop(offline).await?;
    let stopped = t.devnet.cmt(0).latest_height().await?;
    eprintln!("validator {offline} (seat {}) stopped at height {stopped}", bond.seat);
    let staking = &t.staking;
    wait_until(
        &format!("the release of the seat of validator {offline}"),
        RUN_WAIT,
        POLL,
        || async move {
            let seat = staking.seat_of_bond(bond.id, BlockId::latest()).await?;
            Ok(seat.is_none().then_some(()))
        },
    )
    .await?;

    // R: the first block whose post-state holds the release.
    let mut r = stopped;
    while t.staking.seat_of_bond(bond.id, BlockId::number(r)).await?.is_some() {
        r += 1;
    }
    ensure!(r > release, "the release at {r} came before {release} blocks were possible");
    let first = r - release;
    for h in first + 1..=r {
        assert!(
            seat_missed(&t.devnet, h, bond.seat).await?,
            "seat {} not missed at {h}",
            bond.seat
        );
    }
    assert!(
        !seat_missed(&t.devnet, first, bond.seat).await?,
        "seat {} missed at {first}",
        bond.seat
    );

    // The count never resets: each multiple of `missLimit` compounds a penalty until R.
    let mut stake = before;
    let mut penalties = Vec::new();
    for h in first + 1..=r {
        let count = h - first;
        let now = t.staking.bond(bond.id, BlockId::number(h)).await?.effStake;
        if t.params.penalizes(count) {
            assert_eq!(
                now,
                stake - t.params.miss_penalty(stake),
                "the penalty at {h}, miss {count}"
            );
            penalties.push(h);
        } else {
            assert_eq!(now, stake, "no penalty at {h}, miss {count}");
        }
        stake = now;
        if h < r {
            assert!(!t.params.releases(count), "a release due at {h}, miss {count}");
            let at = BlockId::number(h);
            assert_eq!(t.staking.seat_of_bond(bond.id, at).await?, Some(bond.seat), "seat at {h}");
            let kept = u64::from(t.staking.miss_count(bond.seat, at).await?);
            assert_eq!(kept, count, "the count at {h}, a penalty's included");
        }
    }
    assert!(penalties.len() >= 2, "the run is penalized more than once: {penalties:?}");
    assert!(stake >= t.params.min_stake, "the release at {r} is the count's, not the stake's");
    eprintln!("penalties {penalties:?}; seat released in block {r} at stake {stake}");

    let f = next_full_store(r - 1); // A release during onBlockStart enters a store at R itself.
    for &p in penalties.iter().filter(|&&p| p < f) {
        assert!(updates_at(&t.devnet, p).await?.is_empty(), "no update at {p}");
    }

    let at_r = BlockId::number(r);
    let released = t.staking.bond(bond.id, at_r).await?;
    assert!(!released.holdsSeat, "the bond holds a seat at {r}");
    assert!(!released.withdrawn, "the bond is withdrawn at {r}");
    assert_eq!(released.exitHeight.to::<u64>(), abci::UINT48_MAX, "an exit set at {r}");
    assert_eq!(released.effStake, stake, "the stake at {r}");
    let seat_word = |at| staking.key_seat_word(key.address(), at);
    assert_eq!(
        abci::staking::decode_seat(seat_word(BlockId::number(r - 1)).await?),
        Some(bond.seat)
    );
    assert_eq!(seat_word(at_r).await?, U256::ZERO, "the key's key-to-seat word at {r}");
    assert_eq!(t.staking.miss_count(bond.seat, at_r).await?, 0, "the released seat's count");

    // Releasing a live seat leaves the stored candidate in place until F.
    t.devnet.wait_for_height(0, f + 3, RUN_WAIT).await?;
    let (height, total, members) = t.staking.snapshot(BlockId::number(f - 1)).await?;
    assert_eq!(height, U256::from(f - 1));
    assert_eq!((total, members.len()), (t.stake * U256::from(4), 4));
    let (height, total, members) = t.staking.snapshot(BlockId::number(f)).await?;
    assert_eq!(height, U256::from(f));
    assert_eq!((total, members.len()), (t.stake * U256::from(3), 3));
    assert!(members.iter().all(|m| member_key(m).is_ok_and(|member| member != key)));
    assert!(total < t.minimum);
    assert_eq!(t.devnet.cmt(0).signing_set(f + 1).await?, t.candidate);
    assert_eq!(t.devnet.cmt(0).signing_set(f + 2).await?, t.fallback);
    assert_eq!(
        updates_at(&t.devnet, f).await?,
        switch_updates(&t.devnet, None),
        "the mode switch at the full store after release"
    );
    // The member still misses R + 1, but its key maps to no seat any more.
    assert!(!seat_missed(&t.devnet, r + 1, bond.seat).await?, "seat {} missed at R + 1", bond.seat);
    let signers = t.devnet.cmt(0).abci_signers().await?;
    assert_eq!(signers.after.fallback_reason, Some(FallbackReason::BelowMinTotalStake));
    every_fallback_key_precommits(&t, f + 2).await?;

    // T retakes the live seat. The first full store strictly after T restores the candidate.
    let top_up = t.staking.top_up(&owner, bond.id, U256::from(1)).await?;
    let at_t = BlockId::number(top_up);
    let topped = stake + U256::from(1);
    eprintln!("bond {} topped up by one base unit in block {top_up}", bond.id);
    assert_eq!(t.staking.bond(bond.id, at_t).await?.effStake, topped, "the stake at T");
    assert_eq!(t.staking.seat_of_bond(bond.id, at_t).await?, Some(bond.seat), "the seat at T");
    assert_eq!(abci::staking::decode_seat(seat_word(at_t).await?), Some(bond.seat));
    assert_eq!(t.staking.miss_count(bond.seat, at_t).await?, 0, "the count at T");
    let (_, total, members) = t.staking.snapshot(at_t).await?;
    assert_eq!((total, members.len()), (t.stake * U256::from(3), 3), "the snapshot of T");
    let f = next_full_store(top_up);
    t.devnet.wait_for_height(0, f + 4, WAIT).await?;
    let (height, total, members) = t.staking.snapshot(BlockId::number(f)).await?;
    assert_eq!(height, U256::from(f));
    assert_eq!((total, members.len()), (t.stake * U256::from(3) + topped, 4));
    assert!(total >= t.minimum);

    // The fallback keys' commits give the member no miss; the candidate's first commit does.
    let lower = t.params.power(topped)?;
    assert_eq!(t.devnet.cmt(0).signing_set(f + 1).await?, t.fallback);
    let back = reweighted(&t.candidate, key, lower);
    assert_eq!(t.devnet.cmt(0).signing_set(f + 2).await?, back);
    let switch_back =
        reweighted(&switch_updates(&t.devnet, Some(t.params.power(t.stake)?)), key, lower);
    assert_eq!(updates_at(&t.devnet, f).await?, switch_back);
    let addresses = addresses(&t.devnet, CANDIDATE_KEYS.start..offline);
    let signed = t.devnet.cmt(0).commit_signers(f + 2).await?;
    ensure!(
        !signed.is_empty() && signed.iter().all(|a| addresses.contains(a)),
        "F + 2 committed by {signed:?}, not the online candidate members {addresses:?}"
    );
    for (h, count) in [(f + 2, 0), (f + 3, 1)] {
        let counted = t.staking.miss_count(bond.seat, BlockId::number(h)).await?;
        assert_eq!(counted, count, "the count at {h}");
    }

    t.devnet.stop().await?;
    eprintln!("miss penalty and release scenario done after {:?}", started.elapsed());
    Ok(())
}

/// Includes the two fallback-only instances that signed nothing while the candidate did.
#[tokio::test(flavor = "multi_thread")]
#[ignore = "docker"]
async fn exit_below_min_total_stake_returns_to_fallback() -> Result<()> {
    let started = Instant::now();
    let t = take_over().await?;
    let leaving = 2;
    let bond = t.bonds[leaving];
    let e = t.staking.request_exit(&staker(leaving), bond.id).await?;
    eprintln!("bond {} exited in block {e}", bond.id);
    let f = next_full_store(e);
    t.devnet.wait_for_height(0, f + 3, WAIT).await?;

    assert_eq!(t.staking.seat_of_bond(bond.id, BlockId::number(e)).await?, None, "seat at E");
    let (_, total, members) = t.staking.snapshot(BlockId::number(e)).await?;
    assert_eq!((total, members.len()), (t.stake * U256::from(4), 4));
    let (height, total, members) = t.staking.snapshot(BlockId::number(f)).await?;
    assert_eq!(height, U256::from(f));
    assert_eq!(total, t.stake * U256::from(3));
    assert_eq!(members.len(), 3);
    assert!(total < t.minimum);

    assert_eq!(t.devnet.cmt(0).signing_set(f + 1).await?, t.candidate);
    assert_eq!(t.devnet.cmt(0).signing_set(f + 2).await?, t.fallback);
    assert_eq!(
        updates_at(&t.devnet, f).await?,
        switch_updates(&t.devnet, None),
        "the mode switch at the full store after exit"
    );
    let signers = t.devnet.cmt(0).abci_signers().await?;
    assert_eq!(signers.after.fallback_reason, Some(FallbackReason::BelowMinTotalStake));

    every_fallback_key_precommits(&t, f + 2).await?;
    t.devnet.stop().await?;
    eprintln!("exit scenario done after {:?}", started.elapsed());
    Ok(())
}

/// H is the first block whose anchor proves the new minimum; H + 1 is still the candidate's.
#[tokio::test(flavor = "multi_thread")]
#[ignore = "docker"]
async fn max_min_total_stake_forces_fallback() -> Result<()> {
    let started = Instant::now();
    let t = take_over().await?;
    let from = t.devnet.cmt(0).latest_height().await?;
    let l1 = plant_min_total_stake(&t.devnet, U256::MAX).await?;
    let h = first_anchored_at(t.devnet.cmt(0), &t.devnet.l2_provider(0), from, l1, WAIT, || {
        t.devnet.check_apps()
    })
    .await?;
    eprintln!("minTotalStake 2^256 - 1 in L1 block {l1}, first anchored at L2 {h}");
    t.devnet.wait_for_height(0, h + 3, WAIT).await?;

    assert_eq!(t.devnet.cmt(0).signing_set(h + 1).await?, t.candidate, "the set that signs H + 1");
    assert_eq!(t.devnet.cmt(0).signing_set(h + 2).await?, t.fallback, "the set that signs H + 2");
    assert_eq!(
        updates_at(&t.devnet, h).await?,
        switch_updates(&t.devnet, None),
        "the mode switch's one update list at H"
    );
    let (_, total, members) = t.staking.snapshot(BlockId::number(h)).await?;
    assert_eq!((total, members.len()), (t.stake * U256::from(4), 4), "the snapshot of H");
    let signers = t.devnet.cmt(0).abci_signers().await?;
    assert_eq!(signers.after.fallback_reason, Some(FallbackReason::MinTotalStakeMax));
    assert_eq!(signers.after.min_total_stake, Some(U256::MAX));

    every_fallback_key_precommits(&t, h + 2).await?;
    t.devnet.stop().await?;
    eprintln!("maximum minTotalStake scenario done after {:?}", started.elapsed());
    Ok(())
}

/// Anchor the minimum before registration. The first full store after X decides F + 2.
async fn take_over() -> Result<Takeover> {
    let devnet = Devnet::start(DevnetSpec {
        validators: VALIDATORS,
        fallback_keys: FALLBACK_KEYS.len(),
        timeout_commit_ms: 250,
        ..Default::default()
    })
    .await?;
    let mut fallback: Vec<_> =
        devnet.keys()[FALLBACK_KEYS].iter().map(|key| (key.pubkey(), 1)).collect();
    fallback.sort();
    devnet.wait_for_height(0, 3, WAIT).await?;
    for h in [1, 2] {
        assert_eq!(
            devnet.cmt(0).signing_set(h).await?,
            fallback,
            "the origin fallback keys sign {h}"
        );
        let addresses = addresses(&devnet, FALLBACK_KEYS);
        let signed = devnet.cmt(0).commit_signers(h).await?;
        ensure!(
            !signed.is_empty() && signed.iter().all(|a| addresses.contains(a)),
            "height {h} committed by {signed:?}, not the fallback keys {addresses:?}"
        );
    }

    let staking = devnet.staking().await?;
    let params = staking.params().await?;
    let stake = params.min_stake * U256::from(2);
    let minimum = params.min_stake * U256::from(MIN_TOTAL_STAKE_IN_MIN_STAKES);
    for i in 0..CANDIDATE_KEYS.len() {
        let balance = staking.balance(staker(i).address()).await?;
        ensure!(balance >= stake, "staker {i} holds {balance} bridged TAIKO, below {stake}");
    }
    let from = devnet.cmt(0).latest_height().await?;
    let l1 = plant_min_total_stake(&devnet, minimum).await?;
    let proved = first_anchored_at(devnet.cmt(0), &devnet.l2_provider(0), from, l1, WAIT, || {
        devnet.check_apps()
    })
    .await?;
    eprintln!("minTotalStake {minimum} in L1 block {l1}, first anchored at L2 {proved}");

    let registrations: Vec<_> = CANDIDATE_KEYS
        .enumerate()
        .map(|(i, k)| Registration { owner: staker(i), key: &devnet.keys()[k], amount: stake })
        .collect();
    let bonds = staking.register_all(&registrations).await?;
    let x = bonds.iter().map(|bond| bond.block).max().context("no bond")?;
    ensure!(x > proved, "registered at {x}, not after the minimum's anchor at {proved}");
    eprintln!("bonds {bonds:?} registered; X = {x}");
    let power = params.power(stake)?;
    let mut candidate: Vec<_> =
        devnet.keys()[CANDIDATE_KEYS].iter().map(|key| (key.pubkey(), power)).collect();
    candidate.sort();

    let f = next_full_store(x);
    devnet.wait_for_height(0, f + 3, WAIT).await?;
    let (height, total, _) = staking.snapshot(BlockId::number(f - 1)).await?;
    assert_eq!(height, U256::from(f - 1));
    assert!(total < minimum, "the snapshot before F already reaches the minimum: {total}");
    let (height, total, members) = staking.snapshot(BlockId::number(f)).await?;
    assert_eq!(height, U256::from(f));
    assert_eq!(total, stake * U256::from(4));
    let mut snapshot: Vec<_> =
        members.iter().map(|m| Ok((member_key(m)?, m.power))).collect::<Result<_>>()?;
    snapshot.sort();
    assert_eq!(snapshot, candidate, "the members of the snapshot of F");

    assert_eq!(devnet.cmt(0).signing_set(f + 1).await?, fallback);
    for h in [x, f - 1] {
        assert!(updates_at(&devnet, h).await?.is_empty(), "no update at {h}");
    }
    assert_eq!(
        updates_at(&devnet, f).await?,
        switch_updates(&devnet, Some(power)),
        "the mode switch at F"
    );
    assert_eq!(devnet.cmt(0).signing_set(f + 2).await?, candidate, "the candidate signs F + 2");
    let addresses = addresses(&devnet, CANDIDATE_KEYS);
    let signed = devnet.cmt(0).commit_signers(f + 2).await?;
    ensure!(
        !signed.is_empty() && signed.iter().all(|a| addresses.contains(a)),
        "F + 2 committed by {signed:?}, not the candidate {addresses:?}"
    );
    Ok(Takeover { devnet, staking, params, bonds, stake, minimum, fallback, candidate, f })
}

/// Waits until the commits from `from` on cover every fallback key and no other key.
async fn every_fallback_key_precommits(t: &Takeover, from: u64) -> Result<()> {
    let expected = addresses(&t.devnet, FALLBACK_KEYS);
    let deadline = Instant::now() + WAIT;
    let mut seen = BTreeSet::new();
    let mut h = from;
    while seen != expected {
        ensure!(
            Instant::now() < deadline,
            "fallback keys {:?} did not precommit from {from} to {h}",
            expected.difference(&seen).collect::<Vec<_>>()
        );
        // The commit of h is canonical once h + 1 is committed.
        t.devnet
            .wait_for_height(0, h + 1, deadline.saturating_duration_since(Instant::now()))
            .await?;
        let signed = t.devnet.cmt(0).commit_signers(h).await?;
        ensure!(
            signed.iter().all(|a| expected.contains(a)),
            "{h} committed by {signed:?}, not only the fallback keys"
        );
        seen.extend(signed);
        h += 1;
    }
    eprintln!("every fallback key precommitted between {from} and {}", h - 1);
    Ok(())
}

/// Plants `minTotalStake` (slot 279); returns its L1 block.
async fn plant_min_total_stake(devnet: &Devnet, value: U256) -> Result<u64> {
    devnet
        .planter()
        .plant_inbox(&InboxValues { min_total_stake: Some(value), ..Default::default() })
        .await?
        .context("the minTotalStake write was a no-op")
}

async fn extra_at(devnet: &Devnet, h: u64) -> Result<ExtraData> {
    let l2 = devnet.l2_provider(0);
    let l2 = &l2;
    wait_until(&format!("L2 block {h} on EL 0"), WAIT, POLL, || async move {
        Ok(Some(extra_data_of(l2, h).await?))
    })
    .await
}

async fn seat_missed(devnet: &Devnet, h: u64, seat: u8) -> Result<bool> {
    Ok((extra_at(devnet, h).await?.miss_bitmap >> seat) & 1 == 1)
}

/// The one update list of a switch to the candidate at `power`, or back to the fallback keys
/// (`None`); the two shared keys are re-weighted, not removed.
fn switch_updates(devnet: &Devnet, to_candidate: Option<u64>) -> Vec<(ConsensusKey, u64)> {
    let mut updates: Vec<_> = devnet
        .keys()
        .iter()
        .enumerate()
        .map(|(k, key)| {
            let power = match to_candidate {
                Some(power) if CANDIDATE_KEYS.contains(&k) => power,
                None if FALLBACK_KEYS.contains(&k) => 1,
                _ => 0,
            };
            (key.pubkey(), power)
        })
        .collect();
    updates.sort();
    updates
}

fn reweighted(
    set: &[(ConsensusKey, u64)],
    key: ConsensusKey,
    power: u64,
) -> Vec<(ConsensusKey, u64)> {
    set.iter().map(|&(member, p)| (member, if member == key { power } else { p })).collect()
}

async fn updates_at(devnet: &Devnet, h: u64) -> Result<Vec<(ConsensusKey, u64)>> {
    let mut updates = devnet.cmt(0).validator_updates(h).await?;
    updates.sort();
    Ok(updates)
}

fn addresses(devnet: &Devnet, keys: Range<usize>) -> BTreeSet<String> {
    devnet.keys()[keys].iter().map(|key| key.address()).collect()
}

fn member_key(member: &test_harness::IEtnaStaking::SeatMember) -> Result<ConsensusKey> {
    let bytes = [&[member.ckPrefix][..], member.ckX.as_slice()].concat();
    Ok(ConsensusKey::from_slice(&bytes)?)
}
