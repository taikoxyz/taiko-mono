//! Consume the raw EtnaStaking words without consulting the model's expected signer sets.
use super::fallback;
use crate::{
    committee::{SignerSource, candidate_members, decide, validator_updates},
    key::ConsensusKey,
    test_utils::{fallback_list, test_key},
};
use alloy_primitives::{U256, hex};
use etna_core::staking::{BASE, StakingWords, snapshot_slots};
use std::{collections::BTreeMap, ops::RangeInclusive};

const UNIT: u64 = 1_000_000_000;
pub(super) const MINIMUM: u64 = 12 * UNIT;
pub(super) struct Sample {
    pub success: u64,
    pub full: u64,
    pub words: StakingWords,
}
pub(super) type History = BTreeMap<u64, Sample>;
type Observation = (u64, u64, u64, u64, String, String);

pub(super) fn inputs() -> BTreeMap<u64, History> {
    read_samples(7..=10, 125..=138)
}

pub(super) fn read_samples(
    modes: RangeInclusive<u64>,
    heights: RangeInclusive<u64>,
) -> BTreeMap<u64, History> {
    let histories = read_words("snapshots.json", modes, heights);
    for samples in histories.values() {
        for sample in samples.values() {
            assert_eq!(u64::try_from(sample.words.total_stake).unwrap() % UNIT, 0);
        }
    }
    histories
}

// Rollover also exercises top-ups smaller than one voting power unit.
pub(super) fn read_words(
    file: &str,
    modes: RangeInclusive<u64>,
    heights: RangeInclusive<u64>,
) -> BTreeMap<u64, History> {
    let input = std::fs::read(file).unwrap();
    let cases: Vec<Vec<Observation>> = serde_json::from_slice(&input).unwrap();
    let slots = snapshot_slots();
    for (i, slot) in slots.iter().enumerate() {
        let offset = i + usize::from(i >= 2);
        assert_eq!(
            U256::from_be_slice(slot.as_slice()),
            U256::from_be_slice(BASE.as_slice()) + U256::from(offset)
        );
    }
    let mut inputs = BTreeMap::new();
    assert_eq!(cases.len(), modes.clone().count());
    for (mode, trace) in modes.zip(cases) {
        let mut history = History::new();
        assert_eq!(trace.len(), heights.clone().count());
        for (h, (case, step, success, full, base, raw)) in heights.clone().zip(trace) {
            assert_eq!((case, step), (mode, h));
            assert!(success <= 1);
            let previous = history.get(&(h - 1)).map(|s| &s.words);
            assert_eq!(hex::decode(base).unwrap(), BASE.as_slice());
            let bytes = hex::decode(raw).unwrap();
            assert_eq!(bytes.len(), slots.len() * 32);
            let values: Vec<_> = bytes.chunks_exact(32).map(U256::from_be_slice).collect();
            let words = StakingWords::from_snapshot_values(&values).unwrap();
            let snap = u64::try_from(words.snapshot_height).unwrap();
            if success == 0 {
                assert_eq!(previous, Some(&words));
                assert_eq!(history[&(h - 1)].full, full);
            } else {
                assert_eq!(snap, h);
                if full != h &&
                    let Some(old) = previous
                {
                    assert_eq!(words.records, old.records);
                    assert_eq!(words.total_stake, old.total_stake);
                }
            }
            history.insert(h, Sample { success, full, words });
        }
        inputs.insert(mode, history);
    }
    inputs
}

// COMM-4.3-8b assigns one vote per fallback key. Keep this expectation
// independent of the validator_set() implementation used by decide().
pub(super) fn expected_fallback(seeds: &[u64]) -> Vec<(ConsensusKey, u64)> {
    let mut expected: Vec<_> = seeds.iter().map(|&seed| (test_key(seed), 1)).collect();
    expected.sort();
    expected
}

fn apply_updates(old: &[(ConsensusKey, u64)], new: &[(ConsensusKey, u64)]) -> u64 {
    let delta = validator_updates(old, new);
    check_updates(old, new, &delta);
    delta.len() as u64
}

// Apply the observed updates to H+1. Unique keys in order and no
// redundant updates make the delta to H+2 unambiguous.
pub(super) fn check_updates(
    old: &[(ConsensusKey, u64)],
    new: &[(ConsensusKey, u64)],
    delta: &[(ConsensusKey, u64)],
) {
    assert!(delta.windows(2).all(|pair| pair[0].0 < pair[1].0));
    let mut installed: BTreeMap<_, _> = old.iter().copied().collect();
    assert_eq!(installed.len(), old.len());
    for &(key, power) in delta {
        if power == 0 {
            assert!(installed.remove(&key).is_some());
        } else {
            assert_ne!(installed.insert(key, power), Some(power));
        }
    }
    assert_eq!(installed.into_iter().collect::<Vec<_>>(), new);
}

#[test]
#[ignore = "requires the contract observations staged by snapshot.py"]
fn replay() {
    let keys = fallback_list(&[5, 6, 7]);
    let mut low = vec![(test_key(13), 4), (test_key(14), 6)];
    low.sort();
    let sets = [
        (1, expected_fallback(&[5, 6, 7])),
        (2, fallback::first_candidate()),
        (3, fallback::candidate_46()),
        (5, low),
    ];
    let tag = |set: &[_]| sets.iter().find(|(_, members)| members == set).unwrap().0;
    for (mode, history) in inputs() {
        let mut old = fallback::first_candidate();
        let mut rows = Vec::new();
        for (&h, sample) in history.range(127..) {
            let words = &sample.words;
            let snap = u64::try_from(words.snapshot_height).unwrap();
            let stake = u64::try_from(words.total_stake).unwrap();
            // Classify even a stale or low snapshot independently of the live decision.
            let stored = candidate_members(snap, words, U256::ZERO).unwrap();
            let chosen = decide(h, words, U256::from(MINIMUM), &keys);
            let source = match chosen.source {
                SignerSource::Fallback => 1,
                SignerSource::Candidate => 2,
            };
            let updates = apply_updates(&old, &chosen.members);
            rows.push([
                mode,
                h,
                sample.success,
                sample.full,
                snap,
                stake / UNIT,
                tag(&stored),
                source,
                tag(&chosen.members),
                updates,
            ]);
            old = chosen.members;
        }
        println!("ETNA {}", serde_json::to_string(&rows).unwrap());
    }
}

#[test]
#[ignore = "requires the contract observations staged by retry.py"]
fn retry() {
    stake_changes(read_samples(41..=44, 225..=260));
}

#[test]
#[ignore = "requires the contract observations staged by forfeit.py"]
fn forfeit() {
    stake_changes(read_samples(45..=52, 254..=386));
}

fn stake_changes(cases: BTreeMap<u64, History>) {
    // The initial store at 128 supplies the signing and following sets
    // at the start of both comparisons.
    // Units in the contract are 100 vp_units per minimum stake.
    let keys = fallback_list(&[0, 1, 2, 3]);
    let candidate = |power| {
        let mut set = vec![(test_key(2), 200), (test_key(3), 200), (test_key(4), 200)];
        if power != 0 {
            set.push((test_key(5), power));
        }
        set.sort();
        set
    };
    let sets =
        [(0, expected_fallback(&[0, 1, 2, 3])), (2000, candidate(200)), (1620, candidate(162))];
    let tag = |set: &[_]| {
        sets.iter()
            .find(|(_, members)| members == set)
            .unwrap_or_else(|| panic!("unexpected signing keys or powers: {set:?}"))
            .0
    };
    for (mode, history) in cases {
        let mut signing = candidate(200);
        let mut following = signing.clone();
        let mut rows = Vec::new();
        for (h, sample) in history {
            let words = sample.words;
            let snap = u64::try_from(words.snapshot_height).unwrap();
            let total = u64::try_from(words.total_stake).unwrap() / (UNIT / 10);
            let stored = candidate_members(snap, &words, U256::ZERO).unwrap();
            let power = match total {
                8000 => 200,
                7620 => 162,
                6000 => 0,
                _ => panic!("unexpected stored total {total} at {h}"),
            };
            assert_eq!(stored, candidate(power));
            let chosen = decide(h, &words, U256::from(700 * UNIT), &keys);
            let queued = tag(&chosen.members);
            assert_eq!(chosen.source == SignerSource::Fallback, queued == 0);
            rows.push([
                mode,
                h,
                sample.success,
                snap,
                sample.full,
                total,
                tag(&signing),
                tag(&following),
                queued,
                apply_updates(&following, &chosen.members),
            ]);
            signing = following;
            following = chosen.members;
        }
        println!("ETNA {}", serde_json::to_string(&rows).unwrap());
    }
}
