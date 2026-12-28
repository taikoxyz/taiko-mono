//! Follow a proposal through RPC reads, cold finalization and a fresh store open.
use super::*;
use crate::l1::RpcL1Source;
use alloy_consensus::Header;
use rpc::client::{connect_http_with_timeout, http_timeout_for};
use serde_json::{Value, json};
use std::{
    pin::pin,
    time::{Duration, Instant},
};
use test_harness::rpc_fixture::Endpoint;

type RpcApp = App<RpcL1Source, MockEngine>;
type Observation = [u64; 9];

struct Run {
    mode: u64,
    endpoint: Endpoint,
    store: Store,
    engine: Arc<MockEngine>,
    old: Header,
    target: RawL1Header,
    rows: Vec<Observation>,
}

impl Run {
    fn record(&mut self, event: u64, sample: u64, number: u64) {
        let disk = self.store.load().unwrap().unwrap();
        let payloads =
            self.engine.calls().iter().filter(|c| matches!(c, EngineCall::NewPayload(_))).count();
        self.rows.push([
            self.mode,
            self.rows.len() as u64 + 1,
            event,
            sample,
            number,
            disk.last_height,
            disk.anchor.number,
            payloads as u64,
            u64::from(self.store.fatal_evidence().unwrap().is_some()),
        ]);
    }

    // Observe the actual method and numeric tag. A finalized head above
    // the candidate still requires the hash at the candidate's height.
    fn answer(&mut self, call: Value, sample: u64) -> Value {
        let params = &call["params"];
        let method = call["method"].as_str().unwrap();
        if params == &json!(["finalized", false]) {
            assert_eq!(method, "eth_getBlockByNumber");
            let tip = match sample {
                0 | 1 | 2 | 7..=9 => 65_u64,
                3 => 0,
                4..=6 => 67,
                _ => panic!("unknown finality sample {sample}"),
            };
            self.record(1, sample, tip);
            return if sample == 3 {
                json!({"error":{"code":-32000,"message":"unavailable"}})
            } else {
                json!({"result":{"number":format!("0x{tip:x}")}})
            };
        }
        let number =
            u64::from_str_radix(params[0].as_str().unwrap().strip_prefix("0x").unwrap(), 16)
                .unwrap();
        let mut prior = self.old.clone();
        if matches!(sample, 8 | 9) {
            prior.timestamp = self.target.timestamp();
        }
        let value = match method {
            "eth_getBlockByNumber" => {
                assert_eq!(params, &json!([params[0], false]));
                self.record(2, sample, number);
                match number {
                    65 => {
                        let mut block = json!(prior);
                        block["hash"] = json!(prior.hash_slow());
                        block
                    }
                    66 => match sample {
                        4 => json!({"number":"0x42","hash":self.target.hash()}),
                        5 => json!({"number":"0x42","hash":prior.hash_slow()}),
                        6 => json!({"number":"0x41","hash":prior.hash_slow()}),
                        _ => panic!("unexpected canonical hash query {call}"),
                    },
                    _ => panic!("unexpected block query {call}"),
                }
            }
            "debug_getRawHeader" => {
                assert_eq!(params, &json!(["0x41"]));
                self.record(3, sample, number);
                match sample {
                    2 | 9 => return json!({"error":{"code":-32601,"message":"Method not found"}}),
                    7 => json!(self.target.raw()),
                    _ => json!(RawL1Header::from(&prior).raw()),
                }
            }
            _ => panic!("unexpected request {call}"),
        };
        json!({"result":value})
    }

    // One continuous application call owns all retries. The endpoint
    // suspends each response until the durable state has been read.
    async fn drive(
        &mut self,
        node: &mut RpcApp,
        req: Request,
        samples: &[u64],
    ) -> Result<Response, AbciError> {
        let mut handle = pin!(node.handle(req));
        let mut samples = samples.iter().copied();
        let mut current = None;
        loop {
            tokio::select! {
                result = &mut handle => {
                    assert!(samples.next().is_none(), "returned before consuming the input");
                    return result;
                }
                incoming = self.endpoint.requests.recv() => {
                    let (call, reply) = incoming.expect("HTTP responder exited");
                    if call["params"][0] == "finalized" {
                        current = Some(samples.next().expect("extra finality request"));
                    }
                    let answer = self.answer(call, current.expect("no finality query"));
                    reply.send(answer).unwrap();
                }
            }
        }
    }
}

async fn run(case: &[u64]) -> Vec<Observation> {
    let (&mode, samples) = case.split_first().unwrap();
    let fx = Fixture::genesis(1);
    let dir = tempfile::tempdir().unwrap();
    let prefix = trusted_prefix(&fx, dir.path()).await;
    let old = prefix.l1().state().headers[&65].clone();
    let old = alloy_rlp::decode_exact::<Header>(old.raw()).unwrap();
    let env = checkpoint_proposal(&prefix, &fx, 7);
    let target = env.anchor.as_ref().unwrap().l1_header.clone();
    let hash = env.block.header.hash_slow();
    let proposal =
        process_req(&prefix, next_height(&prefix), bft_time(&prefix), vec![env.encode()]);
    let decision = finalize_req(&proposal);
    let engine = prefix.engine().reopen();
    drop(prefix);

    let endpoint = Endpoint::start().await;
    let opts = AppOptions::default();
    let l1 = RpcL1Source::new(connect_http_with_timeout(
        endpoint.url.clone(),
        http_timeout_for(opts.l1_timeout),
    ));
    let store = Store::new(dir.path().to_owned());
    let mut node = App::new(l1.clone(), engine, fx.params.clone(), store.clone(), opts).unwrap();
    let mut obs =
        Run { mode, endpoint, store, engine: node.engine.clone(), old, target, rows: Vec::new() };
    let outcome = obs.drive(&mut node, Request::ProcessProposal(proposal), &[0]).await.unwrap();
    assert!(matches!(outcome, Response::ProcessProposal(response::ProcessProposal::Reject)));
    assert_eq!(node.halt.as_deref(), Some("anchor_not_final"));
    assert!(node.verdicts.0.is_empty() && node.pending.is_none());
    obs.record(4, 0, 0);
    let start = Instant::now();
    match obs.drive(&mut node, Request::FinalizeBlock(decision), samples).await {
        Ok(Response::FinalizeBlock(_)) => {
            let pending = node.pending.clone().unwrap();
            assert_eq!(pending.parent.hash, hash);
            assert_eq!(pending.anchor.hash, obs.target.hash());
            assert_eq!(node.state().unwrap().last_height, 2);
            assert!(obs.engine.calls().contains(&EngineCall::NewPayload(hash)));
            obs.record(5, 0, 0);
            assert!(matches!(node.handle(Request::Commit).await, Ok(Response::Commit(_))));
            assert_eq!(node.state(), Some(&pending));
            assert_eq!(obs.store.load().unwrap(), Some(pending));
            obs.record(6, 0, 0);
        }
        Err(AbciError::SafetyHalt(reason)) => {
            assert!(node.pending.is_none());
            assert!(obs.store.fatal_evidence().unwrap().unwrap().contains(&reason));
            let event = if reason.contains("not on the own L1 chain") {
                assert!(start.elapsed() >= Duration::from_secs(5));
                if matches!(samples.last(), Some(8 | 9)) {
                    assert!(reason.contains("timestamp"), "{reason}");
                } else {
                    assert!(reason.contains("the own L1 holds"), "{reason}");
                }
                7
            } else {
                let expected = if samples.last() == Some(&6) {
                    L1Error::HeaderNumberMismatch { requested: 66, got: 65 }
                } else {
                    L1Error::HeaderHashMismatch {
                        number: 65,
                        reported: obs.old.hash_slow(),
                        computed: obs.target.hash(),
                    }
                };
                assert!(reason.contains(&expected.to_string()), "{reason}");
                10
            };
            obs.record(event, 0, 0);
        }
        other => panic!("unexpected decision {other:?}"),
    }
    let engine = node.engine().reopen();
    drop(node);
    let saved = obs.store.load().unwrap();
    match App::new(l1, engine, fx.params, Store::new(dir.path().to_owned()), opts) {
        Ok(app) => {
            assert_eq!(app.state(), saved.as_ref());
            assert!(app.pending.is_none());
            obs.record(8, 0, 0);
        }
        Err(AbciError::SafetyHalt(reason)) => {
            assert!(reason.contains("persisted fatal evidence"), "{reason}");
            obs.record(9, 0, 0);
        }
        other => panic!("unexpected reopen {other:?}"),
    }
    obs.rows
}

#[tokio::test]
async fn confirm() {
    let cases = schedules(vec![
        vec![1, 4],
        vec![2, 1, 4],
        vec![3, 2, 4],
        vec![4, 3, 4],
        vec![5, 5, 5, 4],
        vec![6, 6],
        vec![7, 5, 5, 5, 5, 5, 5, 5],
        vec![8, 7],
        vec![9, 9, 9, 9, 9, 9, 9, 9],
        // Additional changes of backend between reads in the native run.
        vec![10, 5, 3, 2, 4],
        vec![11, 2, 1, 6],
        vec![12, 5, 5, 5, 5, 5, 3, 5, 4],
        vec![13, 8, 5, 5, 5, 5, 5, 5],
        vec![14, 8, 8, 8, 8, 8, 8, 8],
        // Treating the missing raw method as unavailable would break the streak.
        vec![15, 8, 8, 8, 8, 9, 8, 8],
    ]);
    for case in cases {
        let rows = tokio::time::timeout(Duration::from_secs(35), run(&case)).await.unwrap();
        println!("ETNA {}", serde_json::to_string(&rows).unwrap());
    }
}
