//! The start decision before the ABCI socket opens, and the start it publishes for the Comet
//! launcher.

use alloy_primitives::{B256, U256};

use super::{
    finalize::short_limit,
    recovery_init::{checkpoint, checkpoint_at, document, request, retained},
    snapshot::{Producer, S, apply, offer},
    *,
};
use crate::{
    app::start::{Blocked, GENESIS_FILE, Start, TRUST_ROOT_FILE, TrustRoot, header_floor},
    genesis::{GenesisDoc, build_genesis, verify_original_genesis},
    l1::layout::inbox,
    rules::chain_id_for,
    store::SNAPSHOT_TRUST_DEPTH,
    test_utils::{
        TestState, filler_accounts, inbox_account, init_chain_request, l1_header,
        recovery_fallback_keys, recovery_fixture, test_options,
    },
};

/// The start one attempt decides; panics on a wait or refusal.
async fn decided(app: &App<MockL1, MockEngine>) -> Start {
    match app.try_start().await {
        Ok(start) => start,
        Err(blocked) => panic!("the start is blocked: {blocked:?}"),
    }
}

/// The reason one attempt refuses the start; panics otherwise.
async fn refused(app: &App<MockL1, MockEngine>) -> String {
    match app.try_start().await {
        Err(Blocked::Refuse(reason)) => reason,
        other => panic!("expected a refusal, got {other:?}"),
    }
}

/// The reason one attempt waits; panics otherwise.
async fn waits(app: &App<MockL1, MockEngine>) -> String {
    match app.try_start().await {
        Err(Blocked::Wait(reason)) => reason,
        other => panic!("expected a wait, got {other:?}"),
    }
}

/// A fresh gen-0 node whose EL head is the Etna start with its state.
fn at_genesis(fx: &Fixture, dir: &Path) -> App<MockL1, MockEngine> {
    let app = fx.app(dir);
    let start = fx.el_chain.last().unwrap().hash_slow();
    app.engine().state().historical_state.insert(start);
    app
}

/// An empty store whose EL head is the Etna start publishes the document `InitChain` verifies
/// and stores, with no trust root.
#[tokio::test]
async fn a_fresh_node_at_the_etna_start_starts_from_genesis() {
    let fx = Fixture::genesis(3);
    let dir = tempfile::tempdir().unwrap();
    let mut app = at_genesis(&fx, dir.path());
    let start = decided(&app).await;
    let Start::Genesis(doc) = &start else { panic!("{start:?}") };
    assert_eq!(start.trust_root(), None);
    assert_eq!(doc, &build_genesis(&fx.l1(), &fx.params).await.unwrap());
    assert_eq!(init_chain_request(doc), fx.request);
    init_chain(&mut app, init_chain_request(doc)).await.unwrap();
    assert_eq!(app.store.load_original_genesis().unwrap().as_ref(), Some(doc));
    // The restarted node resumes from the same document.
    assert_eq!(decided(&app).await, Start::Resume(doc.clone()));
}

/// Unzen preconf blocks the switch dropped stay on the EL above the Etna start: the node starts
/// from genesis below them.
#[tokio::test]
async fn a_fresh_node_with_dropped_unzen_blocks_starts_from_genesis() {
    let fx = Fixture::genesis(3);
    let dir = tempfile::tempdir().unwrap();
    let mut app = at_genesis(&fx, dir.path());
    let start = decided(&app).await;
    let dropped = alloy_consensus::Header {
        number: 1,
        parent_hash: fx.el_chain.last().unwrap().hash_slow(),
        // The Unzen layout: the base-fee share and the uint48 proposal ID.
        extra_data: vec![75, 0, 0, 0, 0, 0, 9].into(),
        ..Default::default()
    };
    app.engine().state().chain.insert(1, dropped);
    assert_eq!(decided(&app).await, start);
    init_chain(&mut app, init_chain_request(start.genesis())).await.unwrap();
}

#[tokio::test]
async fn a_fresh_node_away_from_the_etna_start_is_refused() {
    let fx = short_limit();
    let dir = tempfile::tempdir().unwrap();
    // Another block at the start.
    let app = at_genesis(&fx, dir.path());
    app.engine().state().chain.get_mut(&0).unwrap().gas_limit += 1;
    let reason = refused(&app).await;
    assert!(reason.contains("not generation 0's start"), "{reason}");
    assert!(reason.contains("restore or roll the EL back"), "{reason}");
    // The start without its state.
    let app = fx.app(dir.path());
    assert!(refused(&app).await.contains("lacks the state at its block 0"));
    // No EL head at all.
    let app = fx.app(dir.path());
    app.engine().state().chain.clear();
    assert!(refused(&app).await.contains("install the EL first"));
    assert_eq!(Store::volatile(dir.path().into()).fatal_evidence().unwrap(), None);
}

#[tokio::test]
async fn an_unwritten_etna_start_waits() {
    let fx = Fixture::genesis(3);
    let dir = tempfile::tempdir().unwrap();
    let app = at_genesis(&fx, dir.path());
    let mut inbox = fx.inbox_at_checkpoint(0, B256::ZERO);
    inbox.genesis = None;
    fx.advance_l1(app.l1(), fx.genesis.l1_0 + 1, &inbox);
    assert!(waits(&app).await.contains("the Etna start is not written"));
}

/// A store of the current generation resumes; one that a recovery superseded is refused with
/// the operator's steps, and nothing is recorded or moved.
#[tokio::test]
async fn a_store_resumes_its_generation_and_a_superseded_one_is_refused() {
    let fx = Fixture::genesis(3);
    let dir = tempfile::tempdir().unwrap();
    let app = initialized(&fx, dir.path()).await;
    let stored = app.store.load_original_genesis().unwrap().unwrap();
    assert_eq!(decided(&app).await, Start::Resume(stored));

    let mut inbox = fx.inbox_with(fx.genesis.genesis_height);
    inbox.recovery_generation = 1;
    fx.advance_l1(app.l1(), fx.genesis.l1_0 + 1, &inbox);
    let state = Store::volatile(dir.path().into()).load().unwrap();
    let reason = refused(&app).await;
    assert!(reason.contains("holds generation 0, which generation 1 superseded"), "{reason}");
    assert!(reason.contains("move the app data directory and CometBFT's data directory aside"));
    let store = Store::volatile(dir.path().into());
    assert_eq!(store.fatal_evidence().unwrap(), None);
    assert_eq!(store.load().unwrap(), state);
}

/// A fresh node at a recovery start c publishes the fixed recovery genesis: the next chain id,
/// initial height c + 1 and the generation's key list at power 1, as `InitChain` verifies it.
#[tokio::test]
async fn a_fresh_node_at_the_recovery_start_starts_from_the_recovery_genesis() {
    let (fx, l1, engine, w) = recovery_fixture(1, 6, 1);
    checkpoint(&fx, &l1, &w, 6, retained(&w), 1);
    let dir = tempfile::tempdir().unwrap();
    let mut app = app_with(l1, engine, fx.params.clone(), dir.path(), test_options());
    let start = decided(&app).await;
    let Start::Genesis(doc) = &start else { panic!("{start:?}") };
    assert_eq!(doc, &document(&fx, &w));
    assert_eq!(doc.chain_id, chain_id_for(&fx.params, 1).unwrap());
    assert_eq!(doc.chain_id.len(), 48);
    assert_eq!(doc.initial_height, "7");
    let keys = recovery_fallback_keys();
    let validators: Vec<_> =
        doc.validators.iter().map(|v| (v.pub_key.0, v.power.as_str())).collect();
    assert_eq!(validators, keys.keys().iter().map(|key| (*key, "1")).collect::<Vec<_>>());
    assert_eq!(verify_original_genesis(doc, &fx.params).unwrap().start_height(), 6);

    init_chain(&mut app, request(doc)).await.unwrap();
    assert_eq!(app.store.load_original_genesis().unwrap().as_ref(), Some(doc));
    assert_eq!(decided(&app).await, Start::Resume(doc.clone()));

    // A node that ran generation 0 keeps its blocks above c; it starts from the same document.
    let (fx, l1, engine, w) = recovery_fixture(1, 6, 1);
    checkpoint(&fx, &l1, &w, 6, retained(&w), 1);
    let old = alloy_consensus::Header {
        number: 7,
        parent_hash: w.el_header.hash_slow(),
        extra_data: crate::test_utils::extra_data(0, 64),
        ..Default::default()
    };
    engine.state().chain.insert(7, old);
    let dir = tempfile::tempdir().unwrap();
    let app = app_with(l1, engine, fx.params.clone(), dir.path(), test_options());
    assert_eq!(decided(&app).await, start);

    // A node that starts after a later checkpoint publishes the same fixed document.
    let (fx, l1, engine, w) = recovery_fixture(1, 6, 1);
    let later = [B256::repeat_byte(0x12), B256::repeat_byte(0xc2)];
    checkpoint_at(&fx, &l1, &w, 130, 12, later, 1);
    let dir = tempfile::tempdir().unwrap();
    let app = app_with(l1, engine, fx.params.clone(), dir.path(), test_options());
    assert_eq!(decided(&app).await, start);
}

#[tokio::test]
async fn a_recovery_start_needs_the_el_blocks_and_state_at_c() {
    let (fx, l1, engine, w) = recovery_fixture(1, 6, 1);
    checkpoint(&fx, &l1, &w, 6, retained(&w), 1);
    let dir = tempfile::tempdir().unwrap();
    let app = app_with(l1, engine, fx.params.clone(), dir.path(), test_options());
    let parent = app.engine().state().chain.remove(&5).unwrap();
    let reason = refused(&app).await;
    assert!(reason.contains("lacks block 5"), "{reason}");
    assert!(reason.contains("header manifest that starts at or below 5"), "{reason}");
    app.engine().state().chain.insert(5, parent);
    app.engine().state().historical_state.clear();
    assert!(refused(&app).await.contains("lacks the state at its block 6"));
    // Another block at c is the operator's own chain, never evidence against the landing.
    app.engine().state().chain.get_mut(&6).unwrap().gas_used += 1;
    let reason = refused(&app).await;
    assert!(reason.contains("does not hold the settled block"), "{reason}");
    assert!(reason.contains("restore or roll the EL back"), "{reason}");
    assert_eq!(Store::volatile(dir.path().into()).fatal_evidence().unwrap(), None);
}

/// A landing record at `height`: parent link, EL hash and Comet hash.
type Landing = (u64, u64, B256, B256);

/// Finalizes own-L1 block `number` whose Inbox's latest checkpoint is the first of `landings`,
/// with every landing's slot 257 record.
fn plant_landings(fx: &Fixture, l1: &MockL1, number: u64, landings: &[Landing]) {
    let &(latest, _, hash, comet) = landings.first().expect("a latest landing");
    let mut storage = fx.inbox_at_checkpoint(latest, hash);
    storage.last_checkpoint_comet_hash = comet;
    let mut inbox = inbox_account(fx.params.inbox, &storage);
    for &(height, parent, el_hash, comet_hash) in landings {
        let words = [U256::from(parent), el_hash.into(), comet_hash.into()];
        inbox.4.extend(inbox::landing_record_slots(height).into_iter().zip(words));
    }
    let mut accounts = filler_accounts();
    accounts.push(inbox);
    l1.insert_block(l1_header(number, Fixture::l1_timestamp(number)), TestState::new(accounts));
    l1.set_finalized(number);
}

/// The trust root's height and Comet hash in the state-sync tests.
const L: u64 = S + SNAPSHOT_TRUST_DEPTH;
const TRUST_HASH: B256 = B256::repeat_byte(0xc7);

/// A producer's chain and a fresh node whose EL holds it up to s = [`S`] with its state, its own
/// L1 finalizing `landings` above the producer's.
async fn state_sync_node(
    landings: impl FnOnce(B256) -> Vec<Landing>,
) -> (Producer, App<MockL1, MockEngine>, tempfile::TempDir) {
    let fx = short_limit();
    let p = Producer::run(&fx).await;
    let dir = tempfile::tempdir().unwrap();
    let app = p.joiner(&fx, dir.path(), S);
    let s_hash = app.engine().state().chain[&S].hash_slow();
    let number = app.l1().state().finalized + 1;
    plant_landings(&fx, app.l1(), number, &landings(s_hash));
    (p, app, dir)
}

/// The landed checkpoint L at least 17 above s, whose parent link is `parent`.
fn trust_root(parent: u64) -> Landing {
    (L, parent, B256::repeat_byte(0x27), TRUST_HASH)
}

/// A landing of the EL's block s.
fn landed_s(s_hash: B256) -> Landing {
    (S, 4, s_hash, B256::repeat_byte(0xc1))
}

/// An empty store whose EL head is a landed checkpoint s on the settled chain publishes the
/// generation's original genesis (the one the snapshot chunk carries) and the newest landing at
/// least 17 above s as the trust root.
#[tokio::test]
async fn a_fresh_node_at_a_landed_checkpoint_state_syncs_from_the_trust_root() {
    let (p, app, _dir) = state_sync_node(|s| vec![trust_root(S), landed_s(s)]).await;
    let start = decided(&app).await;
    let genesis = p.app.store.load_original_genesis().unwrap().unwrap();
    let trust = TrustRoot { height: L, hash: TRUST_HASH };
    assert_eq!(start, Start::StateSync { genesis: genesis.clone(), height: S, trust });
    let chunk: serde_json::Value = serde_json::from_slice(&p.chunk).unwrap();
    let carried: GenesisDoc = serde_json::from_value(chunk["genesis"].clone()).unwrap();
    assert_eq!(start.genesis(), &carried);

    // Through an intermediate landing too.
    let (_, app, _dir) = state_sync_node(|s| {
        vec![trust_root(20), (20, S, B256::repeat_byte(0x20), B256::repeat_byte(0xc2)), landed_s(s)]
    })
    .await;
    assert_eq!(decided(&app).await.trust_root(), Some(trust));
}

/// The EL blocks a state-sync start needs reach the next block's BLOCKHASH context (256 blocks)
/// and the unsettled-depth fence max(start, s − U + 1).
#[test]
fn header_floor_covers_blockhash_and_the_inherited_fence() {
    assert_eq!(header_floor(0, 900, 300), 601); // the next block must prove q >= s − U + 1
    assert_eq!(header_floor(0, 70_000, 65_536), 4_465);
    assert_eq!(header_floor(0, 1000, 100), 745); // s − 255 (BLOCKHASH) dominates
    assert_eq!(header_floor(600, 900, 3600), 600); // the start bound
    assert_eq!(header_floor(700, 900, 300), 645); // the BLOCKHASH context may precede the start
    assert_eq!(header_floor(0, 6, 3600), 0);
}

/// A state sync interrupted after the app stored the snapshot and before CometBFT stored its own
/// runs again: the start is checked and the trust root derived as for an empty store. Once
/// CometBFT finalized past s, the EL moved off it and the store resumes.
#[tokio::test]
async fn an_interrupted_state_sync_derives_the_trust_root_again() {
    let fx = short_limit();
    let p = Producer::run(&fx).await;
    let dir = tempfile::tempdir().unwrap();
    let mut app = p.joiner(&fx, dir.path(), S);
    offer(&mut app, &p.snapshot, &p.app_hash(S)).await.unwrap();
    apply(&mut app, &p.chunk).await.unwrap();
    drop(app);

    let app = p.joiner(&fx, dir.path(), S);
    assert_eq!(app.state().map(|state| state.last_height), Some(S));
    let s_hash = app.engine().state().chain[&S].hash_slow();
    let number = app.l1().state().finalized + 1;
    plant_landings(&fx, app.l1(), number, &[trust_root(S), landed_s(s_hash)]);
    let genesis = p.app.store.load_original_genesis().unwrap().unwrap();
    let trust = TrustRoot { height: L, hash: TRUST_HASH };
    assert_eq!(
        decided(&app).await,
        Start::StateSync { genesis: genesis.clone(), height: S, trust }
    );
    let next = p.app.engine().state().chain[&(S + 1)].clone();
    app.engine().state().chain.insert(S + 1, next);
    assert_eq!(decided(&app).await, Start::Resume(genesis));
}

#[tokio::test]
async fn a_state_sync_start_waits_for_own_finalized_landings() {
    // No landing yet at or above s.
    let (_, app, _dir) =
        state_sync_node(|_| vec![(S - 1, 4, B256::repeat_byte(0x09), B256::repeat_byte(0xc9))])
            .await;
    assert!(waits(&app).await.contains("above the latest checkpoint"));
    // s is landed, but no landing stands 17 above it.
    let (_, app, _dir) =
        state_sync_node(|s| vec![(L - 1, S, B256::repeat_byte(0x26), TRUST_HASH), landed_s(s)])
            .await;
    let reason = waits(&app).await;
    assert!(
        reason.contains(&format!("at least {SNAPSHOT_TRUST_DEPTH} above the EL head {S}")),
        "{reason}"
    );
}

/// Asserts the state-sync start over `landings` is refused for `expected`, recording nothing.
async fn assert_refused(landings: fn(B256) -> Vec<Landing>, expected: &str) {
    let (_, app, dir) = state_sync_node(landings).await;
    let reason = refused(&app).await;
    assert!(reason.contains(expected), "{reason}");
    assert_eq!(Store::volatile(dir.path().into()).fatal_evidence().unwrap(), None);
}

/// An EL head that is not the landed s, or lacks the headers below it, is the operator's to fix:
/// refused, never recorded.
#[tokio::test]
async fn a_state_sync_start_refuses_an_el_off_the_settled_chain() {
    // No landing at s.
    assert_refused(|_| vec![trust_root(S)], "is not a checkpoint landed").await;
    // A landing at s that the settled chain skips.
    assert_refused(|s| vec![trust_root(5), landed_s(s)], "is not a checkpoint landed").await;
    // A landing at s of another EL block.
    assert_refused(|_| vec![trust_root(S), landed_s(B256::repeat_byte(0x10))], "not the landed")
        .await;

    let (_, app, _dir) = state_sync_node(|s| vec![trust_root(S), landed_s(s)]).await;
    app.engine().state().chain.remove(&3);
    let reason = refused(&app).await;
    assert!(reason.contains("lacks block 3"), "{reason}");
    assert!(reason.contains("header manifest that starts at or below 0"), "{reason}");
    let (_, app, _dir) = state_sync_node(|s| vec![trust_root(S), landed_s(s)]).await;
    app.engine().state().historical_state.clear();
    assert!(refused(&app).await.contains(&format!("lacks the state at its block {S}")));
}

/// The published directory holds exactly the start's files; a later start replaces it whole.
#[tokio::test]
async fn publication_replaces_the_earlier_start() {
    let fx = Fixture::genesis(3);
    let doc = build_genesis(&fx.l1(), &fx.params).await.unwrap();
    let dir = tempfile::tempdir().unwrap();
    let store = Store::volatile(dir.path().into());
    let trust = TrustRoot { height: 27, hash: B256::repeat_byte(0xab) };
    Start::StateSync { genesis: doc.clone(), height: 10, trust }.publish(&store).unwrap();
    let published = store.start_dir();
    assert_eq!(
        std::fs::read_to_string(published.join(GENESIS_FILE)).unwrap(),
        format!("{}\n", doc.to_json_pretty())
    );
    let root: serde_json::Value =
        serde_json::from_slice(&std::fs::read(published.join(TRUST_ROOT_FILE)).unwrap()).unwrap();
    assert_eq!(root, serde_json::json!({"trust_height": 27, "trust_hash": "AB".repeat(32)}));

    Start::Genesis(doc.clone()).publish(&store).unwrap();
    let mut names: Vec<_> = std::fs::read_dir(&published)
        .unwrap()
        .map(|entry| entry.unwrap().file_name().into_string().unwrap())
        .collect();
    names.sort();
    assert_eq!(names, [GENESIS_FILE]);
    let mut siblings: Vec<_> = std::fs::read_dir(dir.path())
        .unwrap()
        .map(|entry| entry.unwrap().file_name().into_string().unwrap())
        .collect();
    siblings.sort();
    assert_eq!(siblings, ["comet"], "no staging directory is left behind");

    store.withdraw_start().unwrap();
    assert!(!published.exists());
    store.withdraw_start().unwrap();
}
