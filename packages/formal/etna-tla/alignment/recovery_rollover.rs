//! Continue all three recovered stores through the first G1 consensus heights.
use super::*;
use crate::{
    AppState,
    app::start::GENESIS_FILE,
    committee::SignerSource,
    envelope::EtnaEnvelope,
    key::ConsensusKey,
    rules,
    server::{AbciHandler, serve_with},
    store::FallbackReason,
    test_utils::{init_chain_request, test_key},
};
use alloy_primitives::Address;
use etna_core::staking::{StakingWords, snapshot_slots};
use std::{
    fs,
    sync::{Arc, Mutex},
    time::Duration,
};
use tendermint::{abci::types::BlockSignatureInfo, block::BlockIdFlag};
use tokio::{process::Command, task::JoinSet, time::timeout};

#[path = "recovery_finality.rs"]
mod finality;
#[path = "recovery_store.rs"]
mod persistence;

pub(super) enum Tail {
    Plain,
    Finality([u64; 2]),
    Store([u64; 4]),
}

const CHECKPOINT: u64 = 126;
const FIRST: u64 = 127;
const EPOCH_BOUNDARY: u64 = 128;
const LIMIT: u64 = 130;
const LAST: u64 = 131;
const SUCCESSOR: u64 = LAST + 1;
const UNIT: u64 = 1_000_000_000;
pub(super) const MINIMUM: u64 = 3 * UNIT + 2;

// The Go genesis state starts from the published document, so it
// requires an InitChain response without any overrides.
pub(super) fn check_init(reply: &response::InitChain, parent: B256) {
    assert_eq!(reply.app_hash.as_bytes(), parent.as_slice());
    assert!(reply.consensus_params.is_none());
    assert!(reply.validators.is_empty());
}

// Independent of Forge and of the client's candidate decoder. The
// generation change at 127 and epoch boundary at 128 are both full stores.
fn seats(mode: u64, h: u64) -> Vec<(ConsensusKey, u64)> {
    let first = match (mode, h) {
        (0, _) | (3, FIRST) => return vec![],
        (1 | 3, _) | (4, EPOCH_BOUNDARY..) => 2,
        (2, _) | (4, FIRST) => 1,
        _ => panic!("unexpected mode {mode} at {h}"),
    };
    let mut members = vec![(test_key(first), 1), (test_key(3), 2)];
    members.sort();
    members
}

fn check_sample(h: u64, sample: &snapshot::Sample, members: &[(ConsensusKey, u64)]) {
    assert_eq!(sample.success, 1);
    assert_eq!(sample.full, h.min(EPOCH_BOUNDARY));
    let words = &sample.words;
    assert_eq!(words.snapshot_height, U256::from(h));
    let total: u64 = members.iter().map(|(_, power)| power * UNIT + 1).sum();
    assert_eq!(words.total_stake, U256::from(total));
    assert_eq!(total, if members.is_empty() { 0 } else { MINIMUM });
    check_records(words, members);
}

// Check both words of every occupied seat, including the packed power.
// Seats can be sparse. Their physical order does not set voting order.
pub(super) fn check_records(words: &StakingWords, members: &[(ConsensusKey, u64)]) {
    let mut expected: Vec<_> = members
        .iter()
        .map(|&(key, power)| {
            [
                U256::from_be_bytes(key.x().0),
                U256::from(key.prefix()) | (U256::from(power) << 8usize),
            ]
        })
        .collect();
    let mut occupied: Vec<_> =
        words.records.iter().copied().filter(|pair| *pair != [U256::ZERO; 2]).collect();
    expected.sort();
    occupied.sort();
    assert_eq!(occupied, expected);
}

pub(super) fn code(state: &AppState) -> u64 {
    let keys = [test_key(1), test_key(2), test_key(3)];
    state
        .next_validators
        .iter()
        .map(|(key, power)| {
            assert!((1..=2).contains(power));
            let i = keys.iter().position(|k| k == key).unwrap();
            power << (2 * i)
        })
        .sum()
}

fn check_target(app: &Node, pin: u64, height: u64) {
    assert!(app.trust.is_ready(), "{:?}", app.trust.reason);
    let target = app.trust.target.as_ref().unwrap();
    let state = app.state().unwrap();
    let (el, comet) = if matches!(height, FIRST | EPOCH_BOUNDARY) {
        let landed = app.store.load_at(height).unwrap().unwrap();
        assert_eq!((landed.generation, landed.last_height), (1, height));
        (landed.parent.hash, landed.last_comet_hash)
    } else {
        assert_eq!(height, CHECKPOINT);
        let recovery = state.recovery.as_ref().unwrap();
        (recovery.el_hash, recovery.comet_hash)
    };
    assert_eq!((target.generation, target.height, target.l1_number), (1, height, pin));
    assert_eq!(target.l1_hash, app.l1().state().headers[&pin].hash());
    assert_eq!((target.hash, target.comet_hash), (el, Some(comet)));
}

fn trusted(app: &Node) {
    let height = if app.state().unwrap().last_height == LAST {
        // After pruning, trust comes from the first G1 landing. The
        // original genesis is still published even without state 126.
        assert!(app.store.load_at(CHECKPOINT).unwrap().is_none());
        FIRST
    } else {
        CHECKPOINT
    };
    let pin = app.l1().state().finalized;
    check_target(app, pin, height);
}

// Recreate the app, own-L1 wrapper and mock EL from durable data. As in
// Comet's handshake, a start without a G1 commit reports zero and takes
// InitChain again. A later restart reports the actual persisted height.
async fn reopen(app: &mut Node, cut: u64) {
    let disk = app.store.load().unwrap().unwrap();
    let genesis = generation::published(app);
    assert_eq!(app.state(), Some(&disk));
    assert_eq!(disk.last_height, cut);
    assert!(app.pending.is_none());
    let l1 = MockL1::default();
    *l1.state() = std::mem::take(&mut *app.l1().state());
    *app = generation::boot(l1, app.engine().reopen(), app.params.clone(), app.store.clone()).await;
    assert_eq!(app.state(), Some(&disk));
    assert_eq!(generation::published(app), genesis);
    assert!(app.pending.is_none() && app.verdicts.0.is_empty());
    let status = info(app).await.unwrap();
    if cut == CHECKPOINT {
        assert_eq!(status.last_block_height.value(), 0);
        assert!(status.last_block_app_hash.as_bytes().is_empty());
        let reply = init_chain(app, init_chain_request(&genesis)).await.unwrap();
        check_init(&reply, disk.parent.hash);
    } else {
        assert_eq!(status.last_block_height.value(), cut);
        assert_eq!(status.last_block_app_hash.as_bytes(), disk.parent.hash.as_slice());
    }
    let pin = app.l1().state().finalized;
    let height = if cut == LAST { FIRST } else { CHECKPOINT };
    read_record(app, false, height, pin).await.unwrap();
    trusted(app);
}

// Rebuild the parent Inbox from its actual words before applying the
// landing. Preserving its root checks that this projection includes all
// prior records, including G0's two landings and G1's activation at 69.
fn landing_image(
    l1: &MockL1,
    address: Address,
    pin: u64,
    landed: &AppState,
) -> crate::test_utils::TestState {
    let height = landed.last_height;
    assert!(matches!(height, FIRST | EPOCH_BOUNDARY));
    let mut slots = inbox::anchor_slots();
    slots.push(inbox::slot(inbox::CONFIG_HASH));
    for generation in [0, 1] {
        slots.extend(inbox::generation_slots(generation));
    }
    for height in [123, 124, CHECKPOINT] {
        slots.extend(inbox::landing_record_slots(height));
    }
    if height == EPOCH_BOUNDARY {
        slots.extend(inbox::landing_record_slots(FIRST));
    }
    let l1 = l1.state();
    assert!(l1.finalized <= pin);
    let parent = l1.headers[&pin].clone();
    let proof = l1.states[&pin].witness(address, &slots);
    drop(l1);
    let mut words: Vec<_> = proof.storage.into_iter().map(|w| (w.slot, w.value)).collect();
    assert_eq!(inbox_words_state(address, words.clone()).state_root(), parent.state_root());
    let [link, el, comet] = inbox::landing_record_slots(height);
    words.extend([
        (inbox::slot(inbox::LAST_CHECKPOINT_HEIGHT), U256::from(height)),
        (inbox::slot(inbox::LAST_CHECKPOINT_HASH), landed.parent.hash.into()),
        (link, (U256::from(1) << 48usize) | U256::from(height - 1)),
        (el, landed.parent.hash.into()),
        (comet, landed.last_comet_hash.into()),
    ]);
    inbox_words_state(address, words)
}

fn include(l1: &MockL1, address: Address, pin: u64, landed: &AppState, replace: bool) {
    assert_eq!(l1.state().headers.contains_key(&(pin + 1)), replace);
    let mut header = l1_header(pin + 1, Fixture::l1_timestamp(pin + 1));
    header.parent_hash = l1.state().headers[&pin].hash();
    l1.insert_block(header, landing_image(l1, address, pin, landed));
}

// At depth four the next block needs a newer checkpoint. Inclusion
// leaves the old target eligible. Finality lets the worker authenticate
// both hashes. Neither observation can move the app's durable floor.
async fn landing(app: &mut Node, pin: u64, finalized: bool) {
    let before = app.store.load().unwrap().unwrap();
    assert_eq!((before.last_height, before.anchor.number), (LIMIT, pin));
    assert_eq!(before.anchor.inbox.last_checkpoint_height, CHECKPOINT);
    assert_eq!(app.l1().state().finalized, pin);
    let first = app.store.load_at(FIRST).unwrap().unwrap();
    assert_eq!((first.generation, first.last_height), (1, FIRST));
    if finalized {
        app.l1().set_finalized(pin + 1);
        read_record(app, false, FIRST, pin + 1).await.unwrap();
        check_target(app, pin + 1, FIRST);
    } else {
        include(app.l1(), app.params.inbox, pin, &first, false);
        assert!(matches!(app.own_anchor(pin + 1).await, Err(AbciError::L1Pending(_))));
        app.l1().state().calls.clear();
        app.refresh_trust().await.unwrap();
        assert_eq!(app.l1().calls().first(), Some(&L1Call::Finalized));
        trusted(app);
    }
    assert!(app.pending.is_none() && app.verdicts.0.is_empty());
    assert_eq!(app.state(), Some(&before));
    assert_eq!(app.store.load().unwrap().as_ref(), Some(&before));
    assert_eq!(app.store.state_heights().unwrap(), (CHECKPOINT..=LIMIT).collect::<Vec<_>>());
}

// The RPC engine requires a canonical block for storage reads. Preloading
// mock words must not let a read at the new hash precede forkchoice.
pub(super) fn check_reads(app: &Node, start: usize, el: B256, records: bool) {
    let calls = app.engine().calls();
    let mut installed = false;
    let mut reads = Vec::new();
    for call in &calls[start..] {
        match call {
            EngineCall::Forkchoice { head, .. } => {
                assert!(!installed);
                assert_eq!(*head, el);
                installed = true;
            }
            EngineCall::StorageAt { address, hash, slots } => {
                assert!(installed, "staking read before forkchoice");
                assert_eq!((*address, *hash), (app.params.staking, el));
                reads.push(slots.as_slice());
            }
            _ => {}
        }
    }
    let slots = snapshot_slots();
    let wanted = [&slots[..2], &slots[2..]];
    assert_eq!(reads, &wanted[..if records { 2 } else { 1 }]);
}

async fn apply(
    app: &mut Node,
    mode: u64,
    history: &snapshot::History,
    req: request::FinalizeBlock,
    observer: Option<&finality::Observer>,
    replay: Option<&persistence::Trial>,
) -> Result<Response, AbciError> {
    let parent = app.state().unwrap().clone();
    let h = req.height.value();
    assert_eq!(h, parent.last_height + 1);
    let votes = &req.decided_last_commit.votes;
    if h == FIRST {
        assert!(votes.is_empty());
    } else {
        // H-3 decided the signers of H-1. G1 runs its first two
        // heights from the same recovery key list.
        let prior = app.store.load_at((h - 3).max(CHECKPOINT)).unwrap().unwrap();
        assert_eq!(votes.len(), prior.next_validators.len());
        for (key, power) in prior.next_validators {
            let vote =
                votes.iter().find(|v| v.validator.address == key.address().into_array()).unwrap();
            assert_eq!(vote.validator.power.value(), power);
            assert_eq!(vote.sig_info, BlockSignatureInfo::Flag(BlockIdFlag::Commit));
        }
    }
    let [tx] = req.txs.as_slice() else { panic!("expected one G1 envelope") };
    let env = EtnaEnvelope::decode(tx).unwrap();
    let header = &env.block.header;
    let el = header.hash_slow();
    let id = B256::from_slice(req.hash.as_bytes());
    assert_eq!((header.number, header.parent_hash), (h, parent.parent.hash));
    let extra = rules::decode_extra_data(&header.extra_data).unwrap();
    assert_eq!((extra.generation, extra.miss_bitmap), (1, 0));
    let anchor = app.verdicts.get(&req.hash).map(|accepted| {
        assert_eq!(accepted.block.header, *header);
        accepted.anchor.clone()
    });
    let members = seats(mode, h);
    let sample = &history[&h];
    check_sample(h, sample, &members);
    let words = &sample.words;
    app.engine().set_staking_words(el, app.params.staking, words);
    let start = app.engine().state().calls.len();
    let out = if let Some(run) = replay {
        run.replay(app, req, &parent).await?
    } else if anchor.is_some() {
        app.handle(Request::FinalizeBlock(req)).await?
    } else {
        assert_eq!(h, LAST);
        observer.expect("missing live verdict").retry(app, req, &parent).await?
    };
    let Response::FinalizeBlock(ref result) = out else { unreachable!() };
    let pending = app.pending.as_ref().unwrap();
    assert_eq!(result.app_hash.as_bytes(), el.as_slice());
    assert_eq!(result.tx_results.len(), 1);
    assert_eq!(result.tx_results[0].code, Code::Ok);
    assert_eq!((pending.generation, pending.last_height), (1, h));
    assert_eq!((pending.last_comet_hash, pending.parent.hash), (id, el));
    assert_eq!(pending.recovery, parent.recovery);
    if let Some(ref anchor) = anchor {
        assert_eq!(&pending.anchor, anchor);
    }
    assert_eq!(pending.signers.next, Some(parent.signers.after));
    let status = pending.signers.after;
    assert_eq!(status.total_stake, Some(words.total_stake));
    assert_eq!(status.min_total_stake, Some(U256::from(MINIMUM)));
    let expected = if members.is_empty() {
        assert_eq!(status.source, SignerSource::Fallback);
        assert_eq!(status.fallback_reason, Some(FallbackReason::BelowMinTotalStake));
        assert_eq!(status.fallback_keys_hash, Some(pending.anchor.inbox.fallback_keys_hash));
        assert_eq!(status.snapshot_height, None);
        snapshot::expected_fallback(&[1, 2, 3])
    } else {
        assert_eq!(status.source, SignerSource::Candidate);
        assert_eq!(status.snapshot_height, Some(h));
        assert_eq!(status.fallback_reason, None);
        members
    };
    assert_eq!(pending.next_validators, expected);
    snapshot::check_updates(&parent.next_validators, &expected, &finalize::updates_of(result));
    let checkpoint = if h >= LAST {
        let height = h - (LIMIT - CHECKPOINT);
        let child = env.anchor.as_ref().expect("expected a new anchor at the limit");
        assert_eq!(child.l1_header, app.l1().state().headers[&pending.anchor.number]);
        assert_eq!(pending.anchor.hash, child.l1_header.hash());
        assert_eq!(pending.anchor.inbox.last_checkpoint_height, height);
        if h == LAST {
            assert_eq!(
                app.store.state_heights().unwrap(),
                (CHECKPOINT..=LIMIT).collect::<Vec<_>>()
            );
        }
        app.store.load_at(height).unwrap().unwrap().parent.hash
    } else {
        pending.recovery.as_ref().unwrap().el_hash
    };
    assert_eq!(pending.anchor.inbox.last_checkpoint_hash, checkpoint);
    let mut writes = Vec::new();
    if anchor.is_none() {
        writes.push(EngineCall::NewPayload(el));
    }
    let safe = if replay.is_some_and(|run| run.unmatched()) { B256::ZERO } else { el };
    writes.push(EngineCall::Forkchoice { head: el, safe, finalized: checkpoint });
    assert_eq!(successor::NextBlock::writes_since(app, start), writes);
    check_reads(app, start, el, !words.total_stake.is_zero());
    let chain = &app.engine().state().chain;
    assert_eq!(chain.last_key_value(), Some((&h, header)));
    assert_eq!(app.state(), Some(&parent));
    assert_eq!(app.store.load().unwrap().as_ref(), Some(&parent));
    Ok(out)
}

// Record each successful ABCI operation independently of Go's vote sets.
#[derive(Clone, Copy)]
enum Event {
    Reopen,
    Prepare,
    Process,
    Commit,
    Include,
    Blocked,
    Matched,
    Waiting,
}

#[derive(Clone, Copy, Default)]
struct Events {
    masks: [u64; 7],
    waiting: u64,
    floor: Option<u64>,
    rechecked: Option<u64>,
}

struct Peer {
    app: Node,
    bit: u64,
    mode: u64,
    cut: u64,
    pin: u64,
    history: Arc<snapshot::History>,
    baseline: Arc<AppState>,
    events: Arc<Mutex<[Events; 7]>>,
    observer: Option<finality::Observer>,
    persistence: Option<Arc<persistence::Trial>>,
}

impl AbciHandler for Peer {
    async fn handle_request(&mut self, req: Request) -> Result<Response, AbciError> {
        let app = &mut self.app;
        let h = app.state().unwrap().last_height + 1;
        if h == EPOCH_BOUNDARY &&
            matches!(&req, Request::PrepareProposal(_) | Request::ProcessProposal(_)) &&
            app.l1().state().finalized == 69
        {
            // Comet votes use the system clock. Advance the timestamp
            // without changing the Inbox or the original recovery record.
            let state = app.l1().state().states[&69].clone();
            app.l1().insert_block(l1_header(self.pin, Fixture::l1_timestamp(self.pin)), state);
            app.l1().set_finalized(self.pin);
        }
        let mut observer = self.observer.as_mut().filter(|_| h >= LAST);
        let (height, event, out) = match req {
            Request::Flush => return app.handle(req).await,
            Request::Info(_) if self.persistence.is_some() => {
                return self.persistence.as_ref().unwrap().info(app, self.bit, req).await;
            }
            Request::Echo(e) => {
                let (height, event) = match e.message.as_str() {
                    "reopen" => {
                        reopen(app, self.cut).await;
                        (h - 1, Event::Reopen)
                    }
                    "finality/view" | "finality/read" => {
                        observer.unwrap().echo(app, self.pin, &e.message).await;
                        return Ok(Response::Echo(response::Echo { message: "ready".into() }));
                    }
                    command if command.starts_with("store/") => {
                        self.persistence
                            .as_ref()
                            .unwrap()
                            .echo(app, self.bit, self.pin, command)
                            .await;
                        return Ok(Response::Echo(response::Echo { message: "ready".into() }));
                    }
                    "rollover/include" | "rollover/final" => {
                        let finalized = e.message == "rollover/final";
                        if let Some(run) = self.persistence.as_ref().filter(|r| r.lagging(self.bit))
                        {
                            run.wait_at_parent(app, self.pin, finalized).await;
                            (h, if finalized { Event::Waiting } else { Event::Include })
                        } else {
                            landing(app, self.pin, finalized).await;
                            (h, if finalized { Event::Matched } else { Event::Include })
                        }
                    }
                    _ => panic!("unexpected G1 command {e:?}"),
                };
                (height, event, Response::Echo(response::Echo { message: "ready".into() }))
            }
            Request::PrepareProposal(ref p) => {
                assert_eq!(p.height.value(), h);
                let blocked = (h == LAST && app.l1().state().finalized == self.pin)
                    .then(|| app.store.load().unwrap().unwrap());
                let start = app.engine().state().calls.len();
                let out = app.handle(req).await?;
                let Response::PrepareProposal(ref proposal) = out else { unreachable!() };
                if let Some(before) = blocked {
                    assert!(proposal.txs.is_empty());
                    assert_eq!(app.halt.as_deref(), Some("back_pressure"));
                    assert_eq!(app.engine().state().calls.len(), start);
                    assert!(app.pending.is_none() && app.verdicts.0.is_empty());
                    assert_eq!(app.state(), Some(&before));
                    assert_eq!(app.store.load().unwrap().as_ref(), Some(&before));
                    (h, Event::Blocked, out)
                } else {
                    assert_eq!(proposal.txs.len(), 1, "{:?}", app.halt);
                    assert!(app.halt.is_none());
                    (h, Event::Prepare, out)
                }
            }
            Request::ProcessProposal(ref p) => {
                assert_eq!(p.height.value(), h);
                let hash = p.hash;
                let empty = p.txs.is_empty();
                if let Some(peer) = observer.as_deref() {
                    peer.view(app, self.pin);
                }
                let start = app.engine().state().calls.len();
                let run = self
                    .persistence
                    .as_ref()
                    .filter(|_| h >= LAST)
                    .map(|run| (run, app.l1().state().calls.len()));
                let out = app.handle(req).await?;
                if let Some((run, before)) = run {
                    run.process(app, self.bit, h, &out, before);
                }
                if let Some(peer) = observer.as_deref_mut() {
                    peer.process(app, self.pin, &out, empty);
                }
                if (run.is_some() || observer.is_some()) &&
                    matches!(out, Response::ProcessProposal(response::ProcessProposal::Reject))
                {
                    assert!(app.verdicts.get(&hash).is_none());
                    assert!(successor::NextBlock::writes_since(app, start).is_empty());
                    return Ok(out);
                }
                assert!(
                    matches!(out, Response::ProcessProposal(response::ProcessProposal::Accept)),
                    "{:?}",
                    app.halt
                );
                let block = app.verdicts.get(&hash).unwrap();
                let expected_pin = match h {
                    FIRST => 69,
                    LAST => self.pin + 1,
                    SUCCESSOR => self.pin + 2,
                    _ => self.pin,
                };
                assert_eq!(block.anchor.number, expected_pin);
                assert_eq!(block.anchor.inbox.min_total_stake, U256::from(MINIMUM));
                assert_eq!(
                    block.anchor.hash,
                    app.l1().state().headers[&block.anchor.number].hash()
                );
                assert_eq!(
                    (
                        block.anchor.inbox.recovery_generation,
                        block.anchor.inbox.last_checkpoint_height
                    ),
                    (1, CHECKPOINT + h.saturating_sub(LIMIT))
                );
                assert_eq!(
                    successor::NextBlock::writes_since(app, start),
                    [EngineCall::NewPayload(block.block.header.hash_slow())]
                );
                assert!(app.pending.is_none());
                assert_eq!(app.store.load().unwrap().as_ref(), app.state());
                (h, Event::Process, out)
            }
            Request::FinalizeBlock(p) => {
                if let Some(peer) = observer.as_deref() {
                    peer.decide(app.verdicts.get(&p.hash).is_some());
                }
                if let Some(run) = self.persistence.as_ref().filter(|_| h >= LAST) {
                    return run.decide(app, self.bit, &self.history, p).await;
                }
                return apply(app, self.mode, &self.history, p, observer.as_deref(), None).await;
            }
            Request::Commit => {
                let pending = app.pending.clone().unwrap();
                if h == SUCCESSOR {
                    self.persistence.as_ref().unwrap().check_floor(app, self.bit);
                } else {
                    assert_eq!(
                        app.store.load_at(CHECKPOINT).unwrap().as_ref(),
                        Some(self.baseline.as_ref())
                    );
                }
                let out = app.handle(req).await?;
                assert_eq!(app.state(), Some(&pending));
                assert_eq!(app.store.load().unwrap().as_ref(), Some(&pending));
                assert!(app.pending.is_none() && app.verdicts.0.is_empty());
                (h, Event::Commit, out)
            }
            _ => panic!("unexpected G1 request {req:?}"),
        };
        if let Some(peer) = observer {
            peer.event(app, self.pin, event);
            return Ok(out);
        }
        let row = &mut self.events.lock().unwrap()[(height - CHECKPOINT) as usize];
        if matches!(event, Event::Reopen) {
            let record = app.trust.target.as_ref().unwrap().height;
            assert_eq!(*row.rechecked.get_or_insert(record), record);
        }
        // Require the order of the barriers, even if the masks at the
        // end of the height would agree after reordering the commands.
        if height == LAST {
            let [_, _, _, _, included, blocked, matched] = row.masks;
            match event {
                Event::Include => assert_eq!(blocked, 0),
                Event::Blocked => assert_eq!((included, matched), (7, 0)),
                Event::Matched => assert_eq!(blocked.count_ones(), 1),
                Event::Waiting => {
                    assert_eq!(blocked.count_ones(), 1);
                    assert_eq!(row.waiting, 0);
                    row.waiting = self.bit;
                    return Ok(out);
                }
                Event::Prepare => assert_eq!((blocked, matched | row.waiting), (self.bit, 7)),
                Event::Reopen => assert_eq!(row.masks[Event::Commit as usize], 7),
                _ => {}
            }
        }
        if matches!(event, Event::Commit) {
            let retained = app.store.state_heights().unwrap();
            let floor = *retained.first().unwrap();
            assert_eq!(
                retained,
                (app.state().unwrap().anchor.inbox.last_checkpoint_height..=height)
                    .collect::<Vec<_>>()
            );
            assert_eq!(*row.floor.get_or_insert(floor), floor);
        }
        let mask = &mut row.masks[event as usize];
        assert_eq!(*mask & self.bit, 0);
        *mask |= self.bit;
        Ok(out)
    }
}

pub(super) async fn run(
    fx: &Fixture,
    root: &Path,
    nodes: Vec<Node>,
    stores: &[Store],
    [_, _, mode, cut]: [u64; 4],
    history: Arc<snapshot::History>,
    tail: Tail,
) -> (Vec<Vec<u64>>, Option<Vec<Vec<u64>>>) {
    assert_eq!((nodes.len(), stores.len()), (3, 3));
    assert!(matches!(cut, 0 | CHECKPOINT..=LAST));
    assert_eq!(fx.params.unsettled_limit, LIMIT - CHECKPOINT);
    let baseline = Arc::new(nodes[0].state().unwrap().clone());
    let genesis = generation::published(&nodes[0]);
    let publications: Vec<_> =
        nodes.iter().map(|node| node.store.start_dir().join(GENESIS_FILE)).collect();
    let old: Vec<_> = stores.iter().map(|store| store.load().unwrap().unwrap()).collect();
    assert_eq!(baseline.genesis.genesis_height, 123);
    assert_eq!(baseline.last_height, CHECKPOINT);
    // The generation record seeds an artificial parent. Only the
    // first proposal's anchor supplies the threshold for the H+2 set.
    assert_eq!(baseline.anchor.inbox.min_total_stake, U256::MAX);
    assert_eq!(genesis.initial_height, FIRST.to_string());
    rules::check_chain_id(&genesis.chain_id, &fx.params, 1).unwrap();
    let recovery_time = nodes[0].l1().state().headers[&69].timestamp();
    assert_eq!(baseline.next_validators, snapshot::expected_fallback(&[1, 2, 3]));
    assert_eq!(baseline.anchor.inbox.fallback_keys_hash, fx.fallback_keys.hash());
    assert_eq!(baseline.signers.next, Some(baseline.signers.after));
    assert_eq!(baseline.signers.after.source, SignerSource::Fallback);
    assert_eq!(baseline.signers.after.fallback_reason, Some(FallbackReason::GenerationStart));
    let ports = [AbciPort::reserve(), AbciPort::reserve(), AbciPort::reserve()];
    let sockets = ports.each_ref().map(AbciPort::address);
    let input = root.join("rollover.json");
    let mut config = json!({
        "sockets": sockets, "genesis": publications, "mode": mode, "cut": cut,
        "recoveryTime": recovery_time,
        "parentHash": baseline.parent.hash.as_slice(), "oldChain": old[0].chain_id,
    });
    let mut trial = None;
    let mut persistence = None;
    let (test, tag) = match tail {
        Tail::Plain => ("TestEtnaRecoveryRollover", "ETNA-ROLLOVER "),
        Tail::Finality([early, poll]) => {
            config["early"] = json!(early);
            config["poll"] = json!(poll);
            trial = Some(finality::Trial::new(&nodes, mode, [early, poll]));
            ("TestEtnaRecoveryFinality", "ETNA-FINALITY ")
        }
        Tail::Store([target, stop, sibling, advance]) => {
            config["target"] = json!(target);
            config["stop"] = json!(stop);
            persistence = Some(persistence::Trial::new(mode, target, stop, sibling, advance));
            ("TestEtnaRecoveryStore", "ETNA-STORE ")
        }
    };
    fs::write(&input, config.to_string()).unwrap();
    let pin = successor::fresh_pin(if persistence.is_some() { 2 } else { 1 });
    assert!(pin > 69);
    let events = Arc::new(Mutex::new([Events::default(); 7]));
    let mut workers = JoinSet::new();
    let mut fresh = Vec::new();
    for (i, (app, port)) in nodes.into_iter().zip(ports).enumerate() {
        trusted(&app);
        assert_eq!(app.state(), Some(baseline.as_ref()));
        assert_eq!(generation::published(&app), genesis);
        assert_eq!(app.l1().state().headers[&69].timestamp(), recovery_time);
        fresh.push(app.store.clone());
        let peer = Peer {
            app,
            bit: 1 << i,
            mode,
            cut,
            pin,
            history: history.clone(),
            baseline: baseline.clone(),
            events: events.clone(),
            observer: trial.as_ref().map(|run| run.observer(1 << i)),
            persistence: persistence.clone(),
        };
        let addr = port.address();
        drop(port);
        workers.spawn(async move { serve_with(peer, &addr, |msg: &str| panic!("{msg}")).await });
    }
    let drive = async {
        for addr in &sockets {
            wait_abci(addr).await;
        }
        Command::new("./etna-wire.test")
            .args([&format!("-test.run=^{test}$"), "-test.v", "-test.timeout=25s"])
            .env("ETNA_BALLOT_INPUT", input)
            .kill_on_drop(true)
            .output()
            .await
            .unwrap()
    };
    let output = tokio::select! {
        biased;
        stopped = workers.join_next() => panic!("G1 worker stopped: {stopped:?}"),
        result = timeout(Duration::from_secs(30), drive) => result.expect("G1 consensus timeout"),
    };
    workers.shutdown().await;
    let stdout = String::from_utf8(output.stdout).unwrap();
    assert!(
        output.status.success() &&
            stdout.lines().any(|s| s.starts_with(&format!("--- PASS: {test} ("))),
        "mode {mode} cut {cut}: {stdout} {}",
        String::from_utf8_lossy(&output.stderr),
    );
    let mut lines = stdout.lines().filter_map(|line| line.strip_prefix(tag));
    let body = lines.next().unwrap();
    assert!(lines.next().is_none());
    let events = *events.lock().unwrap();
    let (mut rows, rounds) = if let Some(run) = &persistence {
        let [prefix, samples]: [Vec<Vec<u64>>; 2] = serde_json::from_str(body).unwrap();
        assert_eq!(prefix.len(), 4);
        (prefix, Some(run.rows(samples, &events)))
    } else if let Some(run) = trial {
        let [prefix, votes]: [Vec<Vec<u64>>; 2] = serde_json::from_str(body).unwrap();
        assert_eq!(prefix.len(), 4);
        (prefix, Some(run.rows(votes)))
    } else {
        let rows: Vec<Vec<u64>> = serde_json::from_str(body).unwrap();
        assert_eq!(rows.len(), 5);
        (rows, None)
    };
    let mut reopened = events[0].masks[0];
    let mut rechecked = events[0].rechecked.unwrap_or_default();
    assert_eq!(reopened, if cut == CHECKPOINT { 7 } else { 0 });
    for (i, store) in fresh.iter().enumerate() {
        if persistence.is_some() {
            assert_eq!(
                store.state_heights().unwrap(),
                (EPOCH_BOUNDARY..=SUCCESSOR).collect::<Vec<_>>()
            );
            for h in EPOCH_BOUNDARY..=SUCCESSOR {
                assert_eq!(store.load_at(h).unwrap(), fresh[0].load_at(h).unwrap());
            }
        } else {
            assert_eq!(store.state_heights().unwrap(), (FIRST..=LAST).collect::<Vec<_>>());
        }
        assert!(store.fatal_evidence().unwrap().is_none());
        assert_eq!(store.load_original_genesis().unwrap().as_ref(), Some(&genesis));
        assert!(store.load_at(CHECKPOINT).unwrap().is_none());
        assert_eq!(stores[i].load().unwrap().as_ref(), Some(&old[i]));
    }
    let mut parent = baseline.as_ref().clone();
    for (index, row) in rows.iter_mut().enumerate() {
        let h = index as u64 + FIRST;
        assert_eq!(row.len(), 14);
        let probe = row.pop().unwrap();
        assert_eq!(row[0], h);
        let event = events[index + 1];
        let [restart, prepared, processed, committed, included, blocked, matched] = event.masks;
        assert_eq!(blocked, probe);
        let target = if h == LAST { [7, row[1], 7] } else { [0, 0, 0] };
        assert_eq!([included, blocked, matched], target);
        assert_eq!(restart, if h == cut { 7 } else { 0 });
        assert_eq!([prepared, processed, committed], [row[1], 7, 7]);
        reopened |= restart;
        if restart != 0 {
            assert_eq!(rechecked, 0);
            rechecked = event.rechecked.unwrap();
        }
        let state = if let Some(run) = persistence.as_ref().filter(|_| h == FIRST) {
            // H132 pruned 127. Use the image read from all peers before H132.
            run.first()
        } else {
            let state = fresh[0].load_at(h).unwrap().unwrap();
            for store in &fresh[1..] {
                assert_eq!(store.load_at(h).unwrap().as_ref(), Some(&state));
            }
            state
        };
        for store in stores {
            if let Some(previous) = store.load_at(h).unwrap() {
                assert_ne!(previous.parent.hash, state.parent.hash);
                assert_ne!(previous.last_comet_hash, state.last_comet_hash);
            }
        }
        assert_eq!(state.signers.next, Some(parent.signers.after));
        let source = match state.signers.after.source {
            SignerSource::Fallback => 1,
            SignerSource::Candidate => 2,
        };
        row.extend([reopened, prepared, processed, committed, code(&parent), code(&state), source]);
        let sample = &history[&h];
        // Split total stake into units and remainder for TLC's integer range.
        let stake = u64::try_from(state.signers.after.total_stake.unwrap()).unwrap();
        row.extend([
            u64::try_from(sample.words.snapshot_height).unwrap(),
            sample.full,
            stake / UNIT,
            stake % UNIT,
            included,
            blocked,
            matched,
            state.anchor.inbox.last_checkpoint_height,
            event.floor.unwrap(),
            rechecked,
        ]);
        parent = state;
    }
    (rows, rounds)
}
