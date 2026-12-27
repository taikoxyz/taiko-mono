//! Staged as a child of the pinned landed-start tests.
use super::{
    super::alignment::{read_record, schedules},
    *,
};
use crate::{
    AppState, TrustRoot,
    app::trust::TrustPhase,
    l1::RawL1Header,
    server::{AbciHandler, serve_with},
    test_utils::l1_header,
};
use serde_json::json;
use std::{path::PathBuf, time::Duration};
use tokio::{process::Command, time::timeout};

// The Go peer determines the real Comet ID before we plant the landing.
// Test-only Echo barriers schedule startup and trust reads. All consensus,
// Info and status requests go directly to the opened application.
struct Join {
    fx: Fixture,
    parts: Option<(MockL1, MockEngine)>,
    root: PathBuf,
    app: Option<App<MockL1, MockEngine>>,
    imported: Option<TrustRoot>,
    reopened: Option<(AppState, RawL1Header)>,
}

// Extend the finalized L1 chain by one block with identical account state.
// Even the landing record is unchanged. Only the proof's L1 pin moves.
fn repeat_tip(old: &App<MockL1, MockEngine>, l1: &MockL1) -> (AppState, RawL1Header) {
    let saved = old.store.load().unwrap().unwrap();
    assert_eq!(old.state(), Some(&saved));
    assert_eq!(saved.last_height, S);
    assert!(old.trust.is_ready());
    let target = old.trust.target.as_ref().unwrap();
    assert_eq!((target.height, target.hash), (S, saved.parent.hash));
    assert_eq!(target.comet_hash, Some(saved.last_comet_hash));
    let previous = l1.state().finalized;
    assert_eq!(target.l1_number, previous);
    assert_eq!(target.l1_hash, l1.state().headers[&previous].hash());
    let accounts = l1.state().states[&previous].clone();
    let next = previous + 1;
    let mut header = l1_header(next, Fixture::l1_timestamp(next));
    header.parent_hash = target.l1_hash;
    let pin = l1.insert_block(header, accounts);
    l1.set_finalized(next);
    (saved, pin)
}

impl AbciHandler for Join {
    async fn handle_request(&mut self, req: Request) -> Result<Response, AbciError> {
        // The socket can flush before the first Echo supplies the Comet ID.
        // Match App::dispatch without consuming the unopened fixture.
        if self.parts.is_some() && matches!(req, Request::Flush) {
            return Ok(Response::Flush);
        }
        if let Request::Echo(e) = &req {
            if e.message == "refresh" {
                self.app.as_mut().unwrap().refresh_trust().await?;
            } else if matches!(e.message.as_str(), "missing_record" | "retry_record") {
                let app = self.app.as_mut().unwrap();
                let (saved, pin) = self.reopened.as_ref().unwrap();
                let missing = e.message == "missing_record";
                read_record(app, missing, S, pin.number()).await?;
                let target = app.trust.target.as_ref().unwrap();
                assert_eq!((target.l1_number, target.l1_hash), (pin.number(), pin.hash()));
                assert_eq!((target.height, target.hash), (S, saved.parent.hash));
                assert_eq!(target.comet_hash, (!missing).then_some(saved.last_comet_hash));
                if missing {
                    assert!(app.trust.reason.as_ref().unwrap().contains("record unavailable"));
                }
            } else {
                let parts = if matches!(e.message.as_str(), "reopen" | "reopen_tip") {
                    let old = self.app.take().unwrap();
                    let l1 = self.fx.l1();
                    copy_l1(old.l1(), &l1);
                    if e.message == "reopen_tip" {
                        self.reopened = Some(repeat_tip(&old, &l1));
                    }
                    (l1, old.engine().reopen())
                } else {
                    let (l1, engine) = self.parts.take().unwrap();
                    let comet = e.message.parse::<B256>().unwrap();
                    // Derive the expected root from the peer and imported EL before
                    // opening the app. A later commit must not silently drop it.
                    self.imported = Some(TrustRoot {
                        height: B,
                        app_hash: engine.state().chain[&B].hash_slow(),
                        trust_height: S,
                        trust_hash: comet,
                    });
                    let el = engine.state().chain[&S].hash_slow();
                    let pin = l1.state().finalized + 1;
                    plant_landings(&self.fx, &l1, pin, &[(S, S - 1, el, comet)]);
                    (l1, engine)
                };
                let mut app = open(&self.fx, parts, &self.root).await.unwrap();
                app.align_startup().await?;
                if self.reopened.is_some() {
                    assert_eq!(app.trust.phase(), TrustPhase::Acquiring);
                    assert!(app.trust.target.is_none());
                }
                self.app = Some(app);
            }
            if let Some((saved, pin)) = &self.reopened {
                let app = self.app.as_ref().unwrap();
                assert_eq!(app.l1().state().finalized, pin.number());
                assert_eq!(&app.l1().state().headers[&pin.number()], pin);
                assert_eq!(app.engine().state().chain[&S].hash_slow(), saved.parent.hash);
                assert_eq!(app.state(), Some(saved));
                assert_eq!(app.store.load().unwrap().as_ref(), Some(saved));
                assert!(!app.store.start_dir().join(TRUST_ROOT_FILE).try_exists().unwrap());
                assert!(app.store.fatal_evidence().unwrap().is_none());
            }
        }
        let app = self.app.as_mut().unwrap_or_else(|| panic!("request before app open: {req:?}"));
        let reply = app.handle(req).await?;
        if matches!(reply, Response::Commit(_) | Response::Info(_) | Response::Echo(_)) {
            let saved = app.store.load().unwrap().unwrap();
            assert_eq!(app.state(), Some(&saved));
            assert_eq!(saved.trust_root, Some(self.imported.unwrap()));
            assert_eq!(app.status().unwrap().head, saved.last_height);
            assert_eq!(saved.trust_root.unwrap().height, B);
            assert!(app.pending.is_none());
        }
        Ok(reply)
    }
}

#[tokio::test]
#[ignore = "requires the staged etna-comet binary"]
async fn replay() {
    run(schedules(vec![
        vec![1, 1, 2, 3, 4],
        vec![2, 1, 2, 5, 2, 3, 4],
        vec![3, 1, 2, 5, 3, 4],
        vec![4, 1, 2, 3, 5, 4],
        vec![5, 1, 6, 5, 2, 3, 4],
    ]))
    .await;
}

#[tokio::test]
#[ignore = "requires the staged etna-comet binary"]
async fn replay_tip() {
    run(schedules(vec![vec![6, 1, 2, 3, 4, 5, 8], vec![7, 1, 2, 3, 4, 5, 7, 8]])).await;
}

async fn run(cases: Vec<Vec<u64>>) {
    let fx = Fixture::genesis(1);
    let producer = tempfile::tempdir().unwrap();
    let (peer, blocks) = multi_height_run_of(&fx, producer.path(), S).await;
    let proposals = client_proposals(&blocks, B);
    for case in cases {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        let l1 = fx.l1();
        copy_l1(peer.l1(), &l1);
        let engine = engine_at(&peer.engine().state().chain, 0, S);
        let parent = engine.state().chain[&(B - 1)].hash_slow();
        let handler = Join {
            fx: Fixture::genesis(1),
            parts: Some((l1, engine)),
            root: root.into(),
            app: None,
            imported: None,
            reopened: None,
        };
        launch(handler, root, &case, fx.doc.to_json_pretty(), parent, &proposals, None).await;
    }
}

pub(super) fn client_proposals(
    blocks: &[(request::FinalizeBlock, response::FinalizeBlock)],
    base: u64,
) -> Vec<serde_json::Value> {
    blocks
        .iter()
        .skip((base - 1) as usize)
        .map(|(req, resp)| {
            assert_eq!(req.txs.len(), 1);
            json!({
                "height": req.height.value(), "time": req.time.unix_timestamp(),
                "tx": req.txs[0].as_ref(), "next": req.next_validators_hash.as_bytes(),
                "proposer": req.proposer_address.as_bytes(), "appHash": resp.app_hash.as_bytes(),
            })
        })
        .collect()
}

// Both paths send only block inputs and actions. The launcher derives
// the Comet block IDs and returns them over the ABCI socket.
pub(super) async fn launch(
    handler: impl AbciHandler,
    root: &Path,
    case: &[u64],
    genesis: String,
    parent: B256,
    proposals: &[serde_json::Value],
    base_pin: Option<u64>,
) {
    let socket = root.join("app.sock");
    let address = format!("unix://{}", socket.display());
    let input = root.join("case.json");
    let fixture = json!({
        "mode": case[0], "steps": &case[1..], "socket": address, "store": root,
        "genesis": genesis, "parentHash": parent.as_slice(),
        "proposals": proposals, "basePin": base_pin,
    });
    std::fs::write(&input, fixture.to_string()).unwrap();
    let test = if base_pin.is_some() { "TestEtnaAncestor" } else { "TestEtnaSync" };
    let launcher = async {
        while !socket.exists() {
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
        Command::new("./etna-restart.test")
            .arg(format!("-test.run=^{test}$"))
            .args(["-test.v", "-test.timeout=30s"])
            .env("ETNA_SYNC_INPUT", input)
            .kill_on_drop(true)
            .output()
            .await
            .unwrap()
    };
    // The Go peer keeps its 30-second wall timeout. The Tokio watchdog
    // also sees the simulated backoff at each failed or lagging read.
    let mut watchdog = Duration::from_secs(35);
    if base_pin.is_some() {
        let waits = case[1..].iter().filter(|&&step| matches!(step, 6 | 9)).count();
        watchdog += crate::app::trust::MATCHED_RETRY * waits as u32;
    }
    let result = tokio::select! {
        stopped = serve_with(handler, &address, |reason: &str| panic!("{reason}")) =>
            panic!("ABCI stopped for {case:?}: {stopped:?}"),
        output = timeout(watchdog, launcher) => output.expect("launcher timeout"),
    };
    assert!(
        result.status.success(),
        "launcher failed for {case:?}: {} {}",
        String::from_utf8_lossy(&result.stdout),
        String::from_utf8_lossy(&result.stderr),
    );
    assert!(Store::volatile(root.into()).fatal_evidence().unwrap().is_none());
    print!("{}", String::from_utf8(result.stdout).unwrap());
}
