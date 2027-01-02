//! Reopen an ABCI store at 42 or 43 and export the /status replies used by etna-comet.
use super::*;
use crate::test_utils::test_options;
use serde_json::{Value, json};
use tendermint::abci::Code;

mod execution;
mod handshake;
mod parent;
mod recovery_confirm;
mod recovery_quorum;
mod recovery_rollover;
mod resume;
mod storage;
mod worker;
mod write;

const SUPERSEDED: &str = "generation 0 superseded by 1 on own finalized L1";

fn restart_l1(fx: &Fixture, old: &InboxStorage) -> MockL1 {
    let l1 = fx.l1();
    advance(&l1, fx, 65, old, None);
    advance(&l1, fx, 66, old, None);
    l1
}

// Keep the external chain and EL across an app restart. Dropping the old
// OwnL1 wrapper also drops its process-local observations.
pub(super) async fn reopen_committed(app: &Node) -> Node {
    let l1 = MockL1::default();
    *l1.state() = std::mem::take(&mut *app.l1().state());
    let engine = app.engine().reopen();
    let mut fresh =
        App::new(l1, engine, app.params.clone(), app.store.clone(), test_options()).unwrap();
    fresh.align_startup().await.unwrap();
    assert!(fresh.pending.is_none() && fresh.verdicts.0.is_empty());
    assert!(fresh.trust.target.is_none() && !fresh.trust.is_ready());
    fresh
}

async fn reopen(
    fx: &Fixture,
    dir: &Path,
    mode: u64,
) -> (Node, request::ProcessProposal, request::ProcessProposal) {
    let store = Store::new(dir.join("original"));
    let mut app =
        App::new(fx.l1(), fx.engine(), fx.params.clone(), store.clone(), test_options()).unwrap();
    init_chain(&mut app, fx.request.clone()).await.unwrap();
    step(&mut app).await;
    let old = landed(&app, fx, 1);
    advance(app.l1(), fx, 65, &old, None);
    step(&mut app).await;
    advance(app.l1(), fx, 66, &old, None);
    step(&mut app).await;
    // Preserve the exact app prefix and EL before the original node commits 43.
    let snapshot42 = (mode >= 60).then(|| {
        let prefix = Store::new(dir.join("prefix"));
        for height in store.state_heights().unwrap() {
            prefix.save(&store.load_at(height).unwrap().unwrap()).unwrap();
        }
        (prefix, app.engine().reopen())
    });
    let block = propose(&mut app).await;
    let (verdict, replay43) = judge(&mut app, &block).await;
    assert_eq!(verdict, response::ProcessProposal::Accept);
    decide(&mut app, &replay43).await;
    app.refresh_trust().await.unwrap();
    assert_eq!(snapshot(&app, 0, 0), [0, 0, 43, 101, 40, 40, 101, 1]);

    // FilePV signs this candidate before the crash. A peer decision can
    // subsequently deliver the same block to the reopened app.
    let candidate = hand_envelope(&app, None);
    let (verdict, request) = judge(&mut app, &candidate).await;
    assert_eq!(verdict, response::ProcessProposal::Accept);
    let l1 = restart_l1(fx, &old);
    if mode / 10 == 2 {
        advance(&l1, fx, 68, &landed(&app, fx, 3), None);
    }
    let (store, engine) = snapshot42.unwrap_or_else(|| (store, app.engine().reopen()));
    drop(app);
    let mut reopened = App::new(l1, engine, fx.params.clone(), store, test_options()).unwrap();
    reopened.align_startup().await.unwrap();
    assert_eq!(committed(&reopened), [if mode >= 60 { 42 } else { 43 }, 101, 40]);
    (reopened, replay43, request)
}

async fn poll(app: &mut Node, missing: bool, height: u64) {
    let pin = if height == app.state().unwrap().genesis.genesis_height + 3 { 68 } else { 66 };
    read_record(app, missing, height, pin).await.unwrap();
    let target = app.trust.target.as_ref().unwrap();
    assert_eq!((target.height, target.l1_number), (height, pin));
    assert_eq!(target.l1_hash, app.l1().state().headers[&pin].hash());
    let state = app.store.load_at(height).unwrap().unwrap();
    assert_eq!(target.hash, state.parent.hash);
    assert_eq!(target.comet_hash, (!missing).then_some(state.last_comet_hash));
    if missing {
        assert!(app.trust.reason.as_ref().unwrap().contains("record unavailable"));
    }
}

#[tokio::test(start_paused = true)]
async fn replay() {
    let cases = schedules(vec![
        vec![11, 1, 3, 6, 5],
        vec![12, 1, 2, 3, 7, 5],
        vec![21, 1, 2, 3, 5],
        vec![22, 1, 3, 6, 5],
        vec![31, 1, 3],
        vec![32, 1, 2, 3],
        vec![41, 1, 2, 3, 4],
        vec![42, 1, 2, 4, 3],
        vec![51, 1, 3, 4],
        vec![52, 1, 4, 3],
    ]);
    let mut spec = GenesisSpec::new(1);
    spec.params.unsettled_limit = 4;
    let fx = Fixture::build(spec);
    worker::check(&fx).await;
    for case in cases {
        let (&mode, steps) = case.split_first().unwrap();
        let dir = tempfile::tempdir().unwrap();
        let newer = mode / 10 == 2;
        let (mut app, _, candidate) = reopen(&fx, dir.path(), mode).await;
        let mut statuses = Vec::new();
        for &action in steps {
            match action {
                1 if statuses.is_empty() => {}
                2 | 3 => poll(&mut app, action == 2, if newer { 3 } else { 1 }).await,
                4 => {
                    decide(&mut app, &candidate).await;
                    let state = app.state().unwrap();
                    assert_eq!(state.last_comet_hash.as_slice(), candidate.hash.as_bytes());
                    let env = crate::envelope::EtnaEnvelope::decode(&candidate.txs[0]).unwrap();
                    assert_eq!(state.parent.hash, env.block.header.hash_slow());
                }
                5..=7 => {} // FilePV handles these requests separately.
                _ => panic!("unexpected restart action {action}"),
            }
            let answer = query(&mut app, "/status").await;
            assert_eq!(answer.code, Code::Ok);
            assert_eq!(answer.height.value() + 39, committed(&app)[0]);
            assert!(app.store.fatal_evidence().unwrap().is_none());
            statuses.push(serde_json::from_slice::<Value>(&answer.value).unwrap());
        }
        println!(
            "ETNA {}",
            json!({
                "mode": mode, "steps": steps, "statuses": statuses,
                "chain": fx.request.chain_id.to_string(), "block": candidate.hash.as_bytes(),
                "height": candidate.height.value(),
            })
        );
    }
}
