//! Deliver a G0 block, release three trust polls separately, then reuse each EL on G1.
use super::*;
use crate::{
    AppState,
    config::SwitchConfig,
    fallback::getFallbackKeysCall,
    server::{AbciHandler, ServerError, serve_with},
    test_utils::{commit_info, fallback_list, init_chain_request, serve_fallback_keys, test_key},
};
use alloy_sol_types::SolCall;
use etna_core::comet::validators::Validators;
use recovery_rollover::Tail;
use std::{collections::BTreeMap, fs, path::PathBuf, sync::Arc, time::Duration};
use tendermint::block::BlockIdFlag;
use tokio::{process::Command, task::JoinSet, time::timeout};

// The original G0 replay starts at zero. For the rollover comparison place
// the same ballot at 129 so the replacement generation starts at 127.
const SWITCH: u64 = 123;
const G0_MINIMUM: u64 = 4_000_000_004;

async fn prefix(
    fx: &Fixture,
    root: &Path,
    profile: u64,
    history: Option<&snapshot::History>,
) -> Node {
    let start = fx.genesis.genesis_height;
    let store = Store::new(root.to_path_buf());
    let mut app = App::new(fx.l1(), fx.engine(), fx.params.clone(), store, test_options()).unwrap();
    init_chain(&mut app, fx.request.clone()).await.unwrap();
    if let Some(config) = &fx.params.switch {
        app.l1().state().etna_fork_time = Some((fx.params.inbox, config.fork_timestamp));
    }
    for _ in 0..3 {
        step(&mut app).await;
    }
    // The snapshot at S+4 sets the committee for S+6. Only A signs S+4 and S+5.
    let powers = match profile {
        1 => [1, 1, 1],
        2 => [1, 2, 3],
        3 => [1, 1, 2],
        _ => panic!("unknown committee"),
    };
    let mut members =
        vec![(test_key(1), powers[0]), (test_key(2), powers[1]), (test_key(3), powers[2])];
    members.sort();
    if let Some(samples) = history {
        for (&h, sample) in samples {
            assert_eq!(sample.success, 1);
            assert_eq!(sample.full, if h < 128 { 124 } else { 128 });
            let stake = if h < 128 { G0_MINIMUM - 4 } else { G0_MINIMUM - 1 };
            assert_eq!(sample.words.total_stake, U256::from(stake));
            recovery_rollover::check_records(&sample.words, &members);
        }
    }
    let checkpoint = InboxStorage { min_total_stake: U256::from(1), ..landed(&app, fx, start + 1) };
    insert(app.l1(), fx, 66, &checkpoint, start, None);
    app.l1().set_finalized(66);
    for h in start + 4..=start + 5 {
        let before = app.state().unwrap().next_validators.clone();
        let env = hand_envelope(&app, (h == start + 4).then(|| fx.anchor_witness(app.l1(), 66)));
        let words;
        let snapshot = if let Some(samples) = history {
            &samples[&h].words
        } else {
            words = signers::snapshot(h, powers.iter().sum(), &members);
            &words
        };
        let el = env.block.header.hash_slow();
        app.engine().set_staking_words(el, app.params.staking, snapshot);
        let mut p = process_req(&app, h, bft_time(&app), vec![env.encode()]);
        p.proposed_last_commit =
            Some(commit_info(&fx.fallback_keys.validator_set(), &[BlockIdFlag::Commit]));
        assert_eq!(process(&mut app, p.clone()).await, response::ProcessProposal::Accept);
        let first = app.engine().state().calls.len();
        let delta = finalize::updates_of(&decide(&mut app, &p).await);
        if history.is_some() {
            recovery_rollover::check_reads(&app, first, el, true);
        }
        snapshot::check_updates(&before, &members, &delta);
    }
    assert_eq!(app.store.load_at(start + 4).unwrap().unwrap().next_validators, members);
    assert_eq!(app.state().unwrap().next_validators, members);
    poll(&mut app, false, start + 1).await;
    assert!(app.trust.is_ready());
    let minimum = if history.is_some() { G0_MINIMUM } else { 1 };
    let landed =
        InboxStorage { min_total_stake: U256::from(minimum), ..landed(&app, fx, start + 3) };
    let words = checkpoint_words(&app, &landed, start);
    app.l1().insert_block(
        l1_header(68, Fixture::l1_timestamp(68)),
        inbox_words_state(app.params.inbox, words),
    );
    app.l1().set_finalized(68);
    app
}

// A can decide the new proposal without having processed it. B and C
// process it against their own L1 views, which can change between calls.
#[derive(Copy, Clone)]
enum Proposal {
    Original,
    Repeated,
    New(Option<u64>),
}

#[derive(Copy, Clone)]
struct Pin {
    finalized: u64,
    commands: Option<usize>,
    proposal: Proposal,
}

pub(super) fn snapshot_at(app: &Node, height: u64, el: B256) {
    let members = &app.state().unwrap().next_validators;
    app.engine().set_staking_words(
        el,
        app.params.staking,
        &signers::snapshot(height, members.iter().map(|p| p.1).sum(), members),
    );
}

// G0 has already chosen its H+1 signers. At 129 the new anchored minimum
// exceeds the actual stored stake by one, queuing A alone for H+2.
fn last_snapshot(app: &Node, el: B256, history: Option<&snapshot::History>) {
    if let Some(samples) = history {
        app.engine().set_staking_words(el, app.params.staking, &samples[&129].words);
    } else {
        snapshot_at(app, 6, el);
    }
}

// Echo schedules the finalized view and the next worker read independently.
// No wall-clock polling or launcher timing enters this comparison.
struct Peer {
    app: Node,
    fx: Fixture,
    // Each ProcessProposal has a pinned L1 height and, across rounds,
    // a count of the L1 commands already completed at this peer.
    proposal_pins: std::collections::VecDeque<Pin>,
    branches: Option<[u64; 2]>,
    split_views: Option<usize>,
    accepted: Option<(B256, B256)>,
    expect_cold: bool,
    finalized_cold: bool,
    history: Option<Arc<snapshot::History>>,
    child: Option<recovery_confirm::Child>,
}

// Keep the earlier landing at 124 even after the app prunes its G0
// state. The original L1 proof remains available at block 66.
fn checkpoint_words(app: &Node, facts: &InboxStorage, start: u64) -> Vec<(B256, U256)> {
    let mut words = facts.slots();
    words.push((inbox::landing_record_slots(start + 3)[0], U256::from(start + 1)));
    if start == SWITCH {
        let slots = inbox::landing_record_slots(start + 1);
        let prior = app.l1().state().states[&66].witness(app.params.inbox, &slots);
        assert_eq!(prior.storage[0].value, U256::from(start));
        words.extend(prior.storage.into_iter().map(|item| (item.slot, item.value)));
    }
    words
}

fn child(app: &Node, fx: &Fixture, generation: u64, branch: Option<u8>) -> RawL1Header {
    let start = fx.genesis.genesis_height;
    let checkpoint = start + 3;
    let minimum = match (start, generation) {
        (SWITCH, 1) => recovery_rollover::MINIMUM,
        (SWITCH, 0) => G0_MINIMUM,
        _ => 1,
    };
    let mut facts =
        InboxStorage { min_total_stake: U256::from(minimum), ..landed(app, fx, checkpoint) };
    if generation == 1 {
        facts.fallback_keys_hash = fx.fallback_keys.hash();
    }
    let mut words = checkpoint_words(app, &facts, start);
    if generation == 1 {
        generation::mark_recovery(&mut words, checkpoint, 69, fx.fallback_keys.hash());
    }
    let mut header = l1_header(69, Fixture::l1_timestamp(69));
    if let Some(tag) = branch {
        header.parent_hash = app.l1().state().headers[&68].hash();
        header.beneficiary = alloy_primitives::Address::repeat_byte(tag);
    }
    app.l1().insert_block(header, inbox_words_state(app.params.inbox, words))
}

// The fixture can prove the tip without finalizing it. Ask the app
// separately whether it can use that same header as an own-L1 anchor.
async fn view(app: &Node, fx: &Fixture, child: &RawL1Header) -> [u64; 4] {
    let pin = app.l1().state().finalized;
    let latest = fx.anchor_state(app.l1(), 69);
    // Siblings carrying the same generation can also have identical state roots.
    assert_eq!(latest.hash, child.hash());
    let confirmed = fx.anchor_state(app.l1(), pin);
    let checkpoint = fx.genesis.genesis_height + 3;
    let cut = app.store.load_at(checkpoint).unwrap().unwrap();
    for anchor in [&latest, &confirmed] {
        assert_eq!(anchor.inbox.last_checkpoint_height, checkpoint);
        assert_eq!(anchor.inbox.last_checkpoint_hash, cut.parent.hash);
    }
    let pending = match app.own_anchor(69).await {
        Ok(adopted) => {
            assert_eq!(adopted, latest);
            0
        }
        Err(AbciError::L1Pending(_)) => 1,
        Err(error) => panic!("reading the selected child: {error}"),
    };
    [latest.inbox.recovery_generation, pin - 68, confirmed.inbox.recovery_generation, pending]
}

async fn sibling(app: &mut Node, fx: &Fixture, [old, new]: [u64; 2], stage: usize) -> [u64; 4] {
    assert_eq!(app.l1().state().finalized, 68);
    match stage {
        0 => {
            let a = child(app, fx, old, Some(1));
            let first = view(app, fx, &a).await;
            poll(app, false, fx.genesis.genesis_height + 3).await;
            assert!(app.trust.is_ready());
            first
        }
        1 => {
            let prior = app.trust.target.clone().unwrap();
            let a = app.l1().state().headers[&69].clone();
            let b = child(app, fx, new, Some(2));
            assert_ne!(a.hash(), b.hash());
            assert_eq!(a.state_root() == b.state_root(), old == new);
            let second = view(app, fx, &b).await;
            app.l1().state().calls.clear();
            app.refresh_trust().await.unwrap();
            assert_eq!(app.l1().calls(), [L1Call::Finalized]);
            assert_eq!(app.trust.target.as_ref(), Some(&prior));
            assert!(app.trust.is_ready());
            second
        }
        2 => {
            let b = app.l1().state().headers[&69].clone();
            app.l1().set_finalized(69);
            view(app, fx, &b).await
        }
        _ => panic!("extra L1 observation"),
    }
}

impl AbciHandler for Peer {
    async fn handle_request(&mut self, req: Request) -> Result<Response, AbciError> {
        let app = &mut self.app;
        let start = self.fx.genesis.genesis_height;
        let height = start + 6;
        let checkpoint = start + 3;
        if let Some(child) = &mut self.child {
            let header = matches!(&req, Request::Echo(e) if e.message == "header");
            if header ||
                (matches!(
                    &req,
                    Request::PrepareProposal(_) |
                        Request::ProcessProposal(_) |
                        Request::FinalizeBlock(_) |
                        Request::Commit
                ) && app.state().unwrap().last_height == height)
            {
                return child.handle(app, &self.fx, req).await;
            }
        }
        match &req {
            Request::Echo(e) => {
                let message = match e.message.as_str() {
                    "sample" => {
                        let disk = app.store.load().unwrap().unwrap();
                        assert_eq!(app.state(), Some(&disk));
                        assert!((height - 1..=height).contains(&disk.last_height));
                        assert!(app.store.fatal_evidence().unwrap().is_none());
                        let reason = app.halt.as_deref();
                        assert!(matches!(
                            reason,
                            None | Some("superseded" | "placeholder_proposal")
                        ));
                        let message = json!([
                            reason == Some("superseded"),
                            reason == Some("placeholder_proposal"),
                            self.finalized_cold,
                            disk.last_height == height
                        ])
                        .to_string();
                        return Ok(Response::Echo(response::Echo { message }));
                    }
                    "replace" => {
                        assert!(self.split_views.is_none());
                        let mut views = vec![];
                        for stage in 0..3 {
                            views.push(sibling(app, &self.fx, self.branches.unwrap(), stage).await);
                        }
                        let message = json!(views).to_string();
                        return Ok(Response::Echo(response::Echo { message }));
                    }
                    "show" | "select" | "confirm" => {
                        let stage = self.split_views.as_mut().unwrap();
                        assert_eq!(e.message, ["show", "select", "confirm"][*stage]);
                        let sample = sibling(app, &self.fx, self.branches.unwrap(), *stage).await;
                        *stage += 1;
                        let message = json!(sample).to_string();
                        return Ok(Response::Echo(response::Echo { message }));
                    }
                    "recover" => {
                        assert!(self.branches.is_none());
                        assert_eq!(app.l1().state().finalized, 68);
                        child(app, &self.fx, 1, None);
                        app.l1().set_finalized(69);
                        "1"
                    }
                    "poll" => {
                        if let Some(count) = self.split_views {
                            assert_eq!(count, 3);
                            assert!(self.proposal_pins.is_empty());
                        }
                        let old = app.store.load().unwrap().unwrap();
                        assert_eq!(app.state(), Some(&old));
                        check_old_head(app, &old);
                        let prior = app.trust.target.clone().unwrap();
                        let previous = if self.branches.is_some() {
                            (68, checkpoint, 0)
                        } else {
                            (66, start + 1, 0)
                        };
                        assert_eq!((prior.l1_number, prior.height, prior.generation), previous);
                        let pin = app.l1().state().finalized;
                        if matches!(self.branches, Some([_, 0])) {
                            // The selected sibling keeps G0 and the same landing.
                            assert_eq!(pin, 69);
                            app.refresh_trust().await.unwrap();
                            let current = app.trust.target.as_ref().unwrap();
                            assert_eq!(current.l1_number, 69);
                            assert_eq!(current.l1_hash, app.l1().state().headers[&69].hash());
                            assert_eq!(
                                (current.height, current.hash, current.comet_hash),
                                (prior.height, prior.hash, prior.comet_hash)
                            );
                        } else if pin == 69 {
                            // Inspect the read that actually halts the worker, separately
                            // from the proposal's G0 anchor and the command publishing G1.
                            app.l1().state().calls.clear();
                            let result = app.refresh_trust().await;
                            let calls = app.l1().calls();
                            assert_eq!(calls.first(), Some(&L1Call::Finalized));
                            assert!(calls.iter().any(|call| matches!(call,
                                L1Call::AccountWitness { address, slots, block }
                                if *address == app.params.inbox && *block == pin
                                    && inbox::anchor_slots().iter().all(|s| slots.contains(s)))));
                            assert_eq!(app.trust.target.as_ref(), Some(&prior));
                            assert!(matches!(&result, Err(AbciError::SafetyHalt(reason))
                                if reason.contains(SUPERSEDED)));
                            result?;
                        } else {
                            assert_eq!(pin, 68);
                            poll(app, false, checkpoint).await;
                        }
                        assert!(app.trust.is_ready());
                        assert_eq!(app.trust.target.as_ref().unwrap().generation, 0);
                        "ready"
                    }
                    _ => panic!("unexpected command {e:?}"),
                };
                Ok(Response::Echo(response::Echo { message: message.into() }))
            }
            Request::ProcessProposal(p) => {
                assert_eq!(p.height.value(), height);
                let pin = self.proposal_pins.pop_front().expect("extra ProcessProposal");
                assert_eq!(app.l1().state().finalized, pin.finalized);
                assert_eq!(self.split_views, pin.commands);
                let empty = matches!(pin.proposal, Proposal::New(None));
                assert_eq!(p.txs.len(), usize::from(!empty));
                let hash = p.hash;
                let before = app.engine().state().calls.len();
                if empty {
                    assert_eq!(
                        app.halt.as_deref(),
                        self.accepted.is_some().then_some("superseded")
                    );
                }
                let reply = app.handle(req).await?;
                if empty {
                    assert!(matches!(
                        reply,
                        Response::ProcessProposal(response::ProcessProposal::Reject)
                    ));
                    assert!(app.verdicts.get(&hash).is_none());
                    assert_eq!(app.engine().state().calls.len(), before);
                    let reason =
                        if self.accepted.is_some() { "superseded" } else { "placeholder_proposal" };
                    assert_eq!(app.halt.as_deref(), Some(reason));
                    assert!(app.store.fatal_evidence().unwrap().is_none());
                    return Ok(reply);
                }
                assert!(
                    matches!(reply, Response::ProcessProposal(response::ProcessProposal::Accept)),
                    "{:?}",
                    app.halt
                );
                let block = app.verdicts.get(&hash).unwrap();
                let anchor = match pin.proposal {
                    Proposal::New(Some(n)) => n,
                    _ => 68,
                };
                assert_eq!(block.anchor.number, anchor);
                assert_eq!(block.anchor.inbox.recovery_generation, 0);
                assert_eq!(block.anchor.inbox.last_checkpoint_height, checkpoint);
                assert_eq!(
                    block.anchor.inbox.last_checkpoint_hash,
                    app.store.load_at(checkpoint).unwrap().unwrap().parent.hash
                );
                let el = block.block.header.hash_slow();
                let block_id = (B256::from_slice(hash.as_bytes()), el);
                if let Some(prior) = self.accepted.replace(block_id) {
                    match pin.proposal {
                        Proposal::Original => panic!("duplicate original proposal"),
                        Proposal::Repeated => assert_eq!(prior, block_id),
                        Proposal::New(_) => {
                            assert_ne!(prior.0, block_id.0);
                            // The empty mock builder can produce the same execution
                            // payload under a different Comet proposal at the same anchor.
                            assert_eq!(prior.1 == block_id.1, anchor == 68);
                        }
                    }
                }
                // Every accepted proposal goes to the EL, including a repeat.
                let submitted = app.engine().state().calls[before..]
                    .iter()
                    .filter_map(|call| {
                        if let EngineCall::NewPayload(hash) = call { Some(*hash) } else { None }
                    })
                    .collect::<Vec<_>>();
                assert_eq!(submitted, [el]);
                last_snapshot(app, el, self.history.as_deref());
                Ok(reply)
            }
            Request::FinalizeBlock(p) => {
                assert_eq!(p.height.value(), height);
                assert_eq!(p.txs.len(), 1);
                let env = crate::envelope::EtnaEnvelope::decode(&p.txs[0]).unwrap();
                let payload = env.block.header.hash_slow();
                let cold = app.verdicts.get(&p.hash).is_none();
                assert_eq!(cold, self.expect_cold);
                if cold {
                    // A only judged X. Supply the same EL snapshot read as
                    // on B and C without calling ProcessProposal for Y.
                    let id = B256::from_slice(p.hash.as_bytes());
                    assert_ne!(self.accepted.unwrap().0, id);
                    last_snapshot(app, payload, self.history.as_deref());
                    self.accepted = Some((id, payload));
                }
                let (id, el) = self.accepted.unwrap();
                assert_eq!(el, payload);
                assert_eq!(p.hash.as_bytes(), id.as_slice());
                let before = app.engine().state().calls.len();
                let reply = app.handle(req).await?;
                let calls = app.engine().state().calls[before..]
                    .iter()
                    .filter_map(|call| match call {
                        EngineCall::NewPayload(hash) => Some((0, *hash)),
                        EngineCall::Forkchoice { head, .. } => Some((1, *head)),
                        _ => None,
                    })
                    .collect::<Vec<_>>();
                let expected = [(0, el), (1, el)];
                assert_eq!(calls, &expected[usize::from(!cold)..]);
                self.finalized_cold = cold;
                let Response::FinalizeBlock(ref result) = reply else { unreachable!() };
                if self.history.is_some() {
                    recovery_rollover::check_reads(app, before, el, false);
                    let expected = [(test_key(1), 1)];
                    let after = app.pending.as_ref().unwrap().signers.after;
                    assert_eq!(after.total_stake, Some(U256::from(G0_MINIMUM - 1)));
                    assert_eq!(after.min_total_stake, Some(U256::from(G0_MINIMUM)));
                    assert_eq!(
                        after.fallback_reason,
                        Some(crate::store::FallbackReason::BelowMinTotalStake)
                    );
                    snapshot::check_updates(
                        &app.state().unwrap().next_validators,
                        &expected,
                        &finalize::updates_of(result),
                    );
                    assert_eq!(app.pending.as_ref().unwrap().next_validators, expected);
                } else {
                    assert!(result.validator_updates.is_empty());
                }
                assert_eq!(result.app_hash.as_bytes(), el.as_slice());
                assert_eq!(app.store.load().unwrap().unwrap().last_height, height - 1);
                Ok(reply)
            }
            Request::Commit => {
                let result = app.handle(req).await?;
                let disk = app.store.load().unwrap().unwrap();
                assert_eq!(app.state(), Some(&disk));
                assert_eq!((disk.last_height, disk.generation), (height, 0));
                assert_eq!((disk.last_comet_hash, disk.parent.hash), self.accepted.unwrap());
                assert_eq!(app.engine().state().chain[&height].hash_slow(), disk.parent.hash);
                Ok(result)
            }
            Request::PrepareProposal(_) | Request::Flush => app.handle(req).await,
            _ => panic!("unexpected ABCI request {req:?}"),
        }
    }
}

fn check_old_head(app: &Node, old: &AppState) {
    let el = app.engine().state();
    let (h, head) = el.chain.last_key_value().unwrap();
    assert_eq!((*h, head.hash_slow()), (old.last_height, old.parent.hash));
}

// Measure the new stores together, keeping the old EL head of each peer
// distinct. A known payload alone does not count as a canonical block.
fn sample_fresh(nodes: &[Node], stores: &[Store]) -> [u64; 5] {
    assert_eq!(nodes.len(), 3);
    let common = nodes[0].state().unwrap();
    let checkpoint = common.start_height();
    // Preserve the labels 42/43 used by both existing G0 projections.
    let mut row = [common.last_height - checkpoint + 42, 0, 0, 0, 0];
    for (i, app) in nodes.iter().enumerate() {
        assert_eq!(app.state(), Some(common));
        assert_eq!(app.store.load().unwrap().as_ref(), Some(common));
        assert_eq!(app.pending, nodes[0].pending);
        let bit = 1 << i;
        if app.trust.is_ready() {
            row[1] |= bit;
        }
        if app.pending.is_some() {
            row[4] |= bit;
        }
        let el = app.engine().state();
        let (h, head) = el.chain.last_key_value().unwrap();
        if *h == checkpoint + 1 {
            let next = app.pending.as_ref().unwrap_or(common);
            assert_eq!((next.generation, next.last_height), (1, checkpoint + 1));
            assert_eq!(head.hash_slow(), next.parent.hash);
            assert_eq!(
                head.parent_hash,
                stores[i].load_at(checkpoint).unwrap().unwrap().parent.hash
            );
            assert_ne!(
                next.parent.hash,
                stores[i].load_at(checkpoint + 1).unwrap().unwrap().parent.hash
            );
            row[3] |= bit;
        } else {
            let old = stores[i].load().unwrap().unwrap();
            assert_eq!((*h, head.hash_slow()), (old.last_height, old.parent.hash));
            if *h == checkpoint + 3 {
                row[2] |= bit;
            }
        }
    }
    row
}

async fn start_fresh(fx: &Fixture, old: &Store, root: &Path, l1: MockL1, el: MockEngine) -> Node {
    let target = Store::new(root.to_owned());
    // Serve the new list by method only after G0 has stopped. Both the
    // list and the fork time are read at the same finalized L1 hash.
    l1.state().calls.clear();
    serve_fallback_keys(&l1, fx.params.inbox, &fx.fallback_keys);
    let mut app = generation::boot(l1, el, fx.params.clone(), target).await;
    let pin = app.l1().state().headers[&69].hash();
    let mut reads = 0;
    for call in app.l1().calls() {
        if let L1Call::CallAt { address, input, hash } = call &&
            input.as_ref() == getFallbackKeysCall::SELECTOR
        {
            assert_eq!((address, hash), (fx.params.inbox, pin));
            reads += 1;
        }
    }
    assert!(reads > 0);
    let checkpoint = fx.genesis.genesis_height + 3;
    let cut = old.load_at(checkpoint).unwrap().unwrap();
    let state = app.state().unwrap();
    assert_eq!(
        (state.generation, state.last_height, state.start_height()),
        (1, checkpoint, checkpoint)
    );
    assert_ne!(state.chain_id, cut.chain_id);
    assert_eq!(state.last_comet_hash, B256::ZERO);
    assert_eq!(state.parent.hash, cut.parent.hash);
    assert_eq!(state.next_validators, fx.fallback_keys.validator_set());
    let retained = state.recovery.as_ref().unwrap();
    assert_eq!((retained.generation, retained.height, retained.l1_number), (1, checkpoint, 69));
    assert_eq!((retained.el_hash, retained.comet_hash), (cut.parent.hash, cut.last_comet_hash));
    let doc = generation::published(&app);
    assert_eq!(doc.initial_height, (checkpoint + 1).to_string());
    assert_eq!(doc.chain_id, state.chain_id);
    let init = init_chain(&mut app, init_chain_request(&doc)).await.unwrap();
    recovery_rollover::check_init(&init, cut.parent.hash);
    check_old_head(&app, &old.load().unwrap().unwrap());
    app
}

async fn match_fresh(nodes: &mut [Node], stores: &[Store]) -> [[u64; 5]; 2] {
    let installed = sample_fresh(nodes, stores);
    for (i, app) in nodes.iter_mut().enumerate() {
        let checkpoint = app.state().unwrap().start_height();
        read_record(app, false, checkpoint, 69).await.unwrap();
        let target = app.trust.target.as_ref().unwrap();
        let cut = stores[i].load_at(checkpoint).unwrap().unwrap();
        assert_eq!((target.generation, target.l1_number, target.height), (1, 69, checkpoint));
        assert_eq!(target.l1_hash, app.l1().state().headers[&69].hash());
        assert_eq!((target.hash, target.comet_hash), (cut.parent.hash, Some(cut.last_comet_hash)));
    }
    [installed, sample_fresh(nodes, stores)]
}

// The decision at the first G1 height is an input here. Drive one real
// proposal through all three ABCI apps without simulating a second signer set.
async fn follow_fresh(nodes: &mut [Node], stores: &[Store]) -> [[u64; 5]; 4] {
    let [installed, matched] = match_fresh(nodes, stores).await;
    let request = first_request(&mut nodes[0]).await;
    for node in &mut nodes[1..] {
        assert_eq!(process(node, request.clone()).await, response::ProcessProposal::Accept);
    }
    assert_eq!(sample_fresh(nodes, stores), matched);
    let id = B256::from_slice(request.hash.as_bytes());
    assert_ne!(id, B256::ZERO);
    let env = crate::envelope::EtnaEnvelope::decode(&request.txs[0]).unwrap();
    let hash = env.block.header.hash_slow();
    for node in nodes.iter_mut() {
        let accepted = node.verdicts.get(&request.hash).unwrap();
        assert_eq!(accepted.block.header.hash_slow(), hash);
        assert_eq!(accepted.anchor.inbox.recovery_generation, 1);
        let reply = finalize(node, finalize_req(&request)).await.unwrap();
        assert_eq!(reply.app_hash.as_bytes(), hash.as_slice());
        assert_eq!(reply.tx_results.len(), 1);
        assert_eq!(reply.tx_results[0].code, Code::Ok);
        let next = node.pending.as_ref().unwrap();
        assert_eq!((next.last_comet_hash, next.parent.hash), (id, hash));
    }
    let finalized = sample_fresh(nodes, stores);
    let expected = nodes[0].pending.clone().unwrap();
    for node in nodes.iter_mut() {
        commit(node).await.unwrap();
        assert_eq!(node.state(), Some(&expected));
        assert_eq!(node.store.state_heights().unwrap(), [3, 4]);
    }
    [installed, matched, finalized, sample_fresh(nodes, stores)]
}

enum Exercise {
    Single(Option<u64>),
    Repropose(u64),
    Rebuild(u64),
    Confirm(u64, u64),
    Rollover([u64; 4], Arc<snapshot::History>, Arc<snapshot::History>, Tail),
}

// Opening LevelDB for another read would itself rewrite the log. Compare
// the exact files while the G0 homes remain closed for the duration of G1.
fn old_files(root: &Path) -> BTreeMap<PathBuf, Vec<u8>> {
    fn collect(dir: &Path, files: &mut BTreeMap<PathBuf, Vec<u8>>) {
        for item in fs::read_dir(dir).unwrap() {
            let entry = item.unwrap();
            let kind = entry.file_type().unwrap();
            if kind.is_dir() {
                collect(&entry.path(), files);
            } else {
                assert!(kind.is_file());
                files.insert(entry.path(), fs::read(entry.path()).unwrap());
            }
        }
    }
    let mut files = BTreeMap::new();
    for i in 0..3 {
        let dir = root.join(format!("old-comet-{i}"));
        collect(&root.join(i.to_string()), &mut files);
        collect(&dir, &mut files);
        for name in ["key", "state", "state.db/CURRENT", "blockstore.db/CURRENT"] {
            assert!(!files[&dir.join(name)].is_empty());
        }
    }
    files
}

// Read back both sides of each outstanding update before starting G1.
fn old_signers(stdout: &str, stores: &[Store]) -> [u64; 4] {
    let mut reports = stdout.lines().filter_map(|line| line.strip_prefix("ETNA-OLD "));
    let mut values = [0; 4];
    for (i, store) in stores.iter().enumerate() {
        let [role, height, current, next, signed, round, step]: [u64; 7] =
            serde_json::from_str(reports.next().unwrap()).unwrap();
        let disk = store.load().unwrap().unwrap();
        let parent = store.load_at(height - 1).unwrap().unwrap();
        assert_eq!((role, height, signed), (1 << i, disk.last_height, 129));
        assert_eq!(current, recovery_rollover::code(&parent));
        assert_eq!(next, recovery_rollover::code(&disk));
        values[i] = next;
        if round == 2 {
            assert_eq!(step, 2);
            values[3] |= role;
        }
    }
    assert!(reports.next().is_none());
    values
}

async fn compare(fx: &Fixture, root: &Path, inputs: &[u64], exercise: Exercise) {
    let (orphan, test, steps, width, applied_col, after, stable) = match exercise {
        Exercise::Single(old) => {
            (old, "TestEtnaRecoveryQuorum", 8, 20, 13, 0, inputs[1..4] == [4; 3])
        }
        Exercise::Repropose(old) | Exercise::Rollover([old, 0, ..], ..) => {
            (Some(old), "TestEtnaRecoveryRounds", 11, 25, 21, inputs[5], inputs[1..4] == [5; 3])
        }
        Exercise::Rebuild(old) | Exercise::Rollover([old, ..], ..) => {
            (Some(old), "TestEtnaRecoveryFresh", 14, 36, 24, inputs[3], inputs[1] == 0)
        }
        Exercise::Confirm(old, _) => {
            assert_eq!(inputs[1], 0);
            (Some(old), "TestEtnaRecoveryConfirm", 14, 36, 24, inputs[3], true)
        }
    };
    let arrival = if let Exercise::Confirm(_, at) = exercise { Some(at) } else { None };
    let fresh_l1 = arrival.map(|_| successor::fresh_pin(1));
    let multi = !matches!(exercise, Exercise::Single(_));
    let repeat = matches!(exercise, Exercise::Repropose(_) | Exercise::Rollover([_, 0, ..], ..));
    let history = match &exercise {
        Exercise::Rollover(_, prior, ..) => Some(prior.clone()),
        _ => None,
    };
    let rollover = history.is_some();
    let start = fx.genesis.genesis_height;
    assert_eq!(start, if rollover { SWITCH } else { 0 });
    assert_eq!(inputs.len(), if repeat { 6 } else { 5 });
    assert_eq!(inputs[0] == 3, multi);
    let plan = &inputs[..5];
    let branches = orphan.map(|old| [old, u64::from(!stable)]);
    let mut nodes = Vec::new();
    for i in 0..3 {
        nodes.push(prefix(fx, &root.join(i.to_string()), plan[0], history.as_deref()).await);
    }
    let a = &nodes[0];
    let parent = a.state().unwrap();
    let current = a.store.load_at(start + 4).unwrap().unwrap();
    assert_eq!(
        a.store.load_at(start + 3).unwrap().unwrap().next_validators,
        fx.fallback_keys.validator_set()
    );
    // The G0 checkpoint and stores have already been created with A alone
    // in the original generation record. Only G1 names A,B,C.
    let mut selected = fx.clone();
    if rollover {
        selected.fallback_keys = fallback_list(&[1, 2, 3]);
    }
    let ports = [AbciPort::reserve(), AbciPort::reserve(), AbciPort::reserve()];
    let sockets = ports.each_ref().map(AbciPort::address);
    let case = json!({
        "confirmAfter": after, "arrival": arrival, "rollover": rollover,
        "plan": plan, "replace": branches.is_some(), "sockets": sockets, "chain": fx.request.chain_id.to_string(),
        "parentHash": parent.parent.hash.as_slice(), "parentID": parent.last_comet_hash.as_slice(),
        "time": bft_time(a), "current": Validators::from_members(&current.next_validators).unwrap().hash().as_bytes(),
        "next": Validators::from_members(&parent.next_validators).unwrap().hash().as_bytes(),
    });
    let input = root.join("case.json");
    fs::write(&input, case.to_string()).unwrap();
    let mut workers = JoinSet::new();
    let parent = parent.clone();
    let mut stores = vec![];
    let mut backends = vec![];
    for (i, (app, port)) in nodes.into_iter().zip(ports).enumerate() {
        assert_eq!(app.state(), Some(&parent));
        assert_eq!(app.store.load_at(start + 4).unwrap().as_ref(), Some(&current));
        stores.push(app.store.clone());
        backends.push((app.l1.clone(), app.engine.clone()));
        let marker = root.join(format!("halt-{i}"));
        let proposal_pins = if multi {
            let at = |step, proposal| Pin {
                finalized: if step > after { 69 } else { 68 },
                commands: Some(if step == 1 {
                    0
                } else if step > after {
                    3
                } else {
                    2
                }),
                proposal,
            };
            let next = if repeat {
                Proposal::Repeated
            } else if after == 2 {
                Proposal::New(stable.then_some(69))
            } else {
                Proposal::New(Some(68))
            };
            match i {
                0 if !repeat && plan[2] == 8 => {
                    vec![at(1, Proposal::Original), at(12, Proposal::Repeated)]
                }
                0 => vec![at(1, Proposal::Original)],
                1 if repeat && plan[2] <= 1 => vec![], // B never learns the missing prevote.
                1 => vec![at(6, next)],
                2 => vec![at(1, Proposal::Original), at(4, next)],
                _ => unreachable!(),
            }
        } else {
            vec![Pin {
                finalized: if i == 0 || (stable && branches.is_none()) { 68 } else { 69 },
                commands: None,
                proposal: Proposal::Original,
            }]
        };
        let peer = Peer {
            app,
            fx: selected.clone(),
            history: history.clone(),
            proposal_pins: proposal_pins.into(),
            branches,
            split_views: multi.then_some(0),
            accepted: None,
            expect_cold: multi && !repeat && i == 0,
            finalized_cold: false,
            child: fresh_l1.map(recovery_confirm::Child::new),
        };
        let addr = port.address();
        drop(port);
        workers.spawn(async move {
            let stop = serve_with(peer, &addr, |msg: &str| assert!(msg.contains(SUPERSEDED))).await;
            assert!(
                matches!(stop, Err(ServerError::WorkerStopped(ref e)) if e.contains(SUPERSEDED)),
                "{stop:?}"
            );
            fs::write(marker, "1").unwrap();
        });
    }
    for addr in &sockets {
        wait_abci(addr).await;
    }
    let output = Command::new("./etna-wire.test")
        .arg(format!("-test.run=^{test}$"))
        .args(["-test.v", "-test.timeout=15s"])
        .env("ETNA_BALLOT_INPUT", input)
        .kill_on_drop(true)
        .output()
        .await
        .unwrap();
    let stdout = String::from_utf8(output.stdout).unwrap();
    assert!(
        output.status.success() &&
            stdout.lines().any(|s| s.starts_with(&format!("--- PASS: {test} ("))),
        "{inputs:?}, orphan {orphan:?}: {stdout} {}",
        String::from_utf8_lossy(&output.stderr)
    );
    let mut traces = stdout.lines().filter_map(|s| s.strip_prefix("ETNA "));
    let mut rows: Vec<Vec<u64>> = serde_json::from_str(traces.next().unwrap()).unwrap();
    assert!(traces.next().is_none());
    assert_eq!(rows.len(), steps);
    for (i, row) in rows.iter().enumerate() {
        assert_eq!(row.len(), width);
        assert_eq!(&row[..5], plan);
        assert_eq!(row[5], i as u64 + 1);
    }
    let mut views = stdout.lines().filter_map(|s| s.strip_prefix("ETNA-VIEWS "));
    if multi {
        // The Go peer re-reads the ballots at the instant of each L1
        // command. Bind the replies to those measured steps. Confirmation
        // runs between a ballot and the following round of trust polls.
        let observed: [[u64; 5]; 3] = serde_json::from_str(views.next().unwrap()).unwrap();
        assert_eq!(observed.map(|v| v[0]), [1, 2, after], "L1 command at the wrong ballot");
        for row in &mut rows {
            let step = row[5];
            let sample = if step == 1 {
                0
            } else if step <= observed[2][0] {
                1
            } else {
                2
            };
            row[0] = orphan.unwrap();
            if repeat {
                row.insert(5, observed[2][0]);
            }
            row.extend_from_slice(&observed[sample][1..]);
        }
    }
    if stable {
        assert!(workers.try_join_next().is_none());
        workers.shutdown().await;
    } else {
        while let Some(done) = workers.join_next().await {
            done.unwrap();
        }
    }
    let mut applied = 0;
    let mut first = None;
    let mut successor_state = None;
    for (i, store) in stores.iter().enumerate() {
        let state = if stable {
            assert!(store.fatal_evidence().unwrap().is_none());
            store.load().unwrap().unwrap()
        } else {
            handshake::check_persisted_halt(fx, store, SUPERSEDED).await
        };
        if let Some(disk) = store.load_at(start + 6).unwrap() {
            applied |= 1 << i;
            assert_eq!(first.get_or_insert_with(|| disk.clone()), &disk);
            if arrival.is_some() {
                assert_eq!(state.last_height, 7);
                assert_eq!(store.load_at(7).unwrap().as_ref(), Some(&state));
                assert_eq!(successor_state.get_or_insert_with(|| state.clone()), &state);
            } else {
                assert_eq!(disk, state);
            }
        } else {
            assert_eq!(state, parent);
        }
    }
    let last = rows.last().unwrap();
    assert_eq!(last[applied_col], applied);
    let mut trace: Vec<_> = rows.iter().map(|row| [row.as_slice(), &[0; 5]].concat()).collect();
    if !stable {
        let retained = rollover.then(|| old_files(root));
        let mut fresh = Vec::new();
        for (i, (source, engine)) in backends.into_iter().enumerate() {
            let l1 = MockL1::default();
            *l1.state() = std::mem::take(&mut *source.state());
            let dir = root.join(format!("fresh-{i}"));
            fresh.push(start_fresh(&selected, &stores[i], &dir, l1, engine.reopen()).await);
        }
        let mut record = |extra: [u64; 5]| {
            let mut row = last.clone();
            row[if repeat { 6 } else { 5 }] = trace.len() as u64 + 1;
            trace.push([row.as_slice(), &extra].concat());
        };
        if let Exercise::Rollover(key, _, samples, tail) = exercise {
            assert!(views.next().is_none());
            let old = old_signers(&stdout, &stores);
            let homes = match_fresh(&mut fresh, &stores).await;
            for extra in homes {
                record(extra);
            }
            let (g1, rounds) =
                recovery_rollover::run(&selected, root, fresh, &stores, key, samples, tail).await;
            let observed: Vec<_> =
                g1.iter().map(|row| [key.as_slice(), &[homes[1][2]], &old, row].concat()).collect();
            assert!(old_files(root) == retained.unwrap(), "G1 changed a retained G0 home");
            if let Some(rounds) = rounds {
                println!("ETNA {}", json!([trace, observed, rounds]));
            } else {
                println!("ETNA {}", json!([trace, observed]));
            }
            return;
        }
        for extra in follow_fresh(&mut fresh, &stores).await {
            record(extra);
        }
    }
    let mut suffix = stdout.lines().filter_map(|s| s.strip_prefix("ETNA-CONFIRM "));
    if let Some(at) = arrival {
        assert_eq!(applied, 7);
        let key = [orphan.unwrap(), plan[2], after, at];
        let child = recovery_confirm::observations(suffix.next().unwrap(), key, &first.unwrap());
        println!("ETNA {}", json!([trace, child]));
    } else if let Some(old) = orphan.filter(|_| !multi) {
        let samples: [[u64; 4]; 3] = serde_json::from_str(views.next().unwrap()).unwrap();
        println!("ETNA {}", json!([old, samples, trace]));
    } else {
        println!("ETNA {}", json!(trace));
    }
    assert!(views.next().is_none());
    assert!(suffix.next().is_none());
}

#[tokio::test]
#[ignore = "requires the stock CometBFT test built by recovery_rollover.py"]
async fn rollover() {
    let mut native = Vec::new();
    for old in 0..=1 {
        for branch in 0..=2 {
            for mode in 0..=4 {
                for cut in [0, 126, 127, 128, 129, 130, 131] {
                    native.push(vec![old, branch, mode, cut]);
                }
            }
        }
    }
    let cases = schedules(native).into_iter().map(|input| (input.try_into().unwrap(), Tail::Plain));
    drive_rollover(cases, 131).await;
}

#[tokio::test]
#[ignore = "requires the stock CometBFT test built by recovery_finality.py"]
async fn finality() {
    let mut native = Vec::new();
    for mode in 0..=4 {
        for early in 0..=7 {
            for poll in 0..=1 {
                native.push(vec![mode, early, poll]);
            }
        }
    }
    let cases = schedules(native).into_iter().map(|input| {
        let [mode, early, poll]: [u64; 3] = input.try_into().unwrap();
        assert!(early <= 7 && poll <= 1);
        ([0, 1, mode, 0], Tail::Finality([early, poll]))
    });
    drive_rollover(cases, 131).await;
}

#[tokio::test]
#[ignore = "requires the stock CometBFT test built by recovery_store.py"]
async fn store() {
    let mut native = Vec::new();
    for mode in 0..=4 {
        for target in [1, 2, 4] {
            for stop in 0..=6 {
                native.push(vec![mode, target, stop, 0, 0]);
            }
        }
    }
    // Only the non-voter can reject the proposal while all signing
    // power still reaches a decision in this round.
    let observers = [(1, 1), (2, 2), (3, 1), (4, 1)];
    for advance in 0..=3 {
        for (mode, target) in observers {
            for sibling in 1..=2 {
                native.push(vec![mode, target, 0, sibling, advance]);
            }
        }
    }
    let cases = schedules(native).into_iter().map(|input| {
        let [mode, target, stop, sibling, advance]: [u64; 5] = input.try_into().unwrap();
        assert!(matches!(target, 1 | 2 | 4) && stop <= 6);
        if sibling == 0 {
            assert_eq!(advance, 0);
        } else {
            assert!(
                sibling <= 2 && advance <= 3 && stop == 0 && observers.contains(&(mode, target))
            );
        }
        ([0, 1, mode, 0], Tail::Store([target, stop, sibling, advance]))
    });
    drive_rollover(cases, 132).await;
}

async fn drive_rollover(cases: impl Iterator<Item = ([u64; 4], Tail)>, end: u64) {
    let mut spec = GenesisSpec { genesis_height: SWITCH, ..GenesisSpec::new(1) };
    spec.params.unsettled_limit = 4;
    let mut fx = Fixture::build(spec);
    fx.params.switch = Some(SwitchConfig {
        unzen_inbox: alloy_primitives::Address::with_last_byte(1),
        fork_timestamp: fx.el_chain.last().unwrap().timestamp + 1,
        signal_service_implementation: alloy_primitives::Address::with_last_byte(2),
        staking_implementation: alloy_primitives::Address::with_last_byte(3),
    });
    let load = |file, range| {
        snapshot::read_words(file, 0..=4, range)
            .into_iter()
            .map(|(m, samples)| (m, Arc::new(samples)))
            .collect::<BTreeMap<_, _>>()
    };
    let old_words = load("g0-words.json", 124..=129);
    let new_words = load("g1-words.json", 127..=end);
    for (key, tail) in cases {
        let [old, branch, mode, cut] = key;
        assert!(old <= 1 && mode <= 4 && matches!(cut, 0 | 126..=131));
        let plan: &[u64] = match branch {
            0 => &[3, 0, 0, 1, 0, 2], // A still holds the original lock.
            1 => &[3, 1, 8, 10, 2],   // Only B and C have the deciding block.
            2 => &[3, 1, 8, 10, 0],   // A receives the parts before stopping.
            _ => panic!("unknown branch"),
        };
        let dir = tempfile::tempdir().unwrap();
        let exercise =
            Exercise::Rollover(key, old_words[&mode].clone(), new_words[&mode].clone(), tail);
        timeout(Duration::from_secs(60), compare(&fx, dir.path(), plan, exercise))
            .await
            .expect("generation transition timeout");
    }
}

async fn drive_rounds(cuts: &[u64]) {
    let fx = handshake::fixture();
    let mut native = vec![];
    for &cut in cuts {
        let after = 2 * cut + 2;
        for old in 0..=1 {
            for route in 0..=1 {
                native.push(vec![old, 5, 5, 5, route, after]);
                for a in cut.max(2 * route)..=4 {
                    for b in cut..=4 {
                        for c in cut.max(1)..=4 {
                            native.push(vec![old, a, b, c, route, after]);
                        }
                    }
                }
            }
        }
    }
    for mut plan in schedules(native) {
        let dir = tempfile::tempdir().unwrap();
        assert_eq!(plan.len(), 6);
        assert!(cuts.iter().any(|cut| 2 * cut + 2 == plan[5]));
        let old = std::mem::replace(&mut plan[0], 3);
        assert!(old <= 1);
        timeout(Duration::from_secs(30), compare(&fx, dir.path(), &plan, Exercise::Repropose(old)))
            .await
            .expect("round change timeout");
    }
}

#[tokio::test]
#[ignore = "requires the stock CometBFT test built by recovery_rounds.py"]
async fn rounds() {
    drive_rounds(&[0]).await;
}

#[tokio::test]
#[ignore = "requires the stock CometBFT test built by recovery_rounds.py"]
async fn later_rounds() {
    drive_rounds(&[1, 2, 3, 4]).await;
}

#[tokio::test]
#[ignore = "requires the stock CometBFT test built by recovery_confirm.py"]
async fn confirm() {
    let fx = handshake::fixture();
    let mut native = Vec::new();
    for old in 0..=1 {
        for route in [0, 4, 5, 7, 8] {
            for after in [2, 10] {
                for arrival in 0..=2 {
                    native.push(vec![old, route, after, arrival]);
                }
            }
        }
    }
    for input in schedules(native) {
        let [old, route, after, arrival]: [u64; 4] = input.try_into().unwrap();
        assert!(old <= 1);
        let dir = tempfile::tempdir().unwrap();
        let plan = [3, 0, route, after, 0];
        timeout(
            Duration::from_secs(30),
            compare(&fx, dir.path(), &plan, Exercise::Confirm(old, arrival)),
        )
        .await
        .expect("successor timeout");
    }
}

#[tokio::test]
#[ignore = "requires the stock CometBFT test built by recovery_fresh.py"]
async fn fresh() {
    let fx = handshake::fixture();
    let mut native = Vec::new();
    for old in 0..=1 {
        for after in [2, 4, 6, 8, 10] {
            for route in 0..=8 {
                native.push(vec![old, 0, route, after, 0]);
                if after > 2 || matches!(route, 0 | 4) {
                    native.push(vec![old, 1, route, after, 0]);
                }
                if after > 2 && (3..=6).contains(&route) {
                    native.push(vec![old, 1, route, after, 1]);
                }
                if after > 2 && route >= 6 {
                    native.push(vec![old, 1, route, after, 2]);
                }
            }
        }
    }
    for mut plan in schedules(native) {
        let dir = tempfile::tempdir().unwrap();
        assert_eq!(plan.len(), 5);
        let old = std::mem::replace(&mut plan[0], 3);
        assert!(old <= 1);
        timeout(Duration::from_secs(30), compare(&fx, dir.path(), &plan, Exercise::Rebuild(old)))
            .await
            .expect("fresh proposal timeout");
    }
}

#[tokio::test]
#[ignore = "requires the stock CometBFT test built by recovery_quorum.py"]
async fn replay() {
    let fx = handshake::fixture();
    let mut native = vec![];
    for profile in [1, 2] {
        native.push(vec![profile, 4, 4, 4, 0]);
        for a in 1..=3 {
            for b in 0..=3 {
                for c in 0..=3 {
                    native.push(vec![profile, a, b, c, 0]);
                    if [a, b, c].iter().any(|&p| p == 1 || p == 2) {
                        native.push(vec![profile, a, b, c, 1]);
                    }
                    if a >= 2 && b >= 2 && c >= 2 {
                        native.push(vec![profile, a, b, c, 2]);
                        for order in 5..=9 {
                            native.push(vec![profile, a, b, c, order]);
                        }
                        if a == 3 {
                            native.push(vec![profile, a, b, c, 3]);
                            native.push(vec![profile, a, b, c, 4]);
                        }
                    }
                }
            }
        }
    }
    for plan in schedules(native) {
        let dir = tempfile::tempdir().unwrap();
        timeout(Duration::from_secs(30), compare(&fx, dir.path(), &plan, Exercise::Single(None)))
            .await
            .expect("three-node timeout");
    }
}

#[tokio::test]
#[ignore = "requires the stock CometBFT test built by recovery_quorum.py"]
async fn replace_children() {
    let fx = handshake::fixture();
    let mut native = vec![];
    for power in [1, 2] {
        for old in [0, 1] {
            for [a, b, c, route] in [
                [1, 0, 0, 0],
                [1, 2, 2, 0],
                [2, 1, 0, 1],
                [3, 2, 2, 2],
                [3, 2, 2, 4],
                [3, 3, 3, 0],
                [3, 3, 3, 9],
                [4, 4, 4, 0],
            ] {
                native.push(vec![power, a, b, c, route, old]);
            }
        }
    }
    for mut plan in schedules(native) {
        let dir = tempfile::tempdir().unwrap();
        let old = plan.pop().unwrap();
        assert!(old <= 1);
        timeout(
            Duration::from_secs(30),
            compare(&fx, dir.path(), &plan, Exercise::Single(Some(old))),
        )
        .await
        .expect("sibling replacement timeout");
    }
}
