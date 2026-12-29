//! Replay a stored decision through a fresh ABCI worker on the original app store.
use super::*;
use crate::server::{AbciHandler, ServerError, serve_with};
use parent::{States, retained};
use std::{
    collections::BTreeMap,
    sync::{Arc, Mutex},
    time::Duration,
};
use tokio::{sync::oneshot, time::timeout};

type Row = [u64; 8];
type Decisions = BTreeMap<u64, (request::FinalizeBlock, response::FinalizeBlock)>;

// The first worker sees the original Go decisions at all three heights.
struct Live {
    app: Node,
    fx: Fixture,
    case: [u64; 3],
    decisions: Decisions,
    accepted: Option<request::ProcessProposal>,
    stopped: Option<oneshot::Sender<Interrupted>>,
}

struct Interrupted {
    l1: MockL1,
    engine: MockEngine,
    canonical: BTreeMap<u64, alloy_consensus::Header>,
    original: States,
    expected: States,
    decisions: Decisions,
    loss: Row,
}

pub(super) async fn next_block(app: &mut Node, fx: &Fixture) -> String {
    poll(app, false, 1).await;
    assert_eq!(committed(app), [44, 101, 40]);
    advance(app.l1(), fx, 68, &landed(app, fx, 3), None);
    let block = hand_envelope(app, Some(fx.anchor_witness(app.l1(), 68)));
    let request = process_req(app, 6, bft_time(app), vec![block.encode()]);
    handshake::proposal(&request).to_string()
}

impl Live {
    async fn lose_parent(&mut self, req: request::FinalizeBlock) -> AbciError {
        let [mode, answer, _] = self.case;
        let app = &mut self.app;
        assert!(app.trust.is_ready());
        let proposal = self.accepted.take().unwrap();
        assert_eq!(proposal.hash, req.hash);
        let child = app.verdicts.get(&req.hash).unwrap().block.header.hash_slow();
        let original = retained(&app.store);
        let canonical = app.engine().state().chain.clone();

        // Run a control with its own store, L1 and EL. Reuse the real block ID,
        // time and commit from Comet, including the cached live verdict path.
        let dir = tempfile::tempdir().unwrap();
        let store = Store::new(dir.path().to_path_buf());
        for state in original.values() {
            store.save(state).unwrap();
        }
        let l1 = restart_l1(&self.fx, &landed(app, &self.fx, 1));
        let mut control =
            App::new(l1, app.engine().reopen(), app.params.clone(), store, test_options()).unwrap();
        control.align_startup().await.unwrap();
        poll(&mut control, false, 1).await;
        advance(control.l1(), &self.fx, 68, &landed(app, &self.fx, 3), None);
        assert_eq!(process(&mut control, proposal).await, response::ProcessProposal::Accept);
        let response = finalize(&mut control, req.clone()).await.unwrap();
        commit(&mut control).await.unwrap();
        assert_eq!(committed(&control), [45, 103, 42]);
        assert_eq!(control.state().unwrap().parent.hash, child);
        self.decisions.insert(6, (req.clone(), response));

        {
            let mut el = app.engine().state();
            el.require_payload_parent = true;
            el.calls.clear();
            el.chain.remove(&5).unwrap();
            for hash in [child, original[&5].parent.hash] {
                el.known.remove(&hash).unwrap();
                assert!(el.historical_state.remove(&hash));
            }
            if answer == 5 {
                el.header_script.push_back(Err(parent::unavailable()));
            }
        }
        let error = finalize(app, req).await.unwrap_err();
        assert!(matches!(error, AbciError::ExecutionLost(5)));
        assert_eq!(app.state(), Some(&original[&5]));
        assert_eq!(retained(&app.store), original);
        assert!(app.pending.is_none() && app.store.fatal_evidence().unwrap().is_none());
        let probes = app
            .engine()
            .state()
            .calls
            .iter()
            .filter(|call| matches!(call, EngineCall::HeaderByNumber(5)))
            .count() as u64;
        // reopen() drops transient mock scripts. Carry only the database across
        // worker exit and configure the startup inputs on the new EL below.
        let l1 = MockL1::default();
        *l1.state() = std::mem::take(&mut *app.l1().state());
        let stopped = Interrupted {
            l1,
            engine: app.engine().reopen(),
            canonical,
            original,
            expected: retained(&control.store),
            decisions: std::mem::take(&mut self.decisions),
            loss: observe(app, mode, 1, probes),
        };
        assert!(self.stopped.take().unwrap().send(stopped).is_ok());
        error
    }
}

impl AbciHandler for Live {
    async fn handle_request(&mut self, req: Request) -> Result<Response, AbciError> {
        match req {
            Request::Echo(e) if e.message == "next" => {
                let message = next_block(&mut self.app, &self.fx).await;
                Ok(Response::Echo(response::Echo { message }))
            }
            Request::ProcessProposal(p) => {
                assert!(self.accepted.replace(p.clone()).is_none());
                self.app.handle(Request::ProcessProposal(p)).await
            }
            Request::FinalizeBlock(r) if r.height.value() == 6 => Err(self.lose_parent(r).await),
            Request::FinalizeBlock(r) => {
                let reply = finalize(&mut self.app, r.clone()).await?;
                assert!(self.decisions.insert(r.height.value(), (r, reply.clone())).is_none());
                Ok(Response::FinalizeBlock(reply))
            }
            other => self.app.handle(other).await,
        }
    }
}

struct Replaying {
    app: Node,
    mode: u64,
    original: States,
    expected: States,
    decisions: Decisions,
    rows: Arc<Mutex<Vec<Row>>>,
    persisted45: bool,
}

// After the interrupted Go child exits, its parent requests a new worker.
// Move the only app out of this handler. The old socket can only flush.
struct Interruptible {
    worker: Option<Replaying>,
    handoff: Option<oneshot::Sender<Replaying>>,
}

impl AbciHandler for Interruptible {
    async fn align_before_serving(&mut self) -> Result<(), AbciError> {
        self.worker.as_mut().unwrap().align_before_serving().await
    }

    async fn handle_request(&mut self, req: Request) -> Result<Response, AbciError> {
        match req {
            Request::Echo(e) if e.message == "restart" => {
                let worker = self.worker.take().unwrap();
                let cut = observe(&worker.app, worker.mode, 7, 0);
                worker.rows.lock().unwrap().push(cut);
                assert!(self.handoff.take().unwrap().send(worker).is_ok());
                Ok(Response::Echo(response::Echo { message: e.message }))
            }
            Request::Flush if self.worker.is_none() => Ok(Response::Flush),
            other => self.worker.as_mut().unwrap().handle_request(other).await,
        }
    }
}

fn observe(app: &Node, mode: u64, event: u64, count: u64) -> Row {
    let heights = app.store.state_heights().unwrap();
    assert!(app.store.fatal_evidence().unwrap().is_none());
    [
        mode,
        event,
        app.state().unwrap().last_height + 39,
        heights.last().unwrap() + 39,
        app.pending.as_ref().map_or(0, |s| s.last_height + 39),
        heights.first().unwrap() + 39,
        0,
        count,
    ]
}

impl AbciHandler for Replaying {
    async fn align_before_serving(&mut self) -> Result<(), AbciError> {
        let disk = if self.persisted45 { &self.expected } else { &self.original };
        assert_eq!(self.app.state(), Some(disk.last_key_value().unwrap().1));
        assert!(self.app.pending.is_none());
        self.app.align_startup().await?;
        assert_eq!(&retained(&self.app.store), disk);
        Ok(())
    }

    async fn handle_request(&mut self, req: Request) -> Result<Response, AbciError> {
        let app = &mut self.app;
        assert!(!app.trust.is_ready() && app.verdicts.0.is_empty());
        let (reply, event) = match req {
            Request::Flush => return app.handle(Request::Flush).await,
            Request::Info(r) => {
                let reply = app.handle(Request::Info(r)).await?;
                let Response::Info(info) = &reply else { unreachable!() };
                assert_eq!(info.last_block_height.value(), app.state().unwrap().last_height);
                (reply, 2)
            }
            Request::FinalizeBlock(r) => {
                assert!(app.pending.is_none());
                let h = r.height.value();
                assert_eq!(h, app.state().unwrap().last_height + 1);
                let (first, expected) = &self.decisions[&h];
                assert_eq!(&r, first);
                app.engine().state().calls.clear();
                let result = finalize(app, r).await?;
                assert_eq!(&result, expected);
                let saved = if h == 6 { &self.expected } else { &self.original };
                let next = &saved[&h];
                assert_eq!(app.pending.as_ref(), Some(next));
                let el = app.engine().state();
                let calls: Vec<_> = el
                    .calls
                    .iter()
                    .filter(|c| {
                        matches!(c, EngineCall::NewPayload(_) | EngineCall::Forkchoice { .. })
                    })
                    .cloned()
                    .collect();
                assert_eq!(
                    calls,
                    [
                        EngineCall::NewPayload(next.parent.hash),
                        EngineCall::Forkchoice {
                            head: next.parent.hash,
                            safe: B256::ZERO,
                            finalized: next.anchor.inbox.last_checkpoint_hash,
                        },
                    ]
                );
                assert_eq!(el.chain[&h].hash_slow(), next.parent.hash);
                assert!(el.historical_state.contains(&next.parent.hash));
                (Response::FinalizeBlock(result), 3)
            }
            Request::Commit => {
                let result = commit(app).await?;
                assert!(app.pending.is_none());
                self.persisted45 |= app.state().unwrap().last_height == 6;
                (Response::Commit(result), 4)
            }
            other => panic!("unexpected handshake request: {other:?}"),
        };
        let h = app.state().unwrap().last_height;
        let disk = if self.persisted45 { &self.expected } else { &self.original };
        assert_eq!(app.state(), Some(&disk[&h]));
        assert_eq!(&retained(&app.store), disk);
        let mut rows = self.rows.lock().unwrap();
        if event != 2 || matches!(rows.last().unwrap()[1], 1 | 7) {
            rows.push(observe(app, self.mode, event, 0));
        } else {
            assert_eq!(h, 6);
        }
        Ok(reply)
    }
}

async fn replay_again(replay: Replaying, [resume, again_port]: [AbciPort; 2], cut: [u64; 3]) {
    let [height, after, lost] = cut;
    let (handoff, receive) = oneshot::channel();
    let first = Interruptible { worker: Some(replay), handoff: Some(handoff) };
    let again = async {
        let mut next = receive.await.unwrap();
        let h = height - 39;
        let state = next.app.state().unwrap().last_height;
        assert_eq!(state, h - 1 + after);
        assert_eq!(next.app.pending.as_ref().map(|s| s.last_height), (after == 0).then_some(h));
        // Drop the app and its volatile pending state. Keep only the
        // original L1, the EL database and the files written by Commit.
        next.app = parent::restart(next.app).unwrap();
        {
            let mut el = next.app.engine().state();
            el.require_payload_parent = true;
            assert_eq!(el.chain.last_key_value().unwrap().0, &h);
            if lost == 1 {
                let hash = el.chain.remove(&h).unwrap().hash_slow();
                el.known.remove(&hash).unwrap();
                assert!(el.historical_state.remove(&hash));
            }
        }
        let address = again_port.address();
        drop(again_port);
        serve_with(next, &address, |reason: &str| panic!("{reason}")).await
    };
    let socket = resume.address();
    drop(resume);
    let result = tokio::select! {
        done = serve_with(first, &socket, |reason: &str| panic!("{reason}")) => done,
        done = again => done,
    };
    panic!("interrupted replay worker exited: {result:?}");
}

async fn run_case(fx: &Fixture, root: &Path, case: [u64; 3], cut: Option<[u64; 3]>) {
    let [mode, answer, profile] = case;
    assert!(matches!(answer, 3 | 5) && (1..=6).contains(&profile));
    let (app, first, second) = reopen(fx, root, 61).await;
    let steps = cut.as_ref().map_or(&[][..], |spec| &spec[..2]);
    let replay_ports = [AbciPort::reserve(), AbciPort::reserve()];
    let address = handshake::write_case(
        fx,
        root,
        mode,
        steps,
        app.state().unwrap(),
        &first,
        &second,
        Some(&replay_ports),
    );
    let store = app.store.clone();
    let (send, receive) = oneshot::channel();
    let live = Live {
        app,
        fx: fx.clone(),
        case,
        decisions: BTreeMap::new(),
        accepted: None,
        stopped: Some(send),
    };
    let setup = cut.unwrap_or([answer, profile, 0]);
    let rows = Arc::new(Mutex::new(vec![[mode, 0, setup[0], setup[1], setup[2], 0, 0, 0]]));
    let servers = async {
        let result = serve_with(live, &address, |reason: &str| panic!("{reason}")).await;
        assert!(
            matches!(&result, Err(ServerError::WorkerStopped(msg))
            if *msg == AbciError::ExecutionLost(5).to_string()),
            "{result:?}"
        );
        let stopped = receive.await.unwrap();
        let app =
            App::new(stopped.l1, stopped.engine, fx.params.clone(), store.clone(), test_options())
                .unwrap();
        assert_eq!(app.state(), Some(&stopped.original[&5]));
        rows.lock().unwrap().push(stopped.loss);
        parent::layout(&app, &stopped.original, stopped.canonical, profile);
        app.engine().state().require_payload_parent = true;
        let replay = Replaying {
            app,
            mode,
            original: stopped.original,
            expected: stopped.expected,
            decisions: stopped.decisions,
            rows: rows.clone(),
            persisted45: false,
        };
        if let Some(spec) = cut {
            return replay_again(replay, replay_ports, spec).await;
        }
        let resume = replay_ports[0].address();
        drop(replay_ports);
        let result = serve_with(replay, &resume, |reason: &str| panic!("{reason}")).await;
        panic!("replay worker exited: {result:?}");
    };
    let output = tokio::select! {
        _ = servers => unreachable!(),
        output = handshake::run_launcher(root, &case, "TestEtnaResume") => output,
    };
    let stdout = String::from_utf8(output.stdout).unwrap();
    let mut reports = stdout.lines().filter_map(|line| line.strip_prefix("RESUME "));
    let [initial, count, comet, second]: [u64; 4] =
        serde_json::from_str(reports.next().unwrap()).unwrap();
    assert!(reports.next().is_none());
    let mut rows = rows.lock().unwrap();
    let mut cuts = stdout.lines().filter_map(|line| line.strip_prefix("CUT "));
    if cut.is_some() {
        let [start, state, completed]: [u64; 3] =
            serde_json::from_str(cuts.next().unwrap()).unwrap();
        assert_eq!(rows[2][2], start);
        let i = rows.iter().position(|row| row[1] == 7).unwrap();
        rows[i][6] = state;
        rows[i][7] = completed;
        assert_eq!(rows[i + 1][1], 2);
        assert_eq!(rows[i + 1][2], initial);
    } else {
        assert_eq!(rows[2][2], initial);
    }
    assert!(cuts.next().is_none());
    let [_, event, head, disk, 0, floor, ..] = *rows.last().unwrap() else {
        panic!("pending state")
    };
    assert_eq!(event, if initial == 45 { 2 } else { 4 });
    assert_eq!(head, comet);
    rows.push([mode, 5, head, disk, 0, floor, comet, count]);
    rows.push([mode, 6, head, disk, 0, floor, comet, second]);
    println!("ETNA {}", json!(*rows));
}

#[tokio::test]
#[ignore = "requires the staged etna-comet test binary built by execution.py"]
async fn replay() {
    let fx = handshake::fixture();
    let inputs = [3, 5]
        .into_iter()
        .flat_map(|answer| (1..=6).map(move |profile| (answer, profile)))
        .enumerate()
        .map(|(i, (answer, profile))| vec![i as u64 + 1, answer, profile])
        .collect();
    for case in schedules(inputs) {
        let dir = tempfile::tempdir().unwrap();
        timeout(Duration::from_secs(35), run_case(&fx, dir.path(), case.try_into().unwrap(), None))
            .await
            .expect("resume timeout");
    }
}

#[tokio::test]
#[ignore = "requires the staged etna-comet test binary built by execution.py"]
async fn interrupted() {
    let fx = handshake::fixture();
    let mut inputs = Vec::new();
    for height in 43..=45 {
        for after in 0..=1 {
            for lost in 0..=1 {
                inputs.push(vec![inputs.len() as u64 + 1, height, after, lost]);
            }
        }
    }
    for case in schedules(inputs) {
        let [mode, height, after, lost]: [u64; 4] = case.try_into().unwrap();
        assert!((43..=45).contains(&height) && after <= 1 && lost <= 1);
        let dir = tempfile::tempdir().unwrap();
        let run = run_case(&fx, dir.path(), [mode, 3, 3], Some([height, after, lost]));
        timeout(Duration::from_secs(35), run).await.expect("interrupted replay timeout");
    }
}
