//! A node that starts at a landed checkpoint s with an empty store (DATA-5.4): the state it
//! installs, and the blocks it then runs.

use std::collections::BTreeMap;

use alloy_consensus::Header;
use alloy_primitives::B256;

use super::{
    finalize::{multi_height_run_of, short_limit},
    proposal::{MAX_TX_BYTES, commit, finalize, finalize_req, judge, propose},
    recovery_init::document,
    start::{decided, landed_s, plant_landings, refused},
    *,
};
use crate::{
    app::start::{GENESIS_FILE, Start, StartError, TRUST_ROOT_FILE, header_floor},
    genesis::AppStateJson,
    l1::L1Error,
    recovery::RecoveryWitness,
    server::AbciHandler,
    store::ExecutionFloor,
    test_utils::{
        TestState, extended_commit_info, filler_accounts, inbox_account, init_chain_request,
        l1_header, recovery_fixture, test_options,
    },
};

/// The landed checkpoint the joining node starts at.
pub(super) const S: u64 = 10;

/// A node that decided the heights through S + 5, and its decided blocks.
pub(super) struct Producer {
    pub(super) app: App<MockL1, MockEngine>,
    decided: Vec<(request::FinalizeBlock, response::FinalizeBlock)>,
    _dir: tempfile::TempDir,
}

impl Producer {
    pub(super) async fn run(fx: &Fixture) -> Self {
        let dir = tempfile::tempdir().unwrap();
        let (app, decided) = multi_height_run_of(fx, dir.path(), S + 5).await;
        Self { app, decided, _dir: dir }
    }

    /// The own L1 and EL of a fresh node: the producer's L1 without a landing of [`S`], and its
    /// chain through [`S`] with the state there.
    pub(super) fn joiner(&self, fx: &Fixture) -> (MockL1, MockEngine) {
        let l1 = fx.l1();
        copy_l1(self.app.l1(), &l1);
        (l1, engine_at(&self.app.engine().state().chain, 0, S))
    }

    /// [`Self::joiner`] with [`S`] landed on its own L1.
    fn landed(&self, fx: &Fixture) -> (MockL1, MockEngine) {
        let (l1, engine) = self.joiner(fx);
        let s_hash = engine.state().chain[&S].hash_slow();
        let number = l1.state().finalized + 1;
        plant_landings(fx, &l1, number, &[landed_s(s_hash)]);
        (l1, engine)
    }

    /// The producer's decided block s + 1 and its response.
    fn first_block(&self) -> &(request::FinalizeBlock, response::FinalizeBlock) {
        let first = &self.decided[usize::try_from(S).unwrap()];
        assert_eq!(first.0.height.value(), S + 1);
        assert!(!first.0.decided_last_commit.votes.is_empty(), "the LastCommit names the set");
        first
    }
}

/// Gives `to` the L1 blocks, states and finalized number `from` holds.
fn copy_l1(from: &MockL1, to: &MockL1) {
    let from = from.state();
    let mut to = to.state();
    to.headers.extend(from.headers.clone());
    to.states.extend(from.states.clone());
    to.finalized = from.finalized;
}

/// An EL holding the blocks `from` through `head` of `chain`, with the state at `head`.
fn engine_at(chain: &BTreeMap<u64, Header>, from: u64, head: u64) -> MockEngine {
    let blocks: Vec<Header> = chain.range(from..=head).map(|(_, h)| h.clone()).collect();
    let engine = MockEngine::with_chain(blocks);
    engine.state().historical_state.insert(chain[&head].hash_slow());
    engine
}

/// Opens a node over the store in `dir`.
async fn open(
    fx: &Fixture,
    (l1, engine): (MockL1, MockEngine),
    dir: &Path,
) -> Result<App<MockL1, MockEngine>, StartError> {
    let store = Store::volatile(dir.to_path_buf());
    App::open(l1, engine, fx.params.clone(), store, test_options(), None).await
}

/// The published files of the start in `dir`: the genesis document and the trust root, if any.
fn published(dir: &Path) -> (String, Option<serde_json::Value>) {
    let start = Store::volatile(dir.to_path_buf()).start_dir();
    let root = std::fs::read(start.join(TRUST_ROOT_FILE)).ok();
    (
        std::fs::read_to_string(start.join(GENESIS_FILE)).unwrap(),
        root.map(|bytes| serde_json::from_slice(&bytes).unwrap()),
    )
}

/// A joining node installs the state a node that executed every block holds: the same app hash
/// after s, the same responses from s + 1 on, where the set that signs s comes from the decided
/// LastCommit, and the same state at the head. Until s + 1 commits, a restart publishes the trust
/// root again and leaves the state alone.
#[tokio::test]
async fn a_landed_start_installs_the_executed_state() {
    let fx = short_limit();
    let p = Producer::run(&fx).await;
    let dir = tempfile::tempdir().unwrap();
    let mut app = open(&fx, p.landed(&fx), dir.path()).await.unwrap();

    let s_hash = app.engine().state().chain[&S].hash_slow();
    let genesis = p.app.store.load_original_genesis().unwrap().unwrap();
    let root = serde_json::json!({
        "trust_height": S,
        "trust_hash": "C1".repeat(32),
        "app_hash": alloy_primitives::hex::encode_upper(s_hash),
    });
    let files = (format!("{}\n", genesis.to_json_pretty()), Some(root));
    assert_eq!(published(dir.path()), files);
    let answered = info(&mut app).await.unwrap();
    assert_eq!(answered.last_block_height.value(), S);
    assert_eq!(answered.last_block_app_hash.as_bytes(), s_hash.as_slice());
    let state = app.state().unwrap().clone();
    assert_eq!(state.execution_floor, Some(ExecutionFloor { number: S, hash: s_hash }));
    assert_eq!(state.signers.next, None, "the app does not know the set that signs s + 1");
    // The latest checkpoint on the own L1 is s, and the node trusts it before it runs a block.
    app.retry_checkpoint().await.unwrap();
    assert!(app.trust.snapshot().is_ready(), "{:?}", app.trust.snapshot());

    let parts = (p.landed(&fx).0, app.engine().reopen());
    drop(app);
    let mut app = open(&fx, parts, dir.path()).await.unwrap();
    assert_eq!(app.state(), Some(&state));
    assert_eq!(published(dir.path()), files);
    info(&mut app).await.unwrap();
    for (req, resp) in &p.decided[usize::try_from(S).unwrap()..] {
        let height = req.height.value();
        assert_eq!(&finalize(&mut app, req.clone()).await.expect("finalizes"), resp, "{height}");
        commit(&mut app).await.expect("commits");
    }
    let mut expected = p.app.state().unwrap().clone();
    expected.execution_floor = app.state().unwrap().execution_floor;
    assert_eq!(app.state(), Some(&expected));

    let parts = (p.landed(&fx).0, app.engine().reopen());
    drop(app);
    open(&fx, parts, dir.path()).await.unwrap();
    assert_eq!(published(dir.path()), (files.0, None), "it resumes from its own data");
}

/// A validator that enters consensus right after a landed start proposes and accepts block s + 1
/// as the producer did: `PrepareProposal` and `ProcessProposal` take the set that signs s from the
/// LastCommit, as `FinalizeBlock` does.
#[tokio::test]
async fn a_landed_start_proposes_and_accepts_the_first_block() {
    let fx = short_limit();
    let p = Producer::run(&fx).await;
    let (decided, _) = p.first_block().clone();
    let dir = tempfile::tempdir().unwrap();
    let mut app = open(&fx, p.landed(&fx), dir.path()).await.unwrap();
    info(&mut app).await.unwrap();
    // The own L1 as the producer saw it when it proposed s + 1.
    app.l1().set_finalized(fx.genesis.l1_0 + S);
    let req = request::PrepareProposal {
        max_tx_bytes: MAX_TX_BYTES,
        txs: vec![],
        local_last_commit: Some(extended_commit_info(&decided.decided_last_commit)),
        misbehavior: vec![],
        height: decided.height,
        time: decided.time,
        next_validators_hash: decided.next_validators_hash,
        proposer_address: decided.proposer_address,
    };
    match app.handle(Request::PrepareProposal(req)).await {
        Ok(Response::PrepareProposal(r)) => assert_eq!(r.txs, decided.txs),
        other => panic!("PrepareProposal answered {other:?}"),
    }
    let req = request::ProcessProposal {
        txs: decided.txs,
        proposed_last_commit: Some(decided.decided_last_commit),
        misbehavior: vec![],
        hash: decided.hash,
        height: decided.height,
        time: decided.time,
        next_validators_hash: decided.next_validators_hash,
        proposer_address: decided.proposer_address,
    };
    match app.handle(Request::ProcessProposal(req)).await {
        Ok(Response::ProcessProposal(r)) => assert_eq!(r, response::ProcessProposal::Accept),
        other => panic!("ProcessProposal answered {other:?}"),
    }
}

/// An unavailable own L1 leaves the install waiting.
#[tokio::test(start_paused = true)]
async fn a_landed_install_waits_for_an_unavailable_l1() {
    let fx = short_limit();
    let p = Producer::run(&fx).await;
    let dir = tempfile::tempdir().unwrap();
    let (l1, engine) = p.landed(&fx);
    let mut app = app_with(l1, engine, fx.params.clone(), dir.path(), test_options());
    let Start::Landed { genesis, trust } = decided(&app).await else { panic!("no landed start") };
    let down = || Err(L1Error::Rpc("connection refused".into()));
    app.l1().state().finalized_script.extend([down(), down(), down()]);
    app.install_landed(&genesis, trust).await.unwrap();
    assert!(app.l1().state().finalized_script.is_empty());
    assert_eq!(app.state().unwrap().last_height, S);
}

/// A generation-1 producer that recovered at c = 6 and its decided blocks from c + 1 on.
struct RecoveryProducer {
    fx: Fixture,
    w: RecoveryWitness,
    app: App<MockL1, MockEngine>,
    decided: Vec<(request::FinalizeBlock, response::FinalizeBlock)>,
    _dir: tempfile::TempDir,
}

impl RecoveryProducer {
    /// Decides heights c + 1 through `last`, each anchor landing the height below its block.
    async fn run(last: u64) -> Self {
        let (fx, l1, engine, w) = recovery_fixture(1, 6, 1);
        let dir = tempfile::tempdir().unwrap();
        let mut app = app_with(l1, engine, fx.params.clone(), dir.path(), test_options());
        init_chain(&mut app, init_chain_request(&document(&fx, &w))).await.unwrap();
        let mut decided = vec![];
        for l1_block in 111.. {
            let state = app.state().unwrap();
            if state.last_height == last {
                break;
            }
            let checkpoint = (state.last_height, state.parent.hash);
            plant_recovery_l1(&fx, &w, app.l1(), l1_block, checkpoint, &[]);
            let env = propose(&mut app).await;
            let (resp, req) = judge(&mut app, &env).await;
            assert_eq!(resp, response::ProcessProposal::Accept, "{:?}", app.halt);
            let req = finalize_req(&req);
            let out = finalize(&mut app, req.clone()).await.expect("finalizes");
            commit(&mut app).await.expect("commits");
            decided.push((req, out));
        }
        Self { fx, w, app, decided, _dir: dir }
    }

    /// The own L1 and EL of a fresh node: the producer's L1 with a landing of `s` below its latest
    /// one, and the producer's blocks `from` through `s`, with the state at s.
    fn joiner(&self, from: u64, s: u64) -> (MockL1, MockEngine) {
        let (_, l1, _, _) = recovery_fixture(1, 6, 1);
        copy_l1(self.app.l1(), &l1);
        let chain = self.app.engine().state().chain.clone();
        let latest = s + 2;
        let landed = |height: u64, parent: u64| (height, parent, chain[&height].hash_slow());
        let number = l1.state().finalized + 1;
        let head = (latest, chain[&latest].hash_slow());
        plant_recovery_l1(
            &self.fx,
            &self.w,
            &l1,
            number,
            head,
            &[landed(latest, s), landed(s, s - 1)],
        );
        (l1, engine_at(&chain, from, s))
    }

    /// Finalizes and commits the producer's blocks above `s` on `app`, expecting its responses,
    /// and checks that `app` then holds the producer's state.
    async fn replay_above(&self, app: &mut App<MockL1, MockEngine>, s: u64) {
        for (req, resp) in &self.decided[usize::try_from(s - 6).unwrap()..] {
            assert_eq!(&finalize(app, req.clone()).await.expect("finalizes"), resp);
            commit(app).await.expect("commits");
        }
        let (joined, executed) = (app.state().unwrap(), self.app.state().unwrap());
        let mut expected = executed.clone();
        expected.execution_floor = joined.execution_floor;
        assert_eq!(joined, &expected);
    }
}

/// The Comet hash of every landing [`plant_recovery_l1`] writes.
const RECOVERY_COMET_HASH: B256 = B256::repeat_byte(0xc7);

/// Finalizes own-L1 block `number` of generation 1 whose Inbox keeps the generation record and
/// c's landing beside the latest checkpoint `(height, hash)`, with the extra slot 257 records
/// `landings` of `(height, parent, el_hash)`.
fn plant_recovery_l1(
    fx: &Fixture,
    w: &RecoveryWitness,
    l1: &MockL1,
    number: u64,
    (height, hash): (u64, B256),
    landings: &[(u64, u64, B256)],
) {
    use crate::l1::layout::inbox;
    use alloy_primitives::U256;
    let mut inbox = fx.inbox_at_checkpoint(height, hash);
    inbox.recovery_generation = 1;
    inbox.last_checkpoint_comet_hash = RECOVERY_COMET_HASH;
    let (address, nonce, balance, code_hash, slots) = inbox_account(fx.params.inbox, &inbox);
    let mut words: std::collections::BTreeMap<B256, U256> =
        w.finalized_inbox.storage.iter().map(|p| (p.slot, p.value)).collect();
    words.extend(slots);
    for &(height, parent, el_hash) in landings {
        let packed = U256::from(parent) | (U256::from(1) << 48);
        let record = [packed, el_hash.into(), RECOVERY_COMET_HASH.into()];
        words.extend(inbox::landing_record_slots(height).into_iter().zip(record));
    }
    let mut accounts = filler_accounts();
    accounts.push((address, nonce, balance, code_hash, words.into_iter().collect()));
    l1.insert_block(l1_header(number, Fixture::l1_timestamp(number)), TestState::new(accounts));
    l1.set_finalized(number);
}

/// More than 255 blocks above c, past the unsettled limit, the EL a joiner installs holds neither
/// c − 1 nor c. Its start takes the generation's genesis document, which embeds both, from a copy
/// the operator placed in the store, checked against own finalized L1, and it then finalizes the
/// later blocks as the producer did.
#[tokio::test]
async fn a_recovery_generation_joins_without_the_el_blocks_at_c() {
    let s = 262;
    let p = RecoveryProducer::run(s + 3).await;
    let floor = header_floor(6, s, p.fx.params.unsettled_limit);
    assert_eq!(floor, 7, "the header floor is above c");
    let genesis = p.app.store.load_original_genesis().unwrap().unwrap();

    let dir = tempfile::tempdir().unwrap();
    let (l1, engine) = p.joiner(floor, s);
    let app = app_with(l1, engine, p.fx.params.clone(), dir.path(), test_options());
    let reason = refused(&app).await;
    assert!(reason.contains("lacks block 5"), "{reason}");
    assert!(reason.contains(&app.store.original_genesis_path().display().to_string()), "{reason}");

    let mut forged = genesis.clone();
    let mut w = p.w.clone();
    w.el_header.gas_used += 1;
    w.finalized_header = w.recovery_header.clone();
    w.finalized_inbox = w.recovery_inbox.clone();
    forged.app_state = AppStateJson::from(&w);
    app.store.save_original_genesis(&forged).unwrap();
    let reason = refused(&app).await;
    assert!(reason.contains("fails"), "{reason}");

    let dir = tempfile::tempdir().unwrap();
    Store::volatile(dir.path().into()).save_original_genesis(&genesis).unwrap();
    let mut app = open(&p.fx, p.joiner(floor, s), dir.path()).await.unwrap();
    info(&mut app).await.unwrap();
    p.replay_above(&mut app, s).await;
}
