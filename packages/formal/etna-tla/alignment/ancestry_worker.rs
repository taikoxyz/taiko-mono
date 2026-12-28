//! Replay selected histories through the ABCI worker's own one-second timer.
use super::*;
use crate::server::{AbciHandler, AppService};
use tokio::{sync::mpsc, time::timeout};

struct Timed {
    app: Node,
    pending: Option<Staged>,
    ticks: mpsc::UnboundedSender<(Instant, bool)>,
}

impl AbciHandler for Timed {
    async fn refresh_trust(&mut self) -> Result<(), AbciError> {
        self.app.l1().state().calls.clear();
        self.app.refresh_trust().await?;
        let calls = self.app.l1().calls();
        if let Some(first) = calls.first() {
            assert_eq!(first, &L1Call::Finalized);
        }
        assert!(self.app.l1().state().finalized_script.is_empty());
        self.ticks.send((Instant::now(), !calls.is_empty())).unwrap();
        Ok(())
    }

    async fn handle_request(&mut self, req: Request) -> Result<Response, AbciError> {
        match req {
            Request::FinalizeBlock(req) => {
                let (staged, reply) = Staged::finalize(&mut self.app, req).await?;
                assert!(self.pending.replace(staged).is_none());
                Ok(Response::FinalizeBlock(reply))
            }
            Request::Commit => {
                let staged = self.pending.take().expect("missing FinalizeBlock");
                Ok(Response::Commit(staged.commit(&mut self.app).await?))
            }
            req => {
                let reply = self.app.handle(req).await?;
                if let Some(staged) = &self.pending {
                    staged.check(&self.app);
                }
                Ok(reply)
            }
        }
    }
}

async fn status(service: &AppService) -> Status {
    let req = Request::Query(request::Query { path: "/status".into() });
    let Response::Query(reply) = service.call(req).await.unwrap() else { panic!("missing status") };
    assert_eq!(reply.code, Code::Ok, "{}", reply.log);
    let observed: Status = serde_json::from_slice(&reply.value).unwrap();
    assert_eq!(reply.height.value(), observed.head);
    observed
}

async fn service_info(service: &AppService, saved: &AppState) -> response::Info {
    let req = Request::Info(request::Info {
        version: "0.39.0".into(),
        block_version: 11,
        p2p_version: 9,
        abci_version: "2.2.0".into(),
    });
    let Response::Info(reply) = service.call(req).await.unwrap() else { panic!("missing Info") };
    assert_eq!(reply.last_block_height.value(), saved.last_height);
    assert_eq!(reply.last_block_app_hash.as_bytes(), saved.parent.hash.as_slice());
    reply
}

// A fresh session needs both proofs even if its first finalized read failed.
// A new pin at the same checkpoint can reuse the authenticated record.
fn check_reads(history: &History, l1: &MockL1, step: u64, pin: u64, before: &Status) {
    let calls = l1.calls();
    if step == 6 {
        assert_eq!(calls, [L1Call::Finalized]);
        return;
    }
    let known = before.trust_target.as_ref();
    let mut expected = vec![];
    if known.map(|t| t.l1_number) != Some(pin) {
        expected.push(history.anchor_read(pin));
    }
    let cached =
        known.is_some_and(|t| t.height == history.checkpoint(pin) && t.comet_hash.is_some());
    if step == 4 || (step != 10 && !cached) {
        expected.push(history.record_read(pin));
    }
    let proofs = calls.into_iter().filter(|c| matches!(c, L1Call::AccountWitness { .. }));
    assert_eq!(proofs.collect::<Vec<_>>(), expected);
}

pub(super) async fn replay(
    history: &History,
    steps: &[u64],
    mut pin: u64,
    initial_info: response::Info,
) -> Vec<Status> {
    let [1, rest @ ..] = steps else { panic!("missing startup") };
    let dir = tempfile::tempdir().unwrap();
    let mut app = history.startup(dir.path(), pin).await;
    let mut spans = rest.split(|&step| step == 11).peekable();
    let mut statuses = vec![];
    let mut cursor = FLOOR;
    let mut previous = None;
    let mut failed_tick = None;
    loop {
        let [first, rest @ ..] = spans.next().unwrap() else { panic!("missing initial poll") };
        assert!(matches!(*first, 3 | 6 | 9 | 10 | 12));
        if matches!(*first, 6 | 12) {
            assert!(rest.contains(&3));
        }
        let opened_at = cursor;
        let (l1, engine, store) = (app.l1.clone(), app.engine.clone(), app.store.clone());
        let started = Instant::now();
        if *first == 12 {
            l1.state().proof_delay = Some(PROOF_DELAY);
        }
        let initial_pin = script(&l1, *first, pin);
        let (ticks, mut polls) = mpsc::unbounded_channel();
        let (service, worker) =
            AppService::spawn(Timed { app, pending: None, ticks }, |reason: &str| {
                panic!("{reason}")
            });

        let sample = || async {
            let observed = status(&service).await;
            let saved = store.load().unwrap().unwrap();
            assert_eq!(saved.last_height, observed.head);
            assert_eq!(saved.trust_root, Some(history.imported));
            if steps.contains(&14) {
                service_info(&service, &saved).await;
            }
            history.published_height(dir.path(), opened_at);
            observed
        };

        // On each launch, the biased select serves the queued query before the
        // initially due timer. The first refresh must not inherit a retry delay.
        statuses.push(sample().await);
        let grace = Duration::from_millis(100);
        let saved = store.load().unwrap().unwrap();
        let info = service_info(&service, &saved);
        let ((mut tick, read), current) = if *first == 12 {
            // Wait for the initial timer to enter the proof, then enqueue Info.
            assert!(timeout(PROBE, polls.recv()).await.is_err());
            assert_eq!(l1.calls().last(), Some(&L1Call::CanonicalHash(pin)));
            let reply = history.advance_during_proof(&l1, pin, false, started, info).await;
            pin += 1;
            // The worker must have finished the refresh before answering Info.
            let completed = polls.try_recv().unwrap();
            assert!(completed.0.duration_since(started) >= PROOF_DELAY);
            (completed, reply)
        } else {
            (timeout(grace, polls.recv()).await.unwrap().unwrap(), info.await)
        };
        assert!(read, "missing initial finalized read");
        if let Some(failed) = failed_tick.take() {
            assert!(tick.duration_since(failed) < MATCHED_RETRY);
        }
        assert_eq!(&current, previous.as_ref().unwrap_or(&initial_info));
        let opening = statuses.last().unwrap();
        assert_eq!(opening.trust_phase, TrustPhase::Acquiring);
        assert!(opening.trust_target.is_none());
        check_reads(history, &l1, *first, initial_pin, opening);
        statuses.push(sample().await);

        for &step in rest {
            assert!(polls.is_empty());
            match step {
                2 | 14 | 15 => {
                    if step != 15 {
                        let (request, expected) = &history.peer.above(cursor)[0];
                        let reply =
                            service.call(Request::FinalizeBlock(request.clone())).await.unwrap();
                        assert_eq!(reply, Response::FinalizeBlock(expected.clone()));
                    }
                    if step != 14 {
                        assert!(matches!(
                            service.call(Request::Commit).await.unwrap(),
                            Response::Commit(_)
                        ));
                        cursor += 1;
                    }
                }
                3 | 4 | 6 | 9 => {
                    let retry = failed_tick.take();
                    if let Some(failed) = retry {
                        // The worker still ticks once per second during the pause.
                        let before = statuses.last().unwrap();
                        assert_eq!(before.trust_phase, TrustPhase::Ready);
                        let saved = store.load().unwrap();
                        assert_eq!(MATCHED_RETRY, Duration::from_secs(30));
                        for second in 1..MATCHED_RETRY.as_secs() {
                            advance(Duration::from_secs(1)).await;
                            let (next, read) = timeout(grace, polls.recv()).await.unwrap().unwrap();
                            assert_eq!(next - failed, Duration::from_secs(second));
                            assert!(!read && l1.calls().is_empty());
                            assert_eq!(&sample().await, before);
                            assert_eq!(store.load().unwrap(), saved);
                            tick = next;
                        }
                    }
                    let reported = script(&l1, step, pin);
                    if step == 4 {
                        let slot = inbox::landing_record_slots(history.checkpoint(reported))[0];
                        l1.state().proof_fail_slot =
                            Some((slot, L1Error::Rpc("record unavailable".into())));
                    }
                    advance(Duration::from_secs(1)).await;
                    let (next, read) = timeout(grace, polls.recv()).await.unwrap().unwrap();
                    l1.state().proof_fail_slot = None;
                    assert!(read, "missing finalized read at step {step}");
                    assert!((999..=1001).contains(&(next - tick).as_millis()));
                    if let Some(failed) = retry {
                        assert_eq!(next - failed, MATCHED_RETRY);
                    }
                    tick = next;
                    let before = statuses.last().unwrap();
                    check_reads(history, &l1, step, reported, before);
                    // Unmatched sessions must poll again on the very next tick.
                    if step == 6 && before.trust_phase == TrustPhase::Ready {
                        failed_tick = Some(tick);
                    }
                }
                5 => {
                    pin += 1;
                    l1.set_finalized(pin);
                }
                _ => panic!("unexpected worker step {step}"),
            }
            statuses.push(sample().await);
        }
        let saved = store.load().unwrap().unwrap();
        assert_eq!(saved.last_height, cursor);
        previous = Some(service_info(&service, &saved).await);
        drop(service);
        assert_eq!(worker.await.unwrap(), "the request queue closed");
        assert!(polls.is_empty());
        assert!(store.fatal_evidence().unwrap().is_none());
        if spans.peek().is_none() {
            assert_eq!(cursor, S);
            assert!(failed_tick.is_none());
            return statuses;
        }
        app = history.resume(dir.path(), &l1, &engine, &saved, opened_at).await;
    }
}
