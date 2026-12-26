//! `FinalizeBlock` and `Commit` tests.

use std::time::Duration;

use alloy_primitives::B256;
use tendermint::{Hash, abci::Code};

use super::{
    landed::copy_l1,
    proposal::{
        bft_time, commit, finalize, finalize_req, hand_envelope, judge, mid_epoch, next_height,
        process, process_req, propose, step,
    },
    *,
};
use crate::{
    app::{
        MAX_VERDICTS,
        finalize::{Backoff, DECIDED_BLOCK},
    },
    engine::{EngineError, PayloadVerdict},
    l1::{L1Error, RawL1Header},
    store::{AppState, SignerStatus},
    test_utils::{GenesisSpec, L1Call, LogCapture, l1_header},
    types::ParentInfo,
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

#[tokio::test]
async fn commit_prunes_states_below_the_committed_anchor_checkpoint() {
    let fx = started_at(20, GenesisSpec::new(2));
    let dir = tempfile::tempdir().unwrap();
    let mut app = anchor_moving(&fx, dir.path()).await;
    let b = fx.genesis.genesis_height;
    for height in b + 1..=b + 5 {
        app.store.save(&AppState { last_height: height, ..app.state().unwrap().clone() }).unwrap();
    }

    step(&mut app).await;

    assert_eq!(app.state().unwrap().anchor.inbox.last_checkpoint_height, b + 3);
    assert_eq!(app.store.state_heights().unwrap(), (b + 3..=b + 6).collect::<Vec<_>>());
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
    assert_eq!(app.verdicts.0.len(), MAX_VERDICTS);
    assert!(app.verdicts.get(&req.hash).is_none(), "the oldest verdict is evicted");

    // Processing a kept block again refreshes it instead of adding a second verdict.
    let mut kept = req.clone();
    kept.hash = Hash::Sha256([1; 32]);
    assert_eq!(process(&mut app, kept.clone()).await, response::ProcessProposal::Accept);
    assert_eq!(app.verdicts.0.len(), MAX_VERDICTS);

    finalize(&mut app, finalize_req(&req)).await.expect("the evicted block finalizes");
    assert_eq!(app.pending.as_ref().map(|s| s.parent.hash), Some(env.block.header.hash_slow()));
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
    assert_eq!(state.next_validators, expected.next_validators);

    let inbox = fx.inbox_at_checkpoint(h0, expected.parent.hash);
    fx.advance_l1(app.l1(), 66, &inbox);
    step(&mut app).await;
    assert_eq!(app.state().unwrap().anchor, fx.anchor_state(app.l1(), 66));
}

/// These answers are deterministic, so retrying cannot change them.
#[tokio::test]
async fn definitive_el_answers_on_a_decided_block_are_safety_halts() {
    let fx = Fixture::genesis(1);
    let dir = tempfile::tempdir().unwrap();
    let mut app = mid_epoch(&fx, dir.path(), 5).await;
    let env = propose(&mut app).await;
    let req =
        finalize_req(&process_req(&app, next_height(&app), bft_time(&app), vec![env.encode()]));
    let committed = app.state().cloned();
    let hash = env.block.header.hash_slow();
    let payload = EngineCall::NewPayload(hash);
    let fcu = EngineCall::Forkchoice { head: hash, safe: B256::ZERO, finalized: fx.genesis_hash() };
    let refused = EngineError::ErrorReply {
        call: "engine_x at http://el.test/".into(),
        code: -38002,
        message: "Invalid forkchoice state".into(),
    };
    for (reason, answer) in [
        ("answered INVALID", Ok(PayloadVerdict::Invalid("bad state root".into()))),
        ("-38002", Err(refused)),
        ("undecodable", Err(EngineError::BadReply("undecodable".into()))),
    ] {
        let before = app.engine().calls().len();
        app.engine().state().new_payload_script.push_back(answer.clone());
        let msg = safety_halt(finalize(&mut app, req.clone()).await);
        assert!(msg.contains("engine_newPayload") && msg.contains(reason), "{msg}");
        assert_eq!(
            engine_calls_since(&app, before),
            std::slice::from_ref(&payload),
            "{reason}: not retried"
        );

        let before = app.engine().calls().len();
        app.engine().state().forkchoice_script.push_back(answer);
        let msg = safety_halt(finalize(&mut app, req.clone()).await);
        assert!(msg.contains("engine_forkchoiceUpdated") && msg.contains(reason), "{msg}");
        let calls = engine_calls_since(&app, before);
        assert_eq!(calls, [payload.clone(), fcu.clone()], "{reason}: not retried");
        assert_eq!(app.pending, None, "nothing becomes pending");
    }
    assert_eq!(app.state().cloned(), committed);
}

/// reth answers `-32603` during shutdown and on database faults: not a verdict on the block.
#[tokio::test(start_paused = true)]
async fn an_unavailable_el_is_retried_until_the_block_finalizes() {
    let fx = Fixture::genesis(1);
    let dir = tempfile::tempdir().unwrap();
    let mut app = mid_epoch(&fx, dir.path(), 5).await;
    let env = propose(&mut app).await;
    let req =
        finalize_req(&process_req(&app, next_height(&app), bft_time(&app), vec![env.encode()]));
    let fault = || EngineError::ErrorReply {
        call: "engine_x at http://el.test/".into(),
        code: -32603,
        message: "database error".into(),
    };
    let down = || EngineError::Transport("connection refused".into());
    let timeout = app.opts.engine_timeout;
    {
        let mut engine = app.engine().state();
        // The first newPayload times out; the mock does not record it.
        engine.delay_script.push_back(timeout + Duration::from_secs(1));
        // The committed head cannot be read on the first SYNCING and is held on the second.
        engine.new_payload_script.extend([
            Err(fault()),
            Ok(PayloadVerdict::Syncing),
            Ok(PayloadVerdict::Syncing),
        ]);
        engine.header_script.push_back(Err(down()));
        engine.forkchoice_script.extend([
            Err(fault()),
            Err(down()),
            Ok(PayloadVerdict::Syncing),
            Ok(PayloadVerdict::Syncing),
        ]);
    }
    let before = app.engine().calls().len();
    let start = tokio::time::Instant::now();
    finalize(&mut app, req).await.expect("finalizes once the EL answers");

    // One backoff shared by both methods: it doubles from 100 ms to the 5 s cap.
    let pauses = 100 + 200 + 400 + 800 + 1_600 + 3_200 + 5_000 + 5_000;
    assert_eq!(start.elapsed(), timeout + Duration::from_millis(pauses));
    let hash = env.block.header.hash_slow();
    let payload = EngineCall::NewPayload(hash);
    let fcu = EngineCall::Forkchoice { head: hash, safe: B256::ZERO, finalized: fx.genesis_hash() };
    assert_eq!(
        engine_calls_since(&app, before),
        [
            payload.clone(),
            // SYNCING on newPayload checks the committed head.
            payload.clone(),
            EngineCall::HeaderByNumber(5),
            payload.clone(),
            EngineCall::HeaderByNumber(5),
            payload.clone(),
            // A failed forkchoice checks whether the EL holds the block anyway.
            fcu.clone(),
            EngineCall::HeaderByNumber(6),
            fcu.clone(),
            EngineCall::HeaderByNumber(6),
            // SYNCING on the forkchoice re-sends the payload.
            fcu.clone(),
            payload.clone(),
            fcu.clone(),
            payload,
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
    auth.push_success(&serde_json::json!({
        "payloadStatus": { "status": "INVALID", "latestValidHash": null, "validationError": null },
        "payloadId": null,
    }));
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
    assert!(app.verdicts.get(&req.hash).is_some());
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
async fn only_a_decided_blocks_retries_escalate_after_a_minute() {
    let start = tokio::time::Instant::now();
    let mut backoff = Backoff::new(DECIDED_BLOCK, 7);
    let startup = Backoff::startup("InitChain", 0);
    while start.elapsed() < Duration::from_secs(70) {
        let minute_passed = start.elapsed() >= Duration::from_secs(60);
        assert_eq!(backoff.escalated(), minute_passed, "at {:?}", start.elapsed());
        backoff.wait("engine_newPayload", "the execution engine is syncing").await;
    }
    assert!(backoff.escalated() && !startup.escalated());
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
    let started = tokio::time::Instant::now();
    let msg = safety_halt(finalize(&mut node, finalize_req(&req)).await);
    assert!(started.elapsed() >= Duration::from_secs(5), "a stale L1 backend has time to recover");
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
    assert_eq!(app.verdicts.0.len(), 2);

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
    assert!(app.verdicts.0.is_empty(), "the cache is cleared");
    assert_eq!(app.halt, None);
    assert_eq!(store.load().unwrap(), Some(pending.clone()));
    assert_eq!(fx.app(dir.path()).state(), Some(&pending), "a restarted app loads it");

    assert!(matches!(commit(&mut app).await, Err(AbciError::NothingToCommit)));
}

#[tokio::test]
async fn a_failed_state_write_in_commit_leaves_no_fatal_evidence() {
    let fx = Fixture::genesis(2);
    let dir = tempfile::tempdir().unwrap();
    let mut app = initialized(&fx, dir.path()).await;
    let env = propose(&mut app).await;
    let (_, req) = judge(&mut app, &env).await;
    let req = finalize_req(&req);
    finalize(&mut app, req.clone()).await.expect("finalizes");
    let pending = app.pending.clone().expect("pending state");

    let dir_at_state_tmp = dir.path().join("state/tmp");
    std::fs::create_dir(&dir_at_state_tmp).unwrap();
    let error = commit(&mut app).await.expect_err("the state cannot be written");
    assert!(matches!(error, AbciError::Store(_)), "{error:?}");
    assert_eq!(app.store.fatal_evidence().unwrap(), None);

    std::fs::remove_dir(&dir_at_state_tmp).unwrap();
    finalize(&mut app, req).await.expect("the replay finalizes");
    commit(&mut app).await.expect("commits");
    assert_eq!(fx.app(dir.path()).state(), Some(&pending), "a restarted app loads it");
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
    let mut spec = GenesisSpec::new(3);
    spec.params.unsettled_limit = 6;
    Fixture::build(spec)
}

/// The fixture `spec` describes with the Etna start S at `genesis_height`.
pub(super) fn started_at(genesis_height: u64, spec: GenesisSpec) -> Fixture {
    let mut fx = Fixture::build(GenesisSpec { genesis_height, ..spec });
    fx.request.initial_height = (genesis_height + 1).try_into().expect("a CometBFT height");
    fx
}

/// Drives `heights` full heights; each anchor after `H_0` lands the height below its block.
/// Returns the app and every `FinalizeBlock` request and response.
pub(super) async fn multi_height_run_of(
    fx: &Fixture,
    dir: &Path,
    heights: u64,
) -> (App<MockL1, MockEngine>, Vec<(request::FinalizeBlock, response::FinalizeBlock)>) {
    let mut app = initialized(fx, dir).await;
    let (h0, l1_0) = (fx.genesis.genesis_height + 1, fx.genesis.l1_0);
    let mut decided = vec![];
    for k in 0..heights {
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

/// Whether `calls` only confirm anchors, never reading L1 state.
fn only_anchor_confirmations(calls: &[L1Call]) -> bool {
    calls.iter().all(|c| matches!(c, L1Call::Finalized | L1Call::CanonicalHash(_)))
}

/// The app hash after a block is its EL hash.
#[tokio::test]
async fn finalize_block_and_info_answer_the_block_hash_as_app_hash() {
    let fx = Fixture::genesis(3);
    let dir = tempfile::tempdir().unwrap();
    let mut app = initialized(&fx, dir.path()).await;
    let env = propose(&mut app).await;
    let (_, req) = judge(&mut app, &env).await;
    let hash = env.block.header.hash_slow();
    let response = finalize(&mut app, finalize_req(&req)).await.expect("finalizes");
    assert_eq!(response.app_hash.as_bytes(), hash.as_slice());
    commit(&mut app).await.expect("commits");
    let committed = info(&mut app).await.expect("Info answers");
    assert_eq!(committed.last_block_height, req.height);
    assert_eq!(committed.last_block_app_hash, response.app_hash);
}

/// Crashes on both sides of Commit at every fourth height, on an own L1 finalized far past every
/// anchor.
#[tokio::test]
async fn replay_survives_crashes_before_and_after_commit() {
    let fx = short_limit();
    let source_dir = tempfile::tempdir().unwrap();
    let (source, decided) = multi_height_run_of(&fx, source_dir.path(), 15).await;
    let dir = tempfile::tempdir().unwrap();
    let mut app = initialized(&fx, dir.path()).await;
    fx.advance_l1(source.l1(), 10_066, &fx.inbox);
    copy_l1(source.l1(), app.l1());
    let restart = |app: App<MockL1, MockEngine>| {
        let (l1, engine) = (fx.l1(), app.engine().reopen());
        copy_l1(source.l1(), &l1);
        drop(app);
        app_with(l1, engine, fx.params.clone(), dir.path(), crate::test_utils::test_options())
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
            app = restart(app);
            assert_eq!(app.state(), Some(&committed));
            let answered = info(&mut app).await.expect("Info reconciles with an EL ahead");
            assert_eq!(answered.last_block_height.value(), committed.last_height);
            app.l1().state().calls.clear();
            assert_eq!(finalize(&mut app, req.clone()).await.unwrap(), response);
            assert_eq!(app.pending.as_ref(), Some(&pending));
            let calls = app.l1().calls();
            assert!(only_anchor_confirmations(&calls), "replay reads no L1 state: {calls:?}");
        }
        commit(&mut app).await.unwrap();
        assert_eq!(app.state(), Some(&pending));
        if crash {
            app = restart(app);
            assert_eq!(app.state(), Some(&pending));
            info(&mut app).await.unwrap();
            assert_eq!(app.engine().state().chain[&pending.last_height].hash_slow(), hash);
        }
    }
    assert_eq!(crashes, [3, 7, 11, 15]);
    assert_eq!(app.state(), source.state());
}
