//! `Info`, `Query` and `CheckTx`, and `App::new` reloading the store.

use std::time::Duration;

use alloy_primitives::U256;
use tendermint::abci::{Code, request::CheckTxKind};

use super::{
    proposal::next_height,
    signers::{MIN_STAKE, node, snapshot, step},
    *,
};
use crate::{
    app::{APP_NAME, APP_VERSION, Status},
    committee::{SignerSource, Unusable},
    config::{ConfigError, ParamsError},
    engine::PayloadVerdict,
    rules::RuleViolation,
    store::{AppState, FallbackReason, SignerStatus, Signers, TrustRoot},
    test_utils::{InboxStorage, MockEngine, fallback_list, serve_fallback_keys, test_key},
};

#[tokio::test]
async fn info_before_init_chain_reports_height_zero() {
    let fx = Fixture::genesis(1);
    let dir = tempfile::tempdir().unwrap();
    let mut app = fx.app(dir.path());
    let resp = info(&mut app).await.expect("Info succeeds");
    assert_eq!(resp.data, APP_NAME);
    assert_eq!(resp.data, "taiko-abci");
    assert_eq!(resp.version, env!("CARGO_PKG_VERSION"));
    assert_eq!(resp.app_version, APP_VERSION);
    assert_eq!(resp.last_block_height.value(), 0);
    assert!(resp.last_block_app_hash.as_bytes().is_empty());
    assert!(app.engine().calls().is_empty(), "nothing to check before InitChain");
}

#[tokio::test(start_paused = true)]
async fn startup_retries_a_transient_engine_failure() {
    let fx = Fixture::genesis(1);
    let dir = tempfile::tempdir().unwrap();
    drop(initialized(&fx, dir.path()).await);
    let mut app = fx.app(dir.path());
    app.engine().state().delay_script.push_back(Duration::from_secs(60));
    let response = start_and_info(&mut app).await.expect("temporary EL timeout must not fail ABCI");
    assert_eq!(response.last_block_height.value(), 0);
    assert!(!dir.path().join("fatal-evidence.txt").exists());
}

#[tokio::test(start_paused = true)]
async fn startup_stays_pending_when_the_el_has_not_reached_the_committed_block() {
    let fx = Fixture::genesis(2);
    let dir = tempfile::tempdir().unwrap();
    drop(initialized(&fx, dir.path()).await);

    let mut app = app_with(
        fx.l1(),
        MockEngine::new(),
        fx.params.clone(),
        dir.path(),
        crate::test_utils::test_options(),
    );
    assert!(tokio::time::timeout(Duration::from_secs(90), start_and_info(&mut app)).await.is_err());
    assert!(!dir.path().join("fatal-evidence.txt").exists());
}

#[tokio::test(start_paused = true)]
async fn a_startup_forkchoice_halts_on_a_refusal_and_recovers_from_a_transient_reply() {
    let reply = |code| {
        Err(crate::EngineError::ErrorReply {
            call: "engine_forkchoiceUpdatedV4".into(),
            code,
            message: "fixture refusal".into(),
        })
    };
    for (case, answer, halts) in [
        ("INVALID", Ok(PayloadVerdict::Invalid("bad".into())), true),
        ("-38002", reply(-38002), true),
        ("-32603", reply(-32603), false),
    ] {
        let fx = Fixture::genesis(1);
        let dir = tempfile::tempdir().unwrap();
        drop(initialized(&fx, dir.path()).await);
        let engine = MockEngine::with_chain(fx.el_chain.clone());
        engine.state().chain.clear();
        engine.state().forkchoice_script.push_back(answer);
        let mut app = app_with(
            fx.l1(),
            engine,
            fx.params.clone(),
            dir.path(),
            crate::test_utils::test_options(),
        );
        let result = start_and_info(&mut app).await;
        if halts {
            assert!(matches!(result, Err(AbciError::SafetyHalt(_))), "{case}: {result:?}");
        } else {
            assert_eq!(result.unwrap().last_block_height.value(), 0, "{case}");
        }
        assert_eq!(dir.path().join("fatal-evidence.txt").exists(), halts, "{case}");
    }
}

/// The error of opening the store in `dir` with `params`.
pub(super) fn refused_open(fx: &Fixture, params: ChainParams, dir: &Path) -> AbciError {
    let store = Store::volatile(dir.into());
    App::new(fx.l1(), fx.engine(), params, store, crate::test_utils::test_options())
        .expect_err("the app must not open")
}

/// A joined store's first height must lie in (start, committed head].
#[test]
fn app_new_rejects_a_first_height_outside_the_committed_range() {
    let fx = Fixture::genesis(1);
    let dir = tempfile::tempdir().unwrap();
    let store = Store::volatile(dir.path().into());
    let (state, _) = fx.landed_state(12, 12);
    for height in [13, state.start_height()] {
        let mut bad = state.clone();
        bad.trust_root = Some(TrustRoot { height, ..state.trust_root.unwrap() });
        store.save(&bad).unwrap();
        let err = refused_open(&fx, fx.params.clone(), dir.path());
        let refused = matches!(err, AbciError::StoredState(ref m) if m.contains("first height"));
        assert!(refused, "{err:?}");
    }
    store.save(&state).unwrap();
    App::new(fx.l1(), fx.engine(), fx.params.clone(), store, crate::test_utils::test_options())
        .expect("a first height at the head is in range");
}

#[test]
fn app_new_rejects_invalid_parameters() {
    let fx = Fixture::genesis(1);
    let dir = tempfile::tempdir().unwrap();
    let params = ChainParams { unsettled_limit: 0, ..fx.params.clone() };
    let err = refused_open(&fx, params, dir.path());
    assert!(
        matches!(err, AbciError::Config(ConfigError::Params(ParamsError::InvalidUnsettledLimit))),
        "{err:?}"
    );
}

#[tokio::test]
async fn app_new_rejects_a_stored_state_of_another_chain() {
    let fx = Fixture::genesis(1);
    let dir = tempfile::tempdir().unwrap();
    drop(initialized(&fx, dir.path()).await);

    let params = ChainParams { l2_chain_id: fx.params.l2_chain_id + 1, ..fx.params.clone() };
    let err = refused_open(&fx, params, dir.path());
    assert!(matches!(err, AbciError::ChainId(RuleViolation::InvalidChainId { .. })), "{err:?}");
}

#[tokio::test]
async fn app_new_rejects_a_changed_inbox_after_initialization() {
    let fx = Fixture::genesis(1);
    let dir = tempfile::tempdir().unwrap();
    drop(initialized(&fx, dir.path()).await);
    let mut params = fx.params.clone();
    params.inbox = alloy_primitives::Address::repeat_byte(0x11);
    let err = refused_open(&fx, params, dir.path());
    assert!(matches!(err, AbciError::StoredState(_)), "{err:?}");
}

#[test]
fn app_new_rejects_an_inconsistent_stored_state() {
    let fx = Fixture::genesis(1);
    type Edit = fn(&mut AppState);
    let edits: [(&str, Edit); 7] = [
        ("app state schema", |s| s.schema_version -= 1),
        ("app state schema", |s| s.schema_version += 1),
        ("app version", |s| s.app_version += 1),
        ("requires an authenticated recovery start", |s| s.generation = 1),
        ("invalid Etna start height", |s| s.genesis.genesis_height = 1),
        ("differs from the parent block number", |s| s.parent.number += 1),
        ("exceeds the CometBFT height range", |s| {
            (s.last_height, s.parent.number) = (u64::MAX, u64::MAX)
        }),
    ];
    for (reason, edit) in edits {
        let mut state = fx.expected_state();
        edit(&mut state);
        let dir = tempfile::tempdir().unwrap();
        Store::volatile(dir.path().into()).save(&state).unwrap();
        let err = refused_open(&fx, fx.params.clone(), dir.path());
        assert!(matches!(&err, AbciError::StoredState(msg) if msg.contains(reason)), "{err:?}");
    }
}

#[tokio::test]
async fn status_query_reports_the_committed_head() {
    let fx = Fixture::genesis(2);
    let dir = tempfile::tempdir().unwrap();
    let mut app = initialized(&fx, dir.path()).await;
    let resp = query(&mut app, "/status").await;
    assert_eq!(resp.code, Code::Ok, "{}", resp.log);
    assert_eq!(resp.height.value(), fx.genesis.genesis_height);
    let status: Status = serde_json::from_slice(&resp.value).expect("status JSON");
    assert_eq!(
        status,
        Status {
            head: fx.genesis.genesis_height,
            generation: 0,
            last_checkpoint_height: fx.genesis.genesis_height,
            anchor: fx.genesis.l1_0,
            signers: Signers::start(&fx.fallback_keys),
            halt_reason: None,
            trust_phase: crate::app::trust::TrustPhase::Acquiring,
            trust_target: None,
            trust_reason: None,
        }
    );
    assert_eq!(app.status(), Some(status));
}

/// Each block shifts the pair by one; a restarted app reports the same sets from its store.
#[tokio::test]
async fn status_reports_both_sets() {
    let fx = Fixture::genesis(2);
    let dir = tempfile::tempdir().unwrap();
    let other = fallback_list(&[2, 3, 4]);
    let mut app = initialized(&fx, dir.path()).await;
    let min = U256::from(MIN_STAKE);
    serve_fallback_keys(app.l1(), fx.params.inbox, &other);
    let inbox = InboxStorage {
        fallback_keys_hash: other.hash(),
        min_total_stake: min,
        ..fx.inbox_with(fx.genesis.genesis_height)
    };
    fx.advance_l1(app.l1(), 65, &inbox);
    let start = SignerStatus::start(&fx.fallback_keys);
    let fallback = SignerStatus::fallback(&other, Unusable::StaleSnapshot, U256::ZERO, min);
    let candidate =
        |height, total: u64, size| SignerStatus::candidate(height, U256::from(total), min, size);
    let signers = |app: &App<MockL1, MockEngine>| app.status().expect("initialized").signers;
    assert_eq!(signers(&app), Signers { next: Some(start), after: start });

    // No snapshot planted: all words are zero.
    let h = next_height(&app);
    step(&mut app, None).await;
    assert_eq!(signers(&app), Signers { next: Some(start), after: fallback });

    let members = [(test_key(11), 5), (test_key(12), 7), (test_key(13), 1), (test_key(14), 2)];
    step(&mut app, Some(snapshot(h + 1, 4_000, &members))).await;
    let expected = Signers { next: Some(fallback), after: candidate(h + 1, 4_000, 4) };
    assert_eq!(signers(&app), expected);

    step(&mut app, Some(snapshot(h + 2, 5_000, &members[..3]))).await;
    let expected =
        Signers { next: Some(candidate(h + 1, 4_000, 4)), after: candidate(h + 2, 5_000, 3) };
    assert_eq!(signers(&app), expected);

    drop(app);
    assert_eq!(signers(&fx.app(dir.path())), expected, "the restarted app reads its store");
}

/// A generation starts without stake totals.
#[tokio::test]
async fn signers_query_round_trips() {
    let fx = Fixture::genesis(2);
    let dir = tempfile::tempdir().unwrap();
    let mut app = node(&fx, dir.path(), U256::from(MIN_STAKE)).await;
    let h = next_height(&app);
    let members = [(test_key(11), 5), (test_key(12), 7), (test_key(13), 1)];
    step(&mut app, Some(snapshot(h, 4_000, &members))).await;
    let resp = query(&mut app, "/signers").await;
    assert_eq!(resp.code, Code::Ok, "{}", resp.log);
    assert_eq!(resp.height.value(), h);
    let signers: Signers = serde_json::from_slice(&resp.value).expect("signers decode");
    assert_eq!(signers, app.status().unwrap().signers);
    let start = signers.next.expect("the start set signs next");
    assert_eq!((start.total_stake, start.min_total_stake), (None, None));
}

/// Both values are shown, so the gap is visible while the fallback keys sign.
#[tokio::test]
async fn status_reports_a_total_below_the_minimum_as_the_fallback_reason() {
    let fx = Fixture::genesis(2);
    let dir = tempfile::tempdir().unwrap();
    let mut app = node(&fx, dir.path(), U256::from(MIN_STAKE)).await;
    let h = next_height(&app);
    step(&mut app, Some(snapshot(h, MIN_STAKE - 1, &[(test_key(11), 5), (test_key(12), 7)]))).await;
    let expected = SignerStatus {
        source: SignerSource::Fallback,
        fallback_reason: Some(FallbackReason::BelowMinTotalStake),
        snapshot_height: None,
        total_stake: Some(U256::from(MIN_STAKE - 1)),
        min_total_stake: Some(U256::from(MIN_STAKE)),
        fallback_keys_hash: Some(fx.fallback_keys.hash()),
        size: 2,
    };
    assert_eq!(app.status().expect("initialized").signers.after, expected);
}

#[tokio::test]
async fn status_query_before_init_chain_is_an_error() {
    let fx = Fixture::genesis(1);
    let dir = tempfile::tempdir().unwrap();
    let mut app = fx.app(dir.path());
    let resp = query(&mut app, "/status").await;
    assert_eq!(resp.code, Code::from(1));
    assert!(resp.value.is_empty());
    assert_eq!(resp.height.value(), 0);
    assert_eq!(app.status(), None);
}

#[tokio::test]
async fn bad_queries_answer_code_one() {
    let fx = Fixture::genesis(1);
    let dir = tempfile::tempdir().unwrap();
    let mut app = initialized(&fx, dir.path()).await;
    for path in
        ["/committee/0", "/committee/1", "/committee/x", "/committee", "/signers/0", "/nope", ""]
    {
        let resp = query(&mut app, path).await;
        assert_eq!(resp.code, Code::from(1), "{path:?}");
        assert!(!resp.log.is_empty(), "{path:?}");
        assert!(resp.value.is_empty(), "{path:?}");
    }
    let resp = query(&mut app, "/nope").await;
    assert!(resp.log.contains("/nope"), "{}", resp.log);
}

#[tokio::test]
async fn check_tx_rejects_every_transaction() {
    let fx = Fixture::genesis(1);
    let dir = tempfile::tempdir().unwrap();
    let mut app = initialized(&fx, dir.path()).await;
    for kind in [CheckTxKind::New, CheckTxKind::Recheck] {
        let req = request::CheckTx { tx: vec![0x02, 0xf8].into(), kind };
        let Response::CheckTx(resp) = app.handle(Request::CheckTx(req)).await.unwrap() else {
            panic!("CheckTx answered another response");
        };
        assert_eq!(resp.code, Code::from(1));
        assert_eq!(resp.log, "transactions go to the execution layer");
    }
}
