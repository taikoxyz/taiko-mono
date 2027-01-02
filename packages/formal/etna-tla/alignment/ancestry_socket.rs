//! Replay at an older checkpoint with the real CometBFT handshake and block executor.
use super::{
    super::sync::{client_proposals, launch},
    *,
};
use crate::server::AbciHandler;
use std::path::PathBuf;
use tokio::sync::mpsc;

// The peer first receives the transactions and returns Comet block IDs.
// Only then can the app import the first landing and follow the second.
struct Session {
    inputs: Option<(Fixture, Producer)>,
    history: Option<History>,
    app: Option<Node>,
    calls: mpsc::UnboundedSender<(u64, u64)>,
    pending: Option<Staged>,
    discarded: Option<Staged>,
    retry: Option<Failure>,
    root: PathBuf,
    opened_at: u64,
    pin: u64,
    tip: u64,
}

// The socket and Go process use real time. Advance the test clock only
// while handling an Echo, never while waiting for the next socket message.
async fn expire(failed: Failure) {
    let remaining = failed.delay.saturating_sub(failed.at.elapsed());
    advance(remaining).await;
    assert!(failed.at.elapsed() >= failed.delay);
}

impl AbciHandler for Session {
    async fn handle_request(&mut self, req: Request) -> Result<Response, AbciError> {
        if self.inputs.is_some() && matches!(req, Request::Flush) {
            return Ok(Response::Flush);
        }
        if let Request::Echo(e) = &req {
            if let Some((fx, mut peer)) = self.inputs.take() {
                let ids: Vec<String> = serde_json::from_str(&e.message).unwrap();
                let blocks = &mut peer.decided[(FLOOR - 1) as usize..];
                assert_eq!(ids.len(), blocks.len());
                for (id, (block, _)) in ids.iter().zip(blocks) {
                    block.hash = id.parse().unwrap();
                    assert_eq!(block.hash.as_bytes().len(), 32);
                }
                let history = History::new(fx, peer);
                self.app = Some(history.startup(&self.root, self.pin).await);
                self.history = Some(history);
            } else {
                let history = self.history.as_ref().unwrap();
                let mut app = self.app.take().unwrap();
                app.l1().state().calls.clear();
                tokio::time::pause();
                match e.message.parse::<u64>().unwrap() {
                    step @ (3 | 4 | 6 | 9 | 10) => {
                        if let Some(failed) = self.retry.take() {
                            // Modes 62, 66 and 75 omit the idle interval.
                            assert!(matches!(step, 3 | 6));
                            expire(failed).await;
                        }
                        let ready = app.trust.is_ready();
                        let failure = history.poll(&mut app, step, self.pin).await;
                        if let Some(failed) = failure {
                            assert_eq!(
                                failed.delay,
                                if ready { MATCHED_RETRY } else { Duration::ZERO }
                            );
                            if ready {
                                self.retry = Some(failed);
                            }
                        } else {
                            assert!(!matches!(step, 6 | 10));
                        }
                    }
                    7 => self.retry.as_ref().unwrap().boundary(&mut app, 7).await,
                    8 => {
                        // The transport can take longer than the last millisecond.
                        expire(self.retry.take().unwrap()).await;
                        assert!(app.l1().calls().is_empty());
                    }
                    step @ (12 | 13) => {
                        assert_eq!(self.pin + 1, self.tip);
                        history.poll_across_finality(&mut app, step, self.pin).await;
                        self.pin = self.tip;
                    }
                    5 => {
                        assert_eq!(self.pin + 1, self.tip);
                        self.pin += 1;
                        app.l1().set_finalized(self.pin);
                    }
                    11 => {
                        assert!(self.discarded.is_none());
                        self.discarded = self.pending.take();
                        app = history.restart(app, &self.root, self.opened_at).await;
                        if let Some(old) = &self.discarded {
                            old.check_reopened(&app);
                        }
                        if let Some(failed) = self.retry.take() {
                            assert!(failed.at.elapsed() < failed.delay);
                        }
                        self.opened_at = app.state().unwrap().last_height;
                        self.calls.send((11, self.opened_at)).unwrap();
                    }
                    step => panic!("unexpected ancestor step {step}"),
                }
                tokio::time::resume();
                self.app = Some(app);
            }
        }
        let history = self.history.as_ref().expect("missing Comet block IDs");
        let app = self.app.as_mut().unwrap();
        let sample = matches!(&req, Request::Query(q) if q.path == b"/status");
        let reply = match req {
            Request::FinalizeBlock(block) => {
                let h = block.height.value();
                let (source, expected) = &history.peer.above(h - 1)[0];
                assert_eq!(block.hash, source.hash);
                assert_eq!(block.txs, source.txs);
                let (staged, reply) = Staged::finalize(app, block).await?;
                assert_eq!(&reply, expected);
                if let Some(old) = self.discarded.take() {
                    // The handshaker resends the same decision to the reopened app.
                    assert_eq!(staged, old);
                }
                assert!(self.pending.replace(staged).is_none());
                self.calls.send((14, h)).unwrap();
                Response::FinalizeBlock(reply)
            }
            Request::Commit => {
                let staged = self.pending.take().expect("missing FinalizeBlock");
                let reply = staged.commit(app).await?;
                self.calls.send((15, app.state().unwrap().last_height)).unwrap();
                Response::Commit(reply)
            }
            other => app.handle(other).await?,
        };
        if sample {
            let Response::Query(status) = &reply else { panic!("missing status") };
            let cursor = app.state().unwrap().last_height;
            if let Some(staged) = &self.pending {
                staged.check(app);
                history.check_committed(app, cursor, self.pin, self.tip, status);
            } else {
                history.check_status(app, cursor, self.pin, self.tip, status);
            }
            history.published_height(&self.root, self.opened_at);
        }
        Ok(reply)
    }
}

#[tokio::test]
#[ignore = "requires the staged etna-comet binary"]
async fn replay() {
    for case in schedules(cases()) {
        let dir = tempfile::tempdir().unwrap();
        let (fx, peer) = inputs().await;
        let proposals = client_proposals(&peer.decided, FLOOR);
        let parent = peer.app.engine().state().chain[&(FLOOR - 1)].hash_slow();
        let tip = final_pin(case[0], landing_pin(&fx));
        let genesis = fx.doc.to_json_pretty();
        let (calls, mut received) = mpsc::unbounded_channel();
        let handler = Session {
            calls,
            inputs: Some((fx, peer)),
            history: None,
            app: None,
            pending: None,
            discarded: None,
            retry: None,
            root: dir.path().into(),
            opened_at: FLOOR,
            pin: initial_pin(case[0], tip),
            tip,
        };
        launch(handler, dir.path(), &case, genesis, parent, &proposals, Some(tip - 1)).await;

        // Only real ABCI calls reach this channel. A saved Comet response
        // must not cause another app write, even if every sampled head agrees.
        let mut head = FLOOR;
        for &step in &case[1..] {
            if matches!(step, 2 | 14) {
                assert_eq!(received.try_recv().unwrap(), (14, head + 1));
            }
            if matches!(step, 2 | 15) {
                head += 1;
                assert_eq!(received.try_recv().unwrap(), (15, head));
            }
            if step == 11 {
                assert_eq!(received.try_recv().unwrap(), (11, head));
            }
        }
        assert_eq!(head, S);
        assert!(received.is_empty());
    }
}
