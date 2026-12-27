//! Observe the same proposal waits while stock CometBFT owns the request and vote sequence.
use super::*;
use crate::server::AbciHandler;
use serde_json::json;
use std::{future::poll_fn, pin::pin};

struct Wire {
    app: Node,
    mode: u64,
    el: B256,
    hash: Vec<u8>,
    rows: Vec<[u64; 5]>,
}

fn state(store: &Store, pending: u64) -> [u64; 3] {
    let disk = store.load().unwrap().unwrap();
    assert!(store.fatal_evidence().unwrap().is_none());
    [disk.last_height + 39, pending, disk.anchor.number + 35]
}

impl Wire {
    fn snapshot(&self) -> [u64; 3] {
        let app = &self.app;
        assert_eq!(app.state(), app.store.load().unwrap().as_ref());
        state(&app.store, u64::from(app.pending.is_some()))
    }

    // Observe the actual Pending poll after the failed dependency and the
    // corresponding EL lookup. Keep polling the very same App::handle future.
    async fn observe(&mut self, req: Request, event: u64) -> Result<Response, AbciError> {
        use EngineCall::{Forkchoice, HeaderByNumber, NewPayload};

        let engine = self.app.engine.clone();
        let store = self.app.store.clone();
        let parent = self.app.state().unwrap().clone();
        let mode = self.mode;
        let el = self.el;
        engine.state().calls.clear();
        let mut observed = false;
        let mut call = pin!(self.app.handle(req));
        let answer = poll_fn(|cx| {
            let result = call.as_mut().poll(cx);
            if result.is_pending() && !observed {
                let calls = engine.calls();
                match (event, calls.as_slice()) {
                    // The timed-out call never completes MockEngine's initial delay.
                    (1, [HeaderByNumber(1), HeaderByNumber(2)]) => {
                        assert_eq!(mode, 1);
                        assert!(engine.state().delay_script.is_empty());
                    }
                    (1, [HeaderByNumber(1), NewPayload(hash), HeaderByNumber(2)]) => {
                        assert_eq!(*hash, el);
                        assert!(matches!(mode, 2 | 3 | 7));
                    }
                    (4, [Forkchoice { head, safe, finalized }, HeaderByNumber(3)]) => {
                        assert_eq!((*head, *safe), (el, el));
                        assert_eq!(*finalized, parent.anchor.inbox.last_checkpoint_hash);
                        assert!(matches!(mode, 6 | 7));
                    }
                    // Mode 1 can also suspend inside the delayed EL call itself.
                    _ => return result,
                }
                assert!(!engine.state().chain.contains_key(&3));
                assert_eq!(store.load().unwrap().as_ref(), Some(&parent));
                // The live future exclusively borrows App. Read the store now,
                // and mark the in-memory pending slot as unobserved (2).
                let [disk, pending, anchor] = state(&store, 2);
                self.rows.push([event, 0, disk, pending, anchor]);
                observed = true;
            }
            result
        })
        .await?;
        assert_eq!(observed, matches!((event, mode), (1, 1..=3 | 7) | (4, 6 | 7)));
        assert_eq!(store.load().unwrap().as_ref(), Some(&parent));
        Ok(answer)
    }
}

impl AbciHandler for Wire {
    async fn handle_request(&mut self, req: Request) -> Result<Response, AbciError> {
        let (event, result, reply) = match &req {
            Request::Flush => return self.app.handle(req).await,
            Request::Echo(e) => {
                assert_eq!(e.message, "wire");
                let message = json!({
                    "rows": std::mem::take(&mut self.rows),
                    "state": self.snapshot(),
                    "hash": self.hash,
                })
                .to_string();
                return Ok(Response::Echo(response::Echo { message }));
            }
            Request::ProcessProposal(p) => {
                assert!(self.hash.is_empty());
                let hash = p.hash;
                self.hash = hash.as_bytes().to_vec();
                assert_eq!(self.hash.len(), 32);
                let reply = self.observe(req, 1).await?;
                assert!(self.app.pending.is_none());
                let result = match &reply {
                    Response::ProcessProposal(response::ProcessProposal::Accept) => {
                        let cached = self.app.verdicts.get(&hash).unwrap();
                        assert_eq!(cached.block.header.hash_slow(), self.el);
                        assert!(self.app.halt.is_none());
                        1
                    }
                    Response::ProcessProposal(response::ProcessProposal::Reject) => {
                        assert!(self.app.verdicts.get(&hash).is_none());
                        let reason = match self.mode {
                            4 => "payload_invalid",
                            5 => "anchor_not_final",
                            _ => panic!("unexpected rejection"),
                        };
                        assert_eq!(self.app.halt.as_deref(), Some(reason));
                        2
                    }
                    other => panic!("unexpected ProcessProposal reply {other:?}"),
                };
                (2, result, reply)
            }
            Request::FinalizeBlock(p) => {
                assert_eq!(p.hash.as_bytes(), self.hash);
                assert!(self.app.verdicts.get(&p.hash).is_some());
                let reply = self.observe(req, 4).await?;
                let Response::FinalizeBlock(ref block) = reply else { unreachable!() };
                assert_eq!(block.app_hash.as_bytes(), self.el.as_slice());
                let pending = self.app.pending.as_ref().unwrap();
                assert_eq!(pending.last_comet_hash.as_slice(), self.hash);
                assert_eq!(pending.parent.hash, self.el);
                assert_eq!(pending.anchor.number, 66);
                assert_eq!(pending.anchor.hash, self.app.l1().state().headers[&66].hash());
                (5, 1, reply)
            }
            Request::Commit => {
                let pending = self.app.pending.clone().unwrap();
                let reply = self.app.handle(req).await?;
                assert!(matches!(reply, Response::Commit(_)));
                assert!(self.app.pending.is_none() && self.app.verdicts.0.is_empty());
                assert_eq!(self.app.store.load().unwrap().as_ref(), Some(&pending));
                assert_eq!(pending.last_comet_hash.as_slice(), self.hash);
                (7, 1, reply)
            }
            _ => panic!("unexpected wire request {req:?}"),
        };
        let [disk, pending, anchor] = self.snapshot();
        self.rows.push([event, result, disk, pending, anchor]);
        Ok(reply)
    }
}

#[tokio::test]
#[ignore = "requires the stock CometBFT TestEtnaWireWait binary"]
async fn replay() {
    let cases = schedules(vec![vec![1], vec![2], vec![3], vec![4], vec![5], vec![6], vec![7]]);
    let fx = wait::fixture();
    for case in cases {
        let &[mode] = case.as_slice() else { panic!("unexpected wire input {case:?}") };
        let dir = tempfile::tempdir().unwrap();
        let app = trusted_prefix(&fx, dir.path()).await;
        let env = wait::proposal(&app, &fx, mode);
        let el = env.block.header.hash_slow();
        let mut input = ballot::fixture(&app, &fx, &case, &env);
        input["el"] = json!(el.as_slice());
        let handler = Wire { app, mode, el, hash: vec![], rows: vec![] };
        ballot::run(handler, dir.path(), input, "./etna-wire.test", "TestEtnaWireWait").await;
    }
}
