//! Feed the same contract's post-state to both applications, including
//! the block-start branch selected by the observed successor bitmap.
use super::*;
use crate::{committee::SignerSource, key::ConsensusKey, store::AppState, test_utils::test_key};
use alloy_primitives::hex;
use etna_core::staking::{StakingWords, key_to_seat_slot};
use std::collections::BTreeMap;

type Raw = (u64, u64, u128, [u64; 3], String);

pub(super) struct Roster {
    pub profile: u64,
    pub members: Vec<(ConsensusKey, u64)>,
    posts: BTreeMap<(u64, u128), ([u64; 3], StakingWords)>,
}

impl Roster {
    fn load(raw: &[Raw], profile: u64, power: u64) -> Self {
        assert!((1..=3).contains(&profile) && (2..=3).contains(&power));
        let mode = 2 * (profile - 1) + power - 1;
        let mut posts = BTreeMap::new();
        for (m, h, bitmap, keys, data) in raw {
            if *m != mode {
                continue;
            }
            let bytes = hex::decode(data).unwrap();
            assert_eq!(bytes.len(), 258 * 32);
            let values: Vec<_> = bytes.chunks_exact(32).map(U256::from_be_slice).collect();
            let words = StakingWords::from_snapshot_values(&values).unwrap();
            assert_eq!(words.snapshot_height, U256::from(*h));
            assert!(posts.insert((*h, *bitmap), (*keys, words)).is_none());
        }
        for h in 127..=131 {
            let words = &posts[&(h, 0)].1;
            let total = if h == 127 { 0 } else { (1 + power) * 1_000_000_000 };
            assert_eq!(words.total_stake, U256::from(total));
            if h > 128 {
                assert_eq!(words.records, posts[&(128, 0)].1.records);
            }
        }
        if profile != 3 {
            assert_eq!(posts[&(131, u128::from(profile))].1, posts[&(131, 0)].1);
        }
        let mut expected = 5 + usize::from(profile != 3);
        if power == 3 {
            let mut branches = vec![(132, u128::from(profile == 1)), (133, 0), (134, 0)];
            if profile == 1 {
                branches.push((133, 1));
                branches.push((134, 1));
            }
            expected += branches.len();
            for branch in branches {
                let (_, words) = &posts[&branch];
                assert_eq!(words.total_stake, posts[&(128, 0)].1.total_stake);
                assert_eq!(words.records, posts[&(128, 0)].1.records);
            }
        }
        assert_eq!(posts.len(), expected);
        let mut members = vec![(test_key(1), 1), (test_key(2), power)];
        members.sort();
        Self { profile, members, posts }
    }

    pub(super) fn install(&self, app: &Node, h: u64, bitmap: u128, hash: B256) {
        let (keys, words) = &self.posts[&(h, bitmap)];
        app.engine().set_staking_words(hash, app.params.staking, words);
        for (seed, word) in (1..=3).zip(keys) {
            let slot = key_to_seat_slot(test_key(seed).address());
            app.engine().set_storage(hash, app.params.staking, slot, U256::from(*word));
        }
    }

    pub(super) fn check(&self, state: &AppState, h: u64) {
        assert_eq!(state.last_height, h);
        let status = state.signers.after;
        assert_eq!(status.source, SignerSource::Candidate);
        assert_eq!(status.snapshot_height, Some(h));
        // All the branches retain the total of the last full snapshot.
        // At 132 the only captured post may have a nonzero bitmap.
        assert!((128..=134).contains(&h));
        assert_eq!(status.total_stake, Some(self.posts[&(128, 0)].1.total_stake));
        assert_eq!(state.next_validators, self.members);
    }
}

#[tokio::test]
#[ignore = "requires the contract post-states and stock CometBFT wire binary"]
async fn replay() {
    let raw: Vec<Raw> = serde_json::from_slice(&std::fs::read("rosters.json").unwrap()).unwrap();
    let fx = late_wire::fixture(126);
    let mut inputs = Vec::new();
    for profile in 1..=3 {
        inputs.push(vec![profile, 2, 2, 0]);
        for route in 2..=4 {
            for delivery in 0..=2 {
                inputs.push(vec![profile, 3, route, delivery]);
            }
        }
    }
    for input in schedules(inputs) {
        let [profile, power, route, delivery]: [u64; 4] = input.try_into().unwrap();
        let dir = tempfile::tempdir().unwrap();
        let roster = Arc::new(Roster::load(&raw, profile, power));
        late_wire::compare(
            &fx,
            dir.path(),
            power,
            route,
            late_wire::Tail::Together(delivery),
            Some(roster),
        )
        .await;
    }
}

#[tokio::test]
#[ignore = "requires the contract post-states and stock CometBFT wire binary"]
async fn ahead() {
    delayed(Delayed::Ahead).await
}

#[tokio::test]
#[ignore = "requires the contract post-states and stock CometBFT wire binary"]
async fn catch_up() {
    delayed(Delayed::CatchUp).await
}

#[tokio::test]
#[ignore = "requires the contract post-states and stock CometBFT wire binary"]
async fn limit() {
    delayed(Delayed::Limit).await
}

#[tokio::test]
#[ignore = "requires the contract post-states and stock CometBFT wire binary"]
async fn progress() {
    delayed(Delayed::Progress).await
}

enum Delayed {
    Ahead,
    CatchUp,
    Limit,
    Progress,
}

async fn delayed(run: Delayed) {
    let raw: Vec<Raw> = serde_json::from_slice(&std::fs::read("rosters.json").unwrap()).unwrap();
    let fx = late_wire::fixture(126);
    let mut inputs = Vec::new();
    for profile in 1..=3 {
        for route in 3..=4 {
            for choice in 1..=if matches!(run, Delayed::Ahead) { 2 } else { 4 } {
                if matches!(run, Delayed::Limit | Delayed::Progress) {
                    let count = if matches!(run, Delayed::Progress) { 10 } else { 2 };
                    for schedule in 1..=count {
                        inputs.push(vec![profile, route, choice, schedule]);
                    }
                } else {
                    inputs.push(vec![profile, route, choice]);
                }
            }
        }
    }
    for input in schedules(inputs) {
        let &[profile, route, ref options @ ..] = input.as_slice() else {
            panic!("invalid schedule")
        };
        let dir = tempfile::tempdir().unwrap();
        let roster = Arc::new(Roster::load(&raw, profile, 3));
        let tail = match (&run, options) {
            (Delayed::Ahead, &[n]) => late_wire::Tail::Ahead(n),
            (Delayed::CatchUp, &[path]) => late_wire::Tail::CatchUp(path),
            (Delayed::Limit, &[path, first]) => late_wire::Tail::Limit { path, first },
            (Delayed::Progress, &[path, schedule]) => late_wire::Tail::Progress { path, schedule },
            _ => panic!("invalid schedule"),
        };
        late_wire::compare(&fx, dir.path(), 3, route, tail, Some(roster)).await;
    }
}
