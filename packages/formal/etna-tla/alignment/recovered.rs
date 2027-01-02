//! Recheck a retained generation-zero landing after installing generation one.
use super::*;
use crate::test_utils::{init_chain_request, recovery_fixture};
use recovery_init::{checkpoint, checkpoint_at, retained};

async fn run(case: &[u64]) -> Vec<[u64; 9]> {
    let (&mode, steps) = case.split_first().unwrap();
    let (fx, l1, engine, mut w) = recovery_fixture(1, 6);
    let hashes = retained(&w);
    // The base fixture also plants a later landing at 12. Keep the frontier
    // at 6 in both finalized views, with the same recovery block at 100.
    let later = inbox::landing_record_slots(12);
    w.words.retain(|(slot, _)| !later.contains(slot));
    checkpoint_at(&fx, &l1, &w, 110, 6, hashes, 1);
    let dir = tempfile::tempdir().unwrap();
    let mut app = fx.app_over(l1, engine, dir.path());
    let keys = fx.fallback_keys.validator_set();
    let mut rows = Vec::new();
    for &step in steps {
        let outcome = match step {
            1 => {
                let init = init_chain(&mut app, init_chain_request(&w.doc(&fx))).await.unwrap();
                assert_eq!(init.app_hash.as_bytes(), hashes[0].as_slice());
                assert!(app.trust.target.is_none() && !app.trust.is_ready());
                assert_eq!(app.state().unwrap().last_comet_hash, B256::ZERO);

                // Only change the later slot 257 record, never slot 254 or
                // the authenticated input from which the app installed its start.
                let [_, el, comet] = inbox::landing_record_slots(6);
                let other = B256::repeat_byte(0xfe);
                match mode {
                    1 => {}
                    2 => w.words.push((el, other.into())),
                    3 => w.words.push((comet, other.into())),
                    _ => panic!("unexpected recovery mode {mode}"),
                }
                checkpoint(&fx, app.l1(), &w, 6, hashes, 1);
                1
            }
            2 => {
                read_record(&mut app, true, 6, 120).await.unwrap();
                assert!(app.trust.reason.as_ref().unwrap().contains("record unavailable"));
                assert!(!app.trust.is_ready());
                2
            }
            3 => match read_record(&mut app, false, 6, 120).await {
                Ok(()) if mode == 1 => {
                    assert!(app.trust.is_ready() && app.trust.reason.is_none());
                    3
                }
                Err(AbciError::SafetyHalt(reason)) if mode != 1 => {
                    assert_eq!(reason, "invalid checkpoint landing record");
                    assert!(app.store.fatal_evidence().unwrap().unwrap().contains(&reason));
                    assert!(!app.trust.is_ready());
                    4
                }
                result => panic!("unexpected record result for {mode}: {result:?}"),
            },
            4 => {
                assert!(app.trust.is_ready());
                let req = first_request(&mut app).await;
                assert_eq!(
                    u64::try_from(req.time.unix_timestamp()).unwrap(),
                    w.recovery_header.timestamp()
                );
                let env = crate::envelope::EtnaEnvelope::decode(&req.txs[0]).unwrap();
                assert_eq!(env.anchor.as_ref().unwrap().l1_header.number(), 120);
                assert!(decide(&mut app, &req).await.validator_updates.is_empty());
                assert_eq!(info(&mut app).await.unwrap().last_block_height.value(), 7);
                assert_eq!(app.state().unwrap().parent.hash, env.block.header.hash_slow());
                5
            }
            _ => panic!("unexpected recovery step {step}"),
        };
        let state = app.store.load().unwrap().unwrap();
        assert_eq!(app.state(), Some(&state));
        assert_eq!(state.next_validators, keys);
        let start = state.recovery.as_ref().unwrap();
        assert_eq!([start.el_hash, start.comet_hash], hashes);
        assert_eq!(start.l1_number, w.recovery_header.number());
        let target = app.trust.target.as_ref();
        if step > 1 {
            let t = target.unwrap();
            assert_eq!((t.l1_number, t.hash, t.generation), (120, hashes[0], 1));
        }
        let matched = target.and_then(|t| t.comet_hash) == Some(hashes[1]);
        let fatal = app.store.fatal_evidence().unwrap().is_some();
        assert_eq!(fatal, outcome == 4);
        rows.push([
            mode,
            step,
            state.generation,
            state.last_height,
            target.map_or(0, |t| t.height),
            u64::from(matched),
            u64::from(app.trust.is_ready()),
            u64::from(fatal),
            outcome,
        ]);
    }
    rows
}

#[tokio::test]
async fn replay() {
    for case in schedules(vec![
        vec![1, 1, 3, 4],
        vec![1, 1, 2, 3, 4],
        vec![2, 1, 3],
        vec![2, 1, 2, 3],
        vec![3, 1, 3],
        vec![3, 1, 2, 3],
    ]) {
        println!("ETNA {}", serde_json::to_string(&run(&case).await).unwrap());
    }
}
