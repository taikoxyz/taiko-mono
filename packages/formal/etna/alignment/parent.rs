//! Observe a decided child's missing parent, then startup alignment on the same durable store.
use super::*;
use crate::{
    engine::{EngineError, PayloadVerdict},
    store::AppState,
};
use std::collections::BTreeMap;
use tokio::time::{Duration, timeout};

pub(super) type States = BTreeMap<u64, AppState>;
type Observation = [u64; 9];

pub(super) fn retained(store: &Store) -> States {
    store
        .state_heights()
        .unwrap()
        .into_iter()
        .map(|h| (h, store.load_at(h).unwrap().unwrap()))
        .collect()
}

// Capture just the calls of FinalizeBlock or align_startup, before Info makes its own read.
fn observe_calls(rows: &mut Vec<Observation>, app: &Node, states: &States, child: Option<B256>) {
    let mode = rows[0][0];
    let engine = app.engine().state();
    assert!(engine.new_payload_script.is_empty() && engine.forkchoice_script.is_empty());
    assert!(engine.header_script.is_empty() && engine.backfill.is_empty());
    assert!(!engine.calls.is_empty());
    for call in &engine.calls {
        let (event, height, safe, finalized) = match *call {
            EngineCall::NewPayload(hash) => {
                assert_eq!(Some(hash), child);
                (1, 45, 0, 0)
            }
            EngineCall::Forkchoice { head, safe, finalized } => {
                if let Some(hash) = child {
                    assert_eq!((head, safe, finalized), (hash, hash, states[&3].parent.hash));
                    (2, 45, 45, 42)
                } else {
                    assert_eq!(
                        (head, safe, finalized),
                        (states[&5].parent.hash, B256::ZERO, B256::ZERO)
                    );
                    (2, 44, 0, 0)
                }
            }
            EngineCall::HeaderByNumber(number) => (3, number + 39, 0, 0),
            EngineCall::LatestHeader => (9, 0, 0, 0),
            EngineCall::HistoricalState(hash) => {
                let state = states.values().find(|s| s.parent.hash == hash).unwrap();
                (10, state.last_height + 39, 0, 0)
            }
            _ => panic!("unexpected EL call in mode {mode}: {call:?}"),
        };
        rows.push([mode, event, height, safe, finalized, 0, 0, 0, 0]);
    }
}

async fn observe_info(
    rows: &mut Vec<Observation>,
    app: &mut Node,
    event: u64,
    expected: &AppState,
) {
    assert_eq!(app.state(), Some(expected));
    let reported = info(app).await.unwrap();
    let height = reported.last_block_height.value();
    assert_eq!(height, expected.last_height);
    assert_eq!(reported.last_block_app_hash.as_bytes(), expected.parent.hash.as_slice());
    let engine = app.engine().state();
    assert_eq!(engine.chain[&height].hash_slow(), expected.parent.hash);
    assert!(engine.historical_state.contains(&expected.parent.hash));
    assert!(app.store.fatal_evidence().unwrap().is_none());
    rows.push([
        rows[0][0],
        event,
        0,
        0,
        0,
        height + 39,
        app.store.load().unwrap().unwrap().last_height + 39,
        app.pending.as_ref().map_or(0, |s| s.last_height + 39),
        0,
    ]);
}

// Move the external chains across the process boundary. No app caches or trust survive.
pub(super) fn restart(app: Node) -> Result<Node, AbciError> {
    let l1 = MockL1::default();
    *l1.state() = std::mem::take(&mut *app.l1().state());
    let engine = app.engine().reopen();
    let store = app.store.clone();
    let params = app.params.clone();
    drop(app);
    App::new(l1, engine, params, store, test_options())
}

fn halted(rows: &mut Vec<Observation>, app: Node, states: &States, height: u64, error: AbciError) {
    let mode = rows[0][0];
    let store = app.store.clone();
    let actual = app.engine().state().chain[&height].hash_slow();
    let expected = states[&height].parent.hash;
    assert_ne!(actual, expected);
    assert!(matches!(&error, AbciError::SafetyHalt(message)
        if message.contains(&actual.to_string()) && message.contains(&expected.to_string())));
    assert_eq!(app.state(), Some(&states[&5]));
    assert!(app.pending.is_none());
    let evidence = error.to_string();
    assert_eq!(store.fatal_evidence().unwrap().as_ref(), Some(&evidence));
    assert_eq!(&retained(&store), states);
    rows.push([mode, 7, 0, 0, 0, 0, 44, 0, 1]);
    assert!(matches!(restart(app), Err(AbciError::SafetyHalt(reason))
        if reason.contains("persisted fatal evidence") && reason.contains(&evidence)));
    assert_eq!(store.fatal_evidence().unwrap().as_ref(), Some(&evidence));
    assert_eq!(&retained(&store), states);
    rows.push([mode, 8, 0, 0, 0, 0, 44, 0, 1]);
}

pub(super) fn unavailable() -> EngineError {
    EngineError::Transport("EL unavailable".into())
}

pub(super) fn layout(
    app: &Node,
    states: &States,
    canonical: BTreeMap<u64, alloy_consensus::Header>,
    profile: u64,
) {
    let mut engine = app.engine().state();
    let hash = states[&4].parent.hash;
    let parent = states[&5].parent.hash;
    assert_eq!(engine.chain.last_key_value().unwrap().1.hash_slow(), hash);
    match profile {
        1 => {}
        2 => assert!(engine.historical_state.remove(&hash)),
        3 => {
            engine.chain.remove(&4);
            engine.known.remove(&hash).unwrap();
            assert!(engine.historical_state.remove(&hash));
        }
        4 => {
            engine.chain.insert(5, canonical[&5].clone());
            engine.known.insert(parent, canonical[&5].clone());
            engine.historical_state.insert(parent);
        }
        5 => {
            engine.chain.clear();
            engine.known.clear();
            engine.historical_state.clear();
            engine.backfill = canonical;
        }
        6 => engine.header_script.push_back(Err(unavailable())),
        7 => engine.chain.get_mut(&4).unwrap().timestamp += 1,
        _ => panic!("unexpected restart profile {profile}"),
    }
}

#[tokio::test(start_paused = true)]
async fn replay() {
    // Mode, live parent answer, EL profile after restart.
    let cases = schedules(vec![
        vec![1, 1, 0],
        vec![2, 2, 0],
        vec![3, 4, 0],
        vec![4, 3, 1],
        vec![5, 3, 2],
        vec![6, 3, 3],
        vec![7, 3, 4],
        vec![8, 3, 5],
        vec![9, 3, 6],
        vec![10, 3, 7],
        vec![11, 5, 1],
        vec![12, 5, 2],
        vec![13, 5, 3],
        vec![14, 5, 4],
        vec![15, 5, 5],
        vec![16, 5, 6],
        vec![17, 5, 7],
    ]);
    let mut spec = GenesisSpec::new(1);
    spec.params.unsettled_limit = 4;
    let fx = Fixture::build(spec);
    for case in cases {
        let [mode, answer, profile]: [u64; 3] = case.try_into().unwrap();
        let mut rows = vec![[mode, 0, answer, profile, 0, 0, 0, 0, 0]];
        let dir = tempfile::tempdir().unwrap();
        let (mut app, _, candidate) = reopen(&fx, dir.path(), 11).await;
        decide(&mut app, &candidate).await;
        poll(&mut app, false, 1).await;
        let mut states = retained(&app.store);
        let parent = states[&5].parent.hash;
        let checkpoint = landed(&app, &fx, 3);
        advance(app.l1(), &fx, 68, &checkpoint, None);
        let block = hand_envelope(&app, Some(fx.anchor_witness(app.l1(), 68)));
        let header = &block.block.header;
        let child = header.hash_slow();
        assert_eq!((header.number, header.parent_hash), (6, parent));
        let (verdict, proposal) = judge(&mut app, &block).await;
        assert_eq!(verdict, response::ProcessProposal::Accept);
        assert!(app.trust.is_ready() && app.verdicts.get(&proposal.hash).is_some());
        let canonical = {
            let mut engine = app.engine().state();
            engine.calls.clear();
            assert_eq!(engine.known.remove(&child).as_ref(), Some(header));
            assert!(engine.historical_state.remove(&child));
            let canonical = engine.chain.clone();
            assert_eq!(canonical.last_key_value().unwrap().1.hash_slow(), parent);
            if matches!(answer, 2 | 5) {
                engine.header_script.push_back(Err(unavailable()));
            }
            // Unscripted FCU finds no child. A truly missing parent keeps newPayload syncing.
            engine.require_payload_parent = true;
            match answer {
                1 | 2 => engine.new_payload_script.push_back(Ok(PayloadVerdict::Syncing)),
                3 | 4 | 5 => {
                    engine.chain.remove(&5);
                    engine.known.remove(&parent).unwrap();
                    assert!(engine.historical_state.remove(&parent));
                    if answer == 4 {
                        let mut other = canonical[&5].clone();
                        other.timestamp += 1;
                        engine.chain.insert(5, other);
                    }
                }
                _ => panic!("unexpected parent answer {answer}"),
            }
            canonical
        };

        let result = timeout(Duration::from_secs(2), finalize(&mut app, finalize_req(&proposal)))
            .await
            .expect("FinalizeBlock kept waiting for the parent");
        observe_calls(&mut rows, &app, &states, Some(child));
        assert_eq!(retained(&app.store), states);
        assert_eq!(app.state(), Some(&states[&5]));
        match answer {
            1 | 2 => {
                assert_eq!(profile, 0);
                assert_eq!(result.unwrap().app_hash.as_bytes(), child.as_slice());
                let pending = app.pending.clone().unwrap();
                assert_eq!((pending.last_height, pending.parent.hash), (6, child));
                assert_eq!(pending.last_comet_hash.as_slice(), proposal.hash.as_bytes());
                assert_eq!(pending.anchor.number, 68);
                assert_eq!(pending.anchor.hash, app.l1().state().headers[&68].hash());
                assert_eq!(pending.anchor.inbox.last_checkpoint_height, 3);
                assert_eq!(
                    pending.anchor.inbox.last_checkpoint_hash,
                    checkpoint.last_checkpoint_hash
                );
                assert_eq!(app.engine().state().chain.last_key_value().unwrap().1, header);
                observe_info(&mut rows, &mut app, 4, &states[&5]).await;
                assert_eq!(retained(&app.store), states);
                commit(&mut app).await.unwrap();
                assert!(app.pending.is_none());
                states.retain(|&height, _| height >= 3);
                states.insert(6, pending);
                observe_info(&mut rows, &mut app, 5, &states[&6]).await;
                assert_eq!(retained(&app.store), states);
            }
            4 => {
                assert_eq!(profile, 0);
                halted(&mut rows, app, &states, 5, result.unwrap_err());
            }
            3 | 5 => {
                let Err(AbciError::ExecutionLost(height @ 5)) = result else {
                    panic!("expected ExecutionLost(5), got {result:?}");
                };
                assert!(app.pending.is_none() && app.store.fatal_evidence().unwrap().is_none());
                rows.push([mode, 6, height + 39, 0, 0, 0, 44, 0, 0]);
                let mut fresh = restart(app).unwrap();
                assert_eq!(fresh.state(), Some(&states[&5]));
                layout(&fresh, &states, canonical, profile);
                let aligned = timeout(Duration::from_secs(2), fresh.align_startup())
                    .await
                    .expect("startup alignment stalled");
                observe_calls(&mut rows, &fresh, &states, None);
                assert!(fresh.pending.is_none());
                if profile == 7 {
                    halted(&mut rows, fresh, &states, 4, aligned.unwrap_err());
                } else {
                    aligned.unwrap();
                    let selected = match profile {
                        1 | 6 => 4,
                        2 | 3 => 3,
                        4 | 5 => 5,
                        _ => unreachable!(),
                    };
                    observe_info(&mut rows, &mut fresh, 11, &states[&selected]).await;
                    assert_eq!(retained(&fresh.store), states);
                }
            }
            _ => unreachable!(),
        }
        println!("ETNA {}", json!(rows));
    }
}
