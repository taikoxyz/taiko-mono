//! Observe the EL calls made while settling a decided block, then the two ABCI state boundaries.
use super::*;
use crate::engine::{EngineError, PayloadVerdict};
use tokio::time::{Duration, Instant, timeout};

#[tokio::test(start_paused = true)]
async fn replay() {
    // Mode, cold verdict, canonical child (absent/other/same), first and second EL responses.
    let cases = schedules(vec![
        vec![1, 0, 0, 0, 0],
        vec![2, 1, 0, 0, 0],
        vec![3, 0, 0, 1, 0],
        vec![4, 0, 0, 1, 1],
        vec![5, 1, 0, 2, 0],
        vec![6, 1, 0, 3, 0],
        vec![7, 0, 0, 1, 2],
        vec![8, 0, 0, 1, 3],
        vec![9, 0, 0, 4, 0],
        vec![10, 0, 1, 4, 0],
        vec![11, 0, 2, 4, 0],
        vec![12, 0, 0, 4, 1],
        vec![13, 1, 0, 3, 4],
        vec![14, 0, 0, 1, 4],
    ]);
    let mut spec = GenesisSpec::new(1);
    spec.params.unsettled_limit = 4;
    let fx = Fixture::build(spec);
    for case in cases {
        let [mode, cold, canonical, first, second]: [u64; 5] = case.try_into().unwrap();
        let mut rows = vec![[mode, 0, cold, canonical, first, second, 0, 0, 0]];
        let dir = tempfile::tempdir().unwrap();
        let (mut app, _, candidate) = reopen(&fx, dir.path(), 11).await;
        decide(&mut app, &candidate).await;
        poll(&mut app, false, 1).await;
        let parent = app.state().unwrap().clone();
        assert_eq!(parent.last_height, 5);
        let checkpoint = landed(&app, &fx, 3);
        advance(app.l1(), &fx, 68, &checkpoint, None);
        let block = hand_envelope(&app, Some(fx.anchor_witness(app.l1(), 68)));
        let header = &block.block.header;
        let execution = header.hash_slow();
        assert_eq!((header.number, header.parent_hash), (6, parent.parent.hash));
        let (verdict, proposal) = judge(&mut app, &block).await;
        assert_eq!(verdict, response::ProcessProposal::Accept);
        assert!(app.trust.is_ready() && app.verdicts.get(&proposal.hash).is_some());
        assert!(cold <= 1 && canonical <= 2);
        if cold == 1 {
            assert!(app.verdicts.remove(&proposal.hash).is_some());
            assert!(app.verdicts.0.is_empty());
        }
        {
            let mut engine = app.engine().state();
            assert_eq!(engine.known.get(&execution), Some(header));
            assert_eq!(engine.chain.last_key_value().unwrap().0, &5);
            if canonical != 0 {
                let mut child = header.clone();
                if canonical == 1 {
                    child.timestamp += 1;
                    assert_ne!(child.hash_slow(), execution);
                }
                engine.known.insert(child.hash_slow(), child.clone());
                engine.chain.insert(child.number, child);
            }
            let transport = || Err(EngineError::Transport("EL unavailable".into()));
            for (index, stimulus) in [first, second].into_iter().enumerate() {
                match stimulus {
                    0 => {}
                    // Let unscripted FCU discover the missing block.
                    1 if mode == 3 && index == 0 => {
                        engine.known.remove(&execution);
                        engine.historical_state.remove(&execution);
                    }
                    1 => engine.forkchoice_script.push_back(Ok(PayloadVerdict::Syncing)),
                    2 => engine.new_payload_script.push_back(Ok(PayloadVerdict::Syncing)),
                    3 => engine.new_payload_script.push_back(transport()),
                    4 => engine.forkchoice_script.push_back(transport()),
                    _ => panic!("unexpected EL response {stimulus}"),
                }
            }
        }

        let before = app.engine().calls().len();
        // Both EL methods share a 100 ms, 200 ms backoff. An exact canonical match
        // resolves an ambiguous FCU immediately.
        let wait_ms = match (first, second, canonical) {
            (0, 0, _) | (4, 0, 2) => 0,
            (_, 0, _) => 100,
            _ => 300,
        };
        let store = app.store.clone();
        let start = Instant::now();
        let reply = {
            let mut call = std::pin::pin!(finalize(&mut app, finalize_req(&proposal)));
            // Sample each retry interval on Tokio's paused clock without cancelling the call.
            for offset in [50, 150] {
                if offset < wait_ms {
                    let deadline = start + Duration::from_millis(offset);
                    assert!(tokio::time::timeout_at(deadline, &mut call).await.is_err());
                    assert_eq!(store.load().unwrap().as_ref(), Some(&parent));
                    assert!(store.load_at(6).unwrap().is_none());
                    assert!(store.fatal_evidence().unwrap().is_none());
                }
            }
            timeout(Duration::from_secs(2), call)
                .await
                .expect("FinalizeBlock did not settle")
                .unwrap()
        };
        assert_eq!(start.elapsed(), Duration::from_millis(wait_ms), "mode {mode}");
        let calls = app.engine().calls();
        let mut settle = &calls[before..];
        if cold == 1 {
            // Cold validation checks checkpoint ancestry before entering settle.
            settle = settle.strip_prefix(&[EngineCall::HeaderByNumber(3)]).unwrap();
        }
        assert!(!settle.is_empty());
        for call in settle {
            let (event, height, safe, finalized) = match *call {
                EngineCall::NewPayload(hash) => {
                    assert_eq!(hash, execution);
                    (1, header.number + 39, 0, 0)
                }
                EngineCall::Forkchoice { head, safe, finalized } => {
                    assert_eq!((head, safe), (execution, execution));
                    assert_eq!(finalized, checkpoint.last_checkpoint_hash);
                    (
                        2,
                        header.number + 39,
                        header.number + 39,
                        checkpoint.last_checkpoint_height + 39,
                    )
                }
                EngineCall::HeaderByNumber(number @ (5 | 6)) => (3, number + 39, 0, 0),
                _ => panic!("unexpected FinalizeBlock call in mode {mode}: {call:?}"),
            };
            rows.push([mode, event, height, safe, finalized, 0, 0, 0, 0]);
        }

        assert_eq!(reply.app_hash.as_bytes(), execution.as_slice());
        let pending = app.pending.clone().unwrap();
        assert_eq!((pending.last_height, pending.parent.hash), (6, execution));
        assert_eq!(pending.last_comet_hash.as_slice(), proposal.hash.as_bytes());
        assert_eq!(pending.anchor.number, 68);
        assert_eq!(pending.anchor.hash, app.l1().state().headers[&68].hash());
        assert_eq!(pending.anchor.inbox.last_checkpoint_height, 3);
        assert_eq!(pending.anchor.inbox.last_checkpoint_hash, checkpoint.last_checkpoint_hash);
        for event in [4, 5] {
            if event == 5 {
                commit(&mut app).await.unwrap();
            }
            let reported = info(&mut app).await.unwrap();
            assert!(app.store.fatal_evidence().unwrap().is_none());
            let disk = app.store.load().unwrap().unwrap();
            assert_eq!(&disk, if event == 4 { &parent } else { &pending });
            assert_eq!(app.state(), Some(&disk));
            assert_eq!(app.store.load_at(5).unwrap().as_ref(), Some(&parent));
            assert_eq!(app.store.load_at(6).unwrap().as_ref(), (event == 5).then_some(&pending));
            assert_eq!(app.pending.as_ref(), (event == 4).then_some(&pending));
            assert_eq!(reported.last_block_height.value(), disk.last_height);
            assert_eq!(reported.last_block_app_hash.as_bytes(), disk.parent.hash.as_slice());
            let engine = app.engine().state();
            assert!(engine.new_payload_script.is_empty() && engine.forkchoice_script.is_empty());
            let (height, head) = engine.chain.last_key_value().unwrap();
            assert_eq!((*height, head), (6, header));
            rows.push([
                mode,
                event,
                0,
                0,
                0,
                reported.last_block_height.value() + 39,
                disk.last_height + 39,
                app.pending.as_ref().map_or(0, |state| state.last_height + 39),
                *height + 39,
            ]);
        }
        println!("ETNA {}", json!(rows));
    }
}
