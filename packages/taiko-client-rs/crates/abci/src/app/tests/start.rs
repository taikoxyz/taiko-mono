//! The start decision before the ABCI socket opens, and the start it publishes for the Comet
//! launcher.

use alloy_primitives::{B256, U256};

use super::{
    finalize::short_limit,
    landed::{Producer, S},
    recovery_init::{checkpoint, document, request, retained},
    *,
};
use crate::{
    EngineError, PayloadVerdict,
    app::start::{Blocked, GENESIS_FILE, Start, TRUST_ROOT_FILE, header_floor},
    fallback::FALLBACK_KEYS_UPDATED,
    generation::build_genesis,
    l1::{L1Error, layout::inbox},
    rules::chain_id_for,
    store::TrustRoot,
    test_utils::{
        TestState, filler_accounts, inbox_account, init_chain_request, l1_header,
        recovery_fallback_keys, recovery_fixture, test_options,
    },
};

/// The start one attempt decides; panics on a wait or refusal.
pub(super) async fn decided(app: &App<MockL1, MockEngine>) -> Start {
    match app.try_start().await {
        Ok(start) => start,
        Err(blocked) => panic!("the start is blocked: {blocked:?}"),
    }
}

/// The start of a store that `InitChain` started from `genesis`.
fn resumes(genesis: &crate::GenesisDoc) -> Start {
    Start::Resume { genesis: Box::new(genesis.clone()), trust: None }
}

/// The reason one attempt refuses the start; panics otherwise.
pub(super) async fn refused(app: &App<MockL1, MockEngine>) -> String {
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
    assert!(matches!(start, Start::Genesis(_)), "{start:?}");
    let doc = start.genesis();
    assert_eq!(start.trust_root(), None);
    assert_eq!(doc, &fx.doc());
    assert_eq!(doc, &build_genesis(&fx.l1(), &fx.params).await.unwrap());
    assert_eq!(init_chain_request(doc), fx.request);
    init_chain(&mut app, init_chain_request(doc)).await.unwrap();
    assert_eq!(app.store.load_original_genesis().unwrap().as_ref(), Some(doc));
    // The restarted node resumes from the same document.
    assert_eq!(decided(&app).await, resumes(doc));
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
    app.engine().state().historical_state.clear();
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

pub(super) fn finalize_without_inbox(fx: &Fixture, app: &App<MockL1, MockEngine>, number: u64) {
    let state = TestState::new(filler_accounts());
    let proof = state.absent_witness(fx.params.inbox, &inbox::anchor_slots());
    app.l1().insert_block(l1_header(number, Fixture::l1_timestamp(number)), state);
    app.l1().set_finalized(number);
    app.l1().state().proof_override = Some(proof);
}

#[tokio::test]
async fn an_inbox_that_is_not_deployed_yet_waits() {
    let fx = Fixture::genesis(3);
    let (fresh, stored) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
    for app in [at_genesis(&fx, fresh.path()), initialized(&fx, stored.path()).await] {
        finalize_without_inbox(&fx, &app, fx.genesis.l1_0 - 1);
        assert!(waits(&app).await.contains("the Etna start is not written"));
        app.l1().state().proof_override = None;
        app.l1().set_finalized(fx.genesis.l1_0);
        decided(&app).await;
    }
}

#[tokio::test]
async fn a_truncated_absence_proof_is_refused() {
    let fx = Fixture::genesis(3);
    let dir = tempfile::tempdir().unwrap();
    let app = at_genesis(&fx, dir.path());
    finalize_without_inbox(&fx, &app, fx.genesis.l1_0 - 1);
    app.l1().state().proof_override.as_mut().unwrap().account_proof.pop();
    let reason = refused(&app).await;
    assert!(reason.contains("Inbox proof") && !reason.contains("safety halt"), "{reason}");
    assert_eq!(Store::volatile(dir.path().into()).fatal_evidence().unwrap(), None);
}

#[tokio::test]
async fn an_unreachable_engine_api_waits_and_one_without_the_methods_is_refused() {
    let fx = Fixture::genesis(3);
    let dir = tempfile::tempdir().unwrap();
    let app = at_genesis(&fx, dir.path());
    app.engine().state().capabilities = Some(EngineError::Transport("closed".into()));
    assert!(waits(&app).await.contains("closed"));
    app.engine().state().capabilities = Some(EngineError::Setup("no Etna methods".into()));
    assert!(refused(&app).await.contains("no Etna methods"));
}

#[tokio::test]
async fn an_l1_that_lost_the_stored_start_is_refused() {
    let fx = Fixture::genesis(3);
    let dir = tempfile::tempdir().unwrap();
    let app = initialized(&fx, dir.path()).await;
    finalize_without_inbox(&fx, &app, fx.genesis.l1_0);
    assert!(refused(&app).await.contains("check the L1 endpoint and the Inbox address"));
}

/// A store of the current generation resumes; one that a recovery superseded is refused with
/// the operator's steps, and nothing is recorded or moved.
#[tokio::test]
async fn a_store_resumes_its_generation_and_a_superseded_one_is_refused() {
    let fx = Fixture::genesis(3);
    let dir = tempfile::tempdir().unwrap();
    let app = initialized(&fx, dir.path()).await;
    let stored = app.store.load_original_genesis().unwrap().unwrap();
    assert_eq!(decided(&app).await, resumes(&stored));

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
    let (fx, l1, engine, w) = recovery_fixture(1, 6);
    checkpoint(&fx, &l1, &w, 6, retained(&w), 1);
    let dir = tempfile::tempdir().unwrap();
    let mut app = app_with(l1, engine, fx.params.clone(), dir.path(), test_options());
    let start = decided(&app).await;
    assert!(matches!(start, Start::Genesis(_)), "{start:?}");
    let doc = start.genesis();
    assert_eq!(doc, &document(&fx, &w));
    assert_eq!(doc.chain_id, chain_id_for(&fx.params, 1).unwrap());
    assert_eq!(doc.chain_id.len(), 48);
    assert_eq!(doc.initial_height, "7");
    let keys = recovery_fallback_keys();
    let validators: Vec<_> =
        doc.validators.iter().map(|v| (v.pub_key.0, v.power.as_str())).collect();
    assert_eq!(validators, keys.keys().iter().map(|key| (*key, "1")).collect::<Vec<_>>());

    init_chain(&mut app, request(doc)).await.unwrap();
    assert_eq!(app.store.load_original_genesis().unwrap().as_ref(), Some(doc));
    assert_eq!(decided(&app).await, resumes(doc));

    // A node that ran generation 0 keeps its blocks above c; it starts from the same document.
    let (fx, l1, engine, w) = recovery_fixture(1, 6);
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
}

#[tokio::test]
async fn an_el_below_the_start_syncs_to_the_landed_checkpoint() {
    let (fx, l1, engine, w) = recovery_fixture(1, 6);
    checkpoint(&fx, &l1, &w, 6, retained(&w), 1);
    let settled = [w.parent_headers[0].clone(), w.el_header.clone()];
    {
        let mut state = engine.state();
        state.chain = [(0, fx.el_chain[0].clone())].into();
        state.known.clear();
        state.forkchoice_script.extend([
            Err(EngineError::Transport("connection refused".into())),
            Ok(PayloadVerdict::Syncing),
            Ok(PayloadVerdict::Invalid("bad block".into())),
        ]);
    }
    let dir = tempfile::tempdir().unwrap();
    let app = app_with(l1, engine, fx.params.clone(), dir.path(), test_options());
    waits(&app).await;
    assert!(waits(&app).await.contains("syncs to block 6"));
    assert!(refused(&app).await.contains("rejects the settled block 6"));
    let hash = w.el_header.hash_slow();
    let pointed = EngineCall::Forkchoice { head: hash, safe: B256::ZERO, finalized: B256::ZERO };
    assert_eq!(app.engine().calls().iter().filter(|call| **call == pointed).count(), 3);

    app.engine().state().backfill.extend(settled.map(|header| (header.number, header)));
    waits(&app).await;
    assert!(matches!(decided(&app).await, Start::Genesis(_)));
}

#[tokio::test]
async fn a_recovery_start_needs_the_el_blocks_and_state_at_c() {
    let (fx, l1, engine, w) = recovery_fixture(1, 6);
    checkpoint(&fx, &l1, &w, 6, retained(&w), 1);
    let dir = tempfile::tempdir().unwrap();
    let app = app_with(l1, engine, fx.params.clone(), dir.path(), test_options());
    app.engine().state().historical_state.clear();
    assert!(refused(&app).await.contains("lacks the state at its block 6"));
    // Another block at c is the operator's own chain, never evidence against the landing.
    app.engine().state().chain.get_mut(&6).unwrap().gas_used += 1;
    let reason = refused(&app).await;
    assert!(reason.contains("not generation 1's start"), "{reason}");
    assert!(reason.contains("restore or roll the EL back"), "{reason}");
    assert_eq!(Store::volatile(dir.path().into()).fatal_evidence().unwrap(), None);
}

/// A landing record at `height`: parent link, EL hash and Comet hash.
pub(super) type Landing = (u64, u64, B256, B256);

/// Finalizes own-L1 block `number` whose Inbox's latest checkpoint is the first of `landings`,
/// with every landing's slot 257 record.
pub(super) fn plant_landings(fx: &Fixture, l1: &MockL1, number: u64, landings: &[Landing]) {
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

/// The Comet hash of the landing of [`S`].
const S_COMET_HASH: B256 = B256::repeat_byte(0xc1);

/// A producer's chain and a fresh node whose EL holds it up to s = [`S`] with its state, its own
/// L1 finalizing `landings` above the producer's.
async fn landed_node(
    landings: impl FnOnce(B256) -> Vec<Landing>,
) -> (Producer, App<MockL1, MockEngine>, tempfile::TempDir) {
    let fx = short_limit();
    let p = Producer::run(&fx).await;
    let dir = tempfile::tempdir().unwrap();
    let (l1, engine) = p.joiner(&fx);
    let s_hash = engine.state().chain[&S].hash_slow();
    let number = l1.state().finalized + 1;
    plant_landings(&fx, &l1, number, &landings(s_hash));
    (p, app_with(l1, engine, fx.params.clone(), dir.path(), test_options()), dir)
}

/// The latest landing, above s, whose parent link is `parent`.
fn latest(parent: u64) -> Landing {
    (27, parent, B256::repeat_byte(0x27), B256::repeat_byte(0xc7))
}

/// A landing of the EL's block s.
pub(super) fn landed_s(s_hash: B256) -> Landing {
    (S, 4, s_hash, S_COMET_HASH)
}

/// An empty store whose EL head is a landed checkpoint s on the settled chain publishes the
/// generation's original genesis and starts two blocks below s, with the landing of s as the trust
/// root: s may be the latest checkpoint or a parent link away from it.
#[tokio::test]
async fn a_fresh_node_at_a_landed_checkpoint_starts_from_its_landing_record() {
    let chains: [fn(B256) -> Vec<Landing>; 3] = [
        |s| vec![landed_s(s)],
        |s| vec![latest(S), landed_s(s)],
        |s| {
            let between = (20, S, B256::repeat_byte(0x20), B256::repeat_byte(0xc2));
            vec![latest(20), between, landed_s(s)]
        },
    ];
    for landings in chains {
        let (p, app, _dir) = landed_node(landings).await;
        let genesis = p.app.store.load_original_genesis().unwrap().unwrap();
        let app_hash = app.engine().state().chain[&(S - 2)].hash_slow();
        let start = decided(&app).await;
        assert!(matches!(start, Start::Landed { .. }), "{start:?}");
        assert_eq!(start.genesis(), &genesis);
        let trust =
            TrustRoot { height: S - 2, app_hash, trust_height: S, trust_hash: S_COMET_HASH };
        assert_eq!(start.trust_root(), Some(trust));
    }
}

/// The EL blocks a landed start needs reach the next block's BLOCKHASH context (256 blocks)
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

#[tokio::test]
async fn a_landed_start_waits_until_own_finalized_l1_reaches_it() {
    let below = (S - 1, 4, B256::repeat_byte(0x09), B256::repeat_byte(0xc9));
    let (_, app, _dir) = landed_node(|_| vec![below]).await;
    assert!(waits(&app).await.contains("above the latest checkpoint"));
}

/// Asserts the start over `landings` is refused for `expected`, recording nothing.
async fn assert_refused(landings: fn(B256) -> Vec<Landing>, expected: &str) {
    let (_, app, dir) = landed_node(landings).await;
    let reason = refused(&app).await;
    assert!(reason.contains(expected), "{reason}");
    assert_eq!(Store::volatile(dir.path().into()).fatal_evidence().unwrap(), None);
}

/// An EL head that is not the landed s, or lacks the headers below it, is the operator's to fix:
/// refused, never recorded.
#[tokio::test]
async fn a_landed_start_refuses_an_el_off_the_settled_chain() {
    assert_refused(|_| vec![latest(S)], "has no landing record").await;
    // A landing at s of another EL block.
    assert_refused(|_| vec![latest(S), landed_s(B256::repeat_byte(0x10))], "not the landed").await;

    let (_, app, _dir) = landed_node(|s| vec![landed_s(s)]).await;
    app.engine().state().chain.remove(&3);
    let reason = refused(&app).await;
    assert!(reason.contains("lacks block 3"), "{reason}");
    assert!(reason.contains("needs its blocks from 0"), "{reason}");
    let (_, app, _dir) = landed_node(|s| vec![landed_s(s)]).await;
    app.engine().state().historical_state.clear();
    assert!(refused(&app).await.contains(&format!("lacks the state at its block {}", S - 2)));
}

#[tokio::test]
async fn an_el_between_two_landings_syncs_to_the_latest() {
    let (_, app, _dir) = landed_node(|s| vec![latest(5), landed_s(s)]).await;
    assert!(waits(&app).await.contains("syncs to block 27"));
}

/// A new node in generation zero: its EL's head is the Etna start, below a landed checkpoint.
#[tokio::test]
async fn an_el_at_the_start_joins_at_the_landed_checkpoint() {
    let (_, app, _dir) = landed_node(|s| vec![landed_s(s)]).await;
    {
        let mut state = app.engine().state();
        let above = state.chain.split_off(&1);
        state.known.retain(|_, header| header.number == 0);
        state.backfill = above;
    }
    assert!(waits(&app).await.contains(&format!("syncs to block {S}")));
    let start = decided(&app).await;
    assert_eq!(start.trust_root().unwrap().trust_height, S);
}

/// A key list's log query may take longer than another L1 read.
#[tokio::test(start_paused = true)]
async fn the_start_waits_longer_for_a_key_list() {
    let (fx, l1, engine, w) = recovery_fixture(1, 6);
    checkpoint(&fx, &l1, &w, 6, retained(&w), 1);
    let keys = recovery_fallback_keys();
    {
        let mut state = l1.state();
        state.call_fail = Some(L1Error::Rpc("missing trie node".into()));
        state.log_delay = Some(std::time::Duration::from_secs(20));
    }
    let topics = [FALLBACK_KEYS_UPDATED, keys.hash()];
    l1.insert_log(90, fx.params.inbox, topics, keys.abi_encode().into());
    let dir = tempfile::tempdir().unwrap();
    let app = app_with(l1, engine, fx.params.clone(), dir.path(), test_options());
    assert!(matches!(decided(&app).await, Start::Genesis(_)));
}

/// The published directory holds exactly the start's files; a later start replaces it whole.
#[tokio::test]
async fn publication_replaces_the_earlier_start() {
    let fx = Fixture::genesis(3);
    let dir = tempfile::tempdir().unwrap();
    let app = at_genesis(&fx, dir.path());
    let Start::Genesis(start) = decided(&app).await else { panic!("a genesis start") };
    let doc = start.doc.clone();
    let store = Store::volatile(dir.path().into());
    let trust = TrustRoot {
        height: 25,
        app_hash: B256::repeat_byte(0xcd),
        trust_height: 27,
        trust_hash: B256::repeat_byte(0xab),
    };
    let state = fx.expected_state();
    let landed = Start::Landed {
        start: start.clone(),
        trust,
        anchor: Box::new(state.anchor),
        parent: Box::new(state.parent),
    };
    landed.publish(&store).unwrap();
    let published = store.start_dir();
    assert_eq!(
        std::fs::read_to_string(published.join(GENESIS_FILE)).unwrap(),
        format!("{}\n", doc.to_json_pretty())
    );
    let root: serde_json::Value =
        serde_json::from_slice(&std::fs::read(published.join(TRUST_ROOT_FILE)).unwrap()).unwrap();
    let expected = serde_json::json!({
        "height": 25, "app_hash": "CD".repeat(32), "trust_height": 27, "trust_hash": "AB".repeat(32),
    });
    assert_eq!(root, expected);

    Start::Genesis(start).publish(&store).unwrap();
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
