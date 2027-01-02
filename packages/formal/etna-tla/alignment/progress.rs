//! Resume signed consensus at the unsettled limit on two independent L1 views.
use super::*;
use crate::{EtnaEnvelope, app::trust::TrustPhase, rules, store::AppState, test_utils::test_key};
use roster_wire::Roster;
use serde_json::json;
use successor::NextBlock;
use tendermint::{abci::types::BlockSignatureInfo, block::BlockIdFlag};

pub(super) struct Probe {
    fx: Fixture,
    pin: u64,
    path: u64,
    schedule: u64,
    is_a: bool,
    history: Vec<AppState>,
    next: Option<NextBlock>,
    prepared: Option<B256>,
    checked: Option<(B256, u128)>,
    status_reads: usize,
    handshake: bool,
}

impl Probe {
    pub(super) fn new(fx: &Fixture, pin: u64, path: u64, schedule: u64, is_a: bool) -> Self {
        Self {
            fx: fx.clone(),
            pin,
            path,
            schedule,
            is_a,
            history: Vec::new(),
            next: None,
            prepared: None,
            checked: None,
            status_reads: 0,
            handshake: false,
        }
    }

    // Commit prunes below the new checkpoint. A held worker may still
    // match 128, so retain the original hashes independently of the store.
    fn check_history(&self, app: &Node) {
        let state = app.state().unwrap();
        let floor = state.last_height - 4;
        assert_eq!(state.retained_floor(), floor);
        assert_eq!(
            app.store.state_heights().unwrap(),
            (floor..=state.last_height).collect::<Vec<_>>()
        );
        for old in &self.history {
            if old.last_height >= floor {
                assert_eq!(app.store.load_at(old.last_height).unwrap().as_ref(), Some(old));
            }
            assert_eq!(app.engine().state().chain[&old.last_height].hash_slow(), old.parent.hash);
        }
    }

    fn restarting(&self, head: u64) -> bool {
        !self.is_a && self.schedule >= 9 && head == 133
    }

    async fn echo(&mut self, app: &mut Node, command: &str) -> Result<Response, AbciError> {
        let parent = app.state().unwrap();
        let height = parent.last_height + 1;
        let checkpoint = height - 4;
        let next = parent.anchor.number + 1;
        let finalized = app.l1().state().finalized;
        match command {
            "progress/include" => {
                assert!(matches!(height, 133 | 134));
                assert_eq!(finalized, parent.anchor.number);
                assert!(!app.l1().state().headers.contains_key(&next));
                let target = InboxStorage {
                    min_total_stake: U256::from(1),
                    ..landed(app, &self.fx, checkpoint)
                };
                insert(app.l1(), &self.fx, next, &target, checkpoint - 1, None);
                assert_eq!(app.l1().state().finalized, finalized);
                self.prepared = None;
                self.checked = None;
            }
            "progress/final" => {
                assert_eq!(finalized, parent.anchor.number);
                assert!(app.l1().state().headers.contains_key(&next));
                if self.restarting(parent.last_height) {
                    assert!(self.handshake && app.halt.is_none());
                } else if self.is_a == (height == 133) {
                    assert_eq!(app.halt.as_deref(), Some("back_pressure"));
                }
                app.l1().set_finalized(next);
                assert!(self.next.replace(NextBlock::new(next, checkpoint)).is_none());
            }
            "progress/poll" => {
                assert!((2..=10).contains(&self.schedule));
                assert_eq!(finalized, next);
                read_record(app, false, checkpoint, next).await?;
                assert_eq!(app.trust.target.as_ref().unwrap().l1_number, next);
            }
            "progress/missing" | "progress/latest" => {
                let missing = command == "progress/missing";
                assert_eq!(self.schedule, 1);
                assert_eq!((parent.last_height, parent.retained_floor()), (134, 130));
                assert_eq!(finalized, self.pin + 2);
                let retry = self.is_a && !missing;
                assert_eq!(
                    app.trust.target.as_ref().unwrap().height,
                    if retry { 130 } else { 128 }
                );
                assert_eq!(app.trust.is_ready(), !retry);
                let start = app.engine().calls().len();
                read_record(app, missing, 130, finalized).await?;
                assert_eq!(app.trust.target.as_ref().unwrap().l1_number, finalized);
                assert_eq!(app.trust.is_ready(), !missing);
                assert!(NextBlock::writes_since(app, start).is_empty());
                self.check_history(app);
            }
            "progress/reopen" => {
                assert!(self.restarting(parent.last_height));
                assert_eq!((self.status_reads, finalized), (1, self.pin + 1));
                assert_eq!(app.halt.as_deref(), Some("back_pressure"));
                assert!(self.prepared.is_none() && self.checked.is_none() && self.next.is_none());
                *app = restart::reopen_committed(app).await;
                assert!(app.halt.is_none());
                self.check_history(app);
            }
            "progress/reopen-missing" | "progress/reopen-ready" => {
                assert!(self.restarting(parent.last_height));
                let missing = command == "progress/reopen-missing";
                assert_eq!(self.status_reads, if missing { 2 } else { 3 });
                assert_eq!(finalized, self.pin + 1);
                let start = app.engine().calls().len();
                read_record(app, missing, 129, finalized).await?;
                assert_eq!(app.trust.target.as_ref().unwrap().l1_number, finalized);
                assert_eq!(app.trust.is_ready(), !missing);
                assert!(NextBlock::writes_since(app, start).is_empty());
                self.check_history(app);
            }
            "progress/read" => {}
            _ => panic!("unexpected progress command {command}"),
        }
        let (tip, finalized) = {
            let l1 = app.l1().state();
            (*l1.headers.last_key_value().unwrap().0, l1.finalized)
        };
        let cut = |number| self.fx.anchor_state(app.l1(), number).inbox.last_checkpoint_height;
        let state = app.state().unwrap();
        let target_height = if let Some(target) = &app.trust.target {
            let known = &self.history[(target.height - 128) as usize];
            assert_eq!(target.l1_hash, app.l1().state().headers[&target.l1_number].hash());
            assert_eq!(target.hash, known.parent.hash);
            if app.trust.is_ready() {
                assert_eq!(target.comet_hash, Some(known.last_comet_hash));
                assert!(app.trust.reason.is_none());
            } else {
                if self.restarting(state.last_height) {
                    assert_eq!(target.height, 129);
                } else {
                    assert!(self.is_a && self.schedule == 1 && state.last_height == 134);
                    assert_eq!(target.height, 130);
                }
                assert!(target.comet_hash.is_none());
                assert!(app.trust.reason.as_ref().unwrap().contains("record unavailable"));
            }
            target.height
        } else {
            assert!(self.restarting(state.last_height));
            assert_eq!(command, "progress/reopen");
            0
        };
        let message = json!({
            "height": state.last_height, "checkpoint": state.anchor.inbox.last_checkpoint_height,
            "included": cut(tip), "finalized": cut(finalized), "target": target_height,
            "ready": u64::from(app.trust.is_ready()),
            "miss": self.checked.map_or(3, |(_, miss)| miss),
            "hash": self.checked.as_ref().map(|(hash, _)| hash.as_slice()),
        })
        .to_string();
        Ok(Response::Echo(response::Echo { message }))
    }

    pub(super) async fn handle(
        &mut self,
        app: &mut Node,
        req: Request,
        roster: &Roster,
    ) -> Result<Response, AbciError> {
        let parent = app.state().unwrap().clone();
        if self.history.is_empty() {
            assert_eq!((parent.last_height, parent.anchor.number), (132, self.pin));
            self.history = (128..=132).map(|h| app.store.load_at(h).unwrap().unwrap()).collect();
            self.check_history(app);
        }
        let height = parent.last_height + 1;
        let checkpoint = height - 4;
        let pin = parent.anchor.number + 1;
        let proposer = self.is_a == (height == 133);
        let finalized = app.l1().state().finalized;
        let l1_start = app.l1().state().calls.len();
        let polling = matches!(&req, Request::Echo(e) if matches!(e.message.as_str(),
            "progress/poll" | "progress/missing" | "progress/latest" |
            "progress/reopen-missing" | "progress/reopen-ready"));
        let committing = matches!(&req, Request::Commit);
        let pending = app.pending.clone();
        if matches!(&req, Request::PrepareProposal(_) | Request::ProcessProposal(_)) &&
            finalized == pin
        {
            let target = app.trust.target.as_ref().unwrap();
            assert_eq!(target.height, if self.schedule == 1 { 128 } else { checkpoint });
        }
        let reply = match &req {
            Request::Flush => app.handle(req).await?,
            Request::Echo(e) => self.echo(app, &e.message).await?,
            Request::Query(q) if q.path == b"/status" && self.restarting(parent.last_height) => {
                let reply = app.handle(req).await?;
                let Response::Query(ref query) = reply else { unreachable!() };
                let status: crate::app::Status = serde_json::from_slice(&query.value).unwrap();
                let phases = [
                    TrustPhase::Ready,
                    TrustPhase::Acquiring,
                    TrustPhase::CatchingUp,
                    TrustPhase::Ready,
                ];
                assert_eq!(status.trust_phase, phases[self.status_reads]);
                self.status_reads += 1;
                reply
            }
            Request::Info(_) if self.restarting(parent.last_height) => {
                assert_eq!(self.status_reads, 4);
                assert!(app.trust.is_ready() && !self.handshake);
                let start = app.engine().calls().len();
                let reply = app.handle(req).await?;
                let Response::Info(ref info) = reply else { unreachable!() };
                assert_eq!(info.last_block_height.value(), parent.last_height);
                assert_eq!(info.last_block_app_hash.as_bytes(), parent.parent.hash.as_slice());
                assert!(NextBlock::writes_since(app, start).is_empty());
                self.handshake = true;
                reply
            }
            Request::PrepareProposal(p) => {
                assert!(proposer && self.prepared.is_none());
                assert_eq!(p.height.value(), height);
                // Keep the inherited anchor fresh and restore off-interval
                // production policy so the limit alone forces the move.
                app.opts.anchor_interval = AppOptions::default().anchor_interval;
                app.opts.anchor_hold = AppOptions::default().anchor_hold;
                assert_ne!(height % app.opts.anchor_interval, 0);
                let ts = rules::block_timestamp(
                    parent.parent.timestamp,
                    crate::app::unix_secs(p.time),
                    parent.anchor.timestamp,
                );
                rules::check_anchor_freshness(ts, parent.anchor.timestamp, parent.max_anchor_age)
                    .unwrap();
                app.engine().state().calls.clear();
                let reply = if finalized == pin {
                    self.next.as_mut().unwrap().handle(app, req, Some(roster)).await?
                } else {
                    assert_eq!(finalized, parent.anchor.number);
                    app.handle(req).await?
                };
                let Response::PrepareProposal(ref block) = reply else { unreachable!() };
                assert!(NextBlock::writes_since(app, 0).is_empty());
                assert_eq!(app.l1().calls()[l1_start], L1Call::Finalized);
                let builds = app
                    .engine()
                    .calls()
                    .iter()
                    .filter(|c| matches!(c, EngineCall::BuildBlock { .. }))
                    .count();
                if finalized == pin {
                    assert_eq!(builds, 1);
                    assert!(app.halt.is_none());
                    assert_eq!(block.txs.len(), 1);
                    let env = EtnaEnvelope::decode(&block.txs[0]).unwrap();
                    assert_eq!(env.anchor, Some(self.fx.anchor_witness(app.l1(), pin)));
                    self.prepared = Some(env.block.header.hash_slow());
                } else {
                    assert_eq!(builds, 0);
                    assert!(block.txs.is_empty());
                    assert_eq!(app.halt.as_deref(), Some("back_pressure"));
                }
                reply
            }
            Request::ProcessProposal(p) => {
                assert_eq!(finalized, pin);
                assert_eq!(p.height.value(), height);
                assert_eq!(p.txs.len(), 1);
                let env = EtnaEnvelope::decode(&p.txs[0]).unwrap();
                assert_eq!(env.anchor, Some(self.fx.anchor_witness(app.l1(), pin)));
                let id = p.hash;
                let votes = &p.proposed_last_commit.as_ref().unwrap().votes;
                // H134 uses B's live LastCommit. A's late vote can reach
                // it by direct delivery (5) or consensus WAL replay (8 or 10).
                let absent = match height {
                    133 => matches!(self.path, 2 | 4),
                    134 => matches!(self.schedule, 3 | 6 | 7 | 9),
                    _ => unreachable!(),
                };
                let a = test_key(1).address().into_array();
                let flag = if absent { BlockIdFlag::Absent } else { BlockIdFlag::Commit };
                let vote = votes.iter().find(|v| v.validator.address == a).unwrap();
                assert_eq!(vote.sig_info, BlockSignatureInfo::Flag(flag));
                // NextBlock starts a new call log on the receiver. On the
                // proposer keep the seat read made during preparation.
                let start = if proposer { app.engine().calls().len() } else { 0 };
                let reply = self.next.as_mut().unwrap().handle(app, req, Some(roster)).await?;
                let reads: Vec<_> = app
                    .l1()
                    .calls()
                    .into_iter()
                    .skip(l1_start)
                    .filter(|c| matches!(c, L1Call::Finalized | L1Call::CanonicalHash(_)))
                    .collect();
                assert_eq!(reads, [L1Call::Finalized, L1Call::CanonicalHash(pin)]);
                let ancestry: Vec<_> = app
                    .engine()
                    .calls()
                    .into_iter()
                    .skip(start)
                    .filter_map(|c| match c {
                        EngineCall::HeaderByNumber(h) => Some(h),
                        _ => None,
                    })
                    .collect();
                assert_eq!(ancestry, [checkpoint]);
                let cached = app.verdicts.get(&id).unwrap();
                assert_eq!(cached.anchor, self.fx.anchor_state(app.l1(), pin));
                let header = &cached.block.header;
                let hash = header.hash_slow();
                assert_eq!(hash, env.block.header.hash_slow());
                assert_eq!(self.prepared, proposer.then_some(hash));
                let miss = rules::decode_extra_data(&header.extra_data).unwrap().miss_bitmap;
                assert_eq!(miss, u128::from(absent && roster.profile == 1));
                assert!(self.checked.replace((hash, miss)).is_none());
                reply
            }
            Request::FinalizeBlock(p) => {
                assert_eq!(finalized, pin);
                assert!(pending.is_none());
                assert!(app.verdicts.get(&p.hash).is_some());
                let reply = self.next.as_mut().unwrap().handle(app, req, Some(roster)).await?;
                let pending = app.pending.as_ref().unwrap();
                assert_eq!(pending.anchor, self.fx.anchor_state(app.l1(), pin));
                assert_eq!(pending.parent.hash, self.checked.unwrap().0);
                assert_eq!(
                    pending.anchor.inbox.last_checkpoint_hash,
                    self.history[(checkpoint - 128) as usize].parent.hash
                );
                reply
            }
            Request::Commit => {
                let reply = self.next.take().unwrap().handle(app, req, Some(roster)).await?;
                self.history.push(app.state().unwrap().clone());
                self.check_history(app);
                reply
            }
            _ => panic!("unexpected progress request {req:?}"),
        };
        if !polling {
            for call in &app.l1().calls()[l1_start..] {
                if let L1Call::AccountWitness { slots, .. } = call {
                    for h in 129..=130 {
                        let record = inbox::landing_record_slots(h);
                        assert!(!record.iter().any(|slot| slots.contains(slot)));
                    }
                }
            }
        }
        if !committing {
            assert_eq!(app.state(), Some(&parent));
            assert!(app.store.load_at(height).unwrap().is_none());
        }
        if !matches!(reply, Response::FinalizeBlock(_) | Response::Commit(_)) {
            assert_eq!(app.pending, pending);
        }
        // The EL advances on FinalizeBlock. Until Commit the previous
        // ABCI state remains visible in memory and on disk.
        let el = app.pending.as_ref().or(app.state()).unwrap();
        let engine = app.engine().state();
        let (number, header) = engine.chain.last_key_value().unwrap();
        assert_eq!((*number, header.hash_slow()), (el.last_height, el.parent.hash));
        assert_eq!(app.store.load().unwrap().as_ref(), app.state());
        Ok(reply)
    }
}
