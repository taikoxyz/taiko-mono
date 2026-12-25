use std::{path::Path, time::Duration};

use alloy_primitives::B256;

use super::{
    proposal::{
        bft_time, finalize, finalize_req, hand_envelope, mid_epoch, next_height, process_req,
    },
    recovery_init::{checkpoint, checkpoint_at, document, request, retained},
    *,
};
use crate::{
    app::trust::{MATCHED_RETRY, TrustPhase},
    l1::L1Error,
    test_utils::{Recovery, l1_header, recovery_fixture, test_options},
};

/// The recovery start c of [`recovered`].
const C: u64 = 6;

/// A checkpoint above c that a recovered node has not reached, with its EL and Comet hashes.
const AHEAD: (u64, [B256; 2]) = (12, [B256::repeat_byte(0x12), B256::repeat_byte(0x13)]);

/// Generation 1 after `InitChain` at c, checkpointed at L1 block 120; trust still acquiring.
async fn recovered(dir: &Path) -> (Fixture, Recovery, App<MockL1, MockEngine>) {
    let (fx, l1, engine, w) = recovery_fixture(1, C);
    checkpoint(&fx, &l1, &w, C, retained(&w), 1);
    let mut app = app_with(l1, engine, fx.params.clone(), dir, test_options());
    init_chain(&mut app, request(&document(&fx, &w))).await.unwrap();
    (fx, w, app)
}

async fn trusted(dir: &Path) -> (Fixture, Recovery, App<MockL1, MockEngine>) {
    let (fx, w, mut app) = recovered(dir).await;
    app.refresh_trust().await.unwrap();
    assert_trusted_at_start(&app, "after InitChain");
    (fx, w, app)
}

fn assert_trusted_at_start(app: &App<MockL1, MockEngine>, when: &str) {
    assert!(app.trust.is_ready(), "{when}: {:?}", app.trust.reason);
    assert_eq!(app.trust.target.as_ref().unwrap().height, C, "{when}");
}

/// Finalizes L1 block `number` with block 120's state, so the follow path reads it in full.
fn advance(app: &App<MockL1, MockEngine>, number: u64) {
    let state = app.l1().state().states[&120].clone();
    app.l1().insert_block(l1_header(number, Fixture::l1_timestamp(number)), state);
    app.l1().set_finalized(number);
}

/// One way the own L1 fails, by name, and how to make the mock L1 fail that way.
type Flap = (&'static str, fn(&MockL1));

/// One failure per read kind of the recovery evidence check, a timeout, and a view behind R.
fn flaps() -> [Flap; 7] {
    fn down(what: &str) -> L1Error {
        L1Error::Rpc(format!("{what} unavailable"))
    }
    [
        ("unreachable", |l1| l1.state().fail = Some(L1Error::Rpc("connection refused".into()))),
        ("finalized number", |l1| l1.state().finalized_script.push_back(Err(down("finalized")))),
        ("canonical hash", |l1| l1.state().canonical_script.push_back(Err(down("canonical hash")))),
        ("header", |l1| l1.state().header_fail = Some(down("header"))),
        ("Inbox proof", |l1| l1.state().proof_fail = Some(down("eth_getProof"))),
        ("timeout", |l1| l1.state().delay = Some(Duration::from_secs(60))),
        ("behind R", |l1| l1.state().finalized = 99),
    ]
}

/// Ends every failure [`flaps`] sets, except the finalized number, which the caller restores.
fn heal(l1: &MockL1) {
    let mut l1 = l1.state();
    l1.fail = None;
    l1.finalized_script.clear();
    l1.canonical_script.clear();
    l1.header_fail = None;
    l1.proof_fail = None;
    l1.delay = None;
}

/// Each read fails while a newer finalized block is to be followed.
#[tokio::test(start_paused = true)]
async fn a_ready_recovery_generation_keeps_its_matched_result_while_l1_flaps() {
    let dir = tempfile::tempdir().unwrap();
    let (_, _, mut app) = trusted(dir.path()).await;
    let mut number = 120;
    for (name, flap) in flaps() {
        number += 1;
        advance(&app, number);
        flap(app.l1());
        app.refresh_trust().await.unwrap_or_else(|e| panic!("{name}: {e}"));
        assert_trusted_at_start(&app, name);
        assert!(app.store.fatal_evidence().unwrap().is_none(), "{name}");
        heal(app.l1());
        app.l1().set_finalized(number);
        tokio::time::advance(MATCHED_RETRY).await;
        app.refresh_trust().await.unwrap();
        assert_trusted_at_start(&app, name);
    }
}

/// Below R the Inbox still shows the older generation, which is missing data, not a
/// contradiction.
#[tokio::test(start_paused = true)]
async fn an_acquiring_recovery_generation_waits_through_l1_flaps() {
    for (name, flap) in flaps() {
        let dir = tempfile::tempdir().unwrap();
        let (_, _, mut app) = recovered(dir.path()).await;
        flap(app.l1());
        app.refresh_trust().await.unwrap_or_else(|e| panic!("{name}: missing data halted: {e}"));
        assert_eq!(app.trust.phase(), TrustPhase::Acquiring, "{name}");
        assert!(app.trust.reason.is_some(), "{name}");
        assert!(app.store.fatal_evidence().unwrap().is_none(), "{name}");
        heal(app.l1());
        app.l1().set_finalized(120);
        app.refresh_trust().await.unwrap();
        assert_trusted_at_start(&app, name);
    }

    let dir = tempfile::tempdir().unwrap();
    let (fx, w, mut app) = recovered(dir.path()).await;
    let r = w.recovery_header.number();
    checkpoint_at(&fx, app.l1(), &w, r - 1, C, retained(&w), 0);
    app.refresh_trust().await.unwrap_or_else(|e| panic!("an own L1 behind R halted: {e}"));
    assert!(app.trust.reason.as_ref().unwrap().contains("recovery block"));
    app.l1().set_finalized(120);
    app.refresh_trust().await.unwrap();
    assert_trusted_at_start(&app, "back at 120");
}

#[tokio::test]
async fn a_smaller_generation_at_or_after_r_halts() {
    let dir = tempfile::tempdir().unwrap();
    let (fx, w, mut app) = trusted(dir.path()).await;
    checkpoint_at(&fx, app.l1(), &w, 121, C, retained(&w), 0);
    let result = app.refresh_trust().await;
    assert!(
        matches!(&result, Err(AbciError::SafetyHalt(reason)) if reason.contains("below this chain's")),
        "{result:?}"
    );
    assert!(app.store.fatal_evidence().unwrap().is_some());
}

/// Asserts that `dir` holds the fatal record and a restart over it refuses with the operator's
/// steps.
fn assert_restart_refused(fx: &Fixture, dir: &Path) {
    assert!(Store::volatile(dir.into()).fatal_evidence().unwrap().is_some());
    let restart = App::new(
        fx.l1(),
        fx.engine(),
        fx.params.clone(),
        Store::volatile(dir.into()),
        test_options(),
    );
    let Err(AbciError::SafetyHalt(reason)) = restart else { panic!("the restart is not refused") };
    assert!(
        reason.contains("move the app data directory and CometBFT's data directory aside"),
        "{reason}"
    );
    assert!(reason.contains("own finalized L1"), "{reason}");
}

#[tokio::test(start_paused = true)]
async fn a_larger_generation_halts_and_refuses_a_restart() {
    for phase in [TrustPhase::Acquiring, TrustPhase::Ready, TrustPhase::CatchingUp] {
        let dir = tempfile::tempdir().unwrap();
        let (fx, w, mut app) = recovered(dir.path()).await;
        let (height, hashes) =
            if phase == TrustPhase::CatchingUp { AHEAD } else { (C, retained(&w)) };
        if phase != TrustPhase::Acquiring {
            checkpoint_at(&fx, app.l1(), &w, 121, height, hashes, 1);
            app.refresh_trust().await.unwrap();
        }
        assert_eq!(app.trust.phase(), phase);
        app.l1().state().fail = Some(L1Error::Rpc("connection refused".into()));
        app.refresh_trust().await.unwrap();
        app.l1().state().fail = None;
        tokio::time::advance(MATCHED_RETRY).await;
        checkpoint_at(&fx, app.l1(), &w, 122, height, hashes, 2);
        let result = app.refresh_trust().await;
        assert!(
            matches!(&result, Err(AbciError::SafetyHalt(reason)) if reason.contains("superseded")),
            "{phase:?}: {result:?}"
        );
        assert_restart_refused(&fx, dir.path());
    }
}

#[tokio::test(start_paused = true)]
async fn the_worker_stops_through_its_halt_hook() {
    let dir = tempfile::tempdir().unwrap();
    let (fx, w, app) = trusted(dir.path()).await;
    checkpoint_at(&fx, app.l1(), &w, 121, C, retained(&w), 2);
    let (halted, halts) = std::sync::mpsc::channel();
    let (_service, worker) = crate::server::AppService::spawn(app, move |reason: &str| {
        halted.send(reason.to_owned()).unwrap();
    });
    let stopped = worker.await.unwrap();
    assert!(stopped.starts_with("checkpoint trust failed"), "{stopped}");
    assert_eq!(halts.try_iter().collect::<Vec<_>>(), [stopped]);
    assert_restart_refused(&fx, dir.path());
}

/// The generation comes from a header that own finalized L1 has not confirmed.
#[tokio::test]
async fn a_decided_block_of_a_larger_generation_halts_and_refuses_a_restart() {
    let fx = Fixture::genesis(1);
    let dir = tempfile::tempdir().unwrap();
    let mut app = mid_epoch(&fx, dir.path(), 5).await;
    let mut inbox = fx.inbox.clone();
    inbox.recovery_generation = 1;
    fx.plant_l1_block(app.l1(), 66, &inbox);
    let env = hand_envelope(&app, Some(fx.anchor_witness(app.l1(), 66)));
    let req = process_req(&app, next_height(&app), bft_time(&app), vec![env.encode()]);
    let result = finalize(&mut app, finalize_req(&req)).await;
    assert!(matches!(&result, Err(AbciError::SafetyHalt(_))), "{result:?}");
    assert_restart_refused(&fx, dir.path());
}
