//! Per-app finality and trust at H131, observed alongside stock Comet rounds.
use super::*;
use std::{future::poll_fn, pin::pin};

fn mark(mask: &mut u64, bit: u64) {
    assert_eq!(*mask & bit, 0, "duplicate ABCI observation");
    *mask |= bit;
}

// The trust worker may still be pinned to 126 while the L1 source already
// answers pin+1, even after Commit prunes 126. Check the full pair either way.
fn matched(app: &Node, pin: u64) -> bool {
    let height = app.trust.target.as_ref().unwrap().height;
    let latest = height == FIRST;
    check_target(app, pin + u64::from(latest), height);
    latest
}

#[derive(Default)]
struct Sample {
    seen: u64,
    trusted: u64,
    values: Option<[u64; 3]>,
}

impl Sample {
    fn record(&mut self, app: &Node, bit: u64, pin: u64, height: u64) {
        mark(&mut self.seen, bit);
        if matched(app, pin) {
            mark(&mut self.trusted, bit);
        }
        let disk = app.store.load().unwrap().unwrap();
        assert_eq!(disk.last_height, height);
        assert_eq!(app.state(), Some(&disk));
        assert!(app.pending.is_none() && app.store.fatal_evidence().unwrap().is_none());
        let checkpoint = disk.anchor.inbox.last_checkpoint_height;
        let retained = app.store.state_heights().unwrap();
        assert_eq!(retained, (checkpoint..=height).collect::<Vec<_>>());
        let values = [checkpoint, retained[0], code(&disk)];
        assert_eq!(*self.values.get_or_insert(values), values);
    }
}

#[derive(Default)]
struct Round {
    view: u64,
    matched: u64,
    prepared: u64,
    accepted: u64,
    lag: u64,
    empty: u64,
    hot: u64,
    cold: u64,
    waited: u64,
    ahead: u64,
    committed: u64,
    judged: Sample,
    read: Sample,
}

pub(super) struct Trial {
    key: [u64; 3],
    stores: Vec<Store>,
    rounds: Mutex<[Round; 2]>,
}

impl Trial {
    pub(super) fn new(nodes: &[Node], mode: u64, [early, poll]: [u64; 2]) -> Arc<Self> {
        Arc::new(Self {
            key: [mode, early, poll],
            stores: nodes.iter().map(|app| app.store.clone()).collect(),
            rounds: Mutex::default(),
        })
    }

    pub(super) fn observer(self: &Arc<Self>, bit: u64) -> Observer {
        Observer { trial: self.clone(), bit, next: 0, included: false }
    }

    pub(super) fn rows(&self, votes: Vec<Vec<u64>>) -> Vec<Vec<u64>> {
        let rounds = self.rounds.lock().unwrap();
        let count = votes.len();
        assert!((1..=2).contains(&count));
        assert_eq!(count, rounds.iter().filter(|r| r.judged.seen != 0).count());
        let head = self.stores[0].load().unwrap().unwrap();
        assert_eq!(head.last_height, LAST);
        for store in &self.stores[1..] {
            assert_eq!(store.load().unwrap().as_ref(), Some(&head));
        }
        let mut rows = Vec::new();
        for (i, vote) in votes.into_iter().enumerate() {
            assert_eq!(vote.len(), 14);
            assert_eq!(vote[0], i as u64);
            let r = &rounds[i];
            assert_eq!(r.judged.seen, 7);
            assert_eq!(r.prepared, vote[2]);
            assert_eq!(r.committed, vote[9]);
            let end = if i + 1 == count {
                assert_eq!((r.read.seen, r.committed), (7, 7));
                &r.read
            } else {
                // Until another proposal arrives there are no further ABCI
                // transitions in an undecided round.
                assert_eq!((r.read.seen, r.hot | r.cold | r.committed), (0, 0));
                &r.judged
            };
            let mut row = self.key.to_vec();
            row.extend(vote);
            row.extend([
                r.view,
                r.matched,
                r.prepared,
                r.accepted,
                r.lag,
                r.empty,
                r.hot,
                r.cold,
                r.waited,
                r.ahead,
                r.committed,
                end.trusted,
            ]);
            row.extend(end.values.unwrap());
            rows.push(row);
        }
        rows
    }
}

// ABCI has no round field on these requests. Each peer sees one proposal
// per round, including rejections and the signed empty proposal.
pub(super) struct Observer {
    trial: Arc<Trial>,
    bit: u64,
    next: usize,
    included: bool,
}

impl Observer {
    pub(super) async fn echo(&self, app: &mut Node, pin: u64, message: &str) {
        assert!(self.included);
        if message == "finality/view" {
            assert_eq!(app.state().unwrap().last_height, LIMIT);
            assert_eq!(app.l1().state().finalized, pin);
            assert!(!matched(app, pin));
            if self.trial.key[2] == 1 {
                landing(app, pin, true).await;
            } else {
                app.l1().set_finalized(pin + 1);
            }
        } else {
            assert_eq!(message, "finality/read");
            assert_eq!(app.state().unwrap().last_height, LAST);
            assert_eq!(app.l1().state().finalized, pin + 1);
            if !matched(app, pin) {
                read_record(app, false, FIRST, pin + 1).await.unwrap();
            }
            trusted(app);
            let r = &mut self.trial.rounds.lock().unwrap()[self.next - 1];
            assert_eq!(r.committed, 7);
            r.read.record(app, self.bit, pin, LAST);
        }
    }

    pub(super) fn view(&self, app: &Node, pin: u64) {
        assert!(self.included);
        let r = &mut self.trial.rounds.lock().unwrap()[self.next];
        app.l1().state().calls.clear();
        let finalized = app.l1().state().finalized;
        if finalized == pin + 1 {
            mark(&mut r.view, self.bit);
        } else {
            assert_eq!(finalized, pin);
        }
        if matched(app, pin) {
            mark(&mut r.matched, self.bit);
        }
    }

    pub(super) fn process(&mut self, app: &Node, pin: u64, out: &Response, empty: bool) {
        use response::ProcessProposal::{Accept, Reject};
        let r = &mut self.trial.rounds.lock().unwrap()[self.next];
        match out {
            Response::ProcessProposal(Accept) => {
                assert!(!empty && app.halt.is_none());
                assert!(
                    app.l1()
                        .calls()
                        .starts_with(&[L1Call::Finalized, L1Call::CanonicalHash(pin + 1)])
                );
                mark(&mut r.accepted, self.bit);
            }
            Response::ProcessProposal(Reject) if empty => {
                assert!(app.l1().calls().is_empty());
                // The proposer preserves its earlier PrepareProposal halt.
                let reason = if r.prepared & self.bit != 0 {
                    "back_pressure"
                } else {
                    "placeholder_proposal"
                };
                assert_eq!(app.halt.as_deref(), Some(reason));
                mark(&mut r.empty, self.bit);
            }
            Response::ProcessProposal(Reject) => {
                // This label also covers an off-chain header. No canonical
                // hash was requested here because the source was behind.
                assert_eq!(app.halt.as_deref(), Some("anchor_not_final"));
                assert_eq!(app.l1().calls(), [L1Call::Finalized]);
                mark(&mut r.lag, self.bit);
            }
            _ => panic!("expected ProcessProposal"),
        }
        r.judged.record(app, self.bit, pin, LIMIT);
        self.next += 1;
    }

    pub(super) fn event(&mut self, app: &Node, pin: u64, event: Event) {
        match event {
            Event::Include => assert!(!std::mem::replace(&mut self.included, true)),
            Event::Prepare | Event::Blocked => {
                assert!(self.included);
                mark(&mut self.trial.rounds.lock().unwrap()[self.next].prepared, self.bit);
            }
            Event::Process => {}
            Event::Commit => {
                let r = &mut self.trial.rounds.lock().unwrap()[self.next - 1];
                assert_eq!(matched(app, pin), r.matched & self.bit != 0);
                mark(&mut r.committed, self.bit);
            }
            _ => panic!("unexpected H131 event"),
        }
    }

    pub(super) fn decide(&self, hot: bool) {
        let r = &mut self.trial.rounds.lock().unwrap()[self.next - 1];
        mark(if hot { &mut r.hot } else { &mut r.cold }, self.bit);
    }

    // Only the lagging observer needs a cold validation. Advance its own L1
    // after seeing a genuine Pending poll at the old finalized header.
    pub(super) async fn retry(
        &self,
        app: &mut Node,
        req: request::FinalizeBlock,
        parent: &AppState,
    ) -> Result<Response, AbciError> {
        let pin = parent.anchor.number;
        let (l1, engine, store) = (app.l1.clone(), app.engine.clone(), app.store.clone());
        assert_eq!(l1.state().finalized, pin);
        assert!(app.pending.is_none());
        l1.state().calls.clear();
        let start = engine.state().calls.len();
        let mut future = pin!(app.handle(Request::FinalizeBlock(req)));
        let mut waited = false;
        let out = poll_fn(|cx| {
            let result = future.as_mut().poll(cx);
            if !waited &&
                result.is_pending() &&
                l1.calls() == [L1Call::Finalized, L1Call::Header(pin)]
            {
                assert_eq!(l1.state().finalized, pin);
                assert_eq!(engine.state().calls.len(), start);
                assert_eq!(parent.last_height, LIMIT);
                assert_eq!(parent.anchor.inbox.last_checkpoint_height, CHECKPOINT);
                assert_eq!(store.load().unwrap().as_ref(), Some(parent));
                assert_eq!(
                    store.state_heights().unwrap(),
                    (CHECKPOINT..=LIMIT).collect::<Vec<_>>()
                );
                assert!(store.fatal_evidence().unwrap().is_none());
                let r = &mut self.trial.rounds.lock().unwrap()[self.next - 1];
                mark(&mut r.waited, self.bit);
                // Capture the split in durable floors before this peer can
                // resume. A read after all commits would miss that interval.
                let mut committed = None;
                for (i, peer) in self.trial.stores.iter().enumerate() {
                    let disk = peer.load().unwrap().unwrap();
                    if disk.last_height == LAST {
                        assert_eq!(disk.anchor.inbox.last_checkpoint_height, FIRST);
                        assert_eq!(
                            peer.state_heights().unwrap(),
                            (FIRST..=LAST).collect::<Vec<_>>()
                        );
                        assert!(peer.fatal_evidence().unwrap().is_none());
                        assert_eq!(committed.get_or_insert_with(|| disk.clone()), &disk);
                        mark(&mut r.ahead, 1 << i);
                    }
                }
                assert_eq!(r.ahead, r.committed);
                waited = true;
                l1.set_finalized(pin + 1);
            }
            result
        })
        .await?;
        assert!(waited);
        assert!(l1.calls().starts_with(&[
            L1Call::Finalized,
            L1Call::Header(pin),
            L1Call::Finalized,
            L1Call::CanonicalHash(pin + 1),
        ]));
        Ok(out)
    }
}
