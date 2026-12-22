//! Restoring a committed execution suffix when the EL lost it and has no peers.

use std::time::Duration;

use alloy_primitives::B256;

use super::{
    proposal::{bft_time, next_height, process, process_req, propose, step},
    *,
};
use crate::{app::execution_recovery::SuffixRestore, store::Record};

/// Lose all execution blocks above the generation start, retaining only that ancestor's state.
fn lose_suffix(app: &App<MockL1, MockEngine>) {
    let state = app.state().unwrap();
    let boundary = state.start_height();
    let ancestor = app.engine().state().chain[&boundary].hash_slow();
    let mut engine = app.engine().state();
    engine.chain.retain(|number, _| *number <= boundary);
    engine.known.retain(|_, header| header.number <= boundary);
    engine.historical_state.insert(ancestor);
    engine.require_payload_parent = true;
    engine.calls.clear();
    assert!(engine.backfill.is_empty(), "no peer-provided blocks");
}

#[tokio::test(start_paused = true)]
async fn startup_restores_committed_execution_suffix_without_peers() {
    let fx = Fixture::genesis(1);
    let dir = tempfile::tempdir().unwrap();
    let mut app = initialized(&fx, dir.path()).await;
    for _ in 0..3 {
        step(&mut app).await;
    }
    let committed = app.state().unwrap().clone();
    lose_suffix(&app);
    let engine = app.engine().reopen();
    engine.state().historical_state.insert(committed.genesis.genesis_hash);
    engine.state().require_payload_parent = true;
    drop(app);
    let mut reopened =
        app_with(fx.l1(), engine, fx.params.clone(), dir.path(), crate::test_utils::test_options());
    let response = tokio::time::timeout(Duration::from_secs(2), info(&mut reopened))
        .await
        .expect("local committed payloads restore the EL without peer sync")
        .unwrap();
    assert_eq!(response.last_block_height.value(), committed.last_height);
    assert_eq!(response.last_block_app_hash, crate::app::app_hash(&committed));
    assert_eq!(
        reopened.engine().state().chain[&committed.last_height].hash_slow(),
        committed.parent.hash
    );
    assert_eq!(reopened.state(), Some(&committed), "recovery never rewrites app state");
}

#[tokio::test(start_paused = true)]
async fn process_restores_committed_execution_suffix_without_canonicalizing_the_proposal() {
    let fx = Fixture::genesis(1);
    let dir = tempfile::tempdir().unwrap();
    let mut app = initialized(&fx, dir.path()).await;
    for _ in 0..3 {
        step(&mut app).await;
    }
    let envelope = propose(&mut app).await;
    let req = process_req(&app, next_height(&app), bft_time(&app), vec![envelope.encode()]);
    let committed = app.state().unwrap().clone();
    lose_suffix(&app);
    let response = tokio::time::timeout(Duration::from_secs(2), process(&mut app, req))
        .await
        .expect("ProcessProposal re-feeds the committed ancestors");
    assert_eq!(response, response::ProcessProposal::Accept);
    assert_eq!(app.state(), Some(&committed));
    assert_eq!(
        app.engine().state().chain[&committed.last_height].hash_slow(),
        committed.parent.hash
    );
    assert!(!app.engine().calls().iter().any(|call| matches!(call,
        EngineCall::Forkchoice { head, .. } if *head == envelope.block.header.hash_slow())));
    assert!(app.engine().calls().iter().any(|call| matches!(call,
        EngineCall::Forkchoice { head, safe, finalized }
            if *head == committed.parent.hash && *safe == B256::ZERO && *finalized == B256::ZERO)));
}

/// Replace auxiliary bytes with a checksum-valid RLP block, simulating coherent local damage.
fn replace_body(store: &Store, block: &crate::ExecutionBlock) {
    store.execution_blocks().replace(block.header.number, &alloy_rlp::encode(block));
}

#[tokio::test(start_paused = true)]
async fn unavailable_execution_sidecars_keep_process_pending_without_false_rejection() {
    for corrupt in [false, true] {
        let fx = Fixture::genesis(1);
        let dir = tempfile::tempdir().unwrap();
        let mut app = initialized(&fx, dir.path()).await;
        for _ in 0..3 {
            step(&mut app).await;
        }
        let envelope = propose(&mut app).await;
        let req = process_req(&app, next_height(&app), bft_time(&app), vec![envelope.encode()]);
        let committed = app.state().unwrap().clone();
        if corrupt {
            app.store.execution_blocks().replace(2, b"");
        } else {
            app.store.execution_blocks().remove(2).expect("the body is retained");
        }
        lose_suffix(&app);
        assert!(
            tokio::time::timeout(Duration::from_secs(1), process(&mut app, req)).await.is_err()
        );
        assert_eq!(app.state(), Some(&committed));
        assert!(app.halt.is_none(), "missing auxiliary bodies are not invalid proposals");
        assert!(!dir.path().join("fatal-evidence.txt").exists());
        assert!(!app.engine().calls().iter().any(|call| matches!(call,
            EngineCall::Forkchoice { head, .. } if *head == envelope.block.header.hash_slow())));
        assert!(
            !app.engine().state().known.contains_key(&committed.parent.hash),
            "authenticate the complete available suffix before re-feeding it"
        );
    }
}

#[tokio::test(start_paused = true)]
async fn coherent_execution_sidecar_hash_or_transaction_root_damage_halts_before_replay() {
    for damage_transactions in [false, true] {
        let fx = Fixture::genesis(1);
        let dir = tempfile::tempdir().unwrap();
        let mut app = initialized(&fx, dir.path()).await;
        let mut block = step(&mut app).await.block;
        step(&mut app).await;
        if damage_transactions {
            block.transactions.push(alloy_primitives::Bytes::from_static(&[0xff]));
        } else {
            block.header.timestamp += 1;
        }
        replace_body(&app.store, &block);
        let committed = app.state().unwrap().clone();
        lose_suffix(&app);
        let error = app.restore_committed_execution(&committed).await.unwrap_err();
        assert!(matches!(error, AbciError::SafetyHalt(_)), "{error}");
        assert!(
            !app.engine().calls().iter().any(|call| matches!(call, EngineCall::NewPayload(_))),
            "no unauthenticated suffix is executed"
        );
        assert_eq!(app.state(), Some(&committed));
    }
}

#[tokio::test(start_paused = true)]
async fn execution_recovery_stops_at_the_import_floor_and_requires_its_existing_state() {
    for keep_floor in [false, true] {
        let fx = Fixture::genesis(1);
        let dir = tempfile::tempdir().unwrap();
        let mut app = initialized(&fx, dir.path()).await;
        step(&mut app).await;
        let floor = step(&mut app).await.block.header;
        step(&mut app).await;
        let mut committed = app.state().unwrap().clone();
        committed.execution_floor =
            Some(crate::store::ExecutionFloor { number: floor.number, hash: floor.hash_slow() });
        app.store.save(&committed).unwrap();
        lose_suffix(&app);
        if keep_floor {
            let mut engine = app.engine().state();
            engine.chain.insert(floor.number, floor.clone());
            engine.known.insert(floor.hash_slow(), floor.clone());
            engine.historical_state.insert(floor.hash_slow());
        }
        let engine = Arc::clone(&app.engine);
        drop(app);
        let engine = Arc::try_unwrap(engine).expect("app released the execution engine");
        let mut reopened = app_with(
            fx.l1(),
            engine,
            fx.params.clone(),
            dir.path(),
            crate::test_utils::test_options(),
        );
        let result = tokio::time::timeout(Duration::from_secs(1), info(&mut reopened)).await;
        if keep_floor {
            assert_eq!(result.unwrap().unwrap().last_block_height.value(), committed.last_height);
        } else {
            assert!(result.is_err(), "sidecars never recreate an absent execution floor");
        }
        assert!(
            !reopened.engine().calls().iter().any(|call| matches!(call,
            EngineCall::NewPayload(hash) if *hash == floor.hash_slow())),
            "never replay the execution floor"
        );
        assert_eq!(reopened.state(), Some(&committed));
    }
}

#[tokio::test]
async fn execution_sidecar_write_failure_prevents_a_finalized_state_from_becoming_committable() {
    let fx = Fixture::genesis(1);
    let dir = tempfile::tempdir().unwrap();
    let mut app = initialized(&fx, dir.path()).await;
    let original = app.state().unwrap().clone();
    let envelope = propose(&mut app).await;
    let (accepted, req) = super::proposal::judge(&mut app, &envelope).await;
    assert_eq!(accepted, response::ProcessProposal::Accept);
    std::fs::write(dir.path().join("execution-block"), b"").unwrap();
    let result = super::proposal::finalize(&mut app, super::proposal::finalize_req(&req)).await;
    assert!(matches!(result, Err(AbciError::Store(_))), "{result:?}");
    assert!(app.pending.is_none(), "failed payload durability prevents Commit acknowledgement");
    assert_eq!(app.state(), Some(&original));
    assert_eq!(app.store.load().unwrap(), Some(original));
}

#[tokio::test(start_paused = true)]
async fn syncing_payload_nudges_the_committed_head_even_when_its_state_is_present() {
    let fx = Fixture::genesis(1);
    let dir = tempfile::tempdir().unwrap();
    let mut app = initialized(&fx, dir.path()).await;
    step(&mut app).await;
    let envelope = propose(&mut app).await;
    let committed = app.state().unwrap().clone();
    {
        let mut engine = app.engine().state();
        engine.historical_state.insert(committed.parent.hash);
        engine.new_payload_script.extend([
            Ok(crate::engine::PayloadVerdict::Syncing),
            Ok(crate::engine::PayloadVerdict::Valid),
        ]);
        engine.calls.clear();
    }
    let req = process_req(&app, next_height(&app), bft_time(&app), vec![envelope.encode()]);
    assert_eq!(process(&mut app, req).await, response::ProcessProposal::Accept);
    let choices: Vec<_> = app
        .engine()
        .calls()
        .into_iter()
        .filter(|call| matches!(call, EngineCall::Forkchoice { .. }))
        .collect();
    assert_eq!(
        choices,
        [EngineCall::Forkchoice {
            head: committed.parent.hash,
            safe: B256::ZERO,
            finalized: B256::ZERO
        }]
    );
    assert_eq!(
        app.engine().state().chain[&committed.last_height].hash_slow(),
        committed.parent.hash
    );
    assert!(!app.engine().state().chain.contains_key(&envelope.block.header.number));
}

#[tokio::test(start_paused = true)]
async fn missing_start_state_never_replays_the_available_generation_archive() {
    let fx = Fixture::genesis(1);
    let dir = tempfile::tempdir().unwrap();
    let mut app = initialized(&fx, dir.path()).await;
    for _ in 0..6 {
        step(&mut app).await;
    }
    let committed = app.state().unwrap().clone();
    {
        let mut engine = app.engine().state();
        engine.chain.clear();
        engine.known.clear();
        engine.historical_state.clear();
        engine.calls.clear();
    }
    // The EL lacks the start's block and state, which no retained body recreates.
    assert_eq!(
        app.restore_committed_execution(&committed).await.unwrap(),
        SuffixRestore::Missing(committed.start_height())
    );
    assert!(
        !app.engine()
            .calls()
            .iter()
            .any(|call| matches!(call, EngineCall::NewPayload(_) | EngineCall::Forkchoice { .. })),
        "the complete backward traversal must reach an existing stateful ancestor first"
    );
    assert_eq!(app.state(), Some(&committed));
}

/// Bodies below the checkpoint are pruned, so a restore that needs one reports missing data.
#[tokio::test(start_paused = true)]
async fn el_suffix_below_the_checkpoint_is_missing_not_a_halt() {
    let fx = super::finalize::short_limit_at(20);
    let dir = tempfile::tempdir().unwrap();
    let (app, _) = super::finalize::multi_height_run(&fx, dir.path()).await;
    let committed = app.state().unwrap().clone();
    let floor = committed.comet_history_floor();
    assert!(floor > 21, "the checkpoint passed the start");
    assert_eq!(app.store.load_execution_block(floor - 1).unwrap(), Record::Missing);
    assert!(matches!(app.store.load_execution_block(floor).unwrap(), Record::Valid(_)));
    lose_suffix(&app);
    assert_eq!(
        app.restore_committed_execution(&committed).await.unwrap(),
        SuffixRestore::Missing(floor - 1)
    );
    assert!(
        !app.engine().calls().iter().any(|call| matches!(call, EngineCall::NewPayload(_))),
        "nothing is re-fed before the whole suffix is authenticated"
    );
    assert!(app.halt.is_none());
    assert!(app.store.fatal_evidence().unwrap().is_none());
    assert_eq!(app.state(), Some(&committed));
}

#[tokio::test(start_paused = true)]
async fn restart_ignores_execution_sidecars_above_the_committed_app_state() {
    let fx = Fixture::genesis(1);
    let dir = tempfile::tempdir().unwrap();
    let mut app = initialized(&fx, dir.path()).await;
    for _ in 0..3 {
        step(&mut app).await;
    }
    let committed = app.state().unwrap().clone();
    let envelope = propose(&mut app).await;
    let (_, req) = super::proposal::judge(&mut app, &envelope).await;
    super::proposal::finalize(&mut app, super::proposal::finalize_req(&req)).await.unwrap();
    assert!(matches!(app.store.load_execution_block(4).unwrap(), Record::Valid(_)));
    lose_suffix(&app);
    let engine = Arc::clone(&app.engine);
    drop(app);
    let engine = Arc::try_unwrap(engine).expect("app released the execution engine");
    let mut reopened =
        app_with(fx.l1(), engine, fx.params.clone(), dir.path(), crate::test_utils::test_options());
    let response =
        tokio::time::timeout(Duration::from_secs(2), info(&mut reopened)).await.unwrap().unwrap();
    assert_eq!(response.last_block_height.value(), committed.last_height);
    assert!(
        !reopened.engine().calls().iter().any(|call| matches!(call,
        EngineCall::NewPayload(hash) if *hash == envelope.block.header.hash_slow())),
        "an orphan sidecar is never evidence of an app commit"
    );
    assert_eq!(reopened.state(), Some(&committed));
}

#[tokio::test(start_paused = true)]
async fn cached_finalize_restores_a_suffix_lost_after_process_accepted_without_peers() {
    let fx = Fixture::genesis(1);
    let dir = tempfile::tempdir().unwrap();
    let mut app = initialized(&fx, dir.path()).await;
    for _ in 0..3 {
        step(&mut app).await;
    }
    let committed = app.state().unwrap().clone();
    let envelope = propose(&mut app).await;
    let (accepted, req) = super::proposal::judge(&mut app, &envelope).await;
    assert_eq!(accepted, response::ProcessProposal::Accept);
    lose_suffix(&app);
    let result = tokio::time::timeout(
        Duration::from_secs(2),
        super::proposal::finalize(&mut app, super::proposal::finalize_req(&req)),
    )
    .await
    .expect("cached Finalize re-feeds committed ancestors without peer sync")
    .unwrap();
    assert_eq!(result.app_hash, crate::app::app_hash(app.pending.as_ref().unwrap()));
    assert_eq!(app.pending.as_ref().unwrap().parent.hash, envelope.block.header.hash_slow());
    assert_eq!(app.state(), Some(&committed), "Finalize leaves the new app state pending");
    assert_eq!(
        app.engine().state().chain[&envelope.block.header.number].hash_slow(),
        envelope.block.header.hash_slow()
    );
}

#[tokio::test(start_paused = true)]
async fn prepare_first_restores_a_lost_committed_suffix_before_building_without_peers() {
    let fx = Fixture::genesis(1);
    let dir = tempfile::tempdir().unwrap();
    let mut app = initialized(&fx, dir.path()).await;
    for _ in 0..3 {
        step(&mut app).await;
    }
    let committed = app.state().unwrap().clone();
    lose_suffix(&app);
    let envelope = propose(&mut app).await;
    assert_eq!(envelope.block.header.parent_hash, committed.parent.hash);
    assert_eq!(app.state(), Some(&committed));
    assert!(!dir.path().join("fatal-evidence.txt").exists());
    let calls = app.engine().calls();
    let restore = calls
        .iter()
        .position(|call| {
            matches!(call,
        EngineCall::Forkchoice { head, .. } if *head == committed.parent.hash)
        })
        .unwrap();
    let build =
        calls.iter().position(|call| matches!(call, EngineCall::BuildBlock { .. })).unwrap();
    assert!(restore < build, "restore the committed parent before asking the EL to build");
    assert!(!calls.iter().any(|call| matches!(call,
        EngineCall::Forkchoice { head, .. } if *head == envelope.block.header.hash_slow())));
}

#[tokio::test(start_paused = true)]
async fn prepare_parent_recovery_uses_the_same_total_proposal_timeout() {
    let fx = Fixture::genesis(1);
    let dir = tempfile::tempdir().unwrap();
    let mut app = initialized(&fx, dir.path()).await;
    for _ in 0..3 {
        step(&mut app).await;
    }
    let committed = app.state().unwrap().clone();
    lose_suffix(&app);
    app.store.execution_blocks().remove(3).expect("the body is retained");
    app.engine().state().delay = Some(app.opts.prepare_timeout / 2);
    let request = super::proposal::prepare_req(&app, next_height(&app), bft_time(&app));
    let start = tokio::time::Instant::now();
    let output = super::proposal::prepare(&mut app, request).await;
    assert!(output.is_empty(), "unavailable parent produces a nonconsuming placeholder");
    assert!(start.elapsed() <= app.opts.prepare_timeout);
    assert_eq!(app.state(), Some(&committed));
    assert!(!dir.path().join("fatal-evidence.txt").exists());
    assert!(!app.engine().calls().iter().any(|call| matches!(call, EngineCall::BuildBlock { .. })));
}

#[tokio::test(start_paused = true)]
async fn prepare_repairs_a_second_execution_crash_at_the_same_committed_parent() {
    let fx = Fixture::genesis(1);
    let dir = tempfile::tempdir().unwrap();
    let mut app = initialized(&fx, dir.path()).await;
    for _ in 0..3 {
        step(&mut app).await;
    }
    let committed = app.state().unwrap().clone();
    for _ in 0..2 {
        lose_suffix(&app);
        let envelope = propose(&mut app).await;
        assert_eq!(envelope.block.header.parent_hash, committed.parent.hash);
        assert_eq!(app.state(), Some(&committed), "no Commit separates the crashes");
        assert_eq!(
            app.engine().state().chain[&committed.last_height].hash_slow(),
            committed.parent.hash
        );
        assert!(
            app.engine().calls().iter().any(|call| matches!(call,
            EngineCall::NewPayload(hash) if *hash == committed.parent.hash)),
            "every new crash re-feeds the lost committed payload"
        );
    }
}
