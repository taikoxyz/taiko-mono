//! Observe the start decision before the ABCI socket opens.
use super::*;
use crate::{
    app::start::{Blocked, Start},
    l1::layout::inbox,
    test_utils::L1Call,
};

// Go beyond try_start. Installation can still refuse a malformed EL
// snapshot after the app has selected the landed checkpoint.
async fn retry_install(steps: &[u64]) {
    assert_eq!(steps, [1, 2]);
    let mut fx = short_limit();
    fx.inbox.min_total_stake = U256::from(1); // Require the staking snapshot.
    let producer = Producer::run(&fx).await;
    let dir = tempfile::tempdir().unwrap();
    let store = Store::volatile(dir.path().into());
    let mut rows = vec![];
    for &step in steps {
        let (l1, engine) = producer.joiner(&fx);
        let head = *engine.state().chain.keys().next_back().unwrap();
        let pin = l1.state().finalized + 1;
        let hash = engine.state().chain[&S].hash_slow();
        plant_landings(&fx, &l1, pin, &[(S, 0, hash, producer.comet_hash(S))]);
        if step == 1 {
            engine.state().storage_script.push_back(Err(EngineError::BadReply("malformed".into())));
        }
        let (result, base, root) = match open(&fx, (l1, engine), dir.path()).await {
            Err(StartError::Refused(reason)) => {
                assert!(reason.contains("staking snapshot") && !reason.contains("safety halt"));
                assert!(store.load().unwrap().is_none());
                assert!(!store.start_dir().exists());
                (5, 0, 0)
            }
            Ok(app) => {
                let state = store.load().unwrap().unwrap();
                assert_eq!(app.state(), Some(&state));
                assert!(!app.trust.is_ready());
                let root = state.trust_root.unwrap();
                assert_eq!(root.height, state.last_height);
                assert_eq!(root.app_hash, producer.app.engine().state().chain[&B].hash_slow());
                assert_eq!(root.trust_hash, producer.comet_hash(S));
                assert_eq!(published(dir.path()).1.unwrap(), serde_json::to_value(root).unwrap());
                (2, state.last_height, root.trust_height)
            }
            Err(error) => panic!("unexpected start failure: {error}"),
        };
        assert!(store.fatal_evidence().unwrap().is_none());
        rows.push([24, step, head, S, result, base, root]);
    }
    println!("ETNA {}", serde_json::to_string(&rows).unwrap());
}

#[tokio::test(start_paused = true)]
async fn replay() {
    let schedules = match std::env::var("ETNA_CLIENT_CASES") {
        Ok(value) => serde_json::from_str::<Vec<Vec<u64>>>(&value).unwrap(),
        Err(std::env::VarError::NotPresent) => vec![
            vec![11, 1, 2],
            vec![12, 1],
            vec![13, 1],
            vec![14, 1],
            vec![15, 1, 2],
            vec![16, 1, 2],
            vec![17, 1, 2, 3],
            vec![18, 1],
            vec![19, 1],
            vec![20, 1],
            vec![21, 1],
            vec![22, 1],
            vec![23, 1, 2],
            vec![24, 1, 2],
        ],
        Err(error) => panic!("{error}"),
    };
    let fx = short_limit();
    let producer = Producer::run(&fx).await;
    let chain = producer.app.engine().state().chain.clone();
    let landing = |h, parent| (h, parent, chain[&h].hash_slow(), producer.comet_hash(h));
    for schedule in schedules {
        let (&mode, steps) = schedule.split_first().unwrap();
        if mode == 24 {
            retry_install(steps).await;
            continue;
        }
        let (head, latest) = match mode {
            11..=14 => (mode - 11, mode - 11),
            15 => (2, 10),
            16 => (8, 10),
            17 => {
                assert_eq!(steps, [1, 2, 3]);
                (10, 9)
            }
            18..=20 => (10, 10),
            21 | 22 => (10, 12),
            23 => (0, 0),
            _ => panic!("unknown mode {mode}"),
        };
        let (l1, _) = producer.joiner(&fx);
        let engine = engine_at(&chain, 0, head);
        let records = match mode {
            11 | 23 => vec![],
            15 => vec![landing(10, 2), landing(2, 0)],
            // A stale record at 8 exists but is outside the latest landing's ancestry.
            16 => vec![landing(10, 7), landing(8, 0)],
            18 => {
                assert!(engine.state().historical_state.remove(&chain[&8].hash_slow()));
                vec![landing(10, 0)]
            }
            19 => {
                engine.state().chain.remove(&3).unwrap();
                vec![landing(10, 0)]
            }
            20 => vec![(10, 0, B256::repeat_byte(0xaa), producer.comet_hash(10))],
            21 => vec![landing(12, 11), landing(11, 10), landing(10, 9)],
            22 => vec![landing(12, 11), landing(11, 10)],
            _ => vec![landing(latest, 0)],
        };
        if records.is_empty() {
            l1.set_finalized(fx.genesis.l1_0);
        } else {
            let pin = l1.state().finalized + 1;
            plant_landings(&fx, &l1, pin, &records);
        }
        if head < latest {
            engine.state().backfill =
                chain.range(head + 1..=latest).map(|(&h, b)| (h, b.clone())).collect();
        }
        let dir = tempfile::tempdir().unwrap();
        let initial_pin = l1.state().finalized;
        let mut included = None;
        let mut app = fx.app_over(l1, engine, dir.path());
        let mut rows = vec![];
        for (index, &step) in steps.iter().enumerate() {
            assert_eq!(step, index as u64 + 1);
            let el = *app.engine().state().chain.keys().next_back().unwrap();
            if step == 2 && matches!(mode, 11 | 23) {
                init_chain(&mut app, fx.request.clone()).await.unwrap();
                if mode == 23 {
                    // A fresh finalized read supplies a nonzero Comet hash at the switch.
                    let pin = app.l1().state().finalized + 1;
                    plant_landings(
                        &fx,
                        app.l1(),
                        pin,
                        &[(0, 0, fx.genesis_hash(), B256::repeat_byte(1))],
                    );
                }
                let status = match app.refresh_trust().await {
                    Ok(()) if app.trust.is_ready() => 6,
                    Err(AbciError::SafetyHalt(reason)) if !app.trust.is_ready() => {
                        assert!(reason.contains("invalid checkpoint landing record"), "{reason}");
                        7
                    }
                    other => panic!("unexpected genesis trust in {mode}: {other:?}"),
                };
                let state = app.store.load().unwrap().unwrap();
                assert!(state.trust_root.is_none());
                rows.push([mode, step, el, latest, status, state.last_height, 0]);
                continue;
            }
            if mode == 17 {
                let l1 = app.l1();
                let next = initial_pin + 1;
                if step == 2 {
                    // The fixture also advances finality. Restore it before the app can read L1.
                    plant_landings(&fx, l1, next, &[landing(head, latest), records[0]]);
                    l1.set_finalized(initial_pin);
                    included = Some(l1.state().headers[&next].hash());
                } else if step == 3 {
                    l1.set_finalized(next);
                }
                l1.state().calls.clear();
            }
            app.engine().state().calls.clear();
            let result = app.try_start().await;
            let updates: Vec<_> = app
                .engine()
                .calls()
                .into_iter()
                .filter(|call| matches!(call, EngineCall::Forkchoice { .. }))
                .collect();
            let (status, base, root) = match result {
                Ok(Start::Genesis(_)) => (1, 0, 0),
                Ok(Start::Landed { trust, .. }) => {
                    assert_eq!(trust.app_hash, chain[&trust.height].hash_slow());
                    assert_eq!(trust.trust_hash, producer.comet_hash(trust.trust_height));
                    (2, trust.height, trust.trust_height)
                }
                Err(Blocked::Wait(reason)) if !updates.is_empty() => {
                    assert!(reason.contains("syncs to block"), "{reason}");
                    (3, 0, 0)
                }
                Err(Blocked::Wait(reason)) => {
                    assert!(reason.contains("above the latest checkpoint"), "{reason}");
                    (4, 0, 0)
                }
                Err(Blocked::Refuse(reason)) => {
                    let cause = match mode {
                        18 => "lacks the state at its block 8",
                        19 => "lacks block 3",
                        20 => "not the landed",
                        22 => "no landing record at 10",
                        _ => panic!("unexpected refusal in {mode}: {reason}"),
                    };
                    assert!(reason.contains(cause), "{reason}");
                    (5, 0, 0)
                }
                other => panic!("unexpected start in {mode}: {other:?}"),
            };
            let latest = if mode == 17 {
                let pin = app.l1().state().finalized;
                let calls = app.l1().calls();
                assert!(calls.starts_with(&[L1Call::Finalized, L1Call::Header(pin)]));
                assert!(calls.contains(&L1Call::CanonicalHash(pin)));
                let witness =
                    |slots| L1Call::AccountWitness { address: fx.params.inbox, slots, block: pin };
                assert!(calls.contains(&witness(inbox::anchor_slots())));
                assert_eq!(
                    calls.contains(&witness(inbox::landing_record_slots(el).to_vec())),
                    step == 3
                );
                assert!(app.engine().calls().contains(&EngineCall::LatestHeader));
                assert_eq!(el, head);
                assert!(app.state().is_none());
                assert!(!app.store.start_dir().exists());
                // Read back the proven checkpoint only after sampling try_start's own calls.
                let frontier = app.own_anchor(pin).await.unwrap();
                assert_eq!(
                    frontier.inbox.last_checkpoint_height,
                    if step < 3 { latest } else { head }
                );
                if step < 3 {
                    assert_eq!(pin, initial_pin);
                    assert!(!calls.contains(&L1Call::Header(initial_pin + 1)));
                    assert_eq!(status, 4);
                } else {
                    assert_eq!(pin, initial_pin + 1);
                    assert_eq!(Some(frontier.hash), included);
                    assert_eq!((status, base, root), (2, B, S));
                }
                frontier.inbox.last_checkpoint_height
            } else {
                latest
            };
            if status == 3 {
                assert_eq!(
                    updates,
                    [EngineCall::Forkchoice {
                        head: chain[&latest].hash_slow(),
                        safe: B256::ZERO,
                        finalized: B256::ZERO,
                    }]
                );
            } else {
                assert!(updates.is_empty());
            }
            assert!(app.store.load().unwrap().is_none());
            assert!(app.store.fatal_evidence().unwrap().is_none());
            rows.push([mode, step, el, latest, status, base, root]);
        }
        println!("ETNA {}", serde_json::to_string(&rows).unwrap());
    }
}
