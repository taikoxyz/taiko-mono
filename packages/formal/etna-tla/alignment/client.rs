//! ABCI observations for the shared Etna model. Loaded only in the archived test crate.
use super::{proposal::*, *};
use crate::{
    l1::{L1Error, RawL1Header, layout::inbox},
    test_utils::{GenesisSpec, InboxStorage, L1Call, inbox_words_state, l1_header},
};
use alloy_primitives::{B256, U256};

mod anchor;
mod anchor_time;
mod ballot;
mod fallback;
mod generation;
mod late_wire;
mod limit;
mod pressure;
mod progress;
mod recovered;
mod restart;
mod roster_wire;
mod rotation;
mod snapshot;
mod startup;
mod successor;
mod unzen_start;
mod upgrade;
mod wait;
mod wait_wire;

type Node = App<MockL1, MockEngine>;
type Row = [u64; 8];

// serve_with takes an address, not a listener. Reserve future workers' ports
// without listening so an early reconnect cannot succeed on a placeholder.
struct AbciPort(tokio::net::TcpSocket);

impl AbciPort {
    fn reserve() -> Self {
        let socket = tokio::net::TcpSocket::new_v4().unwrap();
        socket.bind(([127, 0, 0, 1], 0).into()).unwrap();
        Self(socket)
    }

    fn address(&self) -> String {
        format!("tcp://{}", self.0.local_addr().unwrap())
    }
}

pub(super) fn abci_address() -> String {
    AbciPort::reserve().address()
}

// Both stock servers treat EOF before the first length byte as a clean
// disconnect. This probe never queues an ABCI request or triggers an Echo.
pub(super) async fn wait_abci(address: &str) {
    use std::{io::ErrorKind, net::SocketAddrV4, time::Duration};
    let addr: SocketAddrV4 = address.strip_prefix("tcp://").unwrap().parse().unwrap();
    assert!(addr.ip().is_loopback() && addr.port() != 0);
    tokio::time::timeout(Duration::from_secs(5), async {
        loop {
            match tokio::net::TcpStream::connect(addr).await {
                Ok(_) => break,
                Err(e) if e.kind() == ErrorKind::ConnectionRefused => {
                    tokio::time::sleep(Duration::from_millis(5)).await;
                }
                Err(e) => panic!("connecting to {address}: {e}"),
            }
        }
    })
    .await
    .unwrap_or_else(|_| panic!("ABCI readiness timeout at {address}"));
}

// A staged crate can predate another build in a shared Cargo target.
// Report the path baked into the test binary, independent of its runtime cwd.
#[test]
fn staged_workspace() {
    println!("ETNA-WORKSPACE {}", env!("CARGO_MANIFEST_DIR"));
}

#[test]
#[ignore = "paired with replays that require --ignored"]
fn staged_workspace_ignored() {
    staged_workspace();
}

// A generation's first proposal uses the time in its record. Only later BFT
// samples in this fixture use a two-second step after the parent.
fn timed_proposal(app: &Node) -> (request::PrepareProposal, u64) {
    let state = app.state().unwrap();
    let time = if state.has_generation_commit() {
        bft_time(app)
    } else {
        let doc = app.store.load_original_genesis().unwrap().unwrap();
        let initial = doc.genesis_time.parse::<tendermint::Time>().unwrap();
        assert_eq!(
            initial,
            tendermint::Time::from_unix_timestamp(initial.unix_timestamp(), 0).unwrap()
        );
        u64::try_from(initial.unix_timestamp()).unwrap()
    };
    let mut req = prepare_req(app, next_height(app), time);
    req.next_validators_hash =
        etna_core::comet::validators::Validators::from_members(&state.next_validators)
            .unwrap()
            .hash();
    (req, time)
}

// At a new generation there is no last commit. Drive both proposal
// requests from the same clock sample.
async fn first_request(app: &mut Node) -> request::ProcessProposal {
    assert!(!app.state().unwrap().has_generation_commit());
    let (request, time) = timed_proposal(app);
    let txs = prepare(app, request).await;
    assert_eq!(txs.len(), 1);
    let proposal = process_req(app, next_height(app), time, txs);
    assert_eq!(process(app, proposal.clone()).await, response::ProcessProposal::Accept);
    proposal
}

// Fixture genesis is L2 0 at L1 64. Keep the two height domains separate.
fn committed(app: &Node) -> [u64; 3] {
    let state = app.state().unwrap();
    assert_eq!(app.store.load().unwrap().as_ref(), Some(state));
    assert!(app.pending.is_none());
    let checkpoint = app.store.load_at(state.anchor.inbox.last_checkpoint_height).unwrap().unwrap();
    assert_eq!(state.anchor.inbox.last_checkpoint_hash, checkpoint.parent.hash);
    let l1 = app.l1().state();
    assert_eq!(state.anchor.hash, l1.headers[&state.anchor.number].hash());
    [
        state.last_height + 39,
        state.anchor.number + 35,
        state.anchor.inbox.last_checkpoint_height + 39,
    ]
}

fn snapshot(app: &Node, step: u64, status: u64) -> Row {
    let [head, anchor, cut] = committed(app);
    let target = app.trust.target.as_ref().unwrap();
    assert_eq!(target.l1_hash, app.l1().state().headers[&target.l1_number].hash());
    [
        step,
        status,
        head,
        anchor,
        cut,
        target.height + 39,
        target.l1_number + 35,
        u64::from(app.trust.is_ready()),
    ]
}

fn landed(app: &Node, fx: &Fixture, height: u64) -> InboxStorage {
    let state = app.store.load_at(height).unwrap().unwrap();
    InboxStorage {
        last_checkpoint_comet_hash: state.last_comet_hash,
        ..fx.inbox_at_checkpoint(height, state.parent.hash)
    }
}

// Prove the new target and the landing record under the same state root.
// Mode 9 changes just the record's EL word, leaving slot 254 untouched.
fn publish(app: &Node, fx: &Fixture, mode: u64, el: B256, comet: B256) {
    let other = B256::repeat_byte(0xc4);
    assert!(el != other && comet != other);
    let input = InboxStorage {
        last_checkpoint_comet_hash: if matches!(mode, 8 | 10) { other } else { comet },
        ..fx.inbox_at_checkpoint(3, if mode == 8 { other } else { el })
    };
    advance(app.l1(), fx, 68, &input, (mode == 9).then_some(other));
}

// Record the previous landing explicitly. Inclusion alone leaves finality unchanged.
fn insert(
    l1: &MockL1,
    fx: &Fixture,
    number: u64,
    input: &InboxStorage,
    previous: u64,
    record_el: Option<B256>,
) -> RawL1Header {
    assert!(previous < input.last_checkpoint_height);
    let mut words = input.slots();
    let [parent, record, _] = inbox::landing_record_slots(input.last_checkpoint_height);
    words.push((parent, U256::from(previous)));
    if let Some(el) = record_el {
        words.push((record, el.into()));
    }
    l1.insert_block(
        l1_header(number, Fixture::l1_timestamp(number)),
        inbox_words_state(fx.params.inbox, words),
    )
}

// In the initial fixture only height 1 has landed after genesis.
fn advance(
    l1: &MockL1,
    fx: &Fixture,
    number: u64,
    input: &InboxStorage,
    record_el: Option<B256>,
) -> RawL1Header {
    let previous = u64::from(input.last_checkpoint_height > 1);
    let header = insert(l1, fx, number, input, previous, record_el);
    l1.set_finalized(number);
    header
}

// Exercise the real trust worker and require a fresh read at the expected L1 block.
pub(super) async fn read_record(
    app: &mut Node,
    missing: bool,
    height: u64,
    pin: u64,
) -> Result<(), AbciError> {
    let slots = inbox::landing_record_slots(height);
    app.l1().state().calls.clear();
    app.l1().state().proof_fail_slot =
        missing.then(|| (slots[0], L1Error::Rpc("record unavailable".into())));
    let result = app.refresh_trust().await;
    app.l1().state().proof_fail_slot = None;
    let reads = app.l1().calls().into_iter().filter_map(|call| match call {
        L1Call::AccountWitness { slots: read, block, .. }
            if slots.iter().all(|s| read.contains(s)) =>
        {
            Some(block)
        }
        _ => None,
    });
    assert_eq!(reads.collect::<Vec<_>>(), [pin]);
    result
}

// Poll once without the full record, then retry at the original L1 block.
async fn poll_target(app: &mut Node, missing: bool) -> u64 {
    let result = read_record(app, missing, 3, 68).await;
    let target = app.trust.target.as_ref().unwrap();
    match result {
        Ok(()) if missing => {
            assert!(target.comet_hash.is_none());
            assert!(app.trust.reason.as_ref().unwrap().contains("record unavailable"));
            7
        }
        Ok(()) => {
            assert!(app.trust.is_ready());
            assert!(app.trust.reason.is_none());
            assert_eq!(target.comet_hash, Some(app.state().unwrap().last_comet_hash));
            9
        }
        Err(AbciError::SafetyHalt(msg)) if !missing => {
            if msg.contains("invalid checkpoint landing record") {
                10
            } else if msg.contains("committed checkpoint hash mismatch at 3") {
                11
            } else if msg.contains("committed checkpoint Comet hash mismatch at 3") {
                12
            } else {
                panic!("unexpected halt {msg}");
            }
        }
        other => panic!("unexpected refresh {other:?}"),
    }
}

fn checkpoint_proposal(app: &Node, fx: &Fixture, mode: u64) -> crate::envelope::EtnaEnvelope {
    let mut cut = match mode {
        4 | 6 => landed(app, fx, 2),
        5 => fx.inbox_with(3),
        7..=10 | 25 => landed(app, fx, 1),
        _ => panic!("unknown checkpoint input {mode}"),
    };
    if mode == 6 {
        cut.last_checkpoint_hash = B256::repeat_byte(0xc4);
        assert_ne!(cut.last_checkpoint_hash, app.state().unwrap().parent.hash);
    }
    if mode == 5 {
        cut.last_checkpoint_comet_hash = B256::repeat_byte(0x55);
    }
    advance(app.l1(), fx, 66, &cut, None);
    hand_envelope(app, Some(fx.anchor_witness(app.l1(), 66)))
}

fn checkpoint_status(app: &Node, verdict: response::ProcessProposal) -> u64 {
    match (verdict, app.halt.as_deref()) {
        (response::ProcessProposal::Accept, None) => 1,
        (response::ProcessProposal::Reject, Some("checkpoint_above_parent")) => 5,
        (response::ProcessProposal::Reject, Some("checkpoint_conflict")) => 6,
        other => panic!("unexpected ProcessProposal {other:?}"),
    }
}

// Step 8 has already authenticated the new target. On retry the L1 adapter
// reports another block number for the pinned header, before reading the proof.
async fn wrong_pin(app: &mut Node) -> u64 {
    let l1 = app.l1.clone();
    let mismatch = L1Error::HeaderNumberMismatch { requested: 68, got: 67 };
    l1.state().calls.clear();
    l1.state().header_fail = Some(mismatch.clone());
    let result = app.refresh_trust().await;
    l1.state().header_fail = None;
    assert_eq!(l1.calls(), [L1Call::Finalized, L1Call::Header(68)]);
    let Err(AbciError::SafetyHalt(reason)) = result else {
        panic!("unexpected pinned read {result:?}");
    };
    assert!(reason.contains(&mismatch.to_string()));
    assert!(app.trust.target.as_ref().unwrap().comet_hash.is_none());
    13
}

async fn checkpoint(app: &mut Node, fx: &Fixture, mode: u64, steps: &[u64]) -> Vec<Row> {
    let x = checkpoint_proposal(app, fx, mode);
    let el = x.block.header.hash_slow();
    if mode == 4 {
        app.refresh_trust().await.unwrap();
    }
    assert_eq!(steps[0], 7);
    let before = app.engine().calls().len();
    let (verdict, req) = judge(app, &x).await;
    let comet = B256::from_slice(req.hash.as_bytes());
    let status = checkpoint_status(app, verdict);
    // Proposal rejection alone does not record a fatal error. Poll the
    // authenticated checkpoint separately to distinguish pending from fatal.
    assert!(app.store.fatal_evidence().unwrap().is_none());
    if matches!(mode, 5 | 6) {
        assert!(app.verdicts.0.is_empty());
        assert_eq!(app.engine().calls().len(), before);
        match app.refresh_trust().await {
            Ok(()) => assert!(app.trust.reason.as_ref().unwrap().contains("below the checkpoint")),
            Err(AbciError::SafetyHalt(msg)) => {
                assert!(msg.contains("committed checkpoint hash mismatch at 2"));
            }
            other => panic!("unexpected trust check {other:?}"),
        }
    }
    assert_eq!(app.store.fatal_evidence().unwrap().is_some(), status == 6);
    let mut rows = vec![snapshot(app, 7, status)];
    for &action in &steps[1..] {
        let result = match action {
            8 => {
                publish(app, fx, mode, el, comet);
                poll_target(app, true).await
            }
            9 => {
                let before = app.engine().calls().len();
                match finalize(app, finalize_req(&req)).await {
                    Ok(_) => {
                        commit(app).await.unwrap();
                        let state = app.state().unwrap();
                        assert_eq!(state.parent.hash, el);
                        assert_eq!(state.last_comet_hash, comet);
                        3
                    }
                    Err(AbciError::SafetyHalt(msg)) => {
                        assert!(msg.contains("decided checkpoint hash mismatch at 3"));
                        assert_eq!(app.engine().calls().len(), before);
                        8
                    }
                    other => panic!("unexpected FinalizeBlock {other:?}"),
                }
            }
            10 if mode == 25 => wrong_pin(app).await,
            10 => poll_target(app, false).await,
            11 => poll_target(app, true).await,
            _ => panic!("unknown action {action}"),
        };
        assert_eq!(app.store.fatal_evidence().unwrap().is_some(), matches!(result, 8 | 10..=13));
        rows.push(snapshot(app, action, result));
    }
    rows
}

// Keep the Rust schedules independent of the inputs exported by TLC.
pub(super) fn schedules(independent: Vec<Vec<u64>>) -> Vec<Vec<u64>> {
    match std::env::var("ETNA_CLIENT_CASES") {
        Ok(input) => serde_json::from_str(&input).unwrap(),
        Err(std::env::VarError::NotPresent) => independent,
        Err(error) => panic!("{error}"),
    }
}

async fn trusted_prefix(fx: &Fixture, dir: &std::path::Path) -> Node {
    let mut app = initialized(fx, dir).await;
    step(&mut app).await;
    fx.advance_l1(app.l1(), 65, &landed(&app, fx, 1));
    step(&mut app).await;
    app.refresh_trust().await.unwrap();
    assert_eq!(snapshot(&app, 0, 0), [0, 0, 41, 100, 40, 40, 100, 1]);
    app
}

#[tokio::test(start_paused = true)]
async fn replay() {
    let cases = schedules(vec![
        vec![1, 1, 4],
        vec![2, 1, 5],
        vec![3, 1, 2],
        vec![1, 1, 3],
        vec![3, 1, 6],
        vec![4, 7],
        vec![5, 7],
        vec![6, 7],
        vec![7, 7, 8, 9, 10],
        vec![8, 7, 8, 9],
        vec![8, 7, 9, 8, 10],
        vec![9, 7, 9, 8, 10],
        vec![10, 7, 8, 9, 10],
        vec![7, 7, 9, 8, 11, 10],
        vec![25, 7, 8, 9, 10],
        vec![25, 7, 9, 8, 11, 10],
        vec![11, 11, 12, 13, 14, 12, 13, 14, 12, 13, 14],
        vec![12, 11, 12, 13, 14, 12, 13, 14],
        vec![13, 11, 12, 13, 14, 12, 14],
        vec![13, 11, 12, 14, 13, 12, 13, 14],
        vec![13, 11, 14, 12, 13, 14],
        vec![14, 15, 16, 18, 19],
        vec![15, 16, 17, 18, 19],
        vec![16, 15, 16, 18, 19],
        vec![17, 16, 18, 19, 20, 21, 22],
        vec![18, 16, 18, 19, 20, 21, 22, 23, 24, 25, 21, 22, 26, 27],
        vec![19, 16, 18, 19, 20, 21, 22, 26, 27, 23, 24, 25, 28],
        vec![20, 16, 18, 19, 20, 21, 22, 26, 23, 29, 27, 24, 25, 28],
        vec![20, 16, 18, 19, 20, 21, 22, 26, 23, 24, 25, 29, 27, 28],
        vec![20, 16, 18, 19, 20, 21, 22, 26, 23, 29, 24, 25, 27, 28],
        vec![21, 16, 18, 19, 20, 21, 22, 26, 23, 29, 27, 24, 25, 30, 31, 35, 36],
        vec![22, 16, 18, 19, 20, 21, 22, 26, 23, 29, 27, 24, 25, 32, 33, 35, 36],
        vec![23, 16, 18, 19, 20, 21, 22, 26, 23, 29, 27, 24, 25, 34, 35, 36],
        vec![24, 16, 18, 19, 20, 21, 22, 26, 27, 23, 24, 25, 35, 36],
    ]);
    for case in cases {
        let (&mode, steps) = case.split_first().unwrap();
        let mut spec = GenesisSpec::new(1);
        match mode {
            1..=10 | 14..=20 | 25 => {}
            11 => spec.params.unsettled_limit = 1,
            12 | 13 => spec.params.unsettled_limit = 2,
            21..=24 => spec.params.unsettled_limit = 5,
            _ => panic!("unknown input {mode}"),
        }
        let fx = Fixture::build(spec);
        let dir = tempfile::tempdir().unwrap();
        let mut app = trusted_prefix(&fx, dir.path()).await;
        let rows = match mode {
            1..=3 => serde_json::to_string(&anchor::replay(&mut app, &fx, mode, steps).await),
            4..=10 | 25 => serde_json::to_string(&checkpoint(&mut app, &fx, mode, steps).await),
            11..=13 => serde_json::to_string(&pressure::replay(&mut app, &fx, mode, steps).await),
            _ => serde_json::to_string(&fallback::replay(&mut app, &fx, mode, steps).await),
        };
        println!("ETNA [{mode},{}]", rows.unwrap());
    }
}
