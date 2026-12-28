//! Stock CometBFT builds and applies blocks against one live ABCI app.
//! Mock only the L1 list and EL post-state. Rust never sends expected
//! validator updates or expected vote outcomes to the Go fixture.
use super::*;
use crate::{
    committee::SignerSource,
    config::SwitchConfig,
    envelope::EtnaEnvelope,
    key::ConsensusKey,
    server::{AbciHandler, serve_with},
    store::{AppState, FallbackReason},
    test_utils::{commit_info, fallback_list, serve_fallback_keys, test_key, test_options},
};
use alloy_primitives::Address;
use serde_json::json;
use std::{collections::BTreeMap, sync::Arc, time::Duration};
use tendermint::block::BlockIdFlag;
use tokio::{process::Command, time::timeout};

struct Rotation {
    app: Node,
    fx: Fixture,
    mode: u64,
    history: Option<Arc<snapshot::History>>,
    propose_128: bool,
    expected: Option<AppState>,
    replay: [u64; 2],
}

// A usable snapshot may have precisely the fallback members and powers.
// In that case the signer source changes without any validator update.
fn snapshot_members(mode: u64, h: u64) -> Option<Vec<(ConsensusKey, u64)>> {
    match (mode, h) {
        (_, 44) => Some(fallback::candidate_46()),
        (2, 47..) => Some(fallback::first_candidate()),
        (3, 46..) => Some(vec![(test_key(5), 1), (test_key(6), 4), (test_key(11), 7)]),
        (4, 46..) => Some(fallback_list(&[5, 6, 7]).validator_set()),
        _ => None,
    }
}

// The original client runs block 5 at label 44. The contract fixture
// runs block 127 at that same label. Never relabel a storage word.
impl Rotation {
    fn shift(&self) -> u64 {
        if self.history.is_some() { 122 } else { 0 }
    }

    fn interrupted_step(&self) -> u64 {
        if self.mode >= 19 { 54 } else { 45 }
    }

    // Derive the expected files from the committed anchor independently
    // of the client's pruning calculation.
    fn check_retained(app: &Node, committed: &AppState) {
        let first = committed.anchor.inbox.last_checkpoint_height;
        let expected: Vec<_> = (first..=committed.last_height).collect();
        assert_eq!(app.store.state_heights().unwrap(), expected);
    }

    // Trust is process-local. Even with a saved app result, the new
    // process must check the record against its own retained state.
    async fn match_record(app: &mut Node, height: u64, pin: u64) {
        read_record(app, false, height, pin).await.unwrap();
        assert!(app.trust.is_ready());
        let target = app.trust.target.as_ref().unwrap();
        let local = app.store.load_at(height).unwrap().unwrap();
        assert_eq!((target.height, target.l1_number), (height, pin));
        assert_eq!(target.l1_hash, app.l1().state().headers[&pin].hash());
        assert_eq!(target.hash, local.parent.hash);
        assert_eq!(target.comet_hash, Some(local.last_comet_hash));
    }

    async fn reopen(app: &mut Node, boundary: bool) {
        *app = restart::reopen_committed(app).await;
        if boundary {
            // Test defaults move on every block. Exercise the normal
            // off-interval selection policy after either kind of reopen.
            let defaults = AppOptions::default();
            app.opts.anchor_interval = defaults.anchor_interval;
            app.opts.anchor_hold = defaults.anchor_hold;
        }
    }

    // One new checkpoint restores exactly one slot. Neither L1 nor
    // the local trust worker can change the already committed anchor.
    async fn landing(&mut self, action: &str) -> u64 {
        let app = &mut self.app;
        let before = app.state().unwrap().clone();
        let (height, pin) = match before.last_height {
            136 => (125, 68),
            137 => (126, 69),
            h => panic!("unexpected landing after {h}"),
        };
        assert_eq!(before.anchor.inbox.last_checkpoint_height, height - 1);
        assert_ne!(next_height(app) % app.opts.anchor_interval, 0);
        assert_eq!(app.opts.anchor_hold, AppOptions::default().anchor_hold);
        assert!(Fixture::l1_timestamp(pin) - before.anchor.timestamp <= before.max_anchor_age);
        match action {
            "include" => {
                let facts = InboxStorage {
                    fallback_keys_hash: before.anchor.inbox.fallback_keys_hash,
                    min_total_stake: before.anchor.inbox.min_total_stake,
                    ..landed(app, &self.fx, height)
                };
                insert(app.l1(), &self.fx, pin, &facts, height - 1, None);
            }
            "finalize" => app.l1().set_finalized(pin),
            "match" => {
                Self::match_record(app, height, pin).await;
                // A proposal without the new witness still inherits the old checkpoint.
                let inherited = hand_envelope(app, None);
                assert!(pressure::check(app, &inherited, "back_pressure").await.is_none());
            }
            _ => unreachable!(),
        }
        // Test the same peer witness before and after L1 finality, without
        // a background trust poll or a vote between the two observations.
        let peer =
            if action == "match" { 0 } else { pressure::peer_proposal(app, &self.fx, pin).await };
        assert_eq!(app.state(), Some(&before));
        assert_eq!(app.store.load().unwrap(), Some(before));
        assert!(app.pending.is_none());
        peer
    }

    async fn control(&mut self, request: String) -> String {
        let shift = self.shift();
        let interrupted = self.interrupted_step();
        let app = &mut self.app;
        let checkpoint = if shift == 0 { 1 } else { 124 };
        if request == "reopen" {
            // Both cuts preserve the Comet response. Keep the first app
            // result for comparison only. The new app reads its own store.
            assert!(matches!(self.mode, 5 | 6 | 11..=26) && self.expected.is_none());
            let live = matches!(self.mode, 5 | 11..=14 | 19..=22);
            assert_eq!(app.pending.is_some(), live);
            let disk = app.store.load().unwrap().unwrap();
            let height = shift + interrupted - 39;
            assert_eq!(disk.last_height, height - u64::from(live));
            let first = app.pending.as_ref().unwrap_or(&disk);
            assert_eq!(first.last_height, height);
            if height == 137 {
                assert_eq!(first.anchor, self.fx.anchor_state(app.l1(), 68));
                assert_eq!(disk.anchor.inbox.last_checkpoint_height, if live { 124 } else { 125 });
                Self::check_retained(app, &disk);
            }
            assert_eq!(fallback::list_reads(app.l1()), 0);
            self.expected = Some(first.clone());
            Self::reopen(app, self.history.is_some()).await;
            assert_eq!(app.state(), Some(&disk));
            if height == 137 {
                // The latest landing already points at 125, even if the app
                // still has the anchor at 124 and must execute 137 again.
                Self::match_record(app, 125, 68).await;
            } else {
                Self::match_record(app, checkpoint, 66).await;
            }
            return request;
        }
        let [head, pin, cut] = committed(app);
        let h = head - shift;
        if shift != 0 && h >= 54 {
            let expected = if h == 54 { [103, 125 + 39] } else { [104, 126 + 39] };
            assert_eq!([pin, cut], expected);
        } else {
            assert_eq!([pin, cut], [101, checkpoint + 39]);
        }
        let keys = fallback_list(&[5, 6, 7]);
        assert_eq!(app.state().unwrap().anchor.inbox.fallback_keys_hash, keys.hash());
        match request.as_str() {
            "include" | "finalize" | "match" => return self.landing(&request).await.to_string(),
            "supply" => {
                assert_eq!(h, 43);
                assert_eq!(app.halt.as_deref(), Some("fallback_keys_unavailable"));
                assert!(fallback::list_reads(app.l1()) > 0);
                serve_fallback_keys(app.l1(), app.params.inbox, &keys);
            }
            "restart" => {
                assert_eq!(h, 44);
                fallback::withdraw(app, &keys);
                let saved = app.store.load().unwrap().unwrap();
                Self::reopen(app, self.history.is_some()).await;
                assert_eq!(app.state(), Some(&saved));
                assert!(app.prefetched_fallback_keys(keys.hash()).is_none());
                Self::match_record(app, checkpoint, 66).await;
            }
            "cold" => {
                assert_eq!(h, 44);
                return json!(hand_envelope(app, None).encode().as_ref()).to_string();
            }
            "calls" => {
                assert_eq!(h, interrupted);
                let expected = self.expected.take().unwrap();
                assert_eq!(app.state(), Some(&expected));
                assert_eq!(self.replay[0], self.replay[1]);
                return self.replay[0].to_string();
            }
            "observation" => {
                let state = app.state().unwrap();
                assert_eq!(state.fallback_keys.get(&keys.hash()), Some(&keys));
                assert!(app.store.fatal_evidence().unwrap().is_none());
                if h > 44 {
                    assert_eq!(fallback::list_reads(app.l1()), 0);
                }
                let source = match state.signers.after.source {
                    SignerSource::Candidate => 2,
                    SignerSource::Fallback => 1,
                };
                let mut obs = json!({
                    "source": source,
                    "start": state.genesis.genesis_height,
                    "checkpoint": state.anchor.inbox.last_checkpoint_height,
                    "pin": state.anchor.number,
                    "limit": app.params.unsettled_limit,
                });
                if self.history.is_some() {
                    // Commit raises the retention floor only after persisting
                    // the new anchor. A trust refresh alone cannot prune it.
                    Self::check_retained(app, state);
                    let (included, finalized) = {
                        let l1 = app.l1().state();
                        (*l1.states.last_key_value().unwrap().0, l1.finalized)
                    };
                    let height = |n| self.fx.anchor_state(app.l1(), n).inbox.last_checkpoint_height;
                    assert!(app.trust.is_ready());
                    obs["included"] = json!(height(included));
                    obs["final"] = json!(height(finalized));
                    obs["matched"] = json!(app.trust.target.as_ref().unwrap().height);
                }
                return obs.to_string();
            }
            _ => panic!("unexpected rotation control {request}"),
        }
        request
    }

    async fn apply(&mut self, req: request::FinalizeBlock) -> Result<Response, AbciError> {
        let shift = self.shift();
        let interrupted = self.interrupted_step();
        let app = &mut self.app;
        let parent = app.store.load().unwrap().unwrap();
        let h = req.height.value() + 39 - shift;
        assert_eq!(req.height.value(), parent.last_height + 1);
        // The first local execution has a verdict. A fresh process must
        // execute the stored decision without relying on that verdict.
        let cached = self.expected.is_none() && (h != 45 || self.propose_128);
        assert_eq!(app.verdicts.get(&req.hash).is_some(), cached);
        let [tx] = req.txs.as_slice() else { panic!("expected one envelope") };
        let env = EtnaEnvelope::decode(tx).unwrap();
        let pin = match req.height.value() {
            137 => Some(68),
            138 => Some(69),
            _ => None,
        };
        if let Some(number) = pin {
            assert_eq!(env.anchor, Some(self.fx.anchor_witness(app.l1(), number)));
        } else {
            assert!(env.anchor.is_none());
        }
        let head = env.block.header.hash_slow();
        let id = B256::from_slice(req.hash.as_bytes());
        assert_eq!(env.block.header.number, req.height.value());
        let members = if let Some(history) = &self.history {
            let words = &history[&req.height.value()].words;
            assert_eq!(parent.anchor.inbox.min_total_stake, U256::from(snapshot::MINIMUM));
            if self.expected.is_none() {
                app.engine().set_staking_words(head, app.params.staking, words);
            }
            // Independent of the Rust committee decision and of the Go roster.
            match (7 + (self.mode - 7) % 4, req.height.value()) {
                (_, 127) => Some(fallback::first_candidate()),
                (8, 129..) | (9, 130..) | (10, 129 | 131..) => Some(fallback::candidate_46()),
                _ => None,
            }
        } else {
            let members = snapshot_members(self.mode, h);
            if self.expected.is_none() {
                let stake = signers::MIN_STAKE - u64::from(members.is_none());
                let words = signers::snapshot(
                    req.height.value(),
                    stake,
                    members.as_deref().unwrap_or(&parent.next_validators),
                );
                app.engine().set_staking_words(head, app.params.staking, &words);
            }
            members
        };
        if self.expected.is_some() {
            assert_eq!(h, interrupted);
            self.replay[0] += 1;
        }
        let out = app.handle(Request::FinalizeBlock(req)).await?;
        let Response::FinalizeBlock(ref response) = out else { panic!("expected FinalizeBlock") };
        let pending = app.pending.as_ref().unwrap();
        assert_eq!(app.store.load().unwrap().as_ref(), Some(&parent));
        if self.history.is_some() {
            // FinalizeBlock has returned but the new floor is still pending.
            Self::check_retained(app, &parent);
        }
        if let Some(number) = pin {
            assert_eq!(pending.anchor, self.fx.anchor_state(app.l1(), number));
        } else {
            assert_eq!(pending.anchor, parent.anchor);
        }
        assert_eq!(pending.parent.hash, head);
        assert_eq!(pending.last_comet_hash, id);
        assert_eq!(pending.signers.next, Some(parent.signers.after));
        assert_eq!(pending.signers.after.source == SignerSource::Candidate, members.is_some());
        if let Some(history) = &self.history {
            // At 128 all paths choose fallback. Zeroed words would select it
            // too, so check the inputs and the reason saved by FinalizeBlock.
            let words = &history[&pending.last_height].words;
            let status = pending.signers.after;
            let reason = if words.snapshot_height != U256::from(pending.last_height) {
                Some(FallbackReason::StaleSnapshot)
            } else if words.total_stake < U256::from(snapshot::MINIMUM) {
                Some(FallbackReason::BelowMinTotalStake)
            } else {
                None
            };
            assert_eq!(status.total_stake, Some(words.total_stake));
            assert_eq!(status.min_total_stake, Some(U256::from(snapshot::MINIMUM)));
            assert_eq!(status.fallback_reason, reason);
            assert_eq!(status.snapshot_height, members.is_some().then_some(pending.last_height));
        }
        // Check the exact key and power delta before encoding. Go independently
        // checks decoded state, block hashes and votes against its own fixtures.
        let mut after = members.unwrap_or_else(|| snapshot::expected_fallback(&[5, 6, 7]));
        after.sort();
        assert_eq!(pending.next_validators, after);
        let delta = super::super::finalize::updates_of(response);
        snapshot::check_updates(&parent.next_validators, &after, &delta);
        Ok(out)
    }
}

impl AbciHandler for Rotation {
    async fn handle_request(&mut self, req: Request) -> Result<Response, AbciError> {
        match req {
            Request::Echo(e) => {
                Ok(Response::Echo(response::Echo { message: self.control(e.message).await }))
            }
            Request::PrepareProposal(ref proposal)
                if self.history.is_some() &&
                    proposal.height.value() >= 137 &&
                    self.app.l1().state().finalized ==
                        self.app.state().unwrap().anchor.number =>
            {
                let app = &mut self.app;
                let inherited = hand_envelope(app, None);
                assert!(pressure::check(app, &inherited, "back_pressure").await.is_none());
                app.clear_halt();
                let calls = app.engine().calls().len();
                let out = app.handle(req).await?;
                assert!(matches!(&out, Response::PrepareProposal(r) if r.txs.is_empty()));
                assert_eq!(app.halt.as_deref(), Some("back_pressure"));
                assert_eq!(app.engine().calls().len(), calls);
                Ok(out)
            }
            Request::FinalizeBlock(req) => self.apply(req).await,
            Request::Commit => {
                let pending = self.app.pending.clone().unwrap();
                if let Some(expected) = &self.expected {
                    assert_eq!(&pending, expected);
                    self.replay[1] += 1;
                }
                let result = self.app.handle(Request::Commit).await?;
                assert_eq!(self.app.store.load().unwrap(), Some(pending));
                Ok(result)
            }
            _ => self.app.handle(req).await,
        }
    }
}

async fn stake_landing(app: &mut Node, fx: &Fixture, h: u64, pin: u64, previous: u64, min: U256) {
    let facts = InboxStorage { min_total_stake: min, ..landed(app, fx, h) };
    insert(app.l1(), fx, pin, &facts, previous, None);
    app.l1().set_finalized(pin);
    Rotation::match_record(app, h, pin).await;
}

// Drive StakeSwitch from genesis. Only the timing of the second trust poll
// changes. Comet's decision is represented by a fixed FinalizeBlock request.
async fn stake_switch(
    mode: u64,
    order: u64,
) -> Vec<(request::FinalizeBlock, response::FinalizeBlock)> {
    let equal = U256::from(8);
    let (first, second) = match mode {
        27 => (U256::MAX, equal),
        28 => (equal, U256::MAX),
        _ => panic!("unexpected stake mode {mode}"),
    };
    let mut rows = Vec::new();
    let fx = Fixture::genesis(4);
    let dir = tempfile::tempdir().unwrap();
    let mut app = initialized(&fx, dir.path()).await;
    let fallback = snapshot::expected_fallback(&[1, 2, 3, 4]);
    let mut candidate: Vec<_> = (3..=6).map(|i| (test_key(i), 2)).collect();
    candidate.sort();
    let mut previous = 0;
    for (i, h) in (12..=120).step_by(12).chain([123, 124]).enumerate() {
        while next_height(&app) <= h {
            step(&mut app).await;
        }
        stake_landing(&mut app, &fx, h, 65 + i as u64, previous, U256::from(7)).await;
        previous = h;
    }
    let mut decisions = Vec::new();
    for h in 125..=138 {
        if h == 137 {
            stake_landing(&mut app, &fx, 125, 77, 124, first).await;
        }
        let env = propose(&mut app).await;
        if h >= 128 {
            let words = signers::snapshot(h, 8, &candidate);
            app.engine().set_staking_words(env.block.header.hash_slow(), fx.params.staking, &words);
        }
        let mut req = process_req(&app, h, bft_time(&app), vec![env.encode()]);
        // The full store at 128 first changes the signers of 130.
        let last = if h <= 130 { &fallback } else { &candidate };
        req.proposed_last_commit = Some(commit_info(last, &[BlockIdFlag::Commit; 4]));
        assert_eq!(process(&mut app, req.clone()).await, response::ProcessProposal::Accept);
        let decided = finalize_req(&req);
        if h == 137 && order == 1 {
            stake_landing(&mut app, &fx, 126, 78, 125, second).await;
        }
        let old = app.state().unwrap().next_validators.clone();
        let result = finalize(&mut app, decided.clone()).await.unwrap();
        commit(&mut app).await.unwrap();
        if h >= 137 {
            let min = if h == 137 { first } else { second };
            let state = app.state().unwrap();
            assert!(app.trust.is_ready());
            let matched = app.trust.target.as_ref().unwrap().height;
            let threshold = state.signers.after.min_total_stake.unwrap();
            assert_eq!(threshold, min);
            let expected = if min == U256::MAX { &fallback } else { &candidate };
            assert_eq!(&state.next_validators, expected);
            snapshot::check_updates(&old, expected, &super::super::finalize::updates_of(&result));
            let queued = match state.signers.after.source {
                SignerSource::Fallback => 6,
                SignerSource::Candidate => 7,
            };
            rows.push([
                mode,
                if h == 137 { order } else { 3 },
                state.last_height,
                matched,
                state.anchor.inbox.last_checkpoint_height,
                if threshold == U256::MAX { 9 } else { threshold.to::<u64>() },
                queued,
                result.validator_updates.len() as u64,
            ]);
            decisions.push((decided, result));
        }
        if h == 137 && order == 2 {
            stake_landing(&mut app, &fx, 126, 78, 125, second).await;
        }
    }
    println!("ETNA {}", serde_json::to_string(&rows).unwrap());
    decisions
}

#[tokio::test]
async fn later_stake_pin() {
    let cases = vec![vec![27, 1, 3], vec![27, 2, 3], vec![28, 1, 3], vec![28, 2, 3]];
    let mut runs = BTreeMap::new();
    for case in schedules(cases) {
        let [mode, order @ (1 | 2), 3] = case[..] else {
            panic!("unexpected stake schedule {case:?}");
        };
        assert!(runs.insert((mode, order), stake_switch(mode, order).await).is_none());
    }
    for mode in [27, 28] {
        assert_eq!(runs[&(mode, 1)], runs[&(mode, 2)]);
    }
}

#[tokio::test]
#[ignore = "requires the stock CometBFT test built by rotation.py"]
async fn replay() {
    let mut cases: Vec<_> = (1..=4).map(|mode| vec![mode, 44, 45, 46, 47, 48, 49]).collect();
    cases.extend((5..=6).map(|mode| vec![mode, 44, 50, 45, 46, 47, 48, 49]));
    for case in schedules(cases) {
        run(&case, None, false).await;
    }
}

#[tokio::test]
#[ignore = "requires the stock CometBFT test and contract observations staged by snapshot.py"]
async fn boundary() {
    replay_boundary(false).await;
}

#[tokio::test]
#[ignore = "requires the stock CometBFT test and contract observations staged by snapshot.py"]
async fn proposed() {
    replay_boundary(true).await;
}

async fn replay_boundary(propose_128: bool) {
    let histories: BTreeMap<_, _> =
        snapshot::inputs().into_iter().map(|(mode, history)| (mode, Arc::new(history))).collect();
    let cases = (7..=26)
        .map(|mode| {
            let mut steps = vec![mode, 44, 45, 46, 47, 48, 49, 50, 51, 52, 53, 56, 57, 58];
            if (11..=18).contains(&mode) {
                steps.insert(2, 59);
            } else if mode >= 19 {
                steps.push(59);
            }
            steps.extend([54, 60, 61, 62, 55]);
            steps
        })
        .collect();
    // Compare the complete persisted suffix with its uninterrupted run,
    // including the EL and Comet hashes omitted by the symbolic projection.
    let mut uninterrupted = BTreeMap::new();
    for case in schedules(cases) {
        let mode = 7 + (case[0] - 7) % 4;
        let states = run(&case, Some(histories[&mode].clone()), propose_128).await;
        if mode == case[0] {
            assert!(uninterrupted.insert(mode, states).is_none());
        } else {
            assert_eq!(states, uninterrupted[&mode], "different persisted states for {case:?}");
        }
    }
}

// Start at S=123. Block 124 uses the generation key and is landed at L1 65.
// Blocks 125 and 126 queue the original candidates for 127 and 128. Deliver
// the new anchor cold so a cached fallback list cannot mask the later lookup.
async fn prefix(fx: &Fixture, dir: &std::path::Path, history: &snapshot::History) -> Node {
    let store = Store::new(dir.to_path_buf());
    let mut app = App::new(fx.l1(), fx.engine(), fx.params.clone(), store, test_options()).unwrap();
    init_chain(&mut app, fx.request.clone()).await.unwrap();
    app.l1().state().calls.clear();
    let fork = fx.params.switch.as_ref().unwrap().fork_timestamp;
    app.l1().state().etna_fork_time = Some((fx.params.inbox, fork));
    step(&mut app).await;
    let checkpoint = landed(&app, fx, 124);
    insert(app.l1(), fx, 65, &checkpoint, 123, None);
    app.l1().set_finalized(65);
    read_record(&mut app, false, 124, 65).await.unwrap();
    assert!(app.trust.is_ready(), "{:?}", app.trust.reason);
    let keys = fallback_list(&[5, 6, 7]);
    let facts = InboxStorage {
        fallback_keys_hash: keys.hash(),
        min_total_stake: U256::from(snapshot::MINIMUM),
        ..checkpoint
    };
    insert(app.l1(), fx, 66, &facts, 123, None);
    let env = hand_envelope(&app, Some(fx.anchor_witness(app.l1(), 66)));
    let (verdict, req) = judge(&mut app, &env).await;
    assert_eq!(verdict, response::ProcessProposal::Reject);
    assert_eq!(app.halt.as_deref(), Some("anchor_not_final"));
    app.l1().set_finalized(66);
    app.engine().set_staking_words(
        env.block.header.hash_slow(),
        fx.params.staking,
        &history[&125].words,
    );
    decide(&mut app, &req).await;
    assert_eq!(app.state().unwrap().next_validators, fallback::first_candidate());

    let env = hand_envelope(&app, None);
    let mut req = process_req(&app, 126, bft_time(&app), vec![env.encode()]);
    req.proposed_last_commit =
        Some(commit_info(&fx.fallback_keys.validator_set(), &[BlockIdFlag::Commit]));
    app.engine().set_staking_words(
        env.block.header.hash_slow(),
        fx.params.staking,
        &history[&126].words,
    );
    decide(&mut app, &req).await;
    assert!(app.prefetched_fallback_keys(keys.hash()).is_none());
    app
}

async fn run(
    case: &[u64],
    history: Option<Arc<snapshot::History>>,
    propose_128: bool,
) -> Vec<AppState> {
    let (&mode, steps) = case.split_first().unwrap();
    let dir = tempfile::tempdir().unwrap();
    let (fx, app) = if let Some(raw) = &history {
        let mut fx = Fixture::build(GenesisSpec { genesis_height: 123, ..GenesisSpec::new(1) });
        fx.params.switch = Some(SwitchConfig {
            unzen_inbox: Address::with_last_byte(1),
            fork_timestamp: fx.el_chain.last().unwrap().timestamp + 1,
            signal_service_implementation: Address::with_last_byte(2),
            staking_implementation: Address::with_last_byte(3),
        });
        let app = prefix(&fx, dir.path(), raw).await;
        assert_eq!(app.state().unwrap().last_height, 126);
        (fx, app)
    } else {
        let fx = Fixture::genesis(1);
        let mut app = trusted_prefix(&fx, dir.path()).await;
        fallback::replay(&mut app, &fx, 17, &[16, 18, 19, 20]).await;
        assert_eq!(app.state().unwrap().last_height, 4);
        (fx, app)
    };
    assert_eq!(fx.params.unsettled_limit, 12);
    let state = app.state().unwrap();
    assert_eq!(state.next_validators, fallback::first_candidate());
    let socket = dir.path().join("app.sock");
    let address = format!("unix://{}", socket.display());
    let input = dir.path().join("case.json");
    let fixture = json!({
        "mode": mode, "steps": steps, "chain": fx.request.chain_id.to_string(),
        "socket": address, "time": bft_time(&app), "propose128": propose_128,
        "parentHash": state.parent.hash.as_slice(), "parentID": state.last_comet_hash.as_slice(),
    });
    std::fs::write(&input, fixture.to_string()).unwrap();
    let run = async {
        while !socket.exists() {
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
        Command::new("./etna-restart.test")
            .args(["-test.run=^TestEtnaRotation$", "-test.v", "-test.timeout=25s"])
            .env("ETNA_ROTATION_INPUT", input)
            .kill_on_drop(true)
            .output()
            .await
            .unwrap()
    };
    let handler = Rotation { app, fx, mode, history, propose_128, expected: None, replay: [0, 0] };
    let output = tokio::select! {
        stopped = serve_with(handler, &address, |msg: &str| panic!("{msg}")) =>
            panic!("ABCI stopped for {case:?}: {stopped:?}"),
        result = timeout(Duration::from_secs(30), run) => result.expect("rotation timeout"),
    };
    let stdout = String::from_utf8(output.stdout).unwrap();
    assert!(
        output.status.success() && stdout.contains("--- PASS: TestEtnaRotation "),
        "rotation failed for {case:?}: {stdout} {}",
        String::from_utf8_lossy(&output.stderr),
    );
    print!("{stdout}");
    if mode < 7 {
        return Vec::new();
    }
    let store = Store::new(dir.path().to_path_buf());
    let states: Vec<_> = (126..=138).map(|h| store.load_at(h).unwrap().unwrap()).collect();
    let hashes: Vec<_> = stdout.lines().filter(|line| line.starts_with("APPHASH ")).collect();
    let expected: Vec<_> = states
        .iter()
        .filter(|s| s.last_height >= 137)
        .map(|s| format!("APPHASH {} {:x}", s.last_height, s.parent.hash))
        .collect();
    assert_eq!(hashes, expected);
    states
}
