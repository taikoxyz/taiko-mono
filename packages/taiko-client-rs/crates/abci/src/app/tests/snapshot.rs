//! State sync: the snapshots a node serves and the `OfferSnapshot` and `ApplySnapshotChunk`
//! answers of a joining node (DATA-5.4).

use alloy_consensus::Header;
use alloy_primitives::{B256, Bytes, keccak256};
use tendermint::abci::{response::ApplySnapshotChunkResult, types::Snapshot};
use tendermint_proto::v0_38::abci as pb;

use super::{
    finalize::{multi_height_run_of, short_limit},
    proposal::{MAX_TX_BYTES, commit, finalize, finalize_req, judge, propose},
    recovery_init::document,
    *,
};
use crate::{
    app::SNAPSHOT_FORMAT,
    l1::L1Error,
    recovery::RecoveryWitness,
    store::SNAPSHOT_TRUST_DEPTH,
    test_utils::{
        TestState, extended_commit_info, filler_accounts, inbox_account, init_chain_request,
        l1_header, recovery_fixture, test_options,
    },
    valstate::{self, ValState},
};
use alloy_rlp::Decodable;

/// The checkpoint the joining node syncs at.
pub(super) const S: u64 = 10;

/// The heights the producer decides: its anchors land every height through S + 17, so [`S`] is the
/// newest checkpoint it serves.
const PRODUCER_HEIGHTS: u64 = S + SNAPSHOT_TRUST_DEPTH + 1;

/// A node after [`PRODUCER_HEIGHTS`] heights, its decided blocks, and the snapshot it serves at
/// [`S`].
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
        let (mut app, decided) = multi_height_run_of(fx, dir.path(), PRODUCER_HEIGHTS).await;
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

/// The heights `app` lists as snapshots, in its order.
async fn served(app: &mut App<MockL1, MockEngine>) -> Vec<u64> {
    list(app).await.iter().map(|snapshot| snapshot.height.value()).collect()
}

/// A served snapshot restores the state a node that executed every block holds: the same app
/// hash after s, the same responses from s + 1 on, where the set that signs s comes from the
/// decided LastCommit, and the same state at the head.
#[tokio::test]
async fn a_served_snapshot_restores_the_executed_state() {
    let fx = short_limit();
    let mut p = Producer::run(&fx).await;
    // Landings at every height through 27: only checkpoints with one at least 17 above them are
    // listed, newest first, at most the 10 stock CometBFT offers.
    assert_eq!(served(&mut p.app).await, (1..=S).rev().collect::<Vec<_>>());
    assert_eq!(p.app.status().unwrap().served_snapshots, (1..=S).rev().collect::<Vec<_>>());
    assert_eq!((p.snapshot.format, p.snapshot.chunks), (1, 1));
    assert_eq!(p.snapshot.hash, keccak256(&p.chunk).to_vec());
    assert!(load(&mut p.app, S, 2, 0).await.is_empty());
    assert!(load(&mut p.app, S, SNAPSHOT_FORMAT, 1).await.is_empty());
    assert!(load(&mut p.app, S + 1, SNAPSHOT_FORMAT, 0).await.is_empty(), "landed, not usable");

    let dir = tempfile::tempdir().unwrap();
    let mut app = p.joiner(&fx, dir.path(), S);
    assert!(served(&mut app).await.is_empty());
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
    assert!(served(&mut app).await.is_empty(), "no landing it knows stands 17 above s");

    for (req, resp) in &p.decided[usize::try_from(S).unwrap()..] {
        let height = req.height.value();
        assert_eq!(&finalize(&mut app, req.clone()).await.expect("finalizes"), resp, "{height}");
        commit(&mut app).await.expect("commits");
    }
    assert_eq!(served(&mut app).await, [S]);
    assert_eq!(load(&mut app, S, SNAPSHOT_FORMAT, 0).await, p.chunk, "it serves s on");
    let (synced, executed) = (app.state().unwrap(), p.app.state().unwrap());
    let mut expected = executed.clone();
    expected.execution_floor = synced.execution_floor;
    expected.snapshot_checkpoints.retain(|checkpoint| checkpoint.height >= S);
    assert_eq!(synced, &expected);
}

/// `/status` reports only the snapshots `ListSnapshots` lists: none while the node cannot
/// rebuild their chunks, as without its original genesis document.
#[tokio::test]
async fn status_reports_only_the_snapshots_the_node_can_serve() {
    let fx = short_limit();
    let mut p = Producer::run(&fx).await;
    let path = p.app.store.original_genesis_path();
    std::fs::rename(&path, path.with_extension("aside")).unwrap();
    assert!(served(&mut p.app).await.is_empty());
    assert!(p.app.status().unwrap().served_snapshots.is_empty());
}

/// A joiner state-synced at [`S`] from `p`, its own L1 as the producer saw it when it proposed
/// s + 1, and the producer's decided block s + 1.
async fn synced_at_s(
    fx: &Fixture,
    p: &Producer,
    dir: &std::path::Path,
) -> (App<MockL1, MockEngine>, request::FinalizeBlock) {
    let (decided, _) = p.decided[usize::try_from(S).unwrap()].clone();
    assert_eq!(decided.height.value(), S + 1);
    assert!(!decided.decided_last_commit.votes.is_empty(), "the LastCommit names the set");
    let mut app = p.joiner(fx, dir, S);
    offer(&mut app, &p.snapshot, &p.app_hash(S)).await.unwrap();
    apply(&mut app, &p.chunk).await.unwrap();
    app.l1().set_finalized(fx.genesis.l1_0 + S);
    (app, decided)
}

/// A validator that enters consensus right after state sync proposes block s + 1 as the producer
/// did: `PrepareProposal` takes the set that signs s from the LastCommit, as `FinalizeBlock` does.
#[tokio::test]
async fn the_first_proposal_after_state_sync_names_the_signers_of_s_from_the_last_commit() {
    let fx = short_limit();
    let p = Producer::run(&fx).await;
    let dir = tempfile::tempdir().unwrap();
    let (mut app, decided) = synced_at_s(&fx, &p, dir.path()).await;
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
}

/// A node that enters consensus right after state sync accepts the producer's block s + 1:
/// `ProcessProposal` takes the set that signs s from the LastCommit, as `FinalizeBlock` does.
#[tokio::test]
async fn the_first_block_after_state_sync_is_accepted_with_the_signers_of_s_from_the_last_commit() {
    let fx = short_limit();
    let p = Producer::run(&fx).await;
    let dir = tempfile::tempdir().unwrap();
    let (mut app, decided) = synced_at_s(&fx, &p, dir.path()).await;
    let req = request::ProcessProposal {
        txs: decided.txs.clone(),
        proposed_last_commit: Some(decided.decided_last_commit.clone()),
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

/// A generation-1 producer that recovered at c = 6, its decided blocks from c + 1 on, and its
/// store.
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

    /// The snapshot it serves at `s`, its chunk and the app hash after `s`.
    async fn snapshot(&mut self, s: u64) -> (pb::Snapshot, Vec<u8>, Bytes) {
        assert!(served(&mut self.app).await.contains(&s), "a snapshot at {s}");
        let chunk = load(&mut self.app, s, SNAPSHOT_FORMAT, 0).await;
        let snapshot = pb::Snapshot { height: s, ..snapshot_of(&chunk) };
        let (req, resp) = &self.decided[usize::try_from(s - 7).unwrap()];
        assert_eq!(req.height.value(), s);
        (snapshot, chunk, resp.app_hash.as_bytes().to_vec().into())
    }

    /// A fresh node whose own L1 is the producer's and whose EL holds the producer's blocks `from`
    /// through `s`, with the state at s.
    fn joiner(&self, dir: &std::path::Path, from: u64, s: u64) -> App<MockL1, MockEngine> {
        let (_, l1, _, _) = recovery_fixture(1, 6, 1);
        {
            let from = self.app.l1().state();
            let mut to = l1.state();
            to.headers.extend(from.headers.clone());
            to.states.extend(from.states.clone());
            to.finalized = from.finalized;
        }
        let chain: Vec<Header> =
            self.app.engine().state().chain.range(from..=s).map(|(_, h)| h.clone()).collect();
        let engine = MockEngine::with_chain(chain);
        let hash = engine.state().chain[&s].hash_slow();
        engine.state().historical_state.insert(hash);
        app_with(l1, engine, self.fx.params.clone(), dir, test_options())
    }

    /// Finalizes and commits the producer's blocks above `s` on `app`, expecting its responses,
    /// and checks that `app` then holds the producer's state.
    async fn replay_above(&self, app: &mut App<MockL1, MockEngine>, s: u64) {
        for (req, resp) in &self.decided[usize::try_from(s - 6).unwrap()..] {
            assert_eq!(&finalize(app, req.clone()).await.expect("finalizes"), resp);
            commit(app).await.expect("commits");
        }
        let (synced, executed) = (app.state().unwrap(), self.app.state().unwrap());
        let mut expected = executed.clone();
        expected.execution_floor = synced.execution_floor;
        expected.snapshot_checkpoints.retain(|checkpoint| checkpoint.height >= s);
        assert_eq!(synced, &expected);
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

/// A recovery generation restores the same way, its fixed start c and genesis document checked
/// against its recovery witness: a joiner at s = c + 1 finalizes the later blocks as the producer
/// did. A chunk whose genesis document carries another block c or c − 1 is rejected.
#[tokio::test]
async fn a_recovery_generation_snapshot_restores_the_executed_state() {
    // The landing of 24 makes s = 7 usable.
    let mut p = RecoveryProducer::run(25).await;
    let s = 7;
    assert_eq!(served(&mut p.app).await, [s]);
    let (snapshot, chunk, trusted) = p.snapshot(s).await;

    let forged = |edit: fn(&mut RecoveryWitness)| {
        edited(&chunk, |json| {
            let witness: Bytes =
                serde_json::from_value(json["genesis"]["app_state"]["witness"].clone()).unwrap();
            let mut w = RecoveryWitness::decode(&mut &witness[1..]).unwrap();
            edit(&mut w);
            let forged = Bytes::from([&[1u8][..], &alloy_rlp::encode(&w)].concat());
            json["genesis"]["app_state"]["witness"] = serde_json::to_value(forged).unwrap();
        })
    };
    let forged_c = forged(|w| w.el_header.gas_used += 1);
    let forged_parent = forged(|w| w.parent_headers[0].timestamp += 1);
    for (index, chunk) in [forged_c, forged_parent].iter().enumerate() {
        let dir = tempfile::tempdir().unwrap();
        let mut joiner = p.joiner(dir.path(), 0, s);
        let snapshot = pb::Snapshot { height: s, ..snapshot_of(chunk) };
        offer(&mut joiner, &snapshot, &trusted).await.unwrap();
        let rejected = applied(ApplySnapshotChunkResult::RejectSnapshot);
        assert_eq!(apply(&mut joiner, chunk).await.unwrap(), rejected, "case {index}");
        assert!(joiner.state().is_none(), "case {index}");
    }

    let dir = tempfile::tempdir().unwrap();
    let mut joiner = p.joiner(dir.path(), 0, s);
    assert_eq!(
        offer(&mut joiner, &snapshot, &trusted).await.unwrap(),
        response::OfferSnapshot::Accept
    );
    assert_eq!(
        apply(&mut joiner, &chunk).await.unwrap(),
        applied(ApplySnapshotChunkResult::Accept)
    );
    assert_eq!(info(&mut joiner).await.unwrap().last_block_app_hash.as_bytes(), &trusted[..]);
    p.replay_above(&mut joiner, s).await;
}

/// More than 255 blocks above c, past the unsettled limit, the EL a joiner installs holds neither
/// c − 1 nor c. Its start takes the generation's genesis document, which embeds both, from a copy
/// the operator placed in the store, checked against own finalized L1; state sync then restores
/// as for any snapshot.
#[tokio::test]
async fn a_recovery_generation_joins_by_state_sync_without_the_el_blocks_at_c() {
    let s = 262;
    let latest = s + SNAPSHOT_TRUST_DEPTH;
    let mut p = RecoveryProducer::run(latest + 1).await;
    let (snapshot, chunk, trusted) = p.snapshot(s).await;
    let floor = crate::app::start::header_floor(6, s, p.fx.params.unsettled_limit);
    assert_eq!(floor, 7, "the header floor is above c");
    let chain = p.app.engine().state().chain.clone();
    let landed = |height: u64, parent: u64| (height, parent, chain[&height].hash_slow());
    let joiner = |dir: &std::path::Path| {
        let app = p.joiner(dir, floor, s);
        let number = app.l1().state().finalized + 1;
        let landings = [landed(latest, s), landed(s, s - 1)];
        plant_recovery_l1(
            &p.fx,
            &p.w,
            app.l1(),
            number,
            (latest, chain[&latest].hash_slow()),
            &landings,
        );
        app
    };
    let genesis = p.app.store.load_original_genesis().unwrap().unwrap();

    let dir = tempfile::tempdir().unwrap();
    let app = joiner(dir.path());
    let reason = match app.try_start().await {
        Err(crate::app::start::Blocked::Refuse(reason)) => reason,
        other => panic!("expected a refusal, got {other:?}"),
    };
    assert!(reason.contains("lacks block 5"), "{reason}");
    assert!(reason.contains(&app.store.original_genesis_path().display().to_string()), "{reason}");

    let mut forged = genesis.clone();
    let mut w = p.w.clone();
    w.el_header.gas_used += 1;
    w.finalized_header = w.recovery_header.clone();
    w.finalized_inbox = w.recovery_inbox.clone();
    forged.app_state = crate::genesis::AppStateJson::from(&w);
    app.store.save_original_genesis(&forged).unwrap();
    let reason = match app.try_start().await {
        Err(crate::app::start::Blocked::Refuse(reason)) => reason,
        other => panic!("expected a refusal, got {other:?}"),
    };
    assert!(reason.contains("fails"), "{reason}");

    let dir = tempfile::tempdir().unwrap();
    let mut app = joiner(dir.path());
    app.store.save_original_genesis(&genesis).unwrap();
    let trust = crate::app::start::TrustRoot { height: latest, hash: RECOVERY_COMET_HASH };
    match app.try_start().await {
        Ok(start) => {
            assert_eq!(start, crate::app::start::Start::StateSync { genesis, height: s, trust })
        }
        Err(blocked) => panic!("the start is blocked: {blocked:?}"),
    }
    assert_eq!(
        offer(&mut app, &snapshot, &trusted).await.unwrap(),
        response::OfferSnapshot::Accept
    );
    assert_eq!(apply(&mut app, &chunk).await.unwrap(), applied(ApplySnapshotChunkResult::Accept));
    p.replay_above(&mut app, s).await;
}
