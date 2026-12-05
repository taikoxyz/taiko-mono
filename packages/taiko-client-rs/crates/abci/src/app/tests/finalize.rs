//! `FinalizeBlock` and `Commit` tests.

use std::time::Duration;

use alloy_primitives::B256;
use tendermint::{AppHash, Hash, abci::Code};

use super::{
    proposal::{
        bft_time, commit, decide, finalize, finalize_req, hand_envelope, hand_forced_envelope,
        judge, mid_epoch, next_height, plant_due_entry, process, process_req, propose,
        sample_tx_list, set_anchor_age, step, validate, with_extra_transaction,
    },
    *,
};
use crate::{
    app::{
        FINALIZE_RETRY_ESCALATE, FINALIZE_RETRY_INITIAL, FINALIZE_RETRY_MAX, MAX_VERDICTS,
        finalize::{Backoff, DECIDED_BLOCK},
        validate::{Rejection, Validated},
    },
    engine::{EngineError, PayloadVerdict},
    envelope::EtnaEnvelope,
    forced::ForcedError,
    l1::{L1Error, RawL1Header},
    store::{AppState, Record, SEGMENT_HEIGHTS, SignerStatus},
    test_utils::{GenesisSpec, L1Call, LogCapture, l1_header},
    types::ParentInfo,
    valstate,
};

/// `(pubkey, power)` pairs of CometBFT validator updates, in response order.
pub(super) fn updates_of(resp: &response::FinalizeBlock) -> Vec<(crate::key::ConsensusKey, u64)> {
    resp.validator_updates.iter().map(|u| (u.pub_key, u.power.value())).collect()
}

/// The engine calls `app` made after the first `from` ones.
fn engine_calls_since(app: &App<MockL1, MockEngine>, from: usize) -> Vec<EngineCall> {
    app.engine().calls()[from..].to_vec()
}

/// Expects a safety halt; returns its message.
fn safety_halt(result: Result<response::FinalizeBlock, AbciError>) -> String {
    match result {
        Err(AbciError::SafetyHalt(msg)) => msg,
        other => panic!("expected a safety halt, got {other:?}"),
    }
}

/// A mid-epoch app whose own L1 finalized block 66, so its next proposal moves the anchor.
async fn anchor_moving(fx: &Fixture, dir: &Path) -> App<MockL1, MockEngine> {
    let app = mid_epoch(fx, dir, 5).await;
    let inbox = fx.inbox_with(fx.genesis.genesis_height + 3);
    fx.advance_l1(app.l1(), 66, &inbox);
    app
}

/// The moved checkpoint `S + 3` is here the first height of a segment.
#[tokio::test]
async fn commit_prunes_comet_history_below_the_committed_anchor_checkpoint() {
    let fx = started_at(SEGMENT_HEIGHTS - 3, GenesisSpec::new(2));
    let dir = tempfile::tempdir().unwrap();
    let mut app = anchor_moving(&fx, dir.path()).await;
    let b = fx.genesis.genesis_height;
    for height in b + 1..=b + 5 {
        app.store.save_comet_hash(height, B256::repeat_byte(height as u8)).unwrap();
    }

    step(&mut app).await;

    assert_eq!(app.state().unwrap().anchor.inbox.last_checkpoint_height, SEGMENT_HEIGHTS);
    for height in b + 1..b + 3 {
        assert_eq!(app.store.load_comet_hash(height).unwrap(), None, "height {height}");
    }
    for height in b + 3..=b + 6 {
        assert!(app.store.load_comet_hash(height).unwrap().is_some(), "height {height}");
    }
}

#[tokio::test]
async fn finalize_after_process_uses_the_cached_verdict() {
    let fx = Fixture::genesis(2);
    let dir = tempfile::tempdir().unwrap();
    let mut app = anchor_moving(&fx, dir.path()).await;
    let env = propose(&mut app).await;
    assert!(env.anchor.is_some());
    let (resp, req) = judge(&mut app, &env).await;
    assert_eq!(resp, response::ProcessProposal::Accept, "halt = {:?}", app.halt);

    app.l1().state().calls.clear();
    let before = app.engine().calls().len();
    let out = finalize(&mut app, finalize_req(&req)).await.expect("finalizes");
    let hash = env.block.header.hash_slow();
    let checkpoint = fx.inbox_with(fx.genesis.genesis_height + 3).last_checkpoint_hash;
    assert_eq!(
        engine_calls_since(&app, before),
        [EngineCall::Forkchoice { head: hash, safe: B256::ZERO, finalized: checkpoint },],
        "the cached verdict was executed already: no second newPayload"
    );
    assert!(app.l1().calls().is_empty(), "a cached verdict needs no L1 call");

    assert_eq!(out.tx_results.len(), 1, "one result for the one envelope transaction");
    assert_eq!(out.tx_results[0].code, Code::Ok);
    assert!(out.events.is_empty() && out.validator_updates.is_empty());
    assert_eq!(out.consensus_param_updates, None);
    assert_eq!(out.app_hash, crate::app::app_hash(app.pending.as_ref().unwrap()));
    assert_eq!(app.state().unwrap().last_height, next_height(&app) - 1, "not committed yet");
    assert_eq!(app.pending.as_ref().map(|s| s.parent.hash), Some(hash));
}

/// A planted verdict that validation would not derive proves the hit skips revalidation.
#[tokio::test]
async fn a_cached_verdict_is_reused_without_revalidation() {
    let fx = Fixture::genesis(2);
    let dir = tempfile::tempdir().unwrap();
    let mut app = anchor_moving(&fx, dir.path()).await;
    let env = propose(&mut app).await;
    let (resp, req) = judge(&mut app, &env).await;
    assert_eq!(resp, response::ProcessProposal::Accept, "halt = {:?}", app.halt);
    let mut planted = app.verdicts.get(&req.hash).cloned().expect("the verdict is cached");
    planted.anchor.inbox.last_checkpoint_height -= 1;
    assert_ne!(validate(&app, &env).unwrap().anchor, planted.anchor, "validation differs");
    app.verdicts.insert(req.hash, planted.clone());

    app.l1().state().calls.clear();
    finalize(&mut app, finalize_req(&req)).await.expect("finalizes");
    assert_eq!(
        app.pending.as_ref().map(|s| &s.anchor),
        Some(&planted.anchor),
        "the planted verdict decides the pending state"
    );
    assert!(app.l1().calls().is_empty(), "a hit confirms no anchor in the own L1");
    assert!(app.verdicts.is_empty(), "the verdict is taken");
}

#[tokio::test]
async fn the_verdict_cache_is_bounded_and_an_evicted_block_still_finalizes() {
    let fx = Fixture::genesis(2);
    let dir = tempfile::tempdir().unwrap();
    let mut app = anchor_moving(&fx, dir.path()).await;
    let env = propose(&mut app).await;
    let (resp, req) = judge(&mut app, &env).await;
    assert_eq!(resp, response::ProcessProposal::Accept, "halt = {:?}", app.halt);
    for round in 1..=MAX_VERDICTS {
        let mut later = req.clone();
        later.hash = Hash::Sha256([u8::try_from(round).unwrap(); 32]);
        assert_eq!(process(&mut app, later).await, response::ProcessProposal::Accept);
    }
    assert_eq!(app.verdicts.len(), MAX_VERDICTS);
    assert!(app.verdicts.get(&req.hash).is_none(), "the oldest verdict is evicted");

    // Processing a kept block again refreshes it instead of adding a second verdict.
    let mut kept = req.clone();
    kept.hash = Hash::Sha256([1; 32]);
    assert_eq!(process(&mut app, kept.clone()).await, response::ProcessProposal::Accept);
    assert_eq!(app.verdicts.len(), MAX_VERDICTS);

    let before = app.engine().calls().len();
    finalize(&mut app, finalize_req(&req)).await.expect("the evicted block finalizes");
    let hash = env.block.header.hash_slow();
    let checkpoint = fx.inbox_with(fx.genesis.genesis_height + 3).last_checkpoint_hash;
    assert_eq!(
        engine_calls_since(&app, before),
        [
            EngineCall::HeaderByNumber(fx.genesis.genesis_height + 3),
            EngineCall::NewPayload(hash),
            EngineCall::Forkchoice { head: hash, safe: B256::ZERO, finalized: checkpoint },
        ],
        "re-validated, its checkpoint ancestry checked and executed, as on a cold start"
    );
    assert_eq!(app.pending.as_ref().map(|s| s.parent.hash), Some(hash));
}

#[tokio::test]
async fn finalize_without_process_revalidates_and_executes() {
    let fx = Fixture::genesis(2);
    let (proposer_dir, validator_dir) =
        (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
    let mut proposer = anchor_moving(&fx, proposer_dir.path()).await;
    let env = propose(&mut proposer).await;
    let (_, req) = judge(&mut proposer, &env).await;
    let req = finalize_req(&req);

    let mut validator = anchor_moving(&fx, validator_dir.path()).await;
    validator.l1().state().calls.clear();
    let before = validator.engine().calls().len();
    let out = finalize(&mut validator, req.clone()).await.expect("finalizes");
    let hash = env.block.header.hash_slow();
    let checkpoint = fx.inbox_with(fx.genesis.genesis_height + 3).last_checkpoint_hash;
    assert_eq!(
        engine_calls_since(&validator, before),
        [
            EngineCall::HeaderByNumber(fx.genesis.genesis_height + 3),
            EngineCall::NewPayload(hash),
            EngineCall::Forkchoice { head: hash, safe: B256::ZERO, finalized: checkpoint },
        ],
        "the moved anchor's checkpoint is checked against the local chain before execution"
    );
    assert_eq!(
        validator.l1().calls(),
        [L1Call::Finalized, L1Call::CanonicalHash(66)],
        "the moved anchor is confirmed in the own L1 view"
    );
    let pending = validator.pending.as_ref().expect("pending state");
    assert_eq!(pending.anchor, fx.anchor_state(proposer.l1(), 66));

    assert_eq!(finalize(&mut proposer, req).await.expect("finalizes"), out, "same response");
    assert_eq!(proposer.pending, validator.pending, "same next state");
}

/// The EL backfills only once a forkchoice update names a head.
#[tokio::test(start_paused = true)]
async fn cold_finalize_points_an_el_missing_the_checkpoint_block_at_the_committed_head() {
    let fx = Fixture::genesis(2);
    let (proposer_dir, validator_dir) =
        (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
    let mut proposer = anchor_moving(&fx, proposer_dir.path()).await;
    let env = propose(&mut proposer).await;
    let (_, req) = judge(&mut proposer, &env).await;

    let mut validator = anchor_moving(&fx, validator_dir.path()).await;
    let checkpoint_height = fx.genesis.genesis_height + 3;
    let parent = validator.state().unwrap().parent.hash;
    {
        let mut engine = validator.engine().state();
        let lost = engine.chain.split_off(&checkpoint_height);
        assert!(lost.contains_key(&checkpoint_height), "the checkpoint block is lost");
        for header in lost.values() {
            engine.known.remove(&header.hash_slow());
        }
        assert!(!engine.known.contains_key(&parent), "the EL does not hold the committed parent");
        engine.backfill = lost;
        engine.forkchoice_script.push_back(Err(EngineError::Transport("down".into())));
    }
    let before = validator.engine().calls().len();
    let finalizing = finalize(&mut validator, finalize_req(&req));
    let out = tokio::time::timeout(FINALIZE_RETRY_ESCALATE, finalizing)
        .await
        .expect("the EL backfills once pointed at the committed head")
        .expect("finalizes");

    let nudge = EngineCall::Forkchoice { head: parent, safe: B256::ZERO, finalized: B256::ZERO };
    let hash = env.block.header.hash_slow();
    let checkpoint = fx.inbox_with(checkpoint_height).last_checkpoint_hash;
    assert_eq!(
        engine_calls_since(&validator, before),
        [
            EngineCall::HeaderByNumber(checkpoint_height),
            EngineCall::HeaderByNumber(validator.state().unwrap().last_height),
            nudge.clone(),
            EngineCall::HeaderByNumber(checkpoint_height),
            EngineCall::HeaderByNumber(validator.state().unwrap().last_height),
            nudge,
            EngineCall::HeaderByNumber(checkpoint_height),
            EngineCall::NewPayload(hash),
            EngineCall::Forkchoice { head: hash, safe: B256::ZERO, finalized: checkpoint },
        ],
        "missing, nudge fails; missing, nudge backfills; then checked and executed"
    );
    assert!(validator.halt.is_none(), "a missing local block is waited for, never halted on");
    assert_eq!(finalize(&mut proposer, finalize_req(&req)).await.expect("finalizes"), out);
    assert_eq!(proposer.pending, validator.pending, "same next state");
}

#[tokio::test]
async fn finalized_head_advance_keeps_hot_and_cold_finalization_identical() {
    let fx = Fixture::genesis(2);
    let (hot_dir, cold_dir) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
    let mut hot = anchor_moving(&fx, hot_dir.path()).await;
    let env = propose(&mut hot).await;
    assert_eq!(env.anchor.as_ref().unwrap().l1_header.number(), 66);
    let (resp, req) = judge(&mut hot, &env).await;
    assert_eq!(resp, response::ProcessProposal::Accept);
    let mut cold = anchor_moving(&fx, cold_dir.path()).await;
    assert_eq!(hot.state(), cold.state());
    assert!(cold.verdicts.is_empty());

    fx.advance_l1(hot.l1(), 10_066, &fx.inbox);
    fx.advance_l1(cold.l1(), 10_066, &fx.inbox);
    let out = finalize(&mut hot, finalize_req(&req)).await.expect("hot finalizes");
    assert_eq!(finalize(&mut cold, finalize_req(&req)).await.expect("cold finalizes"), out);
    assert_eq!(hot.pending, cold.pending, "independent replay derives the same next state");
    assert_eq!(hot.pending.as_ref().unwrap().anchor.number, 66, "the fixed anchor is retained");

    commit(&mut hot).await.expect("hot commits");
    commit(&mut cold).await.expect("cold commits");
    assert_eq!(hot.state(), cold.state(), "identical state is committed");
    assert_eq!(hot.state().unwrap().parent.hash, env.block.header.hash_slow());
}

#[tokio::test]
async fn finalize_updates_parent_and_anchor() {
    let fx = Fixture::genesis(3);
    let dir = tempfile::tempdir().unwrap();
    let mut app = initialized(&fx, dir.path()).await;
    let h0 = fx.genesis.genesis_height + 1;

    let env = propose(&mut app).await;
    let (_, req) = judge(&mut app, &env).await;
    let before = app.state().unwrap().clone();
    finalize(&mut app, finalize_req(&req)).await.expect("finalizes");
    let h = &env.block.header;
    let mut expected = before.clone();
    expected.last_height = h0;
    expected.parent_signers = before.val_state.current.entries.clone();
    expected.val_state = before.val_state.advance(&[]).unwrap();
    expected.last_comet_hash = B256::from_slice(req.hash.as_bytes());
    expected.parent = ParentInfo {
        number: h0,
        hash: h.hash_slow(),
        timestamp: h.timestamp,
        gas_limit: h.gas_limit,
        gas_used: h.gas_used,
        base_fee: h.base_fee_per_gas.unwrap(),
        difficulty: h.difficulty,
        grandparent_timestamp: before.parent.timestamp,
    };
    expected.anchor = fx.anchor_state(app.l1(), fx.genesis.l1_0);
    // The launch anchor's minimum total stake is 2^256 − 1.
    expected.signers.after = SignerStatus::min_total_stake_max(&fx.fallback_keys);
    assert_eq!(app.pending.as_ref(), Some(&expected));
    assert_eq!(app.state(), Some(&before), "the committed state waits for Commit");
    commit(&mut app).await.expect("commits");
    assert_eq!(app.state(), Some(&expected));

    let env = step(&mut app).await;
    let state = app.state().unwrap();
    assert_eq!(state.last_height, h0 + 1);
    assert_eq!(state.parent.hash, env.block.header.hash_slow());
    assert_eq!(state.parent.grandparent_timestamp, expected.parent.timestamp);
    assert_eq!(state.anchor, expected.anchor);
    assert_eq!(state.val_state.current.members(), expected.val_state.current.members());

    let inbox = fx.inbox_at_checkpoint(h0, expected.parent.hash);
    fx.advance_l1(app.l1(), 66, &inbox);
    step(&mut app).await;
    assert_eq!(app.state().unwrap().anchor, fx.anchor_state(app.l1(), 66));
}

#[tokio::test]
async fn forkchoice_finalizes_the_anchored_checkpoint() {
    let fx = Fixture::genesis(1);
    let dir = tempfile::tempdir().unwrap();

    // At H_0 the anchored checkpoint is the Etna start block.
    let mut app = initialized(&fx, dir.path()).await;
    let before = app.engine().calls().len();
    let env = step(&mut app).await;
    let hash = env.block.header.hash_slow();
    let fcu = EngineCall::Forkchoice { head: hash, safe: B256::ZERO, finalized: fx.genesis_hash() };
    assert!(engine_calls_since(&app, before).ends_with(&[fcu]));

    let h0 = env.block.header.hash_slow();
    let inbox = fx.inbox_at_checkpoint(env.block.header.number, h0);
    fx.advance_l1(app.l1(), 66, &inbox);
    let before = app.engine().calls().len();
    let env = step(&mut app).await;
    let hash = env.block.header.hash_slow();
    let fcu = EngineCall::Forkchoice { head: hash, safe: B256::ZERO, finalized: h0 };
    assert!(engine_calls_since(&app, before).ends_with(&[fcu]));
}

#[tokio::test]
async fn execution_failures_of_a_decided_block_are_safety_halts() {
    let fx = Fixture::genesis(1);
    let dir = tempfile::tempdir().unwrap();
    let mut app = mid_epoch(&fx, dir.path(), 5).await;
    let env = propose(&mut app).await;
    let req =
        finalize_req(&process_req(&app, next_height(&app), bft_time(&app), vec![env.encode()]));
    let committed = app.state().cloned();

    let new_payload = [
        Ok(PayloadVerdict::Invalid("bad state root".into())),
        Err(EngineError::NotEtnaShaped("withdrawals_root")),
    ];
    for script in new_payload {
        app.engine().state().new_payload_script.push_back(script);
        let msg = safety_halt(finalize(&mut app, req.clone()).await);
        assert!(msg.contains("engine_newPayload"), "{msg}");
    }
    app.engine().state().forkchoice_script.push_back(Ok(PayloadVerdict::Invalid("no".into())));
    let msg = safety_halt(finalize(&mut app, req.clone()).await);
    assert!(msg.contains("engine_forkchoiceUpdated"), "{msg}");

    assert_eq!(app.pending, None, "nothing becomes pending");
    assert_eq!(app.state().cloned(), committed);
}

/// These replies are deterministic, so retrying cannot change them.
#[tokio::test]
async fn el_error_replies_on_a_decided_block_are_safety_halts() {
    let fx = Fixture::genesis(1);
    let dir = tempfile::tempdir().unwrap();
    let mut app = mid_epoch(&fx, dir.path(), 5).await;
    let env = propose(&mut app).await;
    let req =
        finalize_req(&process_req(&app, next_height(&app), bft_time(&app), vec![env.encode()]));
    let reply = |code: i64, message: &str| EngineError::ErrorReply {
        call: "engine_x at http://el.test/".into(),
        code,
        message: message.into(),
    };

    let before = app.engine().calls().len();
    app.engine()
        .state()
        .forkchoice_script
        .push_back(Err(reply(-38002, "Invalid forkchoice state")));
    let msg = safety_halt(finalize(&mut app, req.clone()).await);
    assert!(msg.contains("engine_forkchoiceUpdated") && msg.contains("-38002"), "{msg}");
    let fcus = engine_calls_since(&app, before)
        .iter()
        .filter(|c| matches!(c, EngineCall::Forkchoice { .. }))
        .count();
    assert_eq!(fcus, 1, "an error reply is not retried");

    for error in [
        reply(-32602, "Invalid params"),
        reply(-38005, "Unsupported fork"),
        EngineError::BadReply("null".into()),
    ] {
        let before = app.engine().calls().len();
        app.engine().state().new_payload_script.push_back(Err(error.clone()));
        let msg = safety_halt(finalize(&mut app, req.clone()).await);
        assert!(msg.contains("engine_newPayload"), "{error:?}: {msg}");
        assert_eq!(
            engine_calls_since(&app, before),
            [EngineCall::NewPayload(env.block.header.hash_slow())],
            "{error:?} is not retried and the forkchoice never moves"
        );
    }
    assert_eq!(app.pending, None, "nothing becomes pending");
}

/// reth answers `-32603` during shutdown and on database faults: not a verdict on the block.
#[tokio::test(start_paused = true)]
async fn transient_el_error_replies_are_retried_until_the_block_finalizes() {
    let fx = Fixture::genesis(1);
    let dir = tempfile::tempdir().unwrap();
    let mut app = mid_epoch(&fx, dir.path(), 5).await;
    let env = propose(&mut app).await;
    let req =
        finalize_req(&process_req(&app, next_height(&app), bft_time(&app), vec![env.encode()]));
    let reply = |code: i64, message: &str| EngineError::ErrorReply {
        call: "engine_x at http://el.test/".into(),
        code,
        message: message.into(),
    };
    {
        let mut engine = app.engine().state();
        engine.new_payload_script.extend([
            Err(reply(-32603, "beacon consensus engine task stopped")),
            Err(reply(-32603, "database error")),
        ]);
        engine.forkchoice_script.extend([
            Err(reply(-32603, "beacon consensus engine task stopped")),
            Err(reply(-32001, "busy")),
        ]);
    }
    let before = app.engine().calls().len();
    let start = tokio::time::Instant::now();
    tokio::time::timeout(Duration::from_secs(600), finalize(&mut app, req))
        .await
        .expect("the retried calls succeed")
        .expect("finalizes once the EL answers");

    // One backoff shared by newPayload and the forkchoice update.
    assert_eq!(start.elapsed(), Duration::from_millis(100 + 200 + 400 + 800));
    let hash = env.block.header.hash_slow();
    let fcu = EngineCall::Forkchoice { head: hash, safe: B256::ZERO, finalized: fx.genesis_hash() };
    assert_eq!(
        engine_calls_since(&app, before),
        [
            EngineCall::NewPayload(hash),
            EngineCall::NewPayload(hash),
            EngineCall::NewPayload(hash),
            fcu.clone(),
            fcu.clone(),
            fcu,
        ]
    );
    assert_eq!(app.pending.as_ref().map(|s| s.parent.hash), Some(hash));
}

/// alethia-reth sends `INVALID` with a `null` `validationError`, which alloy's decoding refuses.
#[tokio::test(start_paused = true)]
async fn rpc_engine_invalid_without_a_validation_error_is_a_safety_halt() {
    use alloy_provider::ProviderBuilder;
    use alloy_transport::mock::Asserter;

    use crate::engine::RpcEngine;

    let fx = Fixture::genesis(1);
    let dir = tempfile::tempdir().unwrap();
    let mut app = mid_epoch(&fx, dir.path(), 5).await;
    let env = propose(&mut app).await;
    let req =
        finalize_req(&process_req(&app, next_height(&app), bft_time(&app), vec![env.encode()]));
    Store::volatile(dir.path().to_path_buf()).save(app.state().unwrap()).unwrap();
    drop(app);

    let (l2, auth) = (Asserter::new(), Asserter::new());
    let engine = RpcEngine::from_parts(
        ProviderBuilder::default().connect_mocked_client(l2),
        "http://l2-http.test/".into(),
        ProviderBuilder::default().connect_mocked_client(auth.clone()),
        "http://l2-auth.test/".into(),
    );
    auth.push_success(
        &serde_json::json!({ "status": "INVALID", "latestValidHash": null, "validationError": null }),
    );
    let mut app = App::new(
        fx.l1(),
        engine,
        fx.params.clone(),
        Store::volatile(dir.path().to_path_buf()),
        crate::test_utils::test_options(),
    )
    .expect("the app restarts on the RPC engine");
    let result =
        tokio::time::timeout(Duration::from_secs(600), app.handle(Request::FinalizeBlock(req)))
            .await
            .expect("FinalizeBlock halts instead of retrying");
    match result {
        Err(AbciError::SafetyHalt(msg)) => {
            assert!(msg.contains("engine_newPayload answered INVALID: INVALID"), "{msg}")
        }
        other => panic!("expected a safety halt, got {other:?}"),
    }
}

#[tokio::test(start_paused = true)]
async fn forkchoice_syncing_after_a_cached_verdict_resends_the_payload() {
    let fx = Fixture::genesis(1);
    let dir = tempfile::tempdir().unwrap();
    let mut app = mid_epoch(&fx, dir.path(), 5).await;
    let env = propose(&mut app).await;
    let (resp, req) = judge(&mut app, &env).await;
    assert_eq!(resp, response::ProcessProposal::Accept, "halt = {:?}", app.halt);
    let hash = env.block.header.hash_slow();
    assert!(app.verdicts.get(&req.hash).expect("the verdict is cached").executed);
    app.engine().state().known.remove(&hash);

    let before = app.engine().calls().len();
    tokio::time::timeout(Duration::from_secs(600), finalize(&mut app, finalize_req(&req)))
        .await
        .expect("the re-sent payload lets the forkchoice through")
        .expect("finalizes once the EL has the block");
    let fcu = EngineCall::Forkchoice { head: hash, safe: B256::ZERO, finalized: fx.genesis_hash() };
    assert_eq!(
        engine_calls_since(&app, before),
        [fcu.clone(), EngineCall::NewPayload(hash), fcu],
        "SYNCING on the forkchoice re-sends the payload first"
    );
    assert_eq!(
        app.engine().state().chain.get(&env.block.header.number).map(|h| h.hash_slow()),
        Some(hash)
    );
}

#[tokio::test(start_paused = true)]
async fn el_retries_escalate_after_a_minute() {
    let start = tokio::time::Instant::now();
    let mut backoff = Backoff::new(DECIDED_BLOCK, 7);
    let mut log = vec![];
    while start.elapsed() < Duration::from_secs(70) {
        log.push((start.elapsed(), backoff.escalated()));
        backoff.wait("engine_newPayload", "the execution engine is syncing").await;
    }
    assert!(log.iter().all(|(at, escalated)| *escalated == (*at >= FINALIZE_RETRY_ESCALATE)));
    assert!(log.iter().any(|(_, escalated)| !escalated));
    assert!(log.iter().any(|(_, escalated)| *escalated));
    assert_eq!(FINALIZE_RETRY_ESCALATE, Duration::from_secs(60));
}

#[tokio::test(start_paused = true)]
async fn startup_retries_never_escalate() {
    let start = tokio::time::Instant::now();
    let mut backoff = Backoff::startup("InitChain", 0);
    while start.elapsed() < FINALIZE_RETRY_ESCALATE * 3 {
        assert!(!backoff.escalated(), "at {:?}", start.elapsed());
        backoff.wait("genesis verification", "the genesis header is not final").await;
    }
    assert!(!backoff.escalated());
}

#[tokio::test(start_paused = true)]
async fn backoff_doubles_from_the_initial_pause_to_the_cap() {
    for (what, mut backoff) in [
        (DECIDED_BLOCK, Backoff::new(DECIDED_BLOCK, 7)),
        ("InitChain", Backoff::startup("InitChain", 7)),
        ("startup Info", Backoff::startup("startup Info", 7)),
    ] {
        let mut pauses = vec![];
        for _ in 0..8 {
            let before = tokio::time::Instant::now();
            backoff.wait("method", "reason").await;
            pauses.push(before.elapsed());
        }
        let ms = Duration::from_millis;
        assert_eq!(
            pauses,
            [ms(100), ms(200), ms(400), ms(800), ms(1600), ms(3200), ms(5000), ms(5000)],
            "{what}"
        );
        assert_eq!((FINALIZE_RETRY_INITIAL, FINALIZE_RETRY_MAX), (ms(100), ms(5000)));
    }
}

#[tokio::test]
async fn a_decided_block_failing_validation_is_a_safety_halt() {
    let fx = Fixture::genesis(1);
    let dir = tempfile::tempdir().unwrap();
    let mut app = mid_epoch(&fx, dir.path(), 5).await;
    let mut env = propose(&mut app).await;
    env.block.header.timestamp += 1;
    let req =
        finalize_req(&process_req(&app, next_height(&app), bft_time(&app), vec![env.encode()]));
    let before = app.engine().calls().len();
    let msg = safety_halt(finalize(&mut app, req).await);
    assert!(msg.contains("timestamp"), "{msg}");
    assert_eq!(engine_calls_since(&app, before), [], "the EL is not touched");

    let garbage = finalize_req(&process_req(&app, next_height(&app), bft_time(&app), vec![]));
    safety_halt(finalize(&mut app, garbage).await);
    assert_eq!(app.pending, None);
}

#[tokio::test]
async fn a_safety_halt_survives_a_failure_to_persist_its_evidence() {
    let fx = Fixture::genesis(1);
    let dir = tempfile::tempdir().unwrap();
    let mut app = mid_epoch(&fx, dir.path(), 5).await;
    let mut env = propose(&mut app).await;
    env.block.header.timestamp += 1;
    let req =
        finalize_req(&process_req(&app, next_height(&app), bft_time(&app), vec![env.encode()]));
    // A directory where the evidence file belongs makes every read and write of it fail.
    std::fs::create_dir(dir.path().join("fatal-evidence.txt")).unwrap();
    let logs = LogCapture::start();
    let msg = safety_halt(finalize(&mut app, req).await);
    assert!(msg.contains("timestamp"), "{msg}");
    assert!(app.store.fatal_evidence().is_err(), "the evidence could not be persisted");
    assert!(
        logs.at("ERROR").iter().any(|line| line.contains("could not persist the fatal evidence")),
        "{}",
        logs.text()
    );
}

#[tokio::test]
async fn cold_finalize_of_stale_anchor_block_halts() {
    let fx = Fixture::genesis(1);
    let max = fx.timing.max_anchor_age;
    let dir = tempfile::tempdir().unwrap();
    let mut app = mid_epoch(&fx, dir.path(), 5).await;
    set_anchor_age(&mut app, max + 1);
    let env = hand_envelope(&app, None);
    let req =
        finalize_req(&process_req(&app, next_height(&app), bft_time(&app), vec![env.encode()]));
    let before = app.engine().calls().len();
    let msg = safety_halt(finalize(&mut app, req).await);
    let violation = crate::rules::RuleViolation::AnchorTooOld { age: max + 1, max };
    assert!(msg.contains(&violation.to_string()), "{msg}");
    assert_eq!(engine_calls_since(&app, before), [], "the EL is not touched");
    assert_eq!(app.pending, None);
}

/// Models block sync of a forged history whose proofs match only the forged header.
#[tokio::test(start_paused = true)]
async fn cold_finalize_halts_on_an_anchor_off_its_own_l1_chain() {
    let fx = Fixture::genesis(1);
    let (proposer_dir, node_dir) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
    let mut proposer = anchor_moving(&fx, proposer_dir.path()).await;
    let env = propose(&mut proposer).await;
    let (_, req) = judge(&mut proposer, &env).await;

    let mut node = mid_epoch(&fx, node_dir.path(), 5).await;
    let other = fx.inbox_with(fx.genesis.genesis_height + 4);
    let canonical = fx.advance_l1(node.l1(), 66, &other);
    assert_ne!(canonical.hash(), env.anchor.as_ref().unwrap().l1_header.hash());

    let before = node.engine().calls().len();
    let msg = safety_halt(finalize(&mut node, finalize_req(&req)).await);
    assert!(msg.contains("anchor L1 block 66"), "{msg}");
    assert!(msg.contains("not on the own L1 chain"), "{msg}");
    assert_eq!(engine_calls_since(&node, before), [], "the EL is not touched");
    assert_eq!(node.pending, None);
}

#[tokio::test(start_paused = true)]
async fn cold_finalize_waits_until_its_own_l1_confirms_the_anchor() {
    let fx = Fixture::genesis(1);
    let (proposer_dir, node_dir) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
    let mut proposer = anchor_moving(&fx, proposer_dir.path()).await;
    let env = propose(&mut proposer).await;
    let (_, req) = judge(&mut proposer, &env).await;

    let mut node = anchor_moving(&fx, node_dir.path()).await;
    {
        let mut l1 = node.l1().state();
        l1.finalized_script.push_back(Err(L1Error::Rpc("down".into())));
        l1.finalized_script.push_back(Ok(65));
        l1.calls.clear();
    }
    let start = tokio::time::Instant::now();
    finalize(&mut node, finalize_req(&req)).await.expect("finalizes once its L1 confirms");
    assert_eq!(start.elapsed(), Duration::from_millis(100 + 200), "two backoff pauses");
    assert_eq!(
        node.l1().calls(),
        [
            L1Call::Finalized,
            L1Call::Finalized,
            // Behind the anchor, the own finalized header bounds how early block 66 can be.
            L1Call::Header(65),
            L1Call::Finalized,
            L1Call::CanonicalHash(66)
        ]
    );
    assert_eq!(node.pending.as_ref().unwrap().parent.hash, env.block.header.hash_slow());
}

/// Models a lagging backend of a load-balanced L1 endpoint.
#[tokio::test(start_paused = true)]
async fn a_single_off_chain_answer_is_re_read_before_a_halt() {
    let fx = Fixture::genesis(1);
    let (proposer_dir, node_dir) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
    let mut proposer = anchor_moving(&fx, proposer_dir.path()).await;
    let env = propose(&mut proposer).await;
    let (_, req) = judge(&mut proposer, &env).await;

    let mut node = anchor_moving(&fx, node_dir.path()).await;
    {
        let mut l1 = node.l1().state();
        l1.canonical_script.push_back(Ok(B256::repeat_byte(0xee)));
        l1.calls.clear();
    }
    let start = tokio::time::Instant::now();
    finalize(&mut node, finalize_req(&req)).await.expect("the re-read confirms the anchor");
    assert_eq!(start.elapsed(), Duration::from_millis(100), "one backoff pause");
    assert_eq!(
        node.l1().calls(),
        [
            L1Call::Finalized,
            L1Call::CanonicalHash(66),
            L1Call::Finalized,
            L1Call::CanonicalHash(66)
        ]
    );
}

/// Sticky routing can return the same stale backend more than once.
#[tokio::test(start_paused = true)]
async fn repeated_off_chain_answers_can_recover_within_the_suspicion_window() {
    let fx = Fixture::genesis(1);
    let (proposer_dir, node_dir) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
    let mut proposer = anchor_moving(&fx, proposer_dir.path()).await;
    let env = propose(&mut proposer).await;
    let (_, req) = judge(&mut proposer, &env).await;
    let mut node = anchor_moving(&fx, node_dir.path()).await;
    node.l1().state().canonical_script.extend(std::iter::repeat_n(Ok(B256::repeat_byte(0xee)), 4));
    let started = tokio::time::Instant::now();
    finalize(&mut node, finalize_req(&req)).await.expect("a briefly stale backend can recover");
    assert_eq!(started.elapsed(), Duration::from_millis(1500));
}

#[tokio::test(start_paused = true)]
async fn persistent_off_chain_answers_halt_after_the_suspicion_window() {
    let fx = Fixture::genesis(1);
    let dir = tempfile::tempdir().unwrap();
    let node = anchor_moving(&fx, dir.path()).await;
    let forged = RawL1Header::from(&l1_header(66, Fixture::l1_timestamp(66) + 1));
    let started = tokio::time::Instant::now();
    let result = node.confirm_anchor(7, &forged).await;
    assert!(matches!(result, Err(AbciError::SafetyHalt(_))));
    assert!(started.elapsed() >= Duration::from_secs(5));
}

/// A payload id can disappear after an EL restart between FCU and getPayload.
#[tokio::test(start_paused = true)]
async fn cold_forced_skip_retries_an_unknown_payload_id() {
    let fx = Fixture::genesis(1);
    let dir = tempfile::tempdir().unwrap();
    let (mut app, env) = skipped_block(&fx, dir.path()).await;
    app.engine().state().build_script.push_back(Err(EngineError::ErrorReply {
        call: "engine_getPayloadV5".into(),
        code: -38001,
        message: "Unknown payload".into(),
    }));
    app.engine().state().build_script.push_back(Ok(env.block.clone()));
    let req = cold_req(&app, &env);
    finalize(&mut app, req).await.expect("rebuilds with a fresh payload id");
    assert_eq!(app.pending.as_ref().map(|s| s.parent.hash), Some(env.block.header.hash_slow()));
}

#[tokio::test(start_paused = true)]
async fn cold_finalize_confirms_an_anchor_at_the_own_finalized_block() {
    let fx = Fixture::genesis(1);
    let (proposer_dir, node_dir) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
    let mut proposer = anchor_moving(&fx, proposer_dir.path()).await;
    let env = propose(&mut proposer).await;
    let (_, req) = judge(&mut proposer, &env).await;

    let mut node = anchor_moving(&fx, node_dir.path()).await;
    {
        let mut l1 = node.l1().state();
        l1.finalized_script.push_back(Ok(66));
        l1.calls.clear();
    }
    let start = tokio::time::Instant::now();
    finalize(&mut node, finalize_req(&req)).await.expect("finalizes at the finalized block");
    assert_eq!(start.elapsed(), Duration::ZERO, "no backoff pause");
    assert_eq!(node.l1().calls(), [L1Call::Finalized, L1Call::CanonicalHash(66)]);
}

/// L1 timestamps rise by at least a second per block.
#[tokio::test(start_paused = true)]
async fn an_anchor_beyond_the_own_l1_head_with_an_impossible_timestamp_halts() {
    let fx = Fixture::genesis(1);
    let dir = tempfile::tempdir().unwrap();
    let node = anchor_moving(&fx, dir.path()).await;
    // A real block 1066 is at least 1000 s younger than block 66.
    let forged = RawL1Header::from(&l1_header(1066, Fixture::l1_timestamp(66) + 999));
    let halted = tokio::time::timeout(Duration::from_secs(600), node.confirm_anchor(7, &forged));
    match halted.await.expect("halts instead of waiting") {
        Err(AbciError::SafetyHalt(msg)) => {
            assert!(msg.contains("anchor L1 block 1066"), "{msg}");
            assert!(msg.contains("timestamp"), "{msg}");
        }
        other => panic!("expected a safety halt, got {other:?}"),
    }
    let plausible = RawL1Header::from(&l1_header(1066, Fixture::l1_timestamp(66) + 1000));
    let wait = node.confirm_anchor(7, &plausible);
    assert!(
        tokio::time::timeout(Duration::from_secs(600), wait).await.is_err(),
        "still waiting for the own L1 to reach block 1066"
    );
}

#[tokio::test]
async fn a_cold_block_without_an_anchor_witness_needs_no_l1() {
    let fx = Fixture::genesis(1);
    let dir = tempfile::tempdir().unwrap();
    let mut app = mid_epoch(&fx, dir.path(), 5).await;
    let env = hand_envelope(&app, None);
    let req =
        finalize_req(&process_req(&app, next_height(&app), bft_time(&app), vec![env.encode()]));
    {
        let mut l1 = app.l1().state();
        l1.fail = Some(L1Error::Rpc("down".into()));
        l1.calls.clear();
    }
    finalize(&mut app, req).await.expect("finalizes without L1");
    assert!(app.l1().calls().is_empty());
}

/// Covers a different local block at the height and a checkpoint above the parent.
#[tokio::test]
async fn cold_finalize_halts_on_an_anchored_checkpoint_conflicting_with_the_local_chain() {
    let fx = Fixture::genesis(1);
    let parent = fx.genesis.genesis_height + 5;
    let conflicting =
        [fx.inbox_at_checkpoint(3, B256::repeat_byte(0xc4)), fx.inbox_with(parent + 1)];
    for (number, inbox) in (66..).zip(conflicting) {
        let height = inbox.last_checkpoint_height;
        let dir = tempfile::tempdir().unwrap();
        let mut app = mid_epoch(&fx, dir.path(), 5).await;
        fx.advance_l1(app.l1(), number, &inbox);
        let env = hand_envelope(&app, Some(fx.anchor_witness(app.l1(), number)));
        let req =
            finalize_req(&process_req(&app, next_height(&app), bft_time(&app), vec![env.encode()]));
        let committed = app.state().cloned();
        let msg = safety_halt(finalize(&mut app, req).await);
        assert!(msg.contains("lastCheckpoint"), "checkpoint {height}: {msg}");
        assert!(
            !app.engine().calls().iter().any(|call| matches!(call, EngineCall::NewPayload(_))),
            "never executed"
        );
        assert_eq!(app.state().cloned(), committed);
        assert!(app.pending.is_none());
    }
}

#[tokio::test(start_paused = true)]
async fn cold_finalize_waits_until_the_el_serves_the_checkpoint_block() {
    let fx = Fixture::genesis(1);
    let dir = tempfile::tempdir().unwrap();
    let mut app = mid_epoch(&fx, dir.path(), 5).await;
    fx.advance_l1(app.l1(), 66, &fx.inbox_with(3));
    let env = hand_envelope(&app, Some(fx.anchor_witness(app.l1(), 66)));
    let req =
        finalize_req(&process_req(&app, next_height(&app), bft_time(&app), vec![env.encode()]));
    let block = app.engine().state().chain.remove(&3).expect("the local chain holds block 3");
    let waited = tokio::time::timeout(Duration::from_secs(60), finalize(&mut app, req.clone()));
    assert!(waited.await.is_err(), "waits for the EL");
    assert!(app.pending.is_none());

    app.engine().state().chain.insert(3, block);
    finalize(&mut app, req).await.expect("finalizes once the EL serves the block");
    assert_eq!(app.pending.as_ref().map(|s| s.parent.hash), Some(env.block.header.hash_slow()));
}

#[tokio::test(start_paused = true)]
async fn syncing_and_transport_errors_are_retried_with_backoff() {
    let fx = Fixture::genesis(1);
    let dir = tempfile::tempdir().unwrap();
    let mut app = mid_epoch(&fx, dir.path(), 5).await;
    let env = propose(&mut app).await;
    let req =
        finalize_req(&process_req(&app, next_height(&app), bft_time(&app), vec![env.encode()]));
    {
        let mut engine = app.engine().state();
        engine.new_payload_script.push_back(Ok(PayloadVerdict::Syncing));
        engine.new_payload_script.push_back(Err(EngineError::Transport("refused".into())));
        for _ in 0..7 {
            engine.forkchoice_script.push_back(Ok(PayloadVerdict::Syncing));
        }
    }
    let before = app.engine().calls().len();
    let start = tokio::time::Instant::now();
    finalize(&mut app, req).await.expect("finalizes once the EL is ready");

    // 100 + 200 ms for newPayload, then 400..3200 ms and twice the 5 s cap for the forkchoice
    // (each SYNCING re-sends the payload first).
    assert_eq!(start.elapsed(), Duration::from_millis(300 + 6_000 + 10_000));
    let calls = engine_calls_since(&app, before);
    let count = |pred: fn(&EngineCall) -> bool| calls.iter().filter(|c| pred(c)).count();
    assert_eq!(count(|c| matches!(c, EngineCall::NewPayload(_))), 3 + 6);
    assert_eq!(count(|c| matches!(c, EngineCall::Forkchoice { .. })), 1 + 7);
}

#[tokio::test(start_paused = true)]
async fn a_syncing_payload_is_followed_by_a_forkchoice_nudge() {
    let fx = Fixture::genesis(1);
    let dir = tempfile::tempdir().unwrap();
    let mut app = mid_epoch(&fx, dir.path(), 5).await;
    let env = propose(&mut app).await;
    let hash = env.block.header.hash_slow();
    let finalized = app.state().unwrap().anchor.inbox.last_checkpoint_hash;
    let fcu = EngineCall::Forkchoice { head: hash, safe: B256::ZERO, finalized };
    let req =
        finalize_req(&process_req(&app, next_height(&app), bft_time(&app), vec![env.encode()]));

    // This node built the block, so drop it from the mock EL.
    {
        let mut engine = app.engine().state();
        engine.known.remove(&hash);
        engine
            .new_payload_script
            .extend([Ok(PayloadVerdict::Syncing), Ok(PayloadVerdict::Syncing)]);
    }
    let before = app.engine().calls().len();
    finalize(&mut app, req.clone()).await.expect("finalizes once the EL is ready");
    let payload = EngineCall::NewPayload(hash);
    assert_eq!(
        engine_calls_since(&app, before),
        [payload.clone(), fcu.clone(), payload.clone(), fcu.clone(), payload.clone(), fcu.clone(),]
    );

    {
        let mut engine = app.engine().state();
        engine.new_payload_script.push_back(Ok(PayloadVerdict::Syncing));
        engine.forkchoice_script.push_back(Ok(PayloadVerdict::Valid));
    }
    let before = app.engine().calls().len();
    finalize(&mut app, req).await.expect("finalizes on the nudge");
    assert_eq!(engine_calls_since(&app, before), [payload, fcu]);
}

#[tokio::test(start_paused = true)]
async fn a_failed_forkchoice_nudge_logs_its_own_error() {
    let fx = Fixture::genesis(1);
    let dir = tempfile::tempdir().unwrap();
    let mut app = mid_epoch(&fx, dir.path(), 5).await;
    let env = propose(&mut app).await;
    let hash = env.block.header.hash_slow();
    let req =
        finalize_req(&process_req(&app, next_height(&app), bft_time(&app), vec![env.encode()]));
    let slow = app.opts.engine_timeout + Duration::from_secs(1);
    {
        let mut engine = app.engine().state();
        engine.known.remove(&hash);
        engine.new_payload_script.extend((0..3).map(|_| Ok(PayloadVerdict::Syncing)));
        engine.forkchoice_script.push_back(Err(EngineError::Transport("connection reset".into())));
        engine.delay_script.extend([Duration::ZERO, Duration::ZERO, Duration::ZERO, slow]);
    }
    let logs = LogCapture::start();
    finalize(&mut app, req).await.expect("finalizes once the EL executes the block");

    let retries = logs.at("WARN");
    assert_eq!(retries.len(), 3, "{}", logs.text());
    for (line, error) in retries[..2].iter().zip(["connection reset", "timed out"]) {
        assert!(line.contains("pointing it at the block failed") && line.contains(error), "{line}");
        assert!(!line.contains("pointed it at the block"), "{line}");
    }
    assert!(retries[2].contains("pointed it at the block"), "{}", retries[2]);
}

#[tokio::test(start_paused = true)]
async fn a_slow_engine_is_retried() {
    let fx = Fixture::genesis(1);
    let dir = tempfile::tempdir().unwrap();
    let mut app = mid_epoch(&fx, dir.path(), 5).await;
    let env = propose(&mut app).await;
    let req =
        finalize_req(&process_req(&app, next_height(&app), bft_time(&app), vec![env.encode()]));
    let timeout = app.opts.engine_timeout;
    let slow = timeout + Duration::from_secs(1);
    app.engine().state().delay_script.extend([slow, slow]);

    let start = tokio::time::Instant::now();
    finalize(&mut app, req).await.expect("finalizes once the EL answers in time");
    assert_eq!(start.elapsed(), timeout * 2 + Duration::from_millis(300));
}

#[tokio::test]
async fn commit_persists_the_pending_state_and_clears_the_cache() {
    let fx = Fixture::genesis(2);
    let dir = tempfile::tempdir().unwrap();
    let mut app = initialized(&fx, dir.path()).await;
    assert!(matches!(commit(&mut app).await, Err(AbciError::NothingToCommit)));

    let env = propose(&mut app).await;
    let (_, req) = judge(&mut app, &env).await;
    let mut other = req.clone();
    other.hash = Hash::Sha256([7; 32]); // a competing proposal of the same height
    assert_eq!(process(&mut app, other).await, response::ProcessProposal::Accept);
    assert_eq!(app.verdicts.len(), 2);

    finalize(&mut app, finalize_req(&req)).await.expect("finalizes");
    let pending = app.pending.clone().expect("pending state");
    let store = Store::volatile(dir.path().to_path_buf());
    assert_eq!(store.load().unwrap(), Some(fx.expected_state()), "nothing persisted yet");

    app.halt = Some("stale".into());
    let resp = commit(&mut app).await.expect("commits");
    assert_eq!(resp.retain_height.value(), 0, "retain_height = 0 (no pruning)");
    assert!(resp.data.is_empty());
    assert_eq!(app.state(), Some(&pending));
    assert_eq!(app.pending, None);
    assert!(app.verdicts.is_empty(), "the cache is cleared");
    assert_eq!(app.halt, None);
    assert_eq!(store.load().unwrap(), Some(pending.clone()));
    assert_eq!(fx.app(dir.path()).state(), Some(&pending), "a restarted app loads it");

    assert!(matches!(commit(&mut app).await, Err(AbciError::NothingToCommit)));
}

#[tokio::test]
async fn finalize_replays_after_a_crash_before_commit() {
    let fx = Fixture::genesis(2);
    let dir = tempfile::tempdir().unwrap();
    let mut app = initialized(&fx, dir.path()).await;
    step(&mut app).await; // H_0
    let committed = app.state().unwrap().clone();
    let env = propose(&mut app).await;
    let (_, req) = judge(&mut app, &env).await;
    let req = finalize_req(&req);
    let first = finalize(&mut app, req.clone()).await.expect("finalizes");
    let hash = env.block.header.hash_slow();
    let canonical = |app: &App<MockL1, MockEngine>, n| {
        app.engine().state().chain.get(&n).map(|h: &alloy_consensus::Header| h.hash_slow())
    };
    assert_eq!(canonical(&app, committed.last_height + 1), Some(hash), "the EL moved on");

    let engine = app.engine().reopen();
    drop(app);
    let mut app =
        app_with(fx.l1(), engine, fx.params.clone(), dir.path(), crate::test_utils::test_options());
    assert_eq!(app.state(), Some(&committed));
    let resp = info(&mut app).await.expect("Info reconciles with an EL ahead");
    assert_eq!(resp.last_block_height.value(), committed.last_height);

    let replayed = finalize(&mut app, req).await.expect("the replay finalizes");
    assert_eq!(replayed, first);
    assert!(
        app.engine().calls().contains(&EngineCall::NewPayload(hash)),
        "the cache is gone, so the known block is executed again"
    );
    commit(&mut app).await.expect("commits");
    assert_eq!(app.state().unwrap().parent.hash, hash);
}

/// The honest forced block consuming entry 0, planted due in L1 block 66 and anchored there.
fn forced_block_on(fx: &Fixture, app: &App<MockL1, MockEngine>) -> EtnaEnvelope {
    let blob = plant_due_entry(fx, app.l1(), 66, fx.inbox.clone());
    let anchor = Some(fx.anchor_witness(app.l1(), 66));
    let witness = fx.forced_witness(app.l1(), 66, 0, blob);
    hand_forced_envelope(app, anchor, witness, sample_tx_list())
}

/// A mid-epoch app and its [`forced_block_on`].
async fn forced_block(fx: &Fixture, dir: &Path) -> (App<MockL1, MockEngine>, EtnaEnvelope) {
    let app = mid_epoch(fx, dir, 5).await;
    let env = forced_block_on(fx, &app);
    (app, env)
}

/// The `FinalizeBlock` request of `env` at the next height, never judged by `app`.
fn cold_req(app: &App<MockL1, MockEngine>, env: &EtnaEnvelope) -> request::FinalizeBlock {
    finalize_req(&process_req(app, next_height(app), bft_time(app), vec![env.encode()]))
}

#[tokio::test]
async fn cold_inclusion_needs_no_skip_probe() {
    let fx = Fixture::genesis(1);
    let dir = tempfile::tempdir().unwrap();
    let (mut app, mut honest) = forced_block(&fx, dir.path()).await;
    honest.forced.as_mut().unwrap().tx = alloy_primitives::Bytes::new();
    let env = with_extra_transaction(honest);
    let req = cold_req(&app, &env);
    let before = app.engine().calls().len();
    finalize(&mut app, req).await.unwrap();
    assert!(matches!(
        &app.engine().calls()[before..],
        [EngineCall::NewPayload(_), EngineCall::Forkchoice { .. }]
    ));
    assert_eq!(app.pending.as_ref().unwrap().forced_cursor, 1);
}

/// Canonical skip fixture whose ordinary block omits the forced transaction.
async fn skipped_block(fx: &Fixture, dir: &Path) -> (App<MockL1, MockEngine>, EtnaEnvelope) {
    let (app, mut env) = forced_block(fx, dir).await;
    env.block.transactions.clear();
    env.block.header.transactions_root = alloy_consensus::EMPTY_ROOT_HASH;
    (app, env)
}

#[tokio::test(start_paused = true)]
async fn cold_forced_skip_failures_retry_or_halt() {
    let fx = Fixture::genesis(1);
    let dir = tempfile::tempdir().unwrap();
    let (mut app, env) = skipped_block(&fx, dir.path()).await;
    let req = cold_req(&app, &env);
    let slow = app.opts.engine_timeout + Duration::from_secs(1);
    {
        let mut engine = app.engine().state();
        engine.build_script.extend([
            Err(EngineError::Transport("connection refused".into())),
            Err(EngineError::BuildNotStarted(crate::engine::PayloadVerdict::Syncing)),
        ]);
        engine.build_script.push_back(Ok(env.block.clone()));
        engine.delay_script.extend([
            Duration::ZERO,
            Duration::ZERO,
            Duration::ZERO,
            Duration::ZERO,
            slow,
        ]);
    }
    let parent = app.state().unwrap().parent.clone();
    let on_parent = format!("parent {} ({})", parent.number, parent.hash);
    let before = app.engine().calls().len();
    let start = tokio::time::Instant::now();
    let logs = LogCapture::start();
    finalize(&mut app, req.clone()).await.expect("finalizes once the EL rebuilds the block");
    let retries = logs.at("WARN");
    assert_eq!(retries.len(), 3, "{}", logs.text());
    for line in &retries {
        assert!(line.contains("method=\"forced_skip_probe\""), "{line}");
        assert!(line.contains(&on_parent), "{line}");
        assert!(line.contains("may lack"), "{line}");
    }
    assert!(retries[0].contains("connection refused"), "{}", retries[0]);
    assert!(retries[1].contains("SYNCING"), "{}", retries[1]);
    assert_eq!(start.elapsed(), app.opts.engine_timeout + Duration::from_millis(700));
    let builds = engine_calls_since(&app, before)
        .iter()
        .filter(|c| matches!(c, EngineCall::BuildBlock { .. }))
        .count();
    assert_eq!(builds, 3, "the timed-out build is never recorded");
    assert_eq!(app.pending.as_ref().map(|s| s.parent.hash), Some(env.block.header.hash_slow()));

    let refusal = EngineError::ErrorReply {
        call: "engine_forkchoiceUpdatedV3 at http://el.test/".into(),
        code: -38003,
        message: "Invalid payload attributes".into(),
    };
    app.engine().state().build_script.push_back(Err(refusal));
    let msg = safety_halt(finalize(&mut app, req).await);
    assert!(msg.contains("-38003"), "{msg}");
    assert!(msg.contains(&on_parent), "{msg}");
    assert!(msg.contains("historical state"), "{msg}");
    let halts = logs.at("ERROR");
    assert!(
        halts.iter().any(|line| line.contains("reason=\"forced_skip_probe\"")),
        "{}",
        logs.text()
    );
}

/// The witness carries no second copy of the forced transaction.
#[tokio::test]
async fn replay_validates_inclusion_without_admission_log_reads() {
    let fx = Fixture::genesis(1);
    let dir = tempfile::tempdir().unwrap();
    let mut app = initialized(&fx, dir.path()).await;
    step(&mut app).await; // H_0
    let committed = app.state().unwrap().clone();
    let mut env = forced_block_on(&fx, &app);
    env.forced.as_mut().unwrap().tx = alloy_primitives::Bytes::new();
    let hash = env.block.header.hash_slow();
    let (resp, req) = judge(&mut app, &env).await;
    assert_eq!(resp, response::ProcessProposal::Accept, "halt = {:?}", app.halt);
    let req = finalize_req(&req);
    let before = app.engine().calls().len();
    let first = finalize(&mut app, req.clone()).await.expect("finalizes");
    let calls = engine_calls_since(&app, before);
    assert!(
        matches!(calls.as_slice(), [EngineCall::Forkchoice { head, .. }] if *head == hash),
        "the cached verdict was rebuilt and executed already: {calls:?}"
    );

    let engine = app.engine().reopen();
    drop(app);
    let l1 = fx.l1();
    plant_due_entry(&fx, &l1, 66, fx.inbox.clone());
    l1.state().calls.clear();
    let store = Store::volatile(dir.path().to_path_buf());
    let mut app = App::new(l1, engine, fx.params.clone(), store, crate::test_utils::test_options())
        .expect("the app restarts");
    assert_eq!(app.state(), Some(&committed));
    info(&mut app).await.expect("Info reconciles with an EL ahead");

    let before = app.engine().calls().len();
    let replayed = finalize(&mut app, req).await.expect("the replay finalizes");
    assert_eq!(replayed, first);
    assert_eq!(
        app.l1().calls(),
        [L1Call::Finalized, L1Call::CanonicalHash(66)],
        "only the moved anchor is confirmed in the own L1"
    );
    let calls = engine_calls_since(&app, before);
    let [EngineCall::NewPayload(executed), EngineCall::Forkchoice { head, .. }] = calls.as_slice()
    else {
        panic!("ordinary execution only: {calls:?}");
    };
    assert_eq!((*executed, *head), (hash, hash));
    commit(&mut app).await.expect("commits");
    let state = app.state().unwrap();
    assert_eq!((state.parent.hash, state.forced_cursor), (hash, 1));
}

#[tokio::test]
async fn forced_cursor_advances_after_a_forced_block_commits() {
    let fx = Fixture::genesis(1);
    let dir = tempfile::tempdir().unwrap();
    let (mut app, env) = forced_block(&fx, dir.path()).await;
    let (resp, req) = judge(&mut app, &env).await;
    assert_eq!(resp, response::ProcessProposal::Accept, "halt = {:?}", app.halt);
    assert_eq!(app.state().unwrap().forced_cursor, 0, "judging commits nothing");

    let cold_dir = tempfile::tempdir().unwrap();
    let mut cold = mid_epoch(&fx, cold_dir.path(), 5).await;
    share_l1_chain(app.l1(), cold.l1());
    finalize(&mut cold, finalize_req(&req)).await.expect("the cold node finalizes");
    assert_eq!(cold.pending.as_ref().map(|s| s.forced_cursor), Some(1));

    decide(&mut app, &req).await;
    assert_eq!(app.state().unwrap().forced_cursor, 1);
    let stored = Store::volatile(dir.path().to_path_buf()).load().unwrap().expect("persisted");
    assert_eq!(stored.forced_cursor, 1);

    // Cursor 1 == tail 1: the next block is ordinary.
    let next = hand_envelope(&app, None);
    let (resp, req) = judge(&mut app, &next).await;
    assert_eq!(resp, response::ProcessProposal::Accept, "halt = {:?}", app.halt);
    decide(&mut app, &req).await;
    assert_eq!(app.state().unwrap().forced_cursor, 1);
}

#[tokio::test]
async fn forced_cursor_survives_restart() {
    let fx = Fixture::genesis(1);
    let dir = tempfile::tempdir().unwrap();
    let (mut app, env) = forced_block(&fx, dir.path()).await;
    let (_, req) = judge(&mut app, &env).await;
    decide(&mut app, &req).await;
    let committed = app.state().unwrap().clone();
    assert_eq!(committed.forced_cursor, 1);
    let again = env.forced.clone().expect("the consumed entry's witness");

    let engine = app.engine().reopen();
    drop(app);
    let mut app =
        app_with(fx.l1(), engine, fx.params.clone(), dir.path(), crate::test_utils::test_options());
    assert_eq!(app.state(), Some(&committed), "loaded from the store");
    info(&mut app).await.expect("Info answers from the stored state");
    assert_eq!(app.state().unwrap().forced_cursor, 1);

    let ordinary = hand_envelope(&app, None);
    assert!(matches!(validate(&app, &ordinary), Ok(Validated { forced: None, .. })));
    let mut replayed = ordinary;
    replayed.forced = Some(again);
    assert_eq!(
        validate(&app, &replayed).map(|_| ()),
        Err(Rejection::Forced(ForcedError::UnexpectedWitness))
    );
}

#[tokio::test]
async fn finalize_before_init_chain_is_an_error() {
    let fx = Fixture::genesis(1);
    let dir = tempfile::tempdir().unwrap();
    let mut app = fx.app(dir.path());
    let req = finalize_req(&process_req(&app, 1_001, 0, vec![]));
    let err = finalize(&mut app, req).await.expect_err("not initialized");
    assert!(matches!(err, AbciError::Uninitialized("FinalizeBlock")), "{err:?}");
}

/// A three-validator fixture whose unsettled limit of 6 makes the checkpoint rise in a run.
pub(super) fn short_limit() -> Fixture {
    short_limit_at(0)
}

/// [`short_limit`] with the Etna start S at `genesis_height`.
pub(super) fn short_limit_at(genesis_height: u64) -> Fixture {
    let mut spec = GenesisSpec::new(3);
    spec.params.unsettled_limit = 6;
    started_at(genesis_height, spec)
}

/// The fixture `spec` describes with the Etna start S at `genesis_height`.
pub(super) fn started_at(genesis_height: u64, spec: GenesisSpec) -> Fixture {
    let mut fx = Fixture::build(GenesisSpec { genesis_height, ..spec });
    fx.request.initial_height = (genesis_height + 1).try_into().expect("a CometBFT height");
    fx
}

/// The heights a [`multi_height_run`] decides.
pub(super) const RUN_HEIGHTS: u64 = 15;

/// Drives [`RUN_HEIGHTS`] full heights, moving the anchor at every height after `H_0`; returns
/// the app and every `FinalizeBlock` request and response.
pub(super) async fn multi_height_run(
    fx: &Fixture,
    dir: &Path,
) -> (App<MockL1, MockEngine>, Vec<(request::FinalizeBlock, response::FinalizeBlock)>) {
    let mut app = initialized(fx, dir).await;
    let (h0, l1_0) = (fx.genesis.genesis_height + 1, fx.genesis.l1_0);
    let mut decided = vec![];
    for k in 0..RUN_HEIGHTS {
        if k > 0 {
            let state = app.state().unwrap();
            let mut inbox = fx.inbox_with(state.last_height);
            inbox.last_checkpoint_hash = state.parent.hash;
            fx.advance_l1(app.l1(), l1_0 + k, &inbox);
        }
        let env = propose(&mut app).await;
        assert_eq!(env.block.header.number, h0 + k);
        let (resp, req) = judge(&mut app, &env).await;
        assert_eq!(resp, response::ProcessProposal::Accept, "height {}: {:?}", h0 + k, app.halt);
        let req = finalize_req(&req);
        app.l1().state().calls.clear();
        let out = finalize(&mut app, req.clone()).await.expect("finalizes");
        assert!(app.l1().calls().is_empty(), "height {}: FinalizeBlock called L1", h0 + k);
        commit(&mut app).await.expect("commits");
        decided.push((req, out));
    }
    (app, decided)
}

/// Gives `to` the L1 headers and finalized number `from` holds.
pub(super) fn share_l1_chain(from: &MockL1, to: &MockL1) {
    let (headers, finalized) = {
        let from = from.state();
        (from.headers.clone(), from.finalized)
    };
    let mut to = to.state();
    to.headers.extend(headers);
    to.finalized = finalized;
}

/// Whether `calls` only confirm anchors, never reading L1 state.
fn only_anchor_confirmations(calls: &[L1Call]) -> bool {
    calls.iter().all(|c| matches!(c, L1Call::Finalized | L1Call::CanonicalHash(_)))
}

/// CONS-3.1-8, ENC-A-29b: the validator state after x, never before (29b.c).
#[tokio::test]
async fn finalize_block_and_info_answer_the_app_hash_of_the_block_and_validator_state() {
    let fx = short_limit();
    let source_dir = tempfile::tempdir().unwrap();
    let (source, decided) = multi_height_run(&fx, source_dir.path()).await;
    let dir = tempfile::tempdir().unwrap();
    let mut app = initialized(&fx, dir.path()).await;
    share_l1_chain(source.l1(), app.l1());

    let as_app_hash = |hash: B256| AppHash::try_from(hash.to_vec()).unwrap();
    let mut before = app.state().unwrap().val_state.clone();
    for (req, _) in &decided {
        let height = req.height.value();
        let block_hash = EtnaEnvelope::decode(&req.txs[0]).unwrap().block.header.hash_slow();
        let response = finalize(&mut app, req.clone()).await.expect("finalizes");
        let updates = updates_of(&response);
        assert!(updates.is_empty(), "height {height}");
        let after = before.advance(&updates).unwrap();
        let expected = as_app_hash(valstate::app_hash(block_hash, after.hash()));
        assert_eq!(response.app_hash, expected, "height {height}");
        assert_ne!(response.app_hash, as_app_hash(valstate::app_hash(block_hash, before.hash())));

        commit(&mut app).await.expect("commits");
        let committed = info(&mut app).await.expect("Info answers");
        assert_eq!(committed.last_block_height.value(), height);
        assert_eq!(committed.last_block_app_hash, expected, "height {height}");
        before = after;
    }
}

/// Empty lists are recorded too, so a recompute never confuses a lost record with "no change".
#[tokio::test]
async fn every_height_records_validator_updates() {
    let fx = Fixture::genesis(3);
    let dir = tempfile::tempdir().unwrap();
    let mut app = initialized(&fx, dir.path()).await;
    let genesis = app.state().unwrap().val_state.clone();
    let origin = fx.genesis.genesis_height;
    assert_eq!(app.store.load_val_updates(origin).unwrap(), Record::Missing, "none at the origin");
    for _ in 0..8 {
        let env = propose(&mut app).await;
        let (resp, req) = judge(&mut app, &env).await;
        assert_eq!(resp, response::ProcessProposal::Accept, "halt = {:?}", app.halt);
        let height = req.height.value();
        let out = decide(&mut app, &req).await;
        assert!(out.validator_updates.is_empty(), "height {height}");
        let state = app.state().unwrap();
        assert_eq!(state.comet_history_floor(), origin, "nothing is pruned yet");
        assert_eq!(state.val_state.current.members(), genesis.current.members(), "{height}");
    }
    let head = app.state().unwrap().last_height;
    for height in origin + 1..=head {
        assert_eq!(app.store.load_val_updates(height).unwrap(), Record::Valid(vec![]), "{height}");
    }
    let recorded = (origin + 1..=head).collect::<Vec<_>>();
    assert_eq!(app.store.val_updates().heights().unwrap(), recorded);
}

#[tokio::test]
async fn finalize_is_deterministic_across_fresh_apps() {
    let fx = short_limit();
    let dir = tempfile::tempdir().unwrap();
    let (proposer, decided) = multi_height_run(&fx, dir.path()).await;

    let mut states: Vec<AppState> = vec![];
    for _ in 0..2 {
        let dir = tempfile::tempdir().unwrap();
        let mut app = initialized(&fx, dir.path()).await;
        share_l1_chain(proposer.l1(), app.l1());
        for (req, resp) in &decided {
            let replayed = finalize(&mut app, req.clone()).await.expect("finalizes");
            assert_eq!(&replayed, resp, "height {}", req.height);
            commit(&mut app).await.expect("commits");
        }
        states.push(app.state().unwrap().clone());
    }
    assert_eq!(states[0], states[1]);
    assert_eq!(Some(&states[0]), proposer.state());
}

/// Crashes on both sides of Commit at every fourth height.
#[tokio::test]
async fn replay_survives_crashes_before_and_after_commit() {
    let fx = short_limit();
    let source_dir = tempfile::tempdir().unwrap();
    let (source, decided) = multi_height_run(&fx, source_dir.path()).await;
    let dir = tempfile::tempdir().unwrap();
    let mut app = initialized(&fx, dir.path()).await;
    share_l1_chain(source.l1(), app.l1());
    let restarted_l1 = || {
        let l1 = fx.l1();
        share_l1_chain(source.l1(), &l1);
        l1
    };
    let mut crashes = Vec::new();
    for (req, expected) in &decided {
        let crash = req.height.value() % 4 == 3;
        let committed = app.state().unwrap().clone();
        app.l1().state().calls.clear();
        let response = finalize(&mut app, req.clone()).await.unwrap();
        assert_eq!(&response, expected);
        assert!(only_anchor_confirmations(&app.l1().calls()), "{:?}", app.l1().calls());
        let pending = app.pending.as_ref().unwrap().clone();
        let hash = pending.parent.hash;
        assert_eq!(app.engine().state().chain[&pending.last_height].hash_slow(), hash);
        if crash {
            crashes.push(req.height.value());
            assert!(response.validator_updates.is_empty());
            let engine = app.engine().reopen();
            drop(app);
            app = app_with(
                restarted_l1(),
                engine,
                fx.params.clone(),
                dir.path(),
                crate::test_utils::test_options(),
            );
            assert_eq!(app.state(), Some(&committed));
            info(&mut app).await.unwrap();
            app.l1().state().calls.clear();
            assert_eq!(finalize(&mut app, req.clone()).await.unwrap(), response);
            assert_eq!(app.pending.as_ref(), Some(&pending));
            let calls = app.l1().calls();
            assert!(only_anchor_confirmations(&calls), "replay reads no L1 state: {calls:?}");
        }
        commit(&mut app).await.unwrap();
        assert_eq!(app.state(), Some(&pending));
        if crash {
            let engine = app.engine().reopen();
            drop(app);
            app = app_with(
                restarted_l1(),
                engine,
                fx.params.clone(),
                dir.path(),
                crate::test_utils::test_options(),
            );
            assert_eq!(app.state(), Some(&pending));
            info(&mut app).await.unwrap();
            assert_eq!(app.engine().state().chain[&pending.last_height].hash_slow(), hash);
        }
    }
    assert_eq!(crashes, [3, 7, 11, 15]);
}

#[tokio::test]
async fn cold_canonical_skip_advances_cursor_on_replay_and_persists_after_commit() {
    let fx = Fixture::genesis(1);
    let dir = tempfile::tempdir().unwrap();
    let mut app = initialized(&fx, dir.path()).await;
    step(&mut app).await; // A persisted parent with a real canonical EL header for restart.
    let mut env = forced_block_on(&fx, &app);
    env.block.transactions.clear();
    env.block.header.transactions_root = alloy_consensus::EMPTY_ROOT_HASH;
    let parent = app.state().unwrap().clone();
    let req = cold_req(&app, &env);
    app.engine().state().build_script.push_back(Ok(env.block.clone()));
    let first = finalize(&mut app, req.clone()).await.unwrap();
    assert_eq!(app.state().unwrap().forced_cursor, 0, "Finalize has not committed");
    assert_eq!(app.pending.as_ref().unwrap().forced_cursor, 1, "cold canonical skip consumes once");
    let engine = app.engine().reopen();
    drop(app); // Crash after Finalize, before Commit; the persisted cursor is still zero.
    let l1 = fx.l1();
    plant_due_entry(&fx, &l1, 66, fx.inbox.clone());
    let mut replay = App::new(
        l1,
        engine,
        fx.params.clone(),
        Store::volatile(dir.path().into()),
        crate::test_utils::test_options(),
    )
    .unwrap();
    assert_eq!(replay.state(), Some(&parent));
    info(&mut replay).await.unwrap();
    replay.engine().state().build_script.push_back(Ok(env.block.clone()));
    let again = finalize(&mut replay, req).await.unwrap();
    assert_eq!(again, first);
    assert_eq!(replay.pending.as_ref().unwrap().forced_cursor, 1);
    commit(&mut replay).await.unwrap();
    assert_eq!(replay.state().unwrap().forced_cursor, 1);
    let reopened = App::new(
        fx.l1(),
        replay.engine().reopen(),
        fx.params.clone(),
        Store::volatile(dir.path().into()),
        crate::test_utils::test_options(),
    )
    .unwrap();
    assert_eq!(reopened.state().unwrap().forced_cursor, 1);
}

#[tokio::test]
async fn hot_canonical_skip_matches_cold_replay_and_persists_after_commit() {
    let fx = Fixture::genesis(1);
    let hot_dir = tempfile::tempdir().unwrap();
    let cold_dir = tempfile::tempdir().unwrap();
    let mut hot = initialized(&fx, hot_dir.path()).await;
    let mut cold = initialized(&fx, cold_dir.path()).await;
    step(&mut hot).await;
    step(&mut cold).await;
    assert_eq!(hot.state(), cold.state());
    let mut env = forced_block_on(&fx, &hot);
    plant_due_entry(&fx, cold.l1(), 66, fx.inbox.clone());
    env.block.transactions.clear();
    env.block.header.transactions_root = alloy_consensus::EMPTY_ROOT_HASH;
    hot.engine().state().build_script.push_back(Ok(env.block.clone()));
    let (verdict, req) = judge(&mut hot, &env).await;
    assert_eq!(verdict, response::ProcessProposal::Accept, "halt = {:?}", hot.halt);
    assert!(matches!(
        hot.verdicts.get(&req.hash).unwrap().decision,
        crate::forced::ForcedDecision::NeedsSkip { index: 0, .. }
    ));
    let before = hot.engine().calls().len();
    let response = finalize(&mut hot, finalize_req(&req)).await.unwrap();
    assert_eq!(hot.state().unwrap().forced_cursor, 0, "Finalize has not committed");
    assert_eq!(hot.pending.as_ref().unwrap().forced_cursor, 1, "hot canonical skip consumes once");
    let hash = env.block.header.hash_slow();
    assert_eq!(
        engine_calls_since(&hot, before),
        [EngineCall::Forkchoice {
            head: hash,
            safe: B256::ZERO,
            finalized: fx.inbox.last_checkpoint_hash,
        },],
        "hot Finalize must use ProcessProposal's cached consumption without rebuilding"
    );
    assert!(hot.verdicts.get(&req.hash).is_none());
    cold.engine().state().build_script.push_back(Ok(env.block.clone()));
    assert!(cold.verdicts.is_empty(), "cold replay has no ProcessProposal verdict");
    assert_eq!(finalize(&mut cold, finalize_req(&req)).await.unwrap(), response);
    assert_eq!(hot.pending, cold.pending, "complete hot and cold successor states match");
    commit(&mut hot).await.unwrap();
    commit(&mut cold).await.unwrap();
    assert_eq!(hot.state(), cold.state());
    assert_eq!(hot.state().unwrap().forced_cursor, 1);
    let expected = hot.state().unwrap().clone();
    let mut reopened = App::new(
        fx.l1(),
        hot.engine().reopen(),
        fx.params.clone(),
        Store::volatile(hot_dir.path().into()),
        crate::test_utils::test_options(),
    )
    .unwrap();
    assert_eq!(reopened.state(), Some(&expected));
    info(&mut reopened).await.unwrap();
    assert_eq!(reopened.state().unwrap().forced_cursor, 1);
}
