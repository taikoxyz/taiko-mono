//! Observe Commit retries and cold FinalizeBlock replay against a durable ABCI store.
use super::*;
use crate::store::StoreError;

// Block only creation of the temporary file. Return the original error to
// callers that also exercise the ABCI transport.
pub(super) async fn fail_create(app: &mut Node) -> AbciError {
    let tmp = app.store.start_dir().parent().unwrap().join("state/tmp");
    std::fs::create_dir(&tmp).unwrap();
    let error = commit(app).await.unwrap_err();
    std::fs::remove_dir(&tmp).unwrap();
    assert!(
        matches!(&error, AbciError::Store(StoreError::Io { op: "create", path, .. })
        if path == &tmp),
        "{error:?}"
    );
    error
}

async fn try_commit(app: &mut Node, step: u64) -> u64 {
    if step == 3 {
        fail_create(app).await;
        return 1;
    }
    match commit(app).await {
        Ok(_) if step == 4 => 0,
        Err(AbciError::NothingToCommit) if step == 7 => 2,
        other => panic!("unexpected Commit result at step {step}: {other:?}"),
    }
}

#[tokio::test(start_paused = true)]
async fn replay() {
    let cases = schedules(vec![
        vec![1, 1, 2, 4],
        vec![2, 1, 2, 3, 4],
        vec![3, 1, 2, 3, 3, 5, 4],
        vec![4, 1, 2, 3, 6, 7, 5, 4],
        vec![5, 1, 2, 3, 6, 5, 3, 4],
        vec![6, 1, 2, 3, 5, 6, 5, 4],
        vec![7, 1, 2, 3, 4, 6, 7],
    ]);
    let mut spec = GenesisSpec::new(1);
    spec.params.unsettled_limit = 4;
    let fx = Fixture::build(spec);
    for case in cases {
        let (&mode, steps) = case.split_first().unwrap();
        let dir = tempfile::tempdir().unwrap();
        let (mut app, _, candidate) = reopen(&fx, dir.path(), 11).await;
        decide(&mut app, &candidate).await;
        poll(&mut app, false, 1).await;
        let parent = app.state().unwrap().clone();
        let checkpoint = landed(&app, &fx, 3);
        advance(app.l1(), &fx, 68, &checkpoint, None);
        let block = hand_envelope(&app, Some(fx.anchor_witness(app.l1(), 68)));
        let execution = block.block.header.hash_slow();
        let (verdict, proposal) = judge(&mut app, &block).await;
        assert_eq!(verdict, response::ProcessProposal::Accept);
        let request = finalize_req(&proposal);
        let mut first = None;
        let mut rows = Vec::new();
        for &step in steps {
            let mut forkchoice = (0, 0);
            let result = match step {
                1 if rows.is_empty() => 0,
                2 | 5 => {
                    assert_eq!(app.verdicts.get(&request.hash).is_some(), step == 2);
                    let before = app.engine().calls().len();
                    let reply = finalize(&mut app, request.clone()).await.unwrap();
                    let pending = app.pending.as_ref().unwrap();
                    // A replay can leave the canonical EL head unchanged. Inspect the
                    // actual update and its position relative to the payload call.
                    let updates: Vec<_> = app
                        .engine()
                        .calls()
                        .into_iter()
                        .skip(before)
                        .filter(|call| {
                            matches!(
                                call,
                                EngineCall::NewPayload(_) | EngineCall::Forkchoice { .. }
                            )
                        })
                        .collect();
                    let Some((EngineCall::Forkchoice { head, safe, finalized }, payloads)) =
                        updates.split_last()
                    else {
                        panic!("missing final forkchoice at step {step}: {updates:?}");
                    };
                    assert_eq!(*head, execution);
                    assert!(*safe == execution || safe.is_zero());
                    assert_eq!(*finalized, checkpoint.last_checkpoint_hash);
                    forkchoice = (
                        if safe.is_zero() { 0 } else { block.block.header.number + 39 },
                        checkpoint.last_checkpoint_height + 39,
                    );
                    if step == 2 {
                        assert!(payloads.is_empty());
                        assert_eq!(reply.app_hash.as_bytes(), execution.as_slice());
                        assert_eq!(pending.last_comet_hash.as_slice(), request.hash.as_bytes());
                        assert_eq!((pending.last_height, pending.parent.hash), (6, execution));
                        assert_eq!(pending.anchor.number, 68);
                        assert_eq!(pending.anchor.hash, app.l1().state().headers[&68].hash());
                        assert_eq!(pending.anchor.inbox.last_checkpoint_height, 3);
                        assert_eq!(
                            pending.anchor.inbox.last_checkpoint_hash,
                            checkpoint.last_checkpoint_hash
                        );
                        assert!(first.replace((reply, pending.clone())).is_none());
                    } else {
                        assert_eq!(payloads, [EngineCall::NewPayload(execution)]);
                        let (original, expected) = first.as_ref().unwrap();
                        assert_eq!(&reply, original);
                        assert_eq!(pending, expected);
                    }
                    0
                }
                3 | 4 | 7 => try_commit(&mut app, step).await,
                6 => {
                    // Keep the first result for comparison only. Reopen from disk and the EL.
                    app = reopen_committed(&app).await;
                    0
                }
                _ => panic!("unexpected storage step {step}"),
            };
            let reported = info(&mut app).await.unwrap();
            let disk = app.store.load().unwrap().unwrap();
            assert_eq!(app.state(), Some(&disk));
            assert_eq!(reported.last_block_height.value(), disk.last_height);
            assert_eq!(reported.last_block_app_hash.as_bytes(), disk.parent.hash.as_slice());
            assert_eq!(app.store.load_at(5).unwrap().as_ref(), Some(&parent));
            let expected = first.as_ref().map(|(_, state)| state);
            let saved = (disk.last_height == 6).then_some(&disk);
            assert_eq!(app.store.load_at(6).unwrap().as_ref(), saved);
            if let Some(next) = app.pending.as_ref() {
                assert_eq!(Some(next), expected);
                assert!(saved.is_none());
            }
            assert_eq!(&disk, if saved.is_some() { expected.unwrap() } else { &parent });
            let engine = app.engine().state();
            let (height, header) = engine.chain.last_key_value().unwrap();
            assert_eq!(header.hash_slow(), expected.unwrap_or(&parent).parent.hash);
            rows.push([
                mode,
                step,
                result,
                reported.last_block_height.value() + 39,
                disk.last_height + 39,
                app.pending.as_ref().map_or(0, |state| state.last_height + 39),
                *height + 39,
                u64::from(app.store.fatal_evidence().unwrap().is_some()),
                u64::from(app.trust.is_ready()),
                forkchoice.0,
                forkchoice.1,
            ]);
        }
        println!("ETNA {}", json!(rows));
    }
}
