//! Observe a single peer across interrupted H131 application, startup,
//! the stock Comet handshake and the next committed settlement.
use super::*;
use crate::{envelope::AnchorWitness, l1::verify_anchor_witness, types::AnchorState};
use std::{future::poll_fn, pin::pin};

// Read the selected tip independently of the finalized pointer. The
// reference is the anchor actually decided by the two unaffected peers.
fn tip(l1: &MockL1, address: Address, b: &AnchorState) -> [u64; 3] {
    let view = l1.state();
    let (&n, header) = view.headers.last_key_value().unwrap();
    assert!(n == b.number || n == b.number + 1);
    let witness = AnchorWitness {
        l1_header: header.clone(),
        inbox: view.states[&n].witness(address, &inbox::anchor_slots()),
    };
    let anchor = verify_anchor_witness(&witness, address).unwrap();
    let branch = if n > b.number {
        assert_eq!(view.headers[&b.number].hash(), b.hash);
        let mut child = l1_header(n, Fixture::l1_timestamp(n));
        child.parent_hash = b.hash;
        child.state_root = anchor.state_root;
        assert_eq!(header, &RawL1Header::from(&child));
        0
    } else if anchor.hash == b.hash {
        assert_eq!(&anchor, b);
        0
    } else {
        let mut sibling = l1_header(n, Fixture::l1_timestamp(n));
        sibling.parent_hash = view.headers[&(n - 1)].hash();
        sibling.beneficiary = Address::repeat_byte(3);
        sibling.state_root = anchor.state_root;
        assert_eq!(header, &RawL1Header::from(&sibling));
        if anchor.state_root == b.state_root { 2 } else { 1 }
    };
    [branch, anchor.inbox.last_checkpoint_height, view.finalized - (b.number - 1)]
}

// Install the same linked landing whether the observer sees it before
// reopening, during replay, or immediately before the next proposal.
fn finalize_child(l1: &MockL1, address: Address, pin: u64, store: &Store) {
    let next = store.load_at(EPOCH_BOUNDARY).unwrap().unwrap();
    include(l1, address, pin + 1, &next, false);
    l1.set_finalized(pin + 2);
}

// read_record clears the L1 log immediately before refreshing trust.
// Inspect just that refresh for any extra read of the previous landing.
async fn refresh_checkpoint(app: &mut Node, missing: bool, height: u64, pin: u64) {
    read_record(app, missing, height, pin).await.unwrap();
    if height == EPOCH_BOUNDARY {
        let previous = inbox::landing_record_slots(FIRST);
        for call in app.l1().calls() {
            if let L1Call::AccountWitness { slots, .. } = call {
                assert!(previous.iter().all(|slot| !slots.contains(slot)));
            }
        }
    }
}

#[derive(Default)]
struct Trace {
    first: Option<AppState>,
    decided: Option<(request::FinalizeBlock, response::FinalizeBlock, AppState)>,
    live: u64,
    replayed: u64,
    advanced: u64,
    saved: bool,
    reopened: bool,
    infos: usize,
    accepted: Option<bool>,
    polls: u64,
    fcu: Option<[u64; 2]>,
    samples: Vec<[u64; 16]>,
}

pub(super) struct Trial {
    mode: u64,
    target: u64,
    stop: u64,
    sibling: u64,
    advance: u64,
    trace: Mutex<Trace>,
}

impl Trial {
    pub(super) fn new(mode: u64, target: u64, stop: u64, sibling: u64, advance: u64) -> Arc<Self> {
        Arc::new(Self { mode, target, stop, sibling, advance, trace: Mutex::default() })
    }

    pub(super) fn first(&self) -> AppState {
        self.trace.lock().unwrap().first.clone().unwrap()
    }

    pub(super) fn lagging(&self, bit: u64) -> bool {
        bit == self.target && self.sibling != 0
    }

    pub(super) fn unmatched(&self) -> bool {
        self.advance == 3
    }

    fn check_reopened(&self, app: &Node, pin: u64) {
        if self.unmatched() {
            let target = app.trust.target.as_ref().unwrap();
            assert!(!app.trust.is_ready() && target.comet_hash.is_none());
            assert!(app.trust.reason.as_ref().unwrap().contains("record unavailable"));
            assert_eq!(
                (target.generation, target.height, target.l1_number),
                (1, EPOCH_BOUNDARY, pin + 2)
            );
            assert_eq!(target.l1_hash, app.l1().state().headers[&(pin + 2)].hash());
            assert_eq!(
                target.hash,
                app.store.load_at(EPOCH_BOUNDARY).unwrap().unwrap().parent.hash
            );
        } else if self.advance == 2 {
            check_target(app, pin + 2, EPOCH_BOUNDARY);
        } else if self.sibling != 0 {
            check_target(app, pin, CHECKPOINT);
        } else {
            check_target(app, pin + 1, FIRST);
        }
    }

    // The finality barrier advances the validators only. Keep this
    // observer at the common parent through the proposal.
    pub(super) async fn wait_at_parent(&self, app: &mut Node, pin: u64, barrier: bool) {
        let before = app.store.load().unwrap().unwrap();
        assert_eq!((before.last_height, before.anchor.number), (LIMIT, pin));
        assert_eq!(app.l1().state().finalized, pin);
        if !barrier {
            assert!(!app.l1().state().headers.contains_key(&(pin + 1)));
            let mut header = l1_header(pin + 1, Fixture::l1_timestamp(pin + 1));
            header.parent_hash = before.anchor.hash;
            header.beneficiary = Address::repeat_byte(3);
            let state = if self.sibling == 1 {
                app.l1().state().states[&pin].clone()
            } else {
                landing_image(
                    app.l1(),
                    app.params.inbox,
                    pin,
                    &app.store.load_at(FIRST).unwrap().unwrap(),
                )
            };
            app.l1().insert_block(header, state);
        }
        assert!(matches!(app.own_anchor(pin + 1).await, Err(AbciError::L1Pending(_))));
        app.refresh_trust().await.unwrap();
        check_target(app, pin, CHECKPOINT);
        assert!(app.pending.is_none() && app.verdicts.0.is_empty());
        assert_eq!(app.state(), Some(&before));
        assert_eq!(app.store.load().unwrap().as_ref(), Some(&before));
        assert_eq!(app.store.state_heights().unwrap(), (CHECKPOINT..=LIMIT).collect::<Vec<_>>());
    }

    pub(super) fn process(&self, app: &Node, bit: u64, height: u64, out: &Response, before: usize) {
        let accepted = matches!(out, Response::ProcessProposal(response::ProcessProposal::Accept));
        if height == LAST && self.lagging(bit) {
            assert!(matches!(out, Response::ProcessProposal(response::ProcessProposal::Reject)));
            assert_eq!(app.halt.as_deref(), Some("anchor_not_final"));
            assert_eq!(&app.l1().calls()[before..], &[L1Call::Finalized]);
            assert!(app.pending.is_none() && app.verdicts.0.is_empty());
            assert_eq!(app.store.load().unwrap().as_ref(), app.state());
        } else {
            assert!(accepted);
        }
        if bit == self.target {
            assert!(self.trace.lock().unwrap().accepted.replace(accepted).is_none());
        }
    }

    // If the observer still sees the parent finalized, keep one cold
    // FinalizeBlock pending across two distinct reads. In every case
    // require canonicality of the decided anchor at its original height.
    pub(super) async fn replay(
        &self,
        app: &mut Node,
        req: request::FinalizeBlock,
        parent: &AppState,
    ) -> Result<Response, AbciError> {
        if self.sibling == 0 {
            return app.handle(Request::FinalizeBlock(req)).await;
        }
        let b = self.trace.lock().unwrap().decided.as_ref().unwrap().2.anchor.clone();
        let pin = parent.anchor.number;
        assert_eq!(b.number, pin + 1);
        self.check_reopened(app, pin);
        let (l1, engine, store) = (app.l1.clone(), app.engine.clone(), app.store.clone());
        let address = app.params.inbox;
        let expected_polls = if self.advance < 2 { 2 } else { 0 };
        if expected_polls == 0 {
            assert_eq!(tip(&l1, address, &b), [0, EPOCH_BOUNDARY, 2]);
        }
        let mut start = l1.state().calls.len();
        let before = engine.state().calls.len();
        let mut polls = 0;
        let mut future = pin!(app.handle(Request::FinalizeBlock(req)));
        let out = poll_fn(|cx| {
            let result = future.as_mut().poll(cx);
            if result.is_pending() &&
                polls < expected_polls &&
                l1.calls()[start..] == [L1Call::Finalized, L1Call::Header(pin)]
            {
                let [branch, _, finalized] = tip(&l1, address, &b);
                assert_eq!(finalized, 0);
                assert_eq!(l1.state().headers[&pin].hash(), parent.anchor.hash);
                assert_eq!(engine.state().calls.len(), before);
                let el = engine.state();
                let (&h, header) = el.chain.last_key_value().unwrap();
                assert_eq!((h, header.hash_slow()), (LIMIT, parent.parent.hash));
                assert_eq!(store.load().unwrap().as_ref(), Some(parent));
                assert_eq!(
                    store.state_heights().unwrap(),
                    (CHECKPOINT..=LIMIT).collect::<Vec<_>>()
                );
                assert!(store.fatal_evidence().unwrap().is_none());
                if polls == 0 {
                    assert_eq!(branch, self.sibling);
                    include(&l1, address, pin, &store.load_at(FIRST).unwrap().unwrap(), true);
                    assert_eq!(l1.state().headers[&b.number].hash(), b.hash);
                    assert_eq!(l1.state().finalized, pin);
                } else {
                    assert_eq!(branch, 0);
                    if self.advance == 1 {
                        finalize_child(&l1, address, pin, &store);
                    } else {
                        l1.set_finalized(pin + 1);
                    }
                }
                start += 2;
                polls += 1;
            }
            result
        })
        .await?;
        assert_eq!(polls, expected_polls);
        assert!(
            l1.calls()[start..].starts_with(&[L1Call::Finalized, L1Call::CanonicalHash(pin + 1)])
        );
        let expected_tip = if self.advance == 0 { [0, FIRST, 1] } else { [0, EPOCH_BOUNDARY, 2] };
        assert_eq!(tip(&l1, address, &b), expected_tip);
        self.trace.lock().unwrap().polls = polls;
        Ok(out)
    }

    pub(super) async fn info(
        &self,
        app: &mut Node,
        bit: u64,
        req: Request,
    ) -> Result<Response, AbciError> {
        assert_eq!(bit, self.target);
        let reply = app.handle(req).await?;
        let Response::Info(status) = &reply else { unreachable!() };
        // A file can already exist at 131 while the process still reports
        // its live state at 130. Info consults that state and its EL block.
        let state = app.state().unwrap();
        assert_eq!(status.last_block_height.value(), state.last_height);
        assert_eq!(status.last_block_app_hash.as_bytes(), state.parent.hash.as_slice());
        self.trace.lock().unwrap().infos += 1;
        Ok(reply)
    }

    pub(super) async fn decide(
        &self,
        app: &mut Node,
        bit: u64,
        history: &snapshot::History,
        req: request::FinalizeBlock,
    ) -> Result<Response, AbciError> {
        let height = req.height.value();
        assert!(matches!(height, LAST | SUCCESSOR));
        let replay = height == LAST && self.trace.lock().unwrap().reopened;
        if replay {
            assert_eq!(bit, self.target);
            assert!(app.verdicts.0.is_empty() && app.pending.is_none());
            assert_eq!(self.trace.lock().unwrap().samples.len(), 2);
        }
        assert_eq!(app.verdicts.get(&req.hash).is_none(), replay);
        let start = app.engine().state().calls.len();
        let out = apply(app, self.mode, history, req.clone(), None, replay.then_some(self)).await?;
        if bit == self.target {
            // Count only this FinalizeBlock's writes, excluding startup FCUs.
            let writes = successor::NextBlock::writes_since(app, start);
            let Some(EngineCall::Forkchoice { safe, finalized, .. }) = writes.last() else {
                panic!("missing FinalizeBlock forkchoice");
            };
            let engine = app.engine().state();
            let resolve = |hash: &B256| {
                if *hash == B256::ZERO {
                    return 0;
                }
                engine
                    .chain
                    .iter()
                    .rev()
                    .find(|(_, block)| block.hash_slow() == *hash)
                    .unwrap()
                    .0
                    .to_owned()
            };
            let fcu = [resolve(safe), resolve(finalized)];
            assert!(self.trace.lock().unwrap().fcu.replace(fcu).is_none());
        }
        if height == SUCCESSOR {
            return Ok(out);
        }
        let Response::FinalizeBlock(reply) = &out else { unreachable!() };
        let pending = app.pending.as_ref().unwrap();
        let mut trace = self.trace.lock().unwrap();
        // The two unaffected peers finalize first. Their actual request,
        // response and next state must also hold on a cold replay.
        if let Some((original, result, state)) = &trace.decided {
            assert_eq!((&req, reply, pending), (original, result, state));
        } else {
            assert_ne!(bit, self.target);
            trace.decided = Some((req, reply.clone(), pending.clone()));
        }
        let mask = if replay { &mut trace.replayed } else { &mut trace.live };
        assert_eq!(*mask & bit, 0);
        *mask |= bit;
        Ok(out)
    }

    pub(super) async fn echo(&self, app: &mut Node, bit: u64, pin: u64, command: &str) {
        if command == "store/next" {
            self.advance(app, bit, pin).await;
            return;
        }
        assert_eq!(bit, self.target);
        match command {
            "store/save" => {
                // Materialize exactly the image between save and prune in
                // Commit, without changing the live state or answering Commit.
                assert_eq!(self.stop, 3);
                let pending = app.pending.as_ref().unwrap();
                assert_eq!(pending.last_height, LAST);
                assert_eq!(app.state().unwrap().last_height, LIMIT);
                assert_eq!(app.store.load().unwrap().as_ref(), app.state());
                app.store.save(pending).unwrap();
                assert_eq!(app.store.load().unwrap().as_ref(), Some(pending));
                assert_eq!(
                    app.store.state_heights().unwrap(),
                    (CHECKPOINT..=LAST).collect::<Vec<_>>()
                );
                self.trace.lock().unwrap().saved = true;
            }
            "store/reopen" => {
                let disk = app.store.load().unwrap().unwrap();
                let retained = app.store.state_heights().unwrap();
                let doc = generation::published(app);
                let l1 = MockL1::default();
                *l1.state() = std::mem::take(&mut *app.l1().state());
                *app = generation::boot(
                    l1,
                    app.engine().reopen(),
                    app.params.clone(),
                    app.store.clone(),
                )
                .await;
                assert_eq!(app.state(), Some(&disk));
                assert_eq!(generation::published(app), doc);
                assert!(app.pending.is_none() && app.verdicts.0.is_empty());
                let (checkpoint, finalized) = if self.advance >= 2 {
                    assert_eq!(app.l1().state().finalized, pin);
                    include(
                        app.l1(),
                        app.params.inbox,
                        pin,
                        &app.store.load_at(FIRST).unwrap().unwrap(),
                        true,
                    );
                    finalize_child(app.l1(), app.params.inbox, pin, &app.store);
                    (EPOCH_BOUNDARY, pin + 2)
                } else if self.sibling == 0 {
                    (FIRST, pin + 1)
                } else {
                    (CHECKPOINT, pin)
                };
                assert_eq!(app.l1().state().finalized, finalized);
                refresh_checkpoint(app, self.unmatched(), checkpoint, finalized).await;
                self.check_reopened(app, pin);
                assert_eq!(app.store.state_heights().unwrap(), retained);
                let mut trace = self.trace.lock().unwrap();
                assert_eq!((trace.samples.len(), trace.infos), (1, 1));
                assert!(!trace.reopened);
                trace.reopened = true;
            }
            "store/sample" => self.sample(app, pin),
            _ => panic!("unexpected store command {command}"),
        }
    }

    fn sample(&self, app: &Node, pin: u64) {
        let mut trace = self.trace.lock().unwrap();
        let step = trace.samples.len();
        assert_eq!(trace.infos, [0, 1, 3, 4][step]);
        assert_eq!(trace.reopened, step > 0);
        assert_eq!(trace.saved, self.stop == 3);
        let disk = app.store.load().unwrap().unwrap();
        let retained = app.store.state_heights().unwrap();
        let floor = retained[0];
        assert_eq!(retained, (floor..=disk.last_height).collect::<Vec<_>>());
        assert!(app.store.fatal_evidence().unwrap().is_none());
        let local = app.state().unwrap();
        if step == 0 && trace.saved {
            assert_eq!(app.pending.as_ref(), Some(&disk));
            assert_eq!(app.store.load_at(LIMIT).unwrap().as_ref(), Some(local));
        } else {
            assert_eq!(local, &disk);
        }
        if step > 0 {
            assert!(app.pending.is_none() && app.verdicts.0.is_empty());
        }
        let engine = app.engine().state();
        let (&el, header) = engine.chain.last_key_value().unwrap();
        let executed = if el == LAST { &trace.decided.as_ref().unwrap().2 } else { local };
        assert_eq!((el, header.hash_slow()), (executed.last_height, executed.parent.hash));
        let target = app.trust.target.as_ref().unwrap();
        match step {
            0 if self.sibling != 0 => check_target(app, pin, CHECKPOINT),
            0 => check_target(app, pin + 1, FIRST),
            1 | 2 => self.check_reopened(app, pin),
            3 => check_target(app, pin + 2, EPOCH_BOUNDARY),
            _ => unreachable!(),
        }
        let fcu = trace.fcu.take();
        assert_eq!(
            fcu.is_some(),
            match step {
                0 => self.stop >= 1,
                2 => self.stop <= 2,
                3 => true,
                _ => false,
            }
        );
        let [safe, settled] = fcu.unwrap_or_default();
        let [branch, latest, finalized] =
            tip(app.l1(), app.params.inbox, &trace.decided.as_ref().unwrap().2.anchor);
        let polls = std::mem::take(&mut trace.polls);
        let accepted = trace.accepted.take();
        assert_eq!(accepted.is_some(), matches!(step, 0 | 3));
        trace.samples.push([
            disk.last_height,
            local.last_height,
            app.pending.as_ref().map_or(0, |state| state.last_height),
            el,
            disk.anchor.inbox.last_checkpoint_height,
            floor,
            if app.trust.is_ready() { target.height } else { 0 },
            code(&disk),
            branch,
            latest,
            finalized,
            polls,
            u64::from(accepted.unwrap_or(false)),
            target.height,
            safe,
            settled,
        ]);
    }

    pub(super) fn check_floor(&self, app: &Node, bit: u64) {
        // An interrupted save can leave one extra state until a later
        // Commit moves the retained floor again.
        let floor = if bit == self.target && self.stop == 3 { CHECKPOINT } else { FIRST };
        assert_eq!(app.store.state_heights().unwrap(), (floor..=LAST).collect::<Vec<_>>());
    }

    async fn advance(&self, app: &mut Node, bit: u64, pin: u64) {
        self.check_floor(app, bit);
        let disk = app.store.load().unwrap().unwrap();
        assert_eq!(app.state(), Some(&disk));
        assert!(app.pending.is_none() && app.verdicts.0.is_empty());
        let first = app.store.load_at(FIRST).unwrap().unwrap();
        {
            let mut trace = self.trace.lock().unwrap();
            assert_eq!((trace.samples.len(), trace.infos), (3, 4));
            assert_eq!(disk, trace.decided.as_ref().unwrap().2);
            assert_eq!(trace.first.get_or_insert_with(|| first.clone()), &first);
            assert_eq!(trace.advanced & bit, 0);
            trace.advanced |= bit;
        }
        let ahead = bit == self.target && self.advance != 0;
        if ahead {
            assert_eq!(app.l1().state().finalized, pin + 2);
            self.check_reopened(app, pin);
        } else {
            assert_eq!(app.l1().state().finalized, pin + 1);
            if self.lagging(bit) {
                check_target(app, pin, CHECKPOINT);
                read_record(app, false, FIRST, pin + 1).await.unwrap();
            }
            check_target(app, pin + 1, FIRST);
            finalize_child(app.l1(), app.params.inbox, pin, &app.store);
        }
        if !ahead || self.advance != 2 {
            refresh_checkpoint(app, false, EPOCH_BOUNDARY, pin + 2).await;
        }
        check_target(app, pin + 2, EPOCH_BOUNDARY);
        self.check_floor(app, bit);
    }

    pub(super) fn rows(&self, samples: Vec<Vec<u64>>, events: &[Events]) -> Vec<Vec<u64>> {
        let trace = self.trace.lock().unwrap();
        assert_eq!((samples.len(), trace.samples.len(), trace.infos), (4, 4, 5));
        assert_eq!(trace.advanced, 7);
        assert_eq!(trace.live, if self.stop == 0 { 7 ^ self.target } else { 7 });
        assert_eq!(trace.replayed, if self.stop <= 2 { self.target } else { 0 });
        let mut rows = Vec::new();
        for (step, (sample, app)) in samples.into_iter().zip(&trace.samples).enumerate() {
            assert_eq!(sample.len(), 17);
            assert_eq!(sample[0], step as u64);
            assert_eq!(sample[4], app[1]);
            if step == 0 {
                let commits = if self.stop == 3 { 7 ^ self.target } else { 7 };
                let actor = sample[14];
                let waiting = if self.sibling == 0 { 0 } else { self.target };
                assert_eq!(events[5].waiting, waiting);
                let current = 7 ^ waiting;
                assert_eq!(events[5].masks, [0, actor, current, commits, 7, actor, current]);
            } else if step == 3 {
                assert_eq!(events[6].masks, [0, sample[14], 7, 7, 0, 0, 0]);
            }
            let mut row = vec![self.mode, self.target, self.stop, self.sibling, self.advance];
            row.extend(sample);
            row.extend(app);
            rows.push(row);
        }
        rows
    }
}
