//! State sync: the snapshots a node serves and the `OfferSnapshot` and `ApplySnapshotChunk`
//! answers of a joining node (DATA-5.4).

use alloy_consensus::Header;
use alloy_primitives::{B256, Bytes, keccak256};
use tendermint::abci::{response::ApplySnapshotChunkResult, types::Snapshot};
use tendermint_proto::v0_38::abci as pb;

use super::{
    finalize::{multi_height_run, short_limit},
    proposal::{commit, finalize, finalize_req, judge, propose},
    recovery_init::document,
    *,
};
use crate::{
    app::SNAPSHOT_FORMAT,
    l1::L1Error,
    test_utils::{
        TestState, filler_accounts, inbox_account, init_chain_request, l1_header, recovery_fixture,
        test_options,
    },
    valstate::{self, ValState},
};

/// The checkpoint the joining node syncs at; [`multi_height_run`] lands every height below its
/// last.
pub(super) const S: u64 = 10;

/// A node after [`multi_height_run`], its decided blocks, and the snapshot it serves at [`S`].
pub(super) struct Producer {
    pub(super) app: App<MockL1, MockEngine>,
    decided: Vec<(request::FinalizeBlock, response::FinalizeBlock)>,
    pub(super) snapshot: pb::Snapshot,
    pub(super) chunk: Vec<u8>,
    _dir: tempfile::TempDir,
}

impl Producer {
    pub(super) async fn run(fx: &Fixture) -> Self {
        let dir = tempfile::tempdir().unwrap();
        let (mut app, decided) = multi_height_run(fx, dir.path()).await;
        let snapshot = list(&mut app)
            .await
            .into_iter()
            .find(|snapshot| snapshot.height.value() == S)
            .expect("a snapshot at S");
        let chunk = load(&mut app, S, SNAPSHOT_FORMAT, 0).await;
        let snapshot = pb::Snapshot {
            height: S,
            format: snapshot.format,
            chunks: snapshot.chunks,
            hash: snapshot.hash,
            metadata: snapshot.metadata,
        };
        Self { app, decided, snapshot, chunk, _dir: dir }
    }

    /// The app hash after `height`, as header(height + 1) carries it.
    pub(super) fn app_hash(&self, height: u64) -> Bytes {
        let (req, resp) = &self.decided[usize::try_from(height - 1).unwrap()];
        assert_eq!(req.height.value(), height);
        resp.app_hash.as_bytes().to_vec().into()
    }

    /// A fresh node whose own L1 is the producer's and whose EL holds the producer's chain up to
    /// `head`, with the state at `head`, as `etna-el-import` leaves it.
    pub(super) fn joiner(
        &self,
        fx: &Fixture,
        dir: &std::path::Path,
        head: u64,
    ) -> App<MockL1, MockEngine> {
        let l1 = fx.l1();
        {
            let from = self.app.l1().state();
            let mut to = l1.state();
            to.headers.extend(from.headers.clone());
            to.states.extend(from.states.clone());
            to.finalized = from.finalized;
        }
        let chain: Vec<Header> =
            self.app.engine().state().chain.range(..=head).map(|(_, h)| h.clone()).collect();
        let engine = MockEngine::with_chain(chain);
        let hash = engine.state().chain[&head].hash_slow();
        engine.state().historical_state.insert(hash);
        app_with(l1, engine, fx.params.clone(), dir, test_options())
    }
}

async fn list(app: &mut App<MockL1, MockEngine>) -> Vec<Snapshot> {
    match app.handle(Request::ListSnapshots).await.expect("ListSnapshots never fails") {
        Response::ListSnapshots(r) => r.snapshots,
        other => panic!("ListSnapshots answered {other:?}"),
    }
}

async fn load(app: &mut App<MockL1, MockEngine>, height: u64, format: u32, chunk: u32) -> Vec<u8> {
    let req = request::LoadSnapshotChunk { height, format, chunk };
    match app.handle(Request::LoadSnapshotChunk(req)).await.expect("never fails") {
        Response::LoadSnapshotChunk(r) => r.chunk.to_vec(),
        other => panic!("LoadSnapshotChunk answered {other:?}"),
    }
}

pub(super) async fn offer(
    app: &mut App<MockL1, MockEngine>,
    snapshot: &pb::Snapshot,
    app_hash: &Bytes,
) -> Result<response::OfferSnapshot, AbciError> {
    let req =
        request::OfferSnapshot { snapshot: Some(snapshot.clone()), app_hash: app_hash.0.clone() };
    match app.handle(Request::OfferSnapshot(req)).await? {
        Response::OfferSnapshot(r) => Ok(r),
        other => panic!("OfferSnapshot answered {other:?}"),
    }
}

pub(super) async fn apply(
    app: &mut App<MockL1, MockEngine>,
    chunk: &[u8],
) -> Result<response::ApplySnapshotChunk, AbciError> {
    let req = request::ApplySnapshotChunk {
        index: 0,
        chunk: chunk.to_vec().into(),
        sender: "peer".into(),
    };
    match app.handle(Request::ApplySnapshotChunk(req)).await? {
        Response::ApplySnapshotChunk(r) => Ok(r),
        other => panic!("ApplySnapshotChunk answered {other:?}"),
    }
}

/// An `ApplySnapshotChunk` answer of `result` alone.
fn applied(result: ApplySnapshotChunkResult) -> response::ApplySnapshotChunk {
    response::ApplySnapshotChunk { result, refetch_chunks: vec![], reject_senders: vec![] }
}

/// The snapshot at [`S`] whose one chunk is `chunk`.
fn snapshot_of(chunk: &[u8]) -> pb::Snapshot {
    pb::Snapshot {
        height: S,
        format: SNAPSHOT_FORMAT,
        chunks: 1,
        hash: keccak256(chunk).to_vec().into(),
        metadata: Default::default(),
    }
}

/// `chunk` with `edit` applied to its JSON.
fn edited(chunk: &[u8], edit: impl FnOnce(&mut serde_json::Value)) -> Vec<u8> {
    let mut json: serde_json::Value = serde_json::from_slice(chunk).unwrap();
    edit(&mut json);
    serde_json::to_vec(&json).unwrap()
}

/// The validator state `chunk` carries.
fn val_state_of(chunk: &[u8]) -> ValState {
    let json: serde_json::Value = serde_json::from_slice(chunk).unwrap();
    let preimage: Bytes = serde_json::from_value(json["val_state"].clone()).unwrap();
    ValState::decode(&preimage).unwrap()
}

/// The app hash of `el_hash` and `val_state`.
fn app_hash_of(el_hash: B256, val_state: &ValState) -> Bytes {
    valstate::app_hash(el_hash, val_state.hash()).to_vec().into()
}

/// A served snapshot restores the state a node that executed every block holds: the same app
/// hash after s, the same responses from s + 1 on, where the set that signs s comes from the
/// decided LastCommit, and the same state at the head.
#[tokio::test]
async fn a_served_snapshot_restores_the_executed_state() {
    let fx = short_limit();
    let mut p = Producer::run(&fx).await;
    let served: Vec<u64> = list(&mut p.app).await.iter().map(|s| s.height.value()).collect();
    assert_eq!(served, (1..=14).collect::<Vec<_>>(), "every landed checkpoint above the start");
    assert_eq!((p.snapshot.format, p.snapshot.chunks), (1, 1));
    assert_eq!(p.snapshot.hash, keccak256(&p.chunk).to_vec());
    assert!(load(&mut p.app, S, 2, 0).await.is_empty());
    assert!(load(&mut p.app, S, SNAPSHOT_FORMAT, 1).await.is_empty());
    assert!(load(&mut p.app, 15, SNAPSHOT_FORMAT, 0).await.is_empty(), "the head is unlanded");

    let dir = tempfile::tempdir().unwrap();
    let mut app = p.joiner(&fx, dir.path(), S);
    assert!(list(&mut app).await.is_empty());
    let trusted = p.app_hash(S);
    assert_eq!(
        offer(&mut app, &p.snapshot, &trusted).await.unwrap(),
        response::OfferSnapshot::Accept
    );
    assert_eq!(apply(&mut app, &p.chunk).await.unwrap(), applied(ApplySnapshotChunkResult::Accept));
    let answered = info(&mut app).await.unwrap();
    assert_eq!(answered.last_block_height.value(), S);
    assert_eq!(answered.last_block_app_hash.as_bytes(), &trusted[..]);
    let state = app.state().unwrap();
    assert!(state.parent_signers.is_empty(), "the snapshot carries no set that signs s");
    assert_eq!(state.last_comet_hash, B256::ZERO);
    assert_eq!(list(&mut app).await.iter().map(|s| s.height.value()).collect::<Vec<_>>(), [S]);
    assert_eq!(load(&mut app, S, SNAPSHOT_FORMAT, 0).await, p.chunk, "it serves s on");

    for (req, resp) in &p.decided[usize::try_from(S).unwrap()..] {
        let height = req.height.value();
        assert_eq!(&finalize(&mut app, req.clone()).await.expect("finalizes"), resp, "{height}");
        commit(&mut app).await.expect("commits");
    }
    let (synced, executed) = (app.state().unwrap(), p.app.state().unwrap());
    let mut expected = executed.clone();
    expected.execution_floor = synced.execution_floor;
    expected.snapshot_checkpoints.retain(|checkpoint| checkpoint.height >= S);
    assert_eq!(synced, &expected);
}

#[tokio::test]
async fn offer_snapshot_accepts_format_1_with_one_chunk_at_the_el_head_only() {
    let fx = short_limit();
    let p = Producer::run(&fx).await;
    let trusted = p.app_hash(S);
    let dir = tempfile::tempdir().unwrap();
    let mut app = p.joiner(&fx, dir.path(), S);
    let reject = response::OfferSnapshot::Reject;
    let other_format = pb::Snapshot { format: 2, ..p.snapshot.clone() };
    let refused = offer(&mut app, &other_format, &trusted).await.unwrap();
    assert_eq!(refused, response::OfferSnapshot::RejectFormat);
    let two_chunks = pb::Snapshot { chunks: 2, ..p.snapshot.clone() };
    assert_eq!(offer(&mut app, &two_chunks, &trusted).await.unwrap(), reject);
    let short_hash = pb::Snapshot { hash: vec![1; 31].into(), ..p.snapshot.clone() };
    assert_eq!(offer(&mut app, &short_hash, &trusted).await.unwrap(), reject);
    let unrequested = apply(&mut app, &p.chunk).await.unwrap();
    assert_eq!(unrequested, applied(ApplySnapshotChunkResult::RejectSnapshot));

    // The EL holds a later head (a lower checkpoint's header but not its state), no block s, or
    // block s without its state.
    for head in [S + 1, S - 1] {
        let mut app = p.joiner(&fx, dir.path(), head);
        assert_eq!(offer(&mut app, &p.snapshot, &trusted).await.unwrap(), reject, "head {head}");
    }
    let mut app = p.joiner(&fx, dir.path(), S);
    app.engine().state().historical_state.clear();
    assert_eq!(offer(&mut app, &p.snapshot, &trusted).await.unwrap(), reject);
    assert!(app.state().is_none());
    assert_eq!(Store::volatile(dir.path().into()).load().unwrap(), None);
}

#[tokio::test]
async fn apply_snapshot_chunk_refetches_a_bad_chunk_and_rejects_a_bad_candidate() {
    let fx = short_limit();
    let p = Producer::run(&fx).await;
    let trusted = p.app_hash(S);
    let dir = tempfile::tempdir().unwrap();
    let rejected = applied(ApplySnapshotChunkResult::RejectSnapshot);

    let mut app = p.joiner(&fx, dir.path(), S);
    offer(&mut app, &p.snapshot, &trusted).await.unwrap();
    let mut flipped = p.chunk.clone();
    flipped[10] ^= 1;
    assert_eq!(
        apply(&mut app, &flipped).await.unwrap(),
        response::ApplySnapshotChunk {
            result: ApplySnapshotChunkResult::Retry,
            refetch_chunks: vec![0],
            reject_senders: vec!["peer".into()],
        }
    );
    assert_eq!(apply(&mut app, &p.chunk).await.unwrap(), applied(ApplySnapshotChunkResult::Accept));

    let other_genesis = edited(&p.chunk, |json| {
        json["genesis"]["genesis_time"] = "2000-01-01T00:00:00Z".into();
    });
    let candidates = [
        (edited(&p.chunk, |json| json["anchor"] = 1.into()), trusted.clone()),
        (edited(&p.chunk, |json| json["version"] = 2.into()), trusted.clone()),
        (edited(&p.chunk, |json| json["val_state"] = "0x00".into()), trusted.clone()),
        (other_genesis, trusted.clone()),
        (p.chunk.clone(), p.app_hash(S - 1)),
        (vec![b' '; crate::app::MAX_CHUNK_BYTES + 1], trusted.clone()),
    ];
    for (index, (chunk, app_hash)) in candidates.iter().enumerate() {
        let dir = tempfile::tempdir().unwrap();
        let mut app = p.joiner(&fx, dir.path(), S);
        let snapshot = snapshot_of(chunk);
        assert_eq!(
            offer(&mut app, &snapshot, app_hash).await.unwrap(),
            response::OfferSnapshot::Accept
        );
        assert_eq!(apply(&mut app, chunk).await.unwrap(), rejected, "candidate {index}");
        assert!(app.state().is_none(), "candidate {index}");
        assert_eq!(Store::volatile(dir.path().into()).load().unwrap(), None);
    }
}

/// A snapshot whose ELHash(s) or s + 2 set the app contradicts with authenticated data, or a node
/// whose generation is superseded, halts for safety.
#[tokio::test]
async fn apply_snapshot_chunk_halts_on_authenticated_contradictions() {
    let fx = short_limit();
    let p = Producer::run(&fx).await;
    let val_state = val_state_of(&p.chunk);
    let other_el_hash = B256::repeat_byte(0xe1);
    let mut other_next = val_state.clone();
    other_next.next.entries[0].power += 1;
    let el_hash: B256 = {
        let json: serde_json::Value = serde_json::from_slice(&p.chunk).unwrap();
        serde_json::from_value(json["el_hash"].clone()).unwrap()
    };
    let cases = [
        (
            edited(&p.chunk, |json| json["el_hash"] = serde_json::to_value(other_el_hash).unwrap()),
            app_hash_of(other_el_hash, &val_state),
        ),
        (
            edited(&p.chunk, |json| {
                let preimage = Bytes::from(other_next.encode());
                json["val_state"] = serde_json::to_value(preimage).unwrap();
            }),
            app_hash_of(el_hash, &other_next),
        ),
    ];
    for (index, (chunk, app_hash)) in cases.iter().enumerate() {
        let dir = tempfile::tempdir().unwrap();
        let mut app = p.joiner(&fx, dir.path(), S);
        offer(&mut app, &snapshot_of(chunk), app_hash).await.unwrap();
        let error = apply(&mut app, chunk).await.expect_err("a contradiction");
        assert!(matches!(error, AbciError::SafetyHalt(_)), "case {index}: {error:?}");
        assert!(dir.path().join("fatal-evidence.txt").exists(), "case {index}");
        assert_eq!(Store::volatile(dir.path().into()).load().unwrap(), None);
    }

    let dir = tempfile::tempdir().unwrap();
    let mut app = p.joiner(&fx, dir.path(), S);
    let finalized = app.l1().state().finalized;
    let mut superseded = fx.inbox_with(S);
    superseded.recovery_generation = 1;
    fx.advance_l1(app.l1(), finalized + 1, &superseded);
    let trusted = p.app_hash(S);
    offer(&mut app, &p.snapshot, &trusted).await.unwrap();
    let error = apply(&mut app, &p.chunk).await.expect_err("a superseded generation");
    assert!(
        matches!(&error, AbciError::SafetyHalt(reason) if reason.contains("generation")),
        "{error:?}"
    );
}

/// An unavailable own L1 leaves the call waiting, never aborting state sync.
#[tokio::test(start_paused = true)]
async fn apply_snapshot_chunk_waits_for_an_unavailable_l1() {
    let fx = short_limit();
    let p = Producer::run(&fx).await;
    let trusted = p.app_hash(S);
    let dir = tempfile::tempdir().unwrap();
    let mut app = p.joiner(&fx, dir.path(), S);
    offer(&mut app, &p.snapshot, &trusted).await.unwrap();
    let down = || Err(L1Error::Rpc("connection refused".into()));
    app.l1().state().finalized_script.extend([down(), down(), down()]);
    assert_eq!(apply(&mut app, &p.chunk).await.unwrap(), applied(ApplySnapshotChunkResult::Accept));
    assert!(app.l1().state().finalized_script.is_empty());
    assert_eq!(app.state().unwrap().last_height, S);
}

/// After the app stored its state and before CometBFT stored its own, state sync runs again and
/// the app accepts s again; another trusted app hash at s halts.
#[tokio::test]
async fn a_rerun_accepts_the_same_snapshot_again() {
    let fx = short_limit();
    let p = Producer::run(&fx).await;
    let trusted = p.app_hash(S);
    let dir = tempfile::tempdir().unwrap();
    let mut app = p.joiner(&fx, dir.path(), S);
    offer(&mut app, &p.snapshot, &trusted).await.unwrap();
    apply(&mut app, &p.chunk).await.unwrap();
    let installed = app.state().cloned();
    drop(app);

    let mut app = p.joiner(&fx, dir.path(), S);
    assert_eq!(app.state().cloned(), installed);
    let lower = pb::Snapshot { height: S - 1, ..p.snapshot.clone() };
    let refused = offer(&mut app, &lower, &p.app_hash(S - 1)).await.unwrap();
    assert_eq!(refused, response::OfferSnapshot::Reject);
    assert_eq!(
        offer(&mut app, &p.snapshot, &trusted).await.unwrap(),
        response::OfferSnapshot::Accept
    );
    assert_eq!(apply(&mut app, &p.chunk).await.unwrap(), applied(ApplySnapshotChunkResult::Accept));
    assert_eq!(info(&mut app).await.unwrap().last_block_height.value(), S);
    assert_eq!(app.state().cloned(), installed);

    let other = offer(&mut app, &p.snapshot, &p.app_hash(S - 1)).await;
    assert!(matches!(other, Err(AbciError::SafetyHalt(_))), "{other:?}");
}

/// A recovery generation restores the same way, its fixed start c and genesis document checked
/// against its recovery witness: a joiner at s = c + 1 finalizes the later blocks as the producer
/// did.
#[tokio::test]
async fn a_recovery_generation_snapshot_restores_the_executed_state() {
    let (fx, l1, engine, w) = recovery_fixture(1, 6, 1);
    let dir = tempfile::tempdir().unwrap();
    let mut producer = app_with(l1, engine, fx.params.clone(), dir.path(), test_options());
    init_chain(&mut producer, init_chain_request(&document(&fx, &w))).await.unwrap();
    // Each later L1 block keeps the generation record and c's landing beside the new checkpoint.
    let advance = |l1: &MockL1, number: u64, state: &crate::store::AppState| {
        let mut inbox = fx.inbox_at_checkpoint(state.last_height, state.parent.hash);
        inbox.recovery_generation = 1;
        let (address, nonce, balance, code_hash, slots) = inbox_account(fx.params.inbox, &inbox);
        let mut words: Vec<_> =
            w.finalized_inbox.storage.iter().map(|p| (p.slot, p.value)).collect();
        words.extend(slots);
        let mut accounts = filler_accounts();
        accounts.push((address, nonce, balance, code_hash, words));
        l1.insert_block(l1_header(number, Fixture::l1_timestamp(number)), TestState::new(accounts));
        l1.set_finalized(number);
    };
    let mut decided = vec![];
    for l1_block in 111..=113 {
        advance(producer.l1(), l1_block, producer.state().unwrap());
        let env = propose(&mut producer).await;
        let (resp, req) = judge(&mut producer, &env).await;
        assert_eq!(resp, response::ProcessProposal::Accept, "{:?}", producer.halt);
        let req = finalize_req(&req);
        let out = finalize(&mut producer, req.clone()).await.expect("finalizes");
        commit(&mut producer).await.expect("commits");
        decided.push((req, out));
    }
    let s = 7;
    let served = list(&mut producer).await;
    assert_eq!(served.iter().map(|s| s.height.value()).collect::<Vec<_>>(), [7, 8]);
    let chunk = load(&mut producer, s, SNAPSHOT_FORMAT, 0).await;
    let snapshot = pb::Snapshot { height: s, ..snapshot_of(&chunk) };
    let trusted: Bytes = decided[0].1.app_hash.as_bytes().to_vec().into();

    let (_, l1, _, _) = recovery_fixture(1, 6, 1);
    {
        let from = producer.l1().state();
        let mut to = l1.state();
        to.headers.extend(from.headers.clone());
        to.states.extend(from.states.clone());
        to.finalized = from.finalized;
    }
    let chain: Vec<Header> =
        producer.engine().state().chain.range(..=s).map(|(_, h)| h.clone()).collect();
    let engine = MockEngine::with_chain(chain);
    let hash = engine.state().chain[&s].hash_slow();
    engine.state().historical_state.insert(hash);
    let dir = tempfile::tempdir().unwrap();
    let mut joiner = app_with(l1, engine, fx.params.clone(), dir.path(), test_options());
    assert_eq!(
        offer(&mut joiner, &snapshot, &trusted).await.unwrap(),
        response::OfferSnapshot::Accept
    );
    assert_eq!(
        apply(&mut joiner, &chunk).await.unwrap(),
        applied(ApplySnapshotChunkResult::Accept)
    );
    assert_eq!(info(&mut joiner).await.unwrap().last_block_app_hash.as_bytes(), &trusted[..]);
    for (req, resp) in &decided[1..] {
        assert_eq!(&finalize(&mut joiner, req.clone()).await.expect("finalizes"), resp);
        commit(&mut joiner).await.expect("commits");
    }
    let (synced, executed) = (joiner.state().unwrap(), producer.state().unwrap());
    let mut expected = executed.clone();
    expected.execution_floor = synced.execution_floor;
    assert_eq!(synced, &expected);
}
