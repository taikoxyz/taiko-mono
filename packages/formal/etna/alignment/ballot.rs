//! The stock consensus test drives ProcessProposal over ABCI. Echo only
//! schedules a worker read and samples the app between consensus calls.
use super::*;
use crate::server::{AbciHandler, serve_with};
use serde_json::{Value, json};
use std::time::Duration;
use tokio::{process::Command, time::timeout};

struct Ballot {
    app: Node,
    landing_height: u64,
    verdict: u64,
    hash: Vec<u8>,
}

impl AbciHandler for Ballot {
    async fn handle_request(&mut self, req: Request) -> Result<Response, AbciError> {
        match &req {
            Request::Echo(e) => {
                let app = &mut self.app;
                assert!(app.store.fatal_evidence().unwrap().is_none());
                if e.message == "poll" {
                    // Return one final observation on the fatal path. Do not
                    // let the test server perform production process exit.
                    match read_record(app, false, self.landing_height, 66).await {
                        Ok(()) => {
                            assert!(app.store.fatal_evidence().unwrap().is_none());
                            // A missing landing record can also leave the target pending.
                            if app.trust.is_ready() {
                                assert!(app.trust.reason.is_none());
                            } else {
                                let reason = app.trust.reason.as_deref().unwrap();
                                assert!(reason.contains("committed head is below the checkpoint"));
                            }
                        }
                        Err(AbciError::SafetyHalt(msg)) => {
                            assert!(msg.contains("committed checkpoint hash mismatch at 2"));
                            assert!(app.store.fatal_evidence().unwrap().is_some());
                        }
                        other => panic!("unexpected trust refresh {other:?}"),
                    }
                    let target = app.trust.target.as_ref().unwrap();
                    assert_eq!(target.l1_number, 66);
                    assert!(target.comet_hash.is_some());
                } else {
                    assert_eq!(e.message, "sample");
                }
                let [_, _, head, anchor, cut, target, _, ready] = snapshot(app, 0, 0);
                assert_eq!([head, anchor, cut], [41, 100, 40]);
                let message = json!({
                    "head": head, "target": target, "ready": ready,
                    "fatal": u64::from(app.store.fatal_evidence().unwrap().is_some()),
                    "verdict": self.verdict, "hash": self.hash,
                })
                .to_string();
                Ok(Response::Echo(response::Echo { message }))
            }
            Request::ProcessProposal(p) => {
                assert_eq!(self.verdict, 0);
                assert!(self.app.store.fatal_evidence().unwrap().is_none());
                let hash = p.hash;
                let response = self.app.handle(req).await?;
                let Response::ProcessProposal(verdict) = &response else { unreachable!() };
                self.verdict = checkpoint_status(&self.app, *verdict);
                self.hash = hash.as_bytes().to_vec();
                assert_eq!(self.app.verdicts.get(&hash).is_some(), self.verdict == 1);
                assert!(self.app.store.fatal_evidence().unwrap().is_none());
                Ok(response)
            }
            Request::Flush => self.app.handle(req).await,
            _ => panic!("unexpected ballot request {req:?}"),
        }
    }
}

#[tokio::test]
#[ignore = "requires the stock CometBFT consensus test built by ballot.py"]
async fn replay() {
    let cases = schedules(vec![
        vec![4, 1, 2, 3, 4],
        vec![4, 1, 3, 4, 2],
        vec![5, 1, 2, 3, 4],
        vec![5, 1, 3, 2, 4],
        vec![5, 1, 3, 4, 2],
        vec![6, 1, 2],
        vec![6, 1, 3, 2],
        vec![6, 1, 3, 4, 2],
    ]);
    for case in cases {
        let mode = case[0];
        let fx = Fixture::genesis(1);
        let dir = tempfile::tempdir().unwrap();
        let app = trusted_prefix(&fx, dir.path()).await;
        let env = checkpoint_proposal(&app, &fx, mode);
        let input = fixture(&app, &fx, &case, &env);
        let landing_height =
            if mode == 5 { next_height(&app) } else { app.state().unwrap().last_height };
        let handler = Ballot { app, landing_height, verdict: 0, hash: vec![] };
        run(handler, dir.path(), input, "./etna-ballot.test", "TestEtnaBallot").await;
    }
}

// Stock CometBFT builds the proposal and chooses the Comet hash. Only the
// parent, the envelope and the fixed signer come from the Rust fixture.
pub(super) fn fixture(
    app: &Node,
    fx: &Fixture,
    case: &[u64],
    env: &crate::envelope::EtnaEnvelope,
) -> Value {
    let (&mode, steps) = case.split_first().unwrap();
    let p = process_req(app, next_height(app), bft_time(app), vec![env.encode()]);
    let state = app.state().unwrap();
    let [(key, power)] = state.next_validators.as_slice() else { panic!("one validator") };
    json!({
        "mode": mode, "steps": steps, "chain": fx.request.chain_id.to_string(),
        "height": p.height.value(), "time": p.time.unix_timestamp(),
        "tx": p.txs[0].as_ref(), "next": p.next_validators_hash.as_bytes(),
        "proposer": p.proposer_address.as_bytes(), "parentHash": state.parent.hash.as_slice(),
        "parentID": state.last_comet_hash.as_slice(), "pubKey": key.as_bytes().as_slice(),
        "power": power,
    })
}

pub(super) async fn run(
    handler: impl AbciHandler,
    root: &std::path::Path,
    mut fixture: Value,
    binary: &str,
    test: &str,
) {
    let socket = root.join("app.sock");
    let address = format!("unix://{}", socket.display());
    let input = root.join("case.json");
    fixture["socket"] = json!(address);
    std::fs::write(&input, fixture.to_string()).unwrap();
    let run = async {
        while !socket.exists() {
            tokio::task::yield_now().await;
        }
        Command::new(binary)
            .arg(format!("-test.run=^{test}$"))
            .args(["-test.v", "-test.timeout=20s"])
            .env("ETNA_BALLOT_INPUT", input)
            .kill_on_drop(true)
            .output()
            .await
            .unwrap()
    };
    let output = tokio::select! {
        stopped = serve_with(handler, &address, |msg: &str| panic!("{msg}")) =>
            panic!("ABCI stopped for {test}: {stopped:?}"),
        result = timeout(Duration::from_secs(25), run) => result.expect("consensus timeout"),
    };
    let stdout = String::from_utf8(output.stdout).unwrap();
    let pass = format!("--- PASS: {test} (");
    assert!(
        output.status.success() && stdout.lines().any(|line| line.starts_with(&pass)),
        "{test} failed for mode {}: {stdout} {}",
        fixture["mode"],
        String::from_utf8_lossy(&output.stderr),
    );
    let traces: Vec<_> = stdout.lines().filter(|line| line.starts_with("ETNA ")).collect();
    assert_eq!(traces.len(), 1, "expected one {test} trace: {stdout}");
    println!("{}", traces[0]);
}
