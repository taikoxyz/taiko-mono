//! Observe AppService dispatch order with its real trust timer and a paused Tokio clock.
use super::*;
use crate::{
    app::{Status, trust::TrustPhase},
    server::{AbciHandler, AppService},
};
use std::time::Duration;
use tokio::{sync::mpsc, time::timeout};

struct RecordingApp {
    app: Node,
    events: mpsc::UnboundedSender<&'static str>,
}

impl AbciHandler for RecordingApp {
    async fn refresh_trust(&mut self) -> Result<(), AbciError> {
        let result = self.app.refresh_trust().await;
        self.events.send("poll").unwrap();
        result
    }

    async fn handle_request(&mut self, req: Request) -> Result<Response, AbciError> {
        let event = match &req {
            Request::PrepareProposal(_) | Request::ProcessProposal(_) => {
                self.app.engine().state().delay_script.push_back(Duration::from_millis(1500));
                self.events.send("start").unwrap();
                "proposal"
            }
            Request::Query(_) => "status",
            _ => panic!("unexpected request"),
        };
        let reply = self.app.handle(req).await?;
        self.events.send(event).unwrap();
        Ok(reply)
    }
}

async fn during_proposal(fx: &Fixture, preparing: bool) {
    let dir = tempfile::tempdir().unwrap();
    let (mut app, _, candidate) = reopen(fx, dir.path(), 11).await;
    decide(&mut app, &candidate).await;
    let l1 = app.l1.clone();
    let engine = app.engine.clone();
    let store = app.store.clone();
    let checkpoint = landed(&app, fx, 3);
    advance(&l1, fx, 68, &checkpoint, None);
    let envelope = hand_envelope(&app, Some(fx.anchor_witness(&l1, 68))).encode();
    let request = if preparing {
        Request::PrepareProposal(prepare_req(&app, 6, bft_time(&app)))
    } else {
        Request::ProcessProposal(process_req(&app, 6, bft_time(&app), vec![envelope.clone()]))
    };

    let (events, mut log) = mpsc::unbounded_channel();
    let handler = RecordingApp { app, events: events.clone() };
    let (service, worker) = AppService::spawn(handler, move |reason: &str| {
        assert!(reason.contains(SUPERSEDED));
        events.send("halt").unwrap();
    });
    // Consume the initial tick. During the EL wait, finalize recovery and let
    // the next one-second tick become due before adding the status request.
    assert_eq!(log.recv().await, Some("poll"));
    let first_tick = tokio::time::Instant::now();
    let (proposal, status) = tokio::join!(service.call(request), async {
        assert_eq!(log.recv().await, Some("start"));
        assert!(engine.state().delay_script.is_empty());
        let recovery = InboxStorage { recovery_generation: 1, ..checkpoint };
        advance(&l1, fx, 69, &recovery, None);
        tokio::time::advance(Duration::from_millis(1100)).await;
        assert!(log.is_empty());
        assert!(store.fatal_evidence().unwrap().is_none());
        service.call(Request::Query(request::Query { path: "/status".into() })).await
    });
    match proposal.unwrap() {
        Response::PrepareProposal(r) if preparing => assert_eq!(r.txs, [envelope.0]),
        Response::ProcessProposal(r) if !preparing => {
            assert_eq!(r, response::ProcessProposal::Accept)
        }
        other => panic!("unexpected proposal reply {other:?}"),
    }
    let Response::Query(reply) = status.unwrap() else { panic!("missing status") };
    let status: Status = serde_json::from_slice(&reply.value).unwrap();
    assert_eq!((status.head, status.generation, status.trust_phase), (5, 0, TrustPhase::Ready));
    assert_eq!(status.trust_target.unwrap().l1_number, 68);
    let reason = worker.await.unwrap();
    // Only the EL delay should advance virtual time. Allow for timer rounding.
    let elapsed = first_tick.elapsed();
    assert!(
        (Duration::from_millis(1500)..=Duration::from_millis(1510)).contains(&elapsed),
        "expected the overdue tick at EL completion, got {elapsed:?}"
    );
    assert!(reason.starts_with("checkpoint trust failed"));
    let evidence = store.fatal_evidence().unwrap().unwrap();
    assert!(evidence.contains(SUPERSEDED));
    assert!(reason.contains(&evidence));
    // Handler order is observable regardless of when either caller wakes.
    for expected in ["proposal", "status", "poll", "halt"] {
        assert_eq!(log.recv().await, Some(expected));
    }
    assert_eq!(log.recv().await, None);
}

// Compare the controlled handshake schedules with an idle, fresh worker.
// No ABCI request competes with the first tick and L1 answers immediately.
async fn first_poll_after_restart(fx: &Fixture, persisted: bool) {
    let dir = tempfile::tempdir().unwrap();
    let (mut app, _, candidate) = reopen(fx, dir.path(), 11).await;
    decide(&mut app, &candidate).await;
    poll(&mut app, false, 1).await;
    let checkpoint = landed(&app, fx, 3);
    advance(app.l1(), fx, 68, &checkpoint, None);
    let block = hand_envelope(&app, Some(fx.anchor_witness(app.l1(), 68)));
    let (verdict, request) = judge(&mut app, &block).await;
    assert_eq!(verdict, response::ProcessProposal::Accept);
    finalize(&mut app, finalize_req(&request)).await.unwrap();
    if persisted {
        commit(&mut app).await.unwrap();
    }
    advance(app.l1(), fx, 69, &InboxStorage { recovery_generation: 1, ..checkpoint }, None);
    let store = app.store.clone();
    let fresh = reopen_committed(&app).await;
    drop(app);
    assert_eq!(committed(&fresh)[0], if persisted { 45 } else { 44 });
    assert!(store.fatal_evidence().unwrap().is_none());

    // Use the real App handler directly. Keep the queue open through the halt.
    let (service, worker) = AppService::spawn(fresh, |reason: &str| {
        assert!(reason.contains(SUPERSEDED));
    });
    let reason = timeout(Duration::from_millis(500), worker)
        .await
        .expect("expected the initial tick before the next one-second interval")
        .unwrap();
    drop(service);
    assert!(reason.starts_with("checkpoint trust failed"));
    assert!(store.fatal_evidence().unwrap().unwrap().contains(SUPERSEDED));
    assert_eq!(store.load().unwrap().unwrap().last_height, if persisted { 6 } else { 5 });
    assert_eq!(store.load_at(6).unwrap().is_some(), persisted);
}

// Run inside the paused-clock replay used by both directions of restart.py.
pub(super) async fn check(fx: &Fixture) {
    for preparing in [true, false] {
        timeout(Duration::from_secs(10), during_proposal(fx, preparing)).await.unwrap();
    }
    for persisted in [false, true] {
        timeout(Duration::from_secs(10), first_poll_after_restart(fx, persisted)).await.unwrap();
    }
}
