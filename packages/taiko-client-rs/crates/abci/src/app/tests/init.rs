//! `InitChain`: the happy path and every rejection.

use std::time::Duration;

use alloy_primitives::Address;
use tendermint::{Time, vote};

use super::{
    info::refused_open,
    proposal::{bft_time, finalize, finalize_req, hand_envelope, next_height, process_req},
    *,
};
use crate::test_utils::{EngineCall, MockEngine, test_key};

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

    // The EL already holds the Etna start block.
    assert!(
        !app.engine().calls().iter().any(|c| matches!(c, EngineCall::Forkchoice { .. })),
        "{:?}",
        app.engine().calls()
    );
}

#[tokio::test]
async fn init_chain_refuses_a_request_that_names_another_genesis() {
    let fx = Fixture::genesis(3);
    let dir = tempfile::tempdir().unwrap();
    let mut app = initialized(&fx, dir.path()).await;
    type Edit = fn(&mut crate::wire::request::InitChain);
    let edits: [(&str, Edit); 8] = [
        ("chain ID", |r| r.chain_id.push('0')),
        ("initial height", |r| r.initial_height = 2u32.into()),
        ("time", |r| r.time = Time::from_unix_timestamp(1, 0).unwrap()),
        ("consensus parameters", |r| r.consensus_params.version = None),
        ("a missing key", |r| r.validators.truncate(2)),
        ("an extra key", |r| {
            let (pub_key, power) = (test_key(9), vote::Power::from(1u32));
            r.validators.push(crate::wire::ValidatorUpdate { pub_key, power });
        }),
        ("power two", |r| r.validators[1].power = vote::Power::from(2u32)),
        ("app state", |r| r.app_state_bytes = b"{}".to_vec().into()),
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

/// A crash between `FinalizeBlock` and `Commit` of block 1, with S = 0.
#[tokio::test]
async fn init_chain_is_idempotent_at_genesis() {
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

    let mut app = fx.app_over(fx.l1(), engine, dir.path());
    assert_eq!(app.state(), Some(&fx.expected_state()));
    let resp = info(&mut app).await.expect("Info succeeds");
    assert_eq!(resp.last_block_height.value(), 0, "block 1 was never committed");
    assert!(resp.last_block_app_hash.as_bytes().is_empty());
    let mut reordered = fx.request.clone();
    reordered.validators.reverse();
    let again = init_chain(&mut app, reordered).await.expect("re-sent InitChain");
    assert_eq!(again, first);
    assert_eq!(app.engine().state().chain.get(&block_one.0), Some(&block_one.1), "still held");
    let replayed = finalize(&mut app, finalize_req(&req)).await.expect("FinalizeBlock again");
    assert_eq!(replayed, decided);
}

#[tokio::test(start_paused = true)]
async fn el_that_has_not_reached_the_etna_start_keeps_init_chain_pending() {
    let fx = Fixture::genesis(2);
    let dir = tempfile::tempdir().unwrap();
    let mut app = fx.app_over(fx.l1(), MockEngine::new(), dir.path());
    let req = fx.request.clone();
    assert!(
        tokio::time::timeout(Duration::from_secs(90), init_chain(&mut app, req)).await.is_err()
    );
    assert_not_initialized(&app, dir.path());
    assert!(!dir.path().join("fatal-evidence.txt").exists());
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
    let reason = super::start::refused(&wrong.app(empty.path())).await;
    assert!(
        reason.contains(&format!("{local} differs from the authenticated {proven}")),
        "{reason}"
    );
    let error = refused_open(&wrong, wrong.params.clone(), dir.path());
    assert!(
        matches!(&error, AbciError::StoredState(message) if message.contains("configuration hash")),
        "{error:?}"
    );
}
