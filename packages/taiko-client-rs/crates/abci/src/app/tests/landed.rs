//! A node that joins at a landed checkpoint s with an empty store (DATA-5.4): the state it
//! installs two blocks below s, and the blocks it then runs.

use std::collections::BTreeMap;

use alloy_consensus::Header;
use alloy_primitives::{B256, U256};

use super::{
    finalize::{multi_height_run_of, short_limit},
    proposal::{MAX_TX_BYTES, commit, finalize, finalize_req, judge, propose},
    recovery_init::{checkpoint, document, retained},
    start::{landed_s, plant_landings},
    *,
};
use crate::{
    EngineError,
    app::start::{GENESIS_FILE, StartError, TRUST_ROOT_FILE, header_floor},
    l1::L1Error,
    test_utils::{
        Recovery, TestState, extended_commit_info, filler_accounts, inbox_account,
        init_chain_request, l1_header, recovery_fixture, test_options,
    },
};

/// The landed checkpoint the joining node's EL is at.
pub(super) const S: u64 = 10;

/// The height the joining node starts at.
const B: u64 = S - 2;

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
    /// chain through [`S`].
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
        plant_landings(fx, &l1, number, &[(S, 4, s_hash, self.comet_hash(S))]);
        (l1, engine)
    }

    /// The hash of the decided Comet block at `height`.
    fn comet_hash(&self, height: u64) -> B256 {
        B256::from_slice(self.above(height - 1)[0].0.hash.as_bytes())
    }

    /// The producer's decided blocks above `height` and their responses.
    fn above(&self, height: u64) -> &[(request::FinalizeBlock, response::FinalizeBlock)] {
        &self.decided[usize::try_from(height).unwrap()..]
    }
}

/// Finalizes and commits `decided` on `app`, expecting the producer's responses.
async fn run_blocks(
    app: &mut App<MockL1, MockEngine>,
    decided: &[(request::FinalizeBlock, response::FinalizeBlock)],
) {
    for (req, resp) in decided {
        assert_eq!(&finalize(app, req.clone()).await.expect("finalizes"), resp, "{}", req.height);
        commit(app).await.expect("commits");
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

/// An EL holding the blocks `from` through `head` of `chain` with their states.
fn engine_at(chain: &BTreeMap<u64, Header>, from: u64, head: u64) -> MockEngine {
    let blocks: Vec<Header> = chain.range(from..=head).map(|(_, h)| h.clone()).collect();
    MockEngine::with_chain(blocks)
}

/// Opens a node over the store in `dir`.
async fn open(
    fx: &Fixture,
    (l1, engine): (MockL1, MockEngine),
    dir: &Path,
) -> Result<App<MockL1, MockEngine>, StartError> {
    let store = Store::volatile(dir.to_path_buf());
    App::open(l1, engine, fx.params.clone(), store, test_options()).await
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

/// A joining node installs the state a node that executed every block holds two blocks below s: the
/// same app hash, the same responses from s − 1 on, where the set that signs s − 2 comes from the
/// decided LastCommit, and the same state at the head. It trusts the chain once it has s. Until
/// s − 1 commits, a restart publishes the trust root again and leaves the state alone.
#[tokio::test]
async fn a_landed_start_installs_the_executed_state() {
    let fx = short_limit();
    let p = Producer::run(&fx).await;
    let dir = tempfile::tempdir().unwrap();
    let mut app = open(&fx, p.landed(&fx), dir.path()).await.unwrap();

    let app_hash = app.engine().state().chain[&B].hash_slow();
    let genesis = p.app.store.load_original_genesis().unwrap().unwrap();
    let root = serde_json::json!({
        "height": B,
        "app_hash": alloy_primitives::hex::encode_upper(app_hash),
        "trust_height": S,
        "trust_hash": alloy_primitives::hex::encode_upper(p.comet_hash(S)),
    });
    let files = (format!("{}\n", genesis.to_json_pretty()), Some(root));
    assert_eq!(published(dir.path()), files);
    let answered = info(&mut app).await.unwrap();
    assert_eq!(answered.last_block_height.value(), B);
    assert_eq!(answered.last_block_app_hash.as_bytes(), app_hash.as_slice());
    let state = app.state().unwrap().clone();
    assert_eq!(state.signers.next, None, "the app does not know the set that signs s - 1");
    app.refresh_trust().await.unwrap();
    assert!(!app.trust.is_ready(), "the node does not hold s yet");

    let parts = (p.landed(&fx).0, app.engine().reopen());
    drop(app);
    let mut app = open(&fx, parts, dir.path()).await.unwrap();
    assert_eq!(app.state(), Some(&state));
    assert_eq!(published(dir.path()), files);
    info(&mut app).await.unwrap();
    let (up_to_s, after) = p.above(B).split_at(2);
    run_blocks(&mut app, up_to_s).await;
    app.refresh_trust().await.unwrap();
    assert!(app.trust.is_ready(), "{:?}", app.trust.reason);
    run_blocks(&mut app, after).await;
    let mut expected = p.app.state().unwrap().clone();
    expected.trust_root = app.state().unwrap().trust_root;
    assert_eq!(app.state(), Some(&expected));

    let parts = (p.landed(&fx).0, app.engine().reopen());
    drop(app);
    open(&fx, parts, dir.path()).await.unwrap();
    assert_eq!(published(dir.path()), (files.0, None), "it resumes from its own data");
}

/// A node restarts on an own L1 that shows only a landing below the checkpoint s it joined at. It
/// waits, and trusts the chain once that L1 shows s: its store has no Comet hash at s − 2, and a
/// match at s − 1 says nothing about s.
#[tokio::test]
async fn a_restart_on_a_lagging_l1_waits_for_the_checkpoint_the_node_joined_at() {
    let fx = short_limit();
    let p = Producer::run(&fx).await;
    let chain = p.app.engine().state().chain.clone();
    let landing =
        |height: u64, parent| (height, parent, chain[&height].hash_slow(), p.comet_hash(height));
    for (head, latest) in [(B, B), (B + 1, B), (B + 1, B + 1)] {
        let dir = tempfile::tempdir().unwrap();
        let mut app = open(&fx, p.landed(&fx), dir.path()).await.unwrap();
        info(&mut app).await.unwrap();
        let (executed, rest) = p.above(B)[..2].split_at(usize::try_from(head - B).unwrap());
        run_blocks(&mut app, executed).await;

        let (l1, engine) = (p.joiner(&fx).0, app.engine().reopen());
        let number = l1.state().finalized + 1;
        plant_landings(&fx, &l1, number, &[landing(latest, 4)]);
        drop(app);
        let mut app = open(&fx, (l1, engine), dir.path()).await.unwrap();
        let looked = app.refresh_trust().await;
        assert!(looked.is_ok(), "head {head}, landed {latest}: {looked:?}");
        assert!(!app.trust.is_ready(), "head {head}, landed {latest}");

        plant_landings(&fx, app.l1(), number + 1, &[landing(S, latest)]);
        info(&mut app).await.unwrap();
        run_blocks(&mut app, rest).await;
        app.refresh_trust().await.unwrap();
        assert!(app.trust.is_ready(), "head {head}: {:?}", app.trust.reason);
    }
}

/// On a chain that halted at s, CometBFT may enter consensus right above the start, before the
/// node has finalized a block, and it goes on at s + 1: at both the node proposes and accepts the
/// block as the producer did.
#[tokio::test]
async fn a_joined_validator_proposes_and_accepts_blocks_as_the_producer_did() {
    let fx = short_limit();
    let p = Producer::run(&fx).await;
    for finalized in [0, 2] {
        let (decided, _) = p.above(B)[finalized].clone();
        let dir = tempfile::tempdir().unwrap();
        let mut app = open(&fx, p.landed(&fx), dir.path()).await.unwrap();
        info(&mut app).await.unwrap();
        run_blocks(&mut app, &p.above(B)[..finalized]).await;
        // The own L1 as the producer saw it when it proposed the block.
        app.l1().set_finalized(fx.genesis.l1_0 + B + finalized as u64);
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
            Ok(Response::ProcessProposal(r)) => {
                assert_eq!(r, response::ProcessProposal::Accept);
            }
            other => panic!("ProcessProposal answered {other:?}"),
        }
    }
}

/// Before CometBFT has bootstrapped, a restart whose EL lost the block the store starts at
/// publishes the same trust root again, and the EL syncs back to that block.
#[tokio::test(start_paused = true)]
async fn a_landed_start_whose_el_lost_its_block_publishes_the_trust_root_again() {
    let fx = short_limit();
    let p = Producer::run(&fx).await;
    let dir = tempfile::tempdir().unwrap();
    let app = open(&fx, p.landed(&fx), dir.path()).await.unwrap();
    let files = published(dir.path());
    assert!(files.1.is_some());
    let engine = app.engine().reopen();
    {
        let mut state = engine.state();
        let lost = state.chain.split_off(&B);
        state.known.retain(|_, header| header.number < B);
        state.backfill = lost;
    }
    drop(app);
    // A later checkpoint on the own L1 does not move the start.
    let (l1, _) = p.joiner(&fx);
    let chain = p.app.engine().state().chain.clone();
    let later = (S + 2, S, chain[&(S + 2)].hash_slow(), B256::repeat_byte(0xc2));
    let number = l1.state().finalized + 1;
    plant_landings(&fx, &l1, number, &[later, landed_s(chain[&S].hash_slow())]);
    let mut app = open(&fx, (l1, engine), dir.path()).await.unwrap();
    assert_eq!(published(dir.path()), files);
    let answered = start_and_info(&mut app).await.unwrap();
    assert_eq!(answered.last_block_height.value(), B);
}

/// An EL that finalized s refuses to go back to a block below it, which it already holds: the
/// blocks up to s settle without a retry.
#[tokio::test]
async fn a_landed_start_catches_up_on_an_el_that_finalized_the_checkpoint() {
    let fx = short_limit();
    let p = Producer::run(&fx).await;
    let dir = tempfile::tempdir().unwrap();
    let mut app = open(&fx, p.landed(&fx), dir.path()).await.unwrap();
    info(&mut app).await.unwrap();
    app.engine().state().forkchoice_script.push_back(Err(EngineError::ErrorReply {
        call: "engine_forkchoiceUpdatedV4".into(),
        code: -38006,
        message: "Too deep reorg".into(),
    }));
    app.engine().state().calls.clear();
    run_blocks(&mut app, p.above(B)).await;
    let calls = app.engine().calls();
    let updates = calls.iter().filter(|call| matches!(call, EngineCall::Forkchoice { .. })).count();
    assert_eq!(updates, p.above(B).len());
}

/// A checkpoint within two blocks of the generation's start leaves no block to start at below it:
/// the node starts from genesis, on an EL that already holds the checkpoint.
#[tokio::test]
async fn a_checkpoint_right_above_the_start_starts_from_genesis() {
    let fx = short_limit();
    let p = Producer::run(&fx).await;
    for (s, first) in [(1, None), (2, None), (3, Some(1))] {
        let (l1, _) = p.joiner(&fx);
        let chain = p.app.engine().state().chain.clone();
        let landing = (s, 0, chain[&s].hash_slow(), B256::repeat_byte(0xc1));
        let number = l1.state().finalized + 1;
        plant_landings(&fx, &l1, number, &[landing]);
        let dir = tempfile::tempdir().unwrap();
        let mut app = open(&fx, (l1, engine_at(&chain, 0, s)), dir.path()).await.unwrap();
        let root = published(dir.path()).1;
        assert_eq!(root.map(|root| root["height"].as_u64().unwrap()), first, "s = {s}");
        if first.is_none() {
            let genesis = app.store.load_original_genesis().unwrap().unwrap();
            init_chain(&mut app, init_chain_request(&genesis)).await.unwrap();
        }
        run_blocks(&mut app, p.above(first.unwrap_or(0))).await;
        assert_eq!(app.state().unwrap().parent, p.app.state().unwrap().parent);
    }
}

/// An EL at an older checkpoint right above the start does not make the node replay the
/// generation: the EL syncs on to the latest one.
#[tokio::test(start_paused = true)]
async fn an_el_right_above_the_start_syncs_to_a_later_checkpoint() {
    let fx = short_limit();
    let p = Producer::run(&fx).await;
    let (l1, _) = p.joiner(&fx);
    let mut chain = p.app.engine().state().chain.clone();
    let landing =
        |height, parent| (height, parent, chain[&height].hash_slow(), p.comet_hash(height));
    let number = l1.state().finalized + 1;
    plant_landings(&fx, &l1, number, &[landing(S, 2), landing(2, 0)]);
    let engine = engine_at(&chain, 0, 2);
    engine.state().backfill = chain.split_off(&3).into_iter().filter(|(n, _)| *n <= S).collect();
    let dir = tempfile::tempdir().unwrap();
    let app = open(&fx, (l1, engine), dir.path()).await.unwrap();
    assert_eq!(app.state().unwrap().last_height, B);
}

#[tokio::test(start_paused = true)]
async fn a_landed_start_waits_for_an_unavailable_l1() {
    let fx = short_limit();
    let p = Producer::run(&fx).await;
    let dir = tempfile::tempdir().unwrap();
    let (l1, engine) = p.landed(&fx);
    let down = || Err(L1Error::Rpc("connection refused".into()));
    l1.state().finalized_script.extend([down(), down(), down()]);
    let app = open(&fx, (l1, engine), dir.path()).await.unwrap();
    assert!(app.l1().state().finalized_script.is_empty());
    assert_eq!(app.state().unwrap().last_height, B);
}

/// Asserts that an empty store refuses the start over `broken` for `expected`, publishes, stores
/// and records nothing, and then starts over `sound`.
async fn assert_refused_until_sound(
    fx: &Fixture,
    broken: (MockL1, MockEngine),
    sound: (MockL1, MockEngine),
    expected: &str,
) {
    let dir = tempfile::tempdir().unwrap();
    let error = open(fx, broken, dir.path()).await.expect_err("the start is refused");
    assert!(matches!(error, StartError::Refused(_)), "{error:?}");
    let reason = error.to_string();
    assert!(reason.contains(expected) && !reason.contains("safety halt"), "{reason}");
    let store = Store::volatile(dir.path().into());
    assert_eq!(store.fatal_evidence().unwrap(), None);
    assert_eq!(store.load().unwrap(), None);
    assert!(!store.start_dir().exists());
    open(fx, sound, dir.path()).await.expect("the later start succeeds");
}

#[tokio::test]
async fn a_malformed_header_while_genesis_is_installed_is_refused() {
    let fx = Fixture::genesis(2);
    let (l1, engine) = (fx.l1(), fx.engine());
    let start = fx.el_chain.last().unwrap().clone();
    let malformed = Err(EngineError::BadReply("malformed".into()));
    engine.state().header_script.extend([Ok(Some(start)), malformed]);
    assert_refused_until_sound(&fx, (l1, engine), (fx.l1(), fx.engine()), "malformed").await;
}

#[tokio::test]
async fn a_recovery_start_whose_parent_the_el_lacks_is_refused() {
    let parts = || {
        let (fx, l1, engine, w) = recovery_fixture(1, 6);
        checkpoint(&fx, &l1, &w, 6, retained(&w), 1);
        (fx, (l1, engine))
    };
    let (fx, broken) = parts();
    broken.1.state().chain.get_mut(&5).unwrap().gas_limit += 1;
    assert_refused_until_sound(&fx, broken, parts().1, "another parent").await;
}

#[tokio::test]
async fn a_malformed_staking_snapshot_while_a_landed_start_is_installed_is_refused() {
    let mut fx = short_limit();
    // A minimum of 2^256 - 1 skips the snapshot.
    fx.inbox.min_total_stake = U256::from(1);
    let p = Producer::run(&fx).await;
    let broken = p.landed(&fx);
    broken.1.state().storage_script.push_back(Err(EngineError::BadReply("malformed".into())));
    assert_refused_until_sound(&fx, broken, p.landed(&fx), "staking snapshot").await;
}

/// A generation-1 producer that recovered at c = 6 and its decided blocks from c + 1 on.
struct RecoveryProducer {
    fx: Fixture,
    w: Recovery,
    app: App<MockL1, MockEngine>,
    decided: Vec<(request::FinalizeBlock, response::FinalizeBlock)>,
    _dir: tempfile::TempDir,
}

impl RecoveryProducer {
    /// Decides heights c + 1 through `last`, each anchor landing the height below its block.
    async fn run(last: u64) -> Self {
        let (fx, l1, engine, w) = recovery_fixture(1, 6);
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
    /// one, and the producer's blocks `from` through `s`.
    fn joiner(&self, from: u64, s: u64) -> (MockL1, MockEngine) {
        let (_, l1, _, _) = recovery_fixture(1, 6);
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

    /// Finalizes and commits the producer's blocks above `height` on `app`, expecting its
    /// responses, and checks that `app` then holds the producer's state.
    async fn replay_above(&self, app: &mut App<MockL1, MockEngine>, height: u64) {
        run_blocks(app, &self.decided[usize::try_from(height - 6).unwrap()..]).await;
        let (joined, executed) = (app.state().unwrap(), self.app.state().unwrap());
        let mut expected = executed.clone();
        expected.trust_root = joined.trust_root;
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
    w: &Recovery,
    l1: &MockL1,
    number: u64,
    (height, hash): (u64, B256),
    landings: &[(u64, u64, B256)],
) {
    use crate::l1::layout::inbox;
    let mut inbox = fx.inbox_at_checkpoint(height, hash);
    inbox.recovery_generation = 1;
    inbox.last_checkpoint_comet_hash = RECOVERY_COMET_HASH;
    let (address, nonce, balance, code_hash, slots) = inbox_account(fx.params.inbox, &inbox);
    let mut words: std::collections::BTreeMap<B256, U256> = w.words.iter().copied().collect();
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
/// c − 1 nor c.
#[tokio::test]
async fn a_recovery_generation_joins_without_the_el_blocks_at_c() {
    let s = 264;
    let p = RecoveryProducer::run(s + 3).await;
    let floor = header_floor(6, s - 2, p.fx.params.unsettled_limit);
    assert_eq!(floor, 7, "the header floor is above c");
    let genesis = p.app.store.load_original_genesis().unwrap().unwrap();
    let dir = tempfile::tempdir().unwrap();
    let mut app = open(&p.fx, p.joiner(floor, s), dir.path()).await.unwrap();
    assert_eq!(app.store.load_original_genesis().unwrap(), Some(genesis));
    info(&mut app).await.unwrap();
    p.replay_above(&mut app, s - 2).await;
}
