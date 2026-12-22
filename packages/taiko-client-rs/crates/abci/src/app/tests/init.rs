//! `InitChain`: the happy path and every rejection.

use std::time::Duration;

use alloy_primitives::{Address, B256};
use tendermint::{Time, vote};

use super::{
    proposal::{bft_time, finalize, finalize_req, hand_envelope, next_height, process_req},
    *,
};
use crate::{
    config::ChainParamsExt,
    engine::PayloadVerdict,
    genesis::GenesisError,
    l1::witness::WitnessError,
    test_utils::{EngineCall, GenesisSpec, L1Call, MockEngine, edit_l1_header},
};

#[tokio::test]
async fn init_chain_persists_the_verified_genesis_state() {
    let fx = Fixture::genesis(3);
    let dir = tempfile::tempdir().unwrap();
    let mut app = fx.app(dir.path());

    let resp = init_chain(&mut app, fx.request.clone()).await.expect("InitChain succeeds");
    assert!(resp.validators.is_empty());
    assert_eq!(resp.app_hash, crate::app::app_hash(&fx.expected_state()));
    assert_eq!(resp.consensus_params, None);

    let expected = fx.expected_state();
    assert_eq!(app.state(), Some(&expected));
    assert_eq!(Store::volatile(dir.path().to_path_buf()).load().unwrap(), Some(expected));

    assert!(app.l1().calls().is_empty());
    // The EL already holds the Etna start block.
    assert!(
        !app.engine().calls().iter().any(|c| matches!(c, EngineCall::Forkchoice { .. })),
        "{:?}",
        app.engine().calls()
    );
}

#[tokio::test]
async fn init_chain_returns_the_start_block_hash_as_app_hash() {
    let fx = Fixture::genesis(3);
    let dir = tempfile::tempdir().unwrap();
    let mut app = fx.app(dir.path());

    let resp = init_chain(&mut app, fx.request.clone()).await.expect("InitChain succeeds");
    assert_eq!(resp.app_hash.as_bytes(), fx.genesis_hash().as_slice());
}

#[tokio::test]
async fn init_chain_latches_malformed_own_engine_reply_during_genesis_sync() {
    let fx = Fixture::genesis(1);
    let dir = tempfile::tempdir().unwrap();
    let mut app = fx.app(dir.path());
    app.engine().state().header_script.push_back(Err(crate::EngineError::BadReply("null".into())));
    let result = init_chain(&mut app, fx.request.clone()).await;
    assert!(matches!(result, Err(AbciError::SafetyHalt(_))), "{result:?}");
    assert_not_initialized(&app, dir.path());
}

/// InitChain reads no list from L1: the request names it and the generation record's hash binds it.
#[tokio::test]
async fn init_chain_validators_are_the_generation_keys_at_power_one() {
    let fx = Fixture::genesis(4);
    let dir = tempfile::tempdir().unwrap();
    let mut app = fx.app(dir.path());
    init_chain(&mut app, fx.request.clone()).await.expect("InitChain succeeds");
    let state = app.state().expect("initialized");
    assert_eq!(state, &fx.expected_state());
    assert_eq!(state.next_validators, fx.fallback_keys.validator_set());
    assert!(fx.fallback_keys.validator_set().iter().all(|(_, power)| *power == 1));
    assert_eq!(state.fallback_keys.get(&fx.fallback_keys.hash()), Some(&fx.fallback_keys));
    assert!(
        !app.l1()
            .calls()
            .iter()
            .any(|c| matches!(c, L1Call::CallAt { .. } | L1Call::InboxLogs { .. })),
        "{:?}",
        app.l1().calls()
    );
}

/// Every field `InitChain` represents must be the installed document's.
#[tokio::test]
async fn init_chain_refuses_a_request_that_names_another_genesis() {
    let fx = Fixture::genesis(3);
    let dir = tempfile::tempdir().unwrap();
    let mut app = initialized(&fx, dir.path()).await;
    type Edit = fn(&mut crate::wire::request::InitChain);
    let edits: [(&str, Edit); 7] = [
        ("chain ID", |r| r.chain_id.push('0')),
        ("initial height", |r| r.initial_height = 2u32.into()),
        ("time", |r| r.time = Time::from_unix_timestamp(1, 0).unwrap()),
        ("consensus parameters", |r| r.consensus_params.version = None),
        ("a missing key", |r| r.validators.truncate(2)),
        ("power two", |r| r.validators[1].power = vote::Power::from(2u32)),
        ("app state", |r| r.app_state_bytes = b"{\"witness\": \"0x00\"}".to_vec().into()),
    ];
    for (field, edit) in edits {
        let mut req = fx.request.clone();
        edit(&mut req);
        let result = app.handle(crate::wire::Request::InitChain(req)).await;
        assert!(matches!(result, Err(AbciError::GenesisMismatch)), "{field}: {result:?}");
    }
    assert_eq!(app.state(), Some(&fx.expected_state()));
}

/// 128 keys is the most a list holds.
#[tokio::test]
async fn init_chain_accepts_128_keys() {
    let fx = Fixture::genesis(128);
    assert_eq!(fx.fallback_keys.keys().len(), 128);
    let dir = tempfile::tempdir().unwrap();
    let app = initialized(&fx, dir.path()).await;
    let state = app.state().expect("initialized");
    assert_eq!(state, &fx.expected_state());
}

#[tokio::test]
async fn genesis_validators_are_compared_as_a_set() {
    let mut fx = Fixture::genesis(4);
    fx.request.validators.reverse();
    let dir = tempfile::tempdir().unwrap();
    let mut app = fx.app(dir.path());
    let resp = init_chain(&mut app, fx.request.clone()).await.expect("order is irrelevant");
    assert!(resp.validators.is_empty());
}

#[tokio::test]
async fn genesis_at_block_zero_has_a_zero_grandparent_timestamp() {
    let fx = Fixture::build(GenesisSpec { genesis_height: 0, ..GenesisSpec::new(1) });
    let dir = tempfile::tempdir().unwrap();
    let app = initialized(&fx, dir.path()).await;
    let state = app.state().expect("initialized");
    assert_eq!(state.last_height, 0);
    assert_eq!(state.parent.grandparent_timestamp, 0);
    assert_eq!(state, &fx.expected_state());
}

#[tokio::test]
async fn a_later_generation_is_explicitly_unsupported() {
    let fx = Fixture::build(GenesisSpec { recovery_generation: 2, ..GenesisSpec::new(2) });
    let dir = tempfile::tempdir().unwrap();
    let mut app = fx.app(dir.path());
    assert!(matches!(
        init_chain(&mut app, fx.request.clone()).await,
        Err(AbciError::Genesis(GenesisError::UnsupportedRecovery(_)))
    ));
    assert_not_initialized(&app, dir.path());
    assert!(app.engine().calls().is_empty());
}

/// CometBFT re-sends InitChain while the app reports height 0; it is re-verified each time.
#[tokio::test]
async fn init_chain_is_idempotent_at_genesis() {
    let fx = Fixture::genesis(2);
    let dir = tempfile::tempdir().unwrap();
    let mut app = fx.app(dir.path());
    let first = init_chain(&mut app, fx.request.clone()).await.expect("InitChain succeeds");

    let again = init_chain(&mut app, fx.request.clone()).await.expect("re-sent InitChain");
    assert_eq!(again, first);
    assert_eq!(app.state(), Some(&fx.expected_state()));

    let mut app = fx.app(dir.path());
    let restarted = init_chain(&mut app, fx.request.clone()).await.expect("after a restart");
    assert_eq!(restarted, first);
    assert_eq!(app.state(), Some(&fx.expected_state()));
    assert_eq!(
        Store::volatile(dir.path().to_path_buf()).load().unwrap(),
        Some(fx.expected_state())
    );

    let mut reordered = fx.request.clone();
    reordered.validators.reverse();
    let resp = init_chain(&mut app, reordered.clone()).await.expect("same genesis");
    assert!(resp.validators.is_empty());
}

/// A crash between `FinalizeBlock` and `Commit` of block 1, with S = 0.
#[tokio::test]
async fn re_sent_init_chain_after_a_crash_in_block_one_returns_the_same_app_hash() {
    let fx = Fixture::genesis(2);
    assert_eq!(fx.genesis.genesis_height, 0, "S = 0");
    let dir = tempfile::tempdir().unwrap();
    let mut app = fx.app(dir.path());
    let first = init_chain(&mut app, fx.request.clone()).await.expect("InitChain succeeds");

    let env = hand_envelope(&app, Some(fx.anchor_witness(app.l1(), fx.genesis.l1_0)));
    let req = process_req(&app, next_height(&app), bft_time(&app), vec![env.encode()]);
    let decided = finalize(&mut app, finalize_req(&req)).await.expect("FinalizeBlock of block 1");
    let block_one = (fx.genesis.genesis_height + 1, env.block.header.clone());
    assert_eq!(app.engine().state().chain.get(&block_one.0), Some(&block_one.1), "EL holds it");
    let engine = app.engine().reopen();
    drop(app); // Crash before Commit: the store still holds the start state.

    let mut app =
        app_with(fx.l1(), engine, fx.params.clone(), dir.path(), crate::test_utils::test_options());
    assert_eq!(app.state(), Some(&fx.expected_state()));
    let resp = info(&mut app).await.expect("Info succeeds");
    assert_eq!(resp.last_block_height.value(), 0, "block 1 was never committed");
    assert!(resp.last_block_app_hash.as_bytes().is_empty());
    let again = init_chain(&mut app, fx.request.clone()).await.expect("re-sent InitChain");
    assert_eq!(again.app_hash, first.app_hash);
    assert_eq!(again, first);
    assert_eq!(app.engine().state().chain.get(&block_one.0), Some(&block_one.1), "still held");
    let replayed = finalize(&mut app, finalize_req(&req)).await.expect("FinalizeBlock again");
    assert_eq!(replayed, decided);
}

#[tokio::test]
async fn init_chain_with_another_genesis_is_rejected() {
    let fx = Fixture::genesis(2);
    let other = Fixture::genesis(3);
    let dir = tempfile::tempdir().unwrap();
    drop(initialized(&fx, dir.path()).await);

    // `other` verifies against its own L1 and EL, but starts another state.
    let mut app = app_with(
        other.l1(),
        other.engine(),
        other.params.clone(),
        dir.path(),
        crate::test_utils::test_options(),
    );
    let err = init_chain(&mut app, other.request.clone()).await.expect_err("another genesis");
    assert!(matches!(err, AbciError::GenesisMismatch), "{err:?}");
    assert_eq!(app.state(), Some(&fx.expected_state()));
    assert_eq!(
        Store::volatile(dir.path().to_path_buf()).load().unwrap(),
        Some(fx.expected_state())
    );
}

#[tokio::test]
async fn init_chain_after_the_first_block_is_rejected() {
    let fx = Fixture::genesis(2);
    let dir = tempfile::tempdir().unwrap();
    let mut state = fx.expected_state();
    state.last_height += 1;
    state.parent.number += 1;
    Store::volatile(dir.path().to_path_buf()).save(&state).unwrap();

    let mut app = fx.app(dir.path());
    let err = init_chain(&mut app, fx.request.clone()).await.expect_err("past genesis");
    assert!(matches!(err, AbciError::AlreadyInitialized), "{err:?}");
    assert!(app.l1().calls().is_empty(), "nothing is re-verified past genesis");
    assert_eq!(app.state(), Some(&state));
}

#[tokio::test]
async fn witness_of_another_inbox_is_rejected() {
    let fx = Fixture::genesis(2);
    let (l1, engine, mut params, req) = fx.parts();
    params.inbox = Address::repeat_byte(0x11);
    let dir = tempfile::tempdir().unwrap();
    let mut app = app_with(l1, engine, params, dir.path(), crate::test_utils::test_options());
    let err = init_chain(&mut app, req).await.expect_err("wrong inbox");
    assert!(
        matches!(&err, AbciError::Genesis(GenesisError::Witness(e)) if matches!(e.as_ref(), WitnessError::WrongContract { .. })),
        "{err:?}"
    );
    assert_not_initialized(&app, dir.path());
}

#[tokio::test]
async fn genesis_header_must_be_the_initialization_block() {
    let mut fx = Fixture::genesis(2);
    let l1_0 = fx.genesis.l1_0;
    // Same L1 state, but the witness header is block L1_0 + 1 (canonical and final there).
    let mut witness = fx.witness.clone();
    witness.l1_header = edit_l1_header(&witness.l1_header, |h| h.number = l1_0 + 1);
    fx.set_witness(witness.clone());
    let (l1, engine, params, req) = fx.parts();
    l1.insert_header(witness.l1_header);
    l1.set_finalized(l1_0 + 1);
    let dir = tempfile::tempdir().unwrap();
    let mut app = app_with(l1, engine, params, dir.path(), crate::test_utils::test_options());
    let err = init_chain(&mut app, req).await.expect_err("header is not L1_0");
    assert!(
        matches!(err, AbciError::Genesis(GenesisError::InitializationMismatch { l1_0: header, proven: a }) if header == l1_0 + 1 && a == l1_0),
        "{err:?}"
    );
    assert_not_initialized(&app, dir.path());
}

#[tokio::test]
async fn el_missing_the_etna_start_is_synced_first() {
    let fx = Fixture::genesis(2);
    let (l1, _, params, req) = fx.parts();
    // Known but not canonical yet.
    let engine = MockEngine::new();
    for header in &fx.el_chain {
        engine.insert_known(header.clone());
    }
    let dir = tempfile::tempdir().unwrap();
    let mut app = app_with(l1, engine, params, dir.path(), crate::test_utils::test_options());
    init_chain(&mut app, req).await.expect("InitChain succeeds after the EL sync");
    assert_eq!(app.state(), Some(&fx.expected_state()));
    let h = fx.genesis_hash();
    assert!(
        app.engine().calls().contains(&EngineCall::Forkchoice {
            head: h,
            safe: B256::ZERO,
            finalized: B256::ZERO
        }),
        "{:?}",
        app.engine().calls()
    );
}

#[tokio::test(start_paused = true)]
async fn el_that_has_not_reached_the_etna_start_keeps_init_chain_pending() {
    let fx = Fixture::genesis(2);
    let (l1, _, params, req) = fx.parts();
    let opts =
        AppOptions { elsync_timeout: Duration::from_secs(30), ..crate::test_utils::test_options() };
    let dir = tempfile::tempdir().unwrap();
    let mut app = app_with(l1, MockEngine::new(), params, dir.path(), opts);
    assert!(
        tokio::time::timeout(Duration::from_secs(90), init_chain(&mut app, req)).await.is_err()
    );
    assert_not_initialized(&app, dir.path());
    assert!(!dir.path().join("fatal-evidence.txt").exists());
}

#[tokio::test]
async fn el_holding_another_etna_start_is_a_safety_halt() {
    let fx = Fixture::genesis(2);
    let (l1, _, params, req) = fx.parts();
    let mut other = fx.el_chain.clone();
    other[0].timestamp += 1;
    let engine = MockEngine::with_chain(other);
    // VALID for the start hash, yet still serving its own block at that height.
    engine.state().forkchoice_script.push_back(Ok(PayloadVerdict::Valid));
    let dir = tempfile::tempdir().unwrap();
    let mut app = app_with(l1, engine, params, dir.path(), crate::test_utils::test_options());
    let err = init_chain(&mut app, req).await.expect_err("EL disagrees");
    assert!(matches!(err, AbciError::SafetyHalt(_)), "{err:?}");
    assert_not_initialized(&app, dir.path());
}

#[tokio::test]
async fn el_rejecting_the_etna_start_is_a_safety_halt() {
    let fx = Fixture::genesis(2);
    let (l1, _, params, req) = fx.parts();
    let engine = MockEngine::new();
    engine.state().forkchoice_script.push_back(Ok(PayloadVerdict::Invalid("bad block".into())));
    let dir = tempfile::tempdir().unwrap();
    let mut app = app_with(l1, engine, params, dir.path(), crate::test_utils::test_options());
    let err = init_chain(&mut app, req).await.expect_err("EL rejects the start hash");
    assert!(matches!(err, AbciError::SafetyHalt(_)), "{err:?}");
    assert_not_initialized(&app, dir.path());
}

#[tokio::test]
async fn el_serving_another_block_after_sync_is_a_safety_halt() {
    let fx = Fixture::genesis(2);
    let (l1, engine, params, req) = fx.parts();
    let mut other = fx.el_chain[0].clone();
    other.timestamp += 1;
    // ensure_block sees the Etna start block; the follow-up read of it returns another block.
    engine.state().header_script.extend([Ok(Some(fx.el_chain[0].clone())), Ok(Some(other))]);
    let dir = tempfile::tempdir().unwrap();
    let mut app = app_with(l1, engine, params, dir.path(), crate::test_utils::test_options());
    let err = init_chain(&mut app, req).await.expect_err("EL changed its mind");
    assert!(matches!(err, AbciError::SafetyHalt(_)), "{err:?}");
    assert_not_initialized(&app, dir.path());
}

/// Slot 252 binds the built-in chain id, staking proxy and U, at InitChain and restart.
#[tokio::test]
async fn startup_refuses_a_builtin_staking_address_that_misses_slot_252() {
    let fx = Fixture::genesis(2);
    let dir = tempfile::tempdir().unwrap();
    drop(initialized(&fx, dir.path()).await);
    let mut wrong = fx.clone();
    wrong.params.staking = Address::repeat_byte(0x5a);
    let (proven, local) = (fx.genesis.config_hash, wrong.params.config_hash());
    assert_ne!(proven, local);
    let empty = tempfile::tempdir().unwrap();
    let mut app = wrong.app(empty.path());
    let err = init_chain(&mut app, fx.request.clone()).await.unwrap_err();
    assert!(
        matches!(err, AbciError::Genesis(GenesisError::ConfigMismatch { local: l, proven: p })
            if l == local && p == proven),
        "{err:?}"
    );
    assert_not_initialized(&app, empty.path());
    let error = App::new(
        wrong.l1(),
        wrong.engine(),
        wrong.params.clone(),
        Store::volatile(dir.path().into()),
        crate::test_utils::test_options(),
    )
    .expect_err("another staking address opened the stored state");
    assert!(
        matches!(&error, AbciError::StoredState(message) if message.contains("configuration hash")),
        "{error:?}"
    );
}

#[tokio::test]
async fn genesis_rejects_a_different_unsettled_limit() {
    let mut fx = Fixture::genesis(2);
    let proven = fx.genesis.config_hash;
    fx.params.unsettled_limit -= 6;
    let local = fx.params.config_hash();
    let dir = tempfile::tempdir().unwrap();
    let mut app = fx.app(dir.path());
    let err = init_chain(&mut app, fx.request.clone()).await.unwrap_err();
    assert!(
        matches!(err, AbciError::Genesis(GenesisError::ConfigMismatch {local:l,proven:p}) if l==local && p==proven)
    );
    assert_not_initialized(&app, dir.path());
}

/// Back-pressure values are per-chain configuration authenticated at genesis and restart.
#[tokio::test]
async fn genesis_and_restart_authenticate_chain_specific_back_pressure_parameters() {
    let params =
        ChainParams::builtin(167001).unwrap().with_overrides("unsettled_limit = 24").unwrap();
    let fx = Fixture::build(GenesisSpec { params, ..GenesisSpec::new(2) });
    let dir = tempfile::tempdir().unwrap();
    let app = initialized(&fx, dir.path()).await;
    let expected = app.state().unwrap().clone();
    drop(app);
    let mut reopened = fx.app(dir.path());
    info(&mut reopened).await.unwrap();
    assert_eq!(reopened.state(), Some(&expected));
    drop(reopened);
    let limit = fx.params.unsettled_limit;
    for (case, unsettled_limit) in [("smaller", limit - 6), ("larger", limit + 6)] {
        let mut wrong = fx.clone();
        wrong.params.unsettled_limit = unsettled_limit;
        let empty_dir = tempfile::tempdir().unwrap();
        let mut app = wrong.app(empty_dir.path());
        assert!(
            matches!(
                init_chain(&mut app, fx.request.clone()).await,
                Err(AbciError::Genesis(GenesisError::ConfigMismatch { .. }))
            ),
            "a {case} unsettled limit opened genesis"
        );
        assert_not_initialized(&app, empty_dir.path());
        let error = App::new(
            wrong.l1(),
            wrong.engine(),
            wrong.params,
            Store::volatile(dir.path().into()),
            crate::test_utils::test_options(),
        )
        .expect_err("wrong back-pressure configuration opened stored state");
        assert!(
            matches!(error, AbciError::StoredState(message)
            if message.contains("configuration hash")),
            "a {case} unsettled limit opened persisted state"
        );
    }
}
