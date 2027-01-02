//! Run the Go launcher fixture against one reopened app per restore schedule.
use super::*;
use crate::{
    app::start::StartError,
    server::{AbciHandler, SAFETY_HALT_EXIT_CODE, ServerError, serve_with},
    store::AppState,
};
use std::time::Duration;
use tokio::{process::Command, time::timeout};

#[path = "recovery_vote.rs"]
mod recovery_vote;

const WRONG_COMET: &str = "committed checkpoint Comet hash mismatch at 3";

// Echo requests schedule trust checks or release the next worker tick.
// reopen() has already aligned the app before the listener opens.
struct ScheduledApp {
    app: Node,
    fx: Fixture,
    original: Store,
    decided: Option<B256>,
    restart: Option<(MockL1, Option<MockEngine>)>,
    expected: Option<AppState>,
    calls: [u64; 2],
    startup: [u64; 2],
    prepared: Option<(Vec<prost::bytes::Bytes>, Option<String>)>,
    ballot: Option<Value>,
    accepted: Option<(B256, B256)>,
    held_step: Option<u64>,
    armed: bool,
    checkpoint_exit: bool,
    clock: Option<recovery_vote::Clock>,
}

impl ScheduledApp {
    // Read the app and EL independently of the launcher's consensus barrier.
    fn commit_stage(&self) -> Value {
        let (id, execution) = self.accepted.expect("missing accepted block");
        let durable = self.app.store.load().unwrap().unwrap();
        assert_eq!(self.app.state(), Some(&durable));
        let (stage, next) = match (durable.last_height, &self.app.pending) {
            (5, None) => (0, None),
            (5, Some(pending)) => (1, Some(pending)),
            (6, None) => (2, Some(&durable)),
            _ => panic!("unexpected app state during commit"),
        };
        assert_eq!(self.decided, (stage == 1).then_some(id));
        assert_eq!(self.app.store.load_at(6).unwrap().as_ref(), (stage == 2).then_some(&durable));
        // Importing a candidate can make it known to the EL before it is canonical.
        let expected_head = if stage == 0 { (5, durable.parent.hash) } else { (6, execution) };
        {
            let el = self.app.engine().state();
            let (height, header) = el.chain.last_key_value().unwrap();
            assert_eq!((*height, header.hash_slow()), expected_head);
        }
        if let Some(state) = next {
            assert_eq!((state.last_height, state.generation), (6, 0));
            assert_eq!(state.last_comet_hash, id);
            assert_eq!(state.parent.hash, execution);
            assert_eq!(state.anchor.number, 68);
            assert_eq!(state.anchor.hash, self.app.l1().state().headers[&68].hash());
            assert_eq!(state.anchor.inbox.recovery_generation, 0);
            assert_eq!(state.anchor.inbox.last_checkpoint_height, 3);
            assert_eq!(
                state.anchor.inbox.last_checkpoint_hash,
                self.app.store.load_at(3).unwrap().unwrap().parent.hash
            );
        }
        json!({"hash": id.as_slice(), "stage": stage})
    }

    // Go has killed and reaped the first launcher. Recreate the Rust app
    // from the durable files, keeping L1 and the canonical EL chain intact.
    async fn reopen_45(&mut self) -> Value {
        assert!(self.expected.is_none() && self.app.trust.is_ready());
        let (id, execution) = self.accepted.unwrap();
        let stage = self.commit_stage();
        assert!(matches!(stage["stage"].as_u64(), Some(1 | 2)));
        let durable = self.app.store.load().unwrap().unwrap();
        // Retain the first execution result only as an independent comparison.
        self.expected = Some(self.app.pending.as_ref().unwrap_or(&durable).clone());
        self.decided = None;
        self.app = reopen_committed(&self.app).await;
        assert_eq!(self.app.state(), Some(&durable));
        assert_eq!(self.app.engine().state().chain[&6].hash_slow(), execution);
        assert_eq!(self.calls, [0, 0]);
        json!({"hash": id.as_slice(), "execution": execution.as_slice()})
    }

    async fn restart(&mut self) {
        let (l1, old_el) = self.restart.take().expect("unexpected restart");
        let store = self.app.store.clone();
        let durable = store.load().unwrap().unwrap();
        assert!(self.app.trust.is_ready());
        // Keep the expected result for comparison only. The new app sees
        // the durable file and the EL, never the old pending state.
        let expected = self.app.pending.as_ref().unwrap_or(&durable);
        assert_eq!(expected.last_height, 5);
        assert_eq!(self.app.pending.is_some(), self.decided.is_some());
        if let Some(id) = self.decided.take() {
            assert_eq!(durable.last_height, 4);
            assert_eq!(expected.last_comet_hash, id);
        }
        self.expected = Some(expected.clone());
        let engine = old_el.unwrap_or_else(|| self.app.engine().reopen());
        self.app = App::new(l1, engine, self.app.params.clone(), store, test_options()).unwrap();
        self.app.align_startup().await.unwrap();
        assert!(self.app.pending.is_none());
        assert!(!self.app.trust.is_ready());
    }
}

impl AbciHandler for ScheduledApp {
    async fn refresh_trust(&mut self) -> Result<(), AbciError> {
        if let Some(clock) = &mut self.clock {
            return clock.tick(&mut self.app, self.armed).await;
        }
        if !self.armed {
            return Ok(());
        }
        let (result, cause) = if self.checkpoint_exit {
            // The anchor witness carries only the EL word. Check the worker
            // read the landing record at the same, newer L1 block.
            let result = read_record(&mut self.app, false, 3, 68).await;
            let target = self.app.trust.target.as_ref().unwrap();
            let local = self.app.store.load_at(3).unwrap().unwrap();
            assert_eq!(target.hash, local.parent.hash);
            assert_ne!(target.comet_hash.unwrap(), local.last_comet_hash);
            assert!(!self.app.trust.is_ready());
            (result, WRONG_COMET)
        } else {
            (self.app.refresh_trust().await, SUPERSEDED)
        };
        assert!(matches!(&result, Err(AbciError::SafetyHalt(reason)) if reason.contains(cause)));
        assert!(self.app.store.fatal_evidence().unwrap().unwrap().contains(cause));
        result
    }

    async fn handle_request(&mut self, req: Request) -> Result<Response, AbciError> {
        // The voting child drives both calls through stock CometBFT. Capture
        // the actual request hash and app verdict before the first prevote.
        if let Request::PrepareProposal(p) = &req {
            assert_eq!(p.height.value(), 6);
            assert!(self.prepared.is_none() && self.ballot.is_none());
            let reply = self.app.handle(req).await?;
            let Response::PrepareProposal(result) = &reply else { unreachable!() };
            let reason = self.app.halt.as_deref().map(str::to_owned);
            assert_eq!(result.txs.is_empty(), reason.is_some());
            self.prepared = Some((result.txs.clone(), reason));
            return Ok(reply);
        }
        if let Request::ProcessProposal(p) = &req {
            assert_eq!(p.height.value(), 6);
            let (txs, reason) = self.prepared.take().unwrap();
            assert_eq!(txs, p.txs);
            let hash = p.hash;
            let placeholder = p.txs.is_empty();
            let reply = self.app.handle(req).await?;
            let Response::ProcessProposal(result) = &reply else { unreachable!() };
            let accepted = *result == response::ProcessProposal::Accept;
            assert_ne!(accepted, placeholder, "unexpected verdict: {:?}", self.app.halt);
            if accepted {
                let block = self.app.verdicts.get(&hash).unwrap();
                self.accepted =
                    Some((B256::from_slice(hash.as_bytes()), block.block.header.hash_slow()));
                assert_eq!(block.anchor.number, 68);
                assert_eq!(block.anchor.inbox.last_checkpoint_height, 3);
                assert_eq!(block.anchor.inbox.recovery_generation, 0);
                let state = self.app.store.load_at(3).unwrap().unwrap();
                assert_eq!(block.anchor.inbox.last_checkpoint_hash, state.parent.hash);
            } else {
                let expected = match self.app.l1().state().finalized {
                    66 => "back_pressure",
                    68 => "superseded",
                    pin => panic!("unexpected L1 height {pin}"),
                };
                assert_eq!(reason.as_deref(), Some(expected));
            }
            self.ballot =
                Some(json!({"hash": hash.as_bytes(), "accepted": accepted, "reason": reason}));
            return Ok(reply);
        }
        match &req {
            Request::Echo(e) if e.message.starts_with("retry-") => {
                let clock = self.clock.as_mut().expect("unexpected clock command");
                let message = clock.command(&self.app, &e.message);
                return Ok(Response::Echo(response::Echo { message }));
            }
            Request::Echo(e) if e.message == "arm-exit" => {
                // The consensus goroutine may be held at the signed proposal,
                // at the app verdict, after a vote or during block execution.
                assert!(!self.armed);
                assert_eq!(self.prepared.is_some(), self.held_step == Some(31));
                assert_eq!(self.ballot.is_some(), self.held_step == Some(32));
                if let Some(step @ 34..=37) = self.held_step {
                    assert_eq!(self.commit_stage()["stage"], step.saturating_sub(35));
                }
                assert!(self.app.store.fatal_evidence().unwrap().is_none());
                self.armed = true;
                if let Some(clock) = &mut self.clock {
                    clock.release_exit();
                }
            }
            Request::Echo(e) if e.message == "commit-stage" => {
                let message = self.commit_stage().to_string();
                return Ok(Response::Echo(response::Echo { message }));
            }
            Request::Echo(e) if e.message == "prepared" => {
                let (_, reason) = self.prepared.as_ref().expect("missing PrepareProposal");
                let message = reason.as_deref().unwrap_or("envelope").to_owned();
                return Ok(Response::Echo(response::Echo { message }));
            }
            Request::Echo(e) if e.message == "verdict" => {
                let message = self.ballot.as_ref().expect("missing ProcessProposal").to_string();
                return Ok(Response::Echo(response::Echo { message }));
            }
            Request::Echo(e) if e.message == "ballot" => {
                let message = self.ballot.take().expect("missing ProcessProposal").to_string();
                return Ok(Response::Echo(response::Echo { message }));
            }
            Request::Echo(e) if e.message == "refresh" => poll(&mut self.app, false, 1).await,
            // Finality may move while the launcher's goroutine is paused.
            // A status query alone never runs the app's trust worker.
            Request::Echo(e) if matches!(e.message.as_str(), "missing" | "match" | "land") => {
                let mut next = landed(&self.app, &self.fx, 3);
                if self.checkpoint_exit {
                    assert_eq!(e.message, "land");
                    next.last_checkpoint_comet_hash = B256::repeat_byte(0xc4);
                }
                advance(self.app.l1(), &self.fx, 68, &next, None);
                if e.message != "land" {
                    poll(&mut self.app, e.message == "missing", 3).await;
                }
            }
            Request::Echo(e) if e.message == "observe-land" => poll(&mut self.app, true, 3).await,
            Request::Echo(e) if e.message == "retry" => poll(&mut self.app, false, 3).await,
            Request::Echo(e) if matches!(e.message.as_str(), "recover" | "supersede") => {
                let next =
                    InboxStorage { recovery_generation: 1, ..landed(&self.app, &self.fx, 1) };
                advance(self.app.l1(), &self.fx, 68, &next, None);
                if e.message == "supersede" {
                    self.app.refresh_trust().await?;
                }
            }
            Request::Echo(e) if e.message == "observe-recovery" => self.app.refresh_trust().await?,
            Request::Echo(e) if e.message == "recover-42" => {
                // Preserve the proposal's generation-zero witness at 68.
                assert_eq!(self.app.l1().state().finalized, 68);
                assert!(
                    self.prepared.is_some() || self.ballot.is_some() || self.accepted.is_some()
                );
                let next =
                    InboxStorage { recovery_generation: 1, ..landed(&self.app, &self.fx, 3) };
                advance(self.app.l1(), &self.fx, 69, &next, None);
            }
            Request::Echo(e) if e.message == "reopen-45" => {
                let message = self.reopen_45().await.to_string();
                return Ok(Response::Echo(response::Echo { message }));
            }
            Request::Echo(e) if e.message == "match-42" => {
                assert_eq!(self.expected.as_ref().unwrap().last_height, 6);
                poll(&mut self.app, false, 3).await;
                assert!(self.app.trust.is_ready());
            }
            Request::Echo(e) if e.message == "replay-calls" => {
                let expected = self.expected.as_ref().unwrap();
                assert_eq!(expected.last_height, 6);
                let state = self.app.pending.as_ref().unwrap_or_else(|| self.app.state().unwrap());
                assert_eq!(state, expected);
                assert_eq!(
                    self.commit_stage()["stage"],
                    if self.app.pending.is_some() { 1 } else { 2 }
                );
                let message = serde_json::to_string(&self.calls).unwrap();
                return Ok(Response::Echo(response::Echo { message }));
            }
            Request::Echo(e) if e.message == "restart" => self.restart().await,
            Request::Echo(e) if e.message == "calls" => {
                assert!(self.expected.is_some());
                let message = serde_json::to_string(&self.calls).unwrap();
                return Ok(Response::Echo(response::Echo { message }));
            }
            // Read and clear the traffic between two launch barriers. Parent
            // probes and background polling outside those windows are discarded.
            Request::Echo(e) if e.message == "startup" => {
                let message = serde_json::to_string(&std::mem::take(&mut self.startup)).unwrap();
                return Ok(Response::Echo(response::Echo { message }));
            }
            Request::Query(q) if q.path == b"/status" => self.startup[0] += 1,
            Request::Info(_) => self.startup[1] += 1,
            Request::FinalizeBlock(r) => {
                assert!(self.decided.replace(B256::from_slice(r.hash.as_bytes())).is_none());
                if r.height.value() == 6 {
                    assert_eq!(self.decided, self.accepted.map(|pair| pair.0));
                    // Replaying the persisted block must take the cold path.
                    assert_eq!(self.app.verdicts.get(&r.hash).is_some(), self.expected.is_none());
                }
                if self.expected.is_some() {
                    self.calls[0] += 1;
                }
            }
            Request::Commit if self.expected.is_some() => self.calls[1] += 1,
            _ => {}
        }
        // Leave slot 257 unavailable through the vote unless a scheduled
        // retry restored it. Anchor checks use the Inbox's other slots.
        if matches!(&req, Request::Echo(e) if matches!(e.message.as_str(), "missing" | "observe-land"))
        {
            self.app.l1().state().proof_fail_slot = Some((
                inbox::landing_record_slots(3)[0],
                L1Error::Rpc("record unavailable".into()),
            ));
        }
        let reply = self.app.handle(req).await?;
        if let Response::Query(status) = &reply {
            assert_eq!(status.code, Code::Ok);
            let height = status.height.value();
            if self.app.pending.is_some() && self.accepted.is_some() {
                assert_eq!(height, 5);
                assert_eq!(self.commit_stage()["stage"], 1);
            } else if self.expected.is_some() && height == 3 {
                // With the older EL, alignment exposes the retained state
                // at 42 even though the last durable app file is at 43.
                assert_eq!(self.app.store.load().unwrap().unwrap().last_height, 4);
                assert_eq!(self.app.state(), self.app.store.load_at(height).unwrap().as_ref());
            } else {
                assert_eq!(height + 39, committed(&self.app)[0]);
            }
            if let Some(expected) = &self.expected {
                if height == expected.last_height {
                    assert_eq!(self.app.state(), Some(expected));
                }
            }
        }
        if matches!(reply, Response::Commit(_)) {
            let [height, _, _] = committed(&self.app);
            let state = self.app.state().unwrap();
            let id = self.decided.take().unwrap();
            assert_eq!(state.last_comet_hash, id);
            if height == 43 {
                // The Rust-only proposal used a fixture ID. CometBFT hashes the actual header.
                // All remaining fields must match the original commit.
                let mut expected = self.original.load_at(4).unwrap().unwrap();
                expected.last_comet_hash = id;
                assert_eq!(state, &expected);
            }
        }
        Ok(reply)
    }
}

pub(super) fn proposal(p: &request::ProcessProposal) -> Value {
    assert_eq!(p.txs.len(), 1);
    let env = crate::envelope::EtnaEnvelope::decode(&p.txs[0]).unwrap();
    json!({
        "height": p.height.value(), "time": p.time.unix_timestamp(), "tx": p.txs[0].as_ref(),
        "next": p.next_validators_hash.as_bytes(), "proposer": p.proposer_address.as_bytes(),
        "appHash": env.block.header.hash_slow().as_slice(),
    })
}

pub(super) fn fixture() -> Fixture {
    let mut spec = GenesisSpec::new(1);
    spec.params.unsettled_limit = 4;
    Fixture::build(spec)
}

pub(super) fn write_case(
    fx: &Fixture,
    root: &Path,
    mode: u64,
    steps: &[u64],
    state: &AppState,
    replay43: &request::ProcessProposal,
    candidate: &request::ProcessProposal,
    replay: Option<&[AbciPort; 2]>,
) -> String {
    let [(key, power)] = state.next_validators.as_slice() else { panic!("one validator") };
    let address = abci_address();
    let input = root.join("case.json");
    let fixture = json!([{
        "mode": mode, "steps": steps, "chain": fx.request.chain_id.to_string(),
        "height": candidate.height.value(), "socket": address,
        "replaySockets": replay.map(|[resume, again]| [resume.address(), again.address()]),
        "parentHash": state.parent.hash.as_slice(), "parentID": state.last_comet_hash.as_slice(),
        "pubKey": key.as_bytes().as_slice(), "power": power,
        "proposals": [proposal(replay43), proposal(candidate)],
    }]);
    // In check_exit a separate process publishes this address to the parent.
    let pending = root.join("case.tmp");
    std::fs::write(&pending, fixture.to_string()).unwrap();
    std::fs::rename(pending, input).unwrap();
    address
}

async fn prepare_server(fx: &Fixture, root: &Path, case: &[u64]) -> (ScheduledApp, String) {
    let (&mode, steps) = case.split_first().unwrap();
    // Step 43 belongs to the parent, after the launcher and app have exited.
    let checkpoint_exit = steps.ends_with(&[30, 43]);
    let steps = steps.strip_suffix(&[43]).unwrap_or(steps);
    let (mut app, replay43, candidate) = reopen(fx, root, mode).await;
    let restart = if matches!(mode, 91 | 101 | 111) {
        poll(&mut app, false, 1).await;
        let l1 = restart_l1(fx, &landed(&app, fx, 1));
        Some((l1, (mode == 111).then(|| app.engine().reopen())))
    } else {
        None
    };
    let address =
        write_case(fx, root, mode, steps, app.state().unwrap(), &replay43, &candidate, None);
    let handler = ScheduledApp {
        app,
        fx: fx.clone(),
        original: Store::new(root.join("original")),
        decided: None,
        restart,
        expected: None,
        calls: [0, 0],
        startup: [0, 0],
        prepared: None,
        ballot: None,
        accepted: None,
        held_step: steps.iter().copied().rfind(|step| matches!(step, 27 | 28 | 31 | 32 | 34..=41)),
        armed: false,
        checkpoint_exit,
        clock: steps.ends_with(&[49]).then(|| recovery_vote::Clock::new(root)),
    };

    (handler, address)
}

async fn launch(root: &Path, case: &[u64]) -> std::process::Output {
    run_launcher(root, case, "TestEtnaRestart").await
}

pub(super) async fn run_launcher(root: &Path, case: &[u64], test: &str) -> std::process::Output {
    let input = root.join("case.json");
    timeout(Duration::from_secs(5), async {
        while !input.exists() {
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
    })
    .await
    .expect("ABCI case publication timeout");
    let [fixture]: [Value; 1] = serde_json::from_slice(&std::fs::read(&input).unwrap()).unwrap();
    wait_abci(fixture["socket"].as_str().unwrap()).await;
    let result = Command::new("./etna-restart.test")
        .arg(format!("-test.run=^{test}$"))
        .args(["-test.v", "-test.timeout=30s"])
        .env("ETNA_RESTART_INPUT", input)
        .kill_on_drop(true)
        .output()
        .await
        .unwrap();
    assert!(
        result.status.success(),
        "launcher failed for {case:?}: {} {}",
        String::from_utf8_lossy(&result.stdout),
        String::from_utf8_lossy(&result.stderr),
    );
    result
}

// Use the same exit hook as server::serve only in this disposable server process.
#[tokio::test]
#[ignore = "subprocess of handshake::replay"]
async fn exit_server() {
    let dir = std::env::var_os("ETNA_EXIT_ROOT").unwrap();
    let [case]: [Vec<u64>; 1] = schedules(vec![]).try_into().unwrap();
    assert!(exits(&case));
    let (handler, address) = prepare_server(&fixture(), Path::new(&dir), &case).await;
    let result =
        serve_with(handler, &address, |_: &str| std::process::exit(SAFETY_HALT_EXIT_CODE)).await;
    panic!("the safety halt should have exited the process: {result:?}");
}

fn exits(case: &[u64]) -> bool {
    case.ends_with(&[29, 30]) ||
        case.ends_with(&[38, 29]) ||
        case.ends_with(&[30, 43]) ||
        case.ends_with(&[29, 30, 49])
}

async fn check_exit(fx: &Fixture, root: &Path, case: &[u64]) {
    let server = async {
        let stopped = Command::new(std::env::current_exe().unwrap())
            .args([
                "--exact",
                "app::tests::alignment::restart::handshake::exit_server",
                "--ignored",
                "--nocapture",
            ])
            .env("ETNA_EXIT_ROOT", root)
            .env("ETNA_CLIENT_CASES", json!([case]).to_string())
            .kill_on_drop(true)
            .output()
            .await
            .unwrap();
        assert_eq!(stopped.status.code(), Some(SAFETY_HALT_EXIT_CODE), "{stopped:?}");
    };
    let ((), output) = tokio::join!(server, launch(root, case));
    let store = Store::new(root.join("prefix"));
    let checkpoint_exit = case.ends_with(&[43]);
    let cause = if checkpoint_exit { WRONG_COMET } else { SUPERSEDED };
    let durable = check_persisted_halt(fx, &store, cause).await;
    let committed = case.contains(&37) || case.contains(&41);
    assert_eq!(durable.last_height, if committed { 6 } else { 5 });
    assert_eq!(store.load_at(6).unwrap().is_some(), committed);
    let stdout = String::from_utf8(output.stdout).unwrap();
    if case.ends_with(&[49]) {
        recovery_vote::report(root, &stdout, &durable, true);
    } else if checkpoint_exit {
        let mut logs = stdout.lines().filter_map(|line| line.strip_prefix("ETNA "));
        let mut rows: Vec<[u64; 10]> = serde_json::from_str(logs.next().unwrap()).unwrap();
        assert!(logs.next().is_none());
        let &[mode, 30, _, 3, last_target, disk, owner, 7, 0, 0] = rows.last().unwrap() else {
            panic!("missing launcher exit")
        };
        // No launcher runs during this attempt. Carry its last observations forward.
        rows.push([mode, 43, durable.last_height + 39, 3, last_target, disk, owner, 31, 0, 0]);
        println!("ETNA {}", json!(rows));
    } else {
        print!("{stdout}");
    }
}

// Exercise the public startup path over the same store. A pre-publication
// refusal has a different error type and must not count as this halt.
pub(super) async fn check_persisted_halt(fx: &Fixture, store: &Store, cause: &str) -> AppState {
    let evidence = store.fatal_evidence().unwrap().unwrap();
    assert!(evidence.contains(cause));
    let durable = store.load().unwrap().unwrap();
    let restart =
        App::open(fx.l1(), fx.engine(), fx.params.clone(), store.clone(), test_options()).await;
    let Err(StartError::App(error)) = restart else { panic!("expected a persisted app halt") };
    assert!(matches!(*error, AbciError::SafetyHalt(reason)
        if reason.contains("persisted fatal evidence") && reason.contains(&evidence)));
    assert_eq!(store.fatal_evidence().unwrap().as_ref(), Some(&evidence));
    assert_eq!(store.load().unwrap().as_ref(), Some(&durable));
    assert!(!store.start_dir().exists());
    durable
}

#[tokio::test]
#[ignore = "requires the staged etna-comet test binary built by restart.py"]
async fn replay() {
    run_cases(schedules(vec![
        vec![61, 1, 3, 9, 8, 10],
        vec![61, 1, 9, 8, 10, 3],
        vec![71, 1, 3, 9, 10, 8, 4],
        vec![71, 1, 9, 10, 8, 4, 3],
        vec![81, 1, 3, 9, 10, 8, 4],
        vec![81, 1, 9, 10, 3, 8, 4],
        vec![81, 1, 9, 10, 8, 3, 4],
        vec![81, 1, 9, 10, 8, 4, 3],
        vec![91, 1, 3, 9, 11, 10],
        vec![91, 1, 9, 11, 10, 3],
        vec![101, 1, 3, 9, 11],
        vec![101, 1, 9, 11, 10, 3],
        vec![111, 1, 3, 9, 11, 10],
        vec![111, 1, 9, 11, 10, 3],
        vec![121, 1, 9, 3, 12, 18, 14],
        vec![131, 1, 3, 9, 15, 9],
        vec![141, 1, 3, 9, 15, 9],
        vec![151, 1, 9, 3, 12, 15, 9, 14],
        vec![151, 1, 9, 3, 12, 18, 15, 9, 14],
        vec![161, 1, 3, 9, 15, 9, 14],
        vec![171, 1, 3, 9, 17, 9, 14],
        vec![171, 1, 9, 3, 12, 18, 17, 9, 14],
        vec![181, 1, 9, 3, 12, 19, 18, 20, 12, 18, 14],
        vec![191, 1, 9, 3, 12, 21, 18, 14],
        vec![201, 1, 9, 3, 12, 18, 19, 14],
        vec![211, 1, 9, 3, 12, 22],
        vec![221, 1, 9, 3, 12, 18, 22],
        vec![231, 1, 9, 3, 12, 19, 20, 18, 14],
        vec![241, 1, 9, 3, 12, 23, 18, 14, 25, 20],
        vec![251, 1, 9, 3, 12, 24, 18, 14, 26],
        vec![262, 1, 9, 3, 12, 21, 18, 14, 27],
        vec![272, 1, 9, 3, 12, 19, 18, 20, 12, 18, 14, 27],
        vec![282, 1, 9, 3, 12, 18, 19, 14, 27],
        vec![292, 1, 9, 3, 12, 23, 18, 14, 25, 27],
        vec![302, 1, 9, 3, 12, 18, 19, 14, 20, 27],
        vec![312, 1, 9, 3, 12, 18, 14, 27],
        vec![322, 1, 9, 3, 12, 24, 18, 14, 26],
        vec![332, 1, 9, 3, 12, 23, 18, 14, 27],
        vec![342, 1, 9, 3, 12, 24, 18, 14, 27],
        vec![352, 1, 9, 3, 12, 24, 18, 14, 29, 30],
        vec![362, 1, 9, 3, 12, 24, 18, 14, 27, 29, 30],
        vec![372, 1, 9, 3, 12, 24, 18, 14, 27, 28, 29, 30],
        vec![382, 1, 9, 3, 12, 18, 14, 27, 28],
        vec![392, 1, 9, 3, 12, 24, 18, 14, 31, 29, 30],
        vec![402, 1, 9, 3, 12, 24, 18, 14, 31, 32, 29, 30],
        vec![412, 1, 9, 3, 12, 23, 18, 14, 31, 33, 29, 30],
        vec![422, 1, 9, 3, 12, 23, 18, 14, 31, 33, 32, 29, 30],
        vec![432, 1, 9, 3, 12, 23, 18, 14, 31, 33, 32, 27, 29, 30],
        vec![442, 1, 9, 3, 12, 23, 18, 14, 31, 32, 33, 27, 29, 30],
        vec![452, 1, 9, 3, 12, 23, 18, 14, 31, 32, 27],
        vec![462, 1, 9, 3, 12, 24, 18, 14, 31, 32, 27, 29, 30],
        vec![472, 1, 9, 3, 12, 23, 18, 14, 31, 33, 32, 27, 34, 29, 30],
        vec![482, 1, 9, 3, 12, 23, 18, 14, 31, 33, 32, 27, 34, 35, 29, 30],
        vec![492, 1, 9, 3, 12, 23, 18, 14, 31, 33, 32, 27, 34, 35, 36, 29, 30],
        vec![502, 1, 9, 3, 12, 23, 18, 14, 31, 33, 32, 27, 34, 35, 36, 37, 29, 30],
        vec![512, 1, 9, 3, 12, 23, 18, 14, 31, 32, 27, 34, 35, 36, 33, 37, 29, 30],
        vec![522, 1, 9, 3, 12, 23, 18, 14, 31, 32, 27, 34, 35, 36, 37, 33, 29, 30],
        vec![532, 1, 9, 3, 12, 23, 18, 14, 31, 32, 27, 34, 35, 36, 37],
        vec![542, 1, 9, 3, 12, 23, 18, 14, 31, 32, 27, 33, 34, 35, 36, 37, 29, 30],
        vec![552, 1, 9, 3, 12, 23, 18, 14, 31, 32, 27, 34, 33, 35, 36, 37, 29, 30],
        vec![562, 1, 9, 3, 12, 23, 18, 14, 31, 32, 27, 34, 35, 33, 36, 37, 29, 30],
        vec![572, 1, 9, 3, 12, 23, 18, 14, 31, 32, 27, 34, 35, 36, 33, 38, 29],
        vec![582, 1, 9, 3, 12, 23, 18, 14, 31, 32, 27, 34, 35, 36, 33, 38, 39, 29, 30],
        vec![592, 1, 9, 3, 12, 23, 18, 14, 31, 32, 27, 34, 35, 36, 33, 38, 39, 40, 29, 30],
        vec![602, 1, 9, 3, 12, 23, 18, 14, 31, 32, 27, 34, 35, 36, 33, 38, 39, 40, 41, 29, 30],
        vec![612, 1, 9, 3, 12, 23, 18, 14, 31, 32, 27, 34, 35, 36, 38, 42, 39, 40, 41],
        vec![622, 1, 9, 3, 12, 23, 18, 14, 31, 32, 27, 34, 35, 36, 38, 39, 40, 41, 42],
        vec![632, 1, 9, 3, 12, 23, 18, 14, 31, 32, 27, 34, 35, 36, 37, 33, 38, 29],
        vec![642, 1, 9, 3, 12, 23, 18, 14, 31, 32, 27, 34, 35, 36, 37, 33, 38, 39, 29, 30],
        vec![652, 1, 9, 3, 12, 23, 18, 14, 31, 32, 27, 34, 35, 36, 37, 33, 38, 39, 40, 29, 30],
        vec![662, 1, 9, 3, 12, 23, 18, 14, 31, 32, 27, 34, 35, 36, 37, 33, 38, 39, 40, 41, 29, 30],
        vec![672, 1, 9, 3, 12, 23, 18, 14, 31, 32, 27, 34, 35, 36, 37, 38, 42, 39, 40, 41],
        vec![682, 1, 9, 3, 12, 23, 18, 14, 31, 32, 27, 34, 35, 36, 37, 38, 39, 40, 41, 42],
        vec![692, 1, 9, 3, 12, 23, 18, 14, 29, 30, 43],
        vec![702, 1, 9, 3, 12, 23, 18, 14, 31, 29, 30, 43],
        vec![712, 1, 9, 3, 12, 23, 18, 14, 31, 32, 29, 30, 43],
        vec![722, 1, 9, 3, 12, 23, 18, 14, 31, 32, 27, 29, 30, 43],
        vec![732, 1, 9, 3, 12, 23, 18, 14, 31, 32, 27, 34, 29, 30, 43],
        vec![742, 1, 9, 3, 12, 23, 18, 14, 31, 32, 29, 44, 30, 43],
        vec![752, 1, 9, 3, 12, 23, 18, 14, 31, 32, 27, 29, 45, 30, 43],
        vec![762, 1, 9, 3, 12, 23, 18, 14, 31, 32, 29, 44, 45, 30, 43],
    ]))
    .await;
}

async fn run_cases(cases: Vec<Vec<u64>>) {
    let fx = fixture();
    for case in cases {
        let mode = case[0];
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        if exits(&case) {
            timeout(Duration::from_secs(35), check_exit(&fx, root, &case))
                .await
                .expect("exit timeout");
            continue;
        }
        let (handler, address) = prepare_server(&fx, root, &case).await;
        let store = handler.app.store.clone();
        let launcher = launch(root, &case);
        let halt = matches!(mode, 211 | 221 | 251 | 322);
        let server = serve_with(handler, &address, move |reason: &str| {
            assert!(halt && reason.contains(SUPERSEDED), "{reason}");
        });
        // Stable timed cases advance 31 virtual seconds inside this runtime.
        let budget = if case.ends_with(&[49]) { 66 } else { 35 };
        let result = timeout(Duration::from_secs(budget), async {
            if halt {
                // Both shutdown and child reaping must finish, in either order.
                let (stopped, output) = tokio::join!(server, launcher);
                assert!(
                    matches!(&stopped, Err(ServerError::WorkerStopped(reason))
                        if reason.contains(SUPERSEDED)),
                    "ABCI stopped for {case:?}: {stopped:?}"
                );
                output
            } else {
                tokio::select! {
                    stopped = server => panic!("ABCI stopped for {case:?}: {stopped:?}"),
                    output = launcher => output,
                }
            }
        })
        .await
        .expect("launcher timeout");
        let evidence = store.fatal_evidence().unwrap();
        if halt {
            assert!(evidence.unwrap().contains(SUPERSEDED));
            assert_eq!(store.load().unwrap().unwrap().last_height, 5);
        } else {
            assert!(evidence.is_none());
            if matches!(mode, 382 | 452 | 532) || case.contains(&38) {
                let app = App::new(fx.l1(), fx.engine(), fx.params.clone(), store, test_options())
                    .unwrap();
                assert_eq!(app.state().unwrap().last_height, if mode >= 532 { 6 } else { 5 });
            }
        }
        let stdout = String::from_utf8(result.stdout).unwrap();
        if case.ends_with(&[49]) {
            let state = Store::new(root.join("prefix")).load().unwrap().unwrap();
            recovery_vote::report(root, &stdout, &state, false);
        } else {
            print!("{stdout}");
        }
    }
}
