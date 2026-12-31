//! Observe a single peer across interrupted H131 application, startup,
//! the stock Comet handshake and the next committed settlement.
use super::*;

#[derive(Default)]
struct Trace {
    first: Option<AppState>,
    decided: Option<(request::FinalizeBlock, response::FinalizeBlock, AppState)>,
    live: u64,
    replayed: u64,
    advanced: u64,
    saved: bool,
    reopened: bool,
    infos: usize,
    samples: Vec<[u64; 8]>,
}

pub(super) struct Trial {
    mode: u64,
    target: u64,
    stop: u64,
    trace: Mutex<Trace>,
}

impl Trial {
    pub(super) fn new(mode: u64, target: u64, stop: u64) -> Arc<Self> {
        Arc::new(Self { mode, target, stop, trace: Mutex::default() })
    }

    pub(super) fn first(&self) -> AppState {
        self.trace.lock().unwrap().first.clone().unwrap()
    }

    pub(super) async fn info(
        &self,
        app: &mut Node,
        bit: u64,
        req: Request,
    ) -> Result<Response, AbciError> {
        assert_eq!(bit, self.target);
        let reply = app.handle(req).await?;
        let Response::Info(status) = &reply else { unreachable!() };
        // A file can already exist at 131 while the process still reports
        // its live state at 130. Info consults that state and its EL block.
        let state = app.state().unwrap();
        assert_eq!(status.last_block_height.value(), state.last_height);
        assert_eq!(status.last_block_app_hash.as_bytes(), state.parent.hash.as_slice());
        self.trace.lock().unwrap().infos += 1;
        Ok(reply)
    }

    pub(super) async fn decide(
        &self,
        app: &mut Node,
        bit: u64,
        history: &snapshot::History,
        req: request::FinalizeBlock,
    ) -> Result<Response, AbciError> {
        let replay = self.trace.lock().unwrap().reopened;
        if replay {
            assert_eq!(bit, self.target);
            assert!(app.verdicts.0.is_empty() && app.pending.is_none());
            assert_eq!(self.trace.lock().unwrap().samples.len(), 2);
        }
        assert_eq!(app.verdicts.get(&req.hash).is_none(), replay);
        let out = apply(app, self.mode, history, req.clone(), None, replay).await?;
        let Response::FinalizeBlock(reply) = &out else { unreachable!() };
        let pending = app.pending.as_ref().unwrap();
        let mut trace = self.trace.lock().unwrap();
        // The two unaffected peers finalize first. Their actual request,
        // response and next state must also hold on a cold replay.
        if let Some((original, result, state)) = &trace.decided {
            assert_eq!((&req, reply, pending), (original, result, state));
        } else {
            assert_ne!(bit, self.target);
            trace.decided = Some((req, reply.clone(), pending.clone()));
        }
        let mask = if replay { &mut trace.replayed } else { &mut trace.live };
        assert_eq!(*mask & bit, 0);
        *mask |= bit;
        Ok(out)
    }

    pub(super) async fn echo(&self, app: &mut Node, bit: u64, pin: u64, command: &str) {
        if command == "store/next" {
            self.advance(app, bit, pin).await;
            return;
        }
        assert_eq!(bit, self.target);
        match command {
            "store/save" => {
                // Materialize exactly the image between save and prune in
                // Commit, without changing the live state or answering Commit.
                assert_eq!(self.stop, 3);
                let pending = app.pending.as_ref().unwrap();
                assert_eq!(pending.last_height, LAST);
                assert_eq!(app.state().unwrap().last_height, LIMIT);
                assert_eq!(app.store.load().unwrap().as_ref(), app.state());
                app.store.save(pending).unwrap();
                assert_eq!(app.store.load().unwrap().as_ref(), Some(pending));
                assert_eq!(
                    app.store.state_heights().unwrap(),
                    (CHECKPOINT..=LAST).collect::<Vec<_>>()
                );
                self.trace.lock().unwrap().saved = true;
            }
            "store/reopen" => {
                let disk = app.store.load().unwrap().unwrap();
                let retained = app.store.state_heights().unwrap();
                let doc = generation::published(app);
                let l1 = MockL1::default();
                *l1.state() = std::mem::take(&mut *app.l1().state());
                *app = generation::boot(
                    l1,
                    app.engine().reopen(),
                    app.params.clone(),
                    app.store.clone(),
                )
                .await;
                assert_eq!(app.state(), Some(&disk));
                assert_eq!(generation::published(app), doc);
                assert!(app.pending.is_none() && app.verdicts.0.is_empty());
                assert_eq!(app.l1().state().finalized, pin + 1);
                read_record(app, false, FIRST, pin + 1).await.unwrap();
                check_target(app, pin + 1, FIRST);
                assert_eq!(app.store.state_heights().unwrap(), retained);
                let mut trace = self.trace.lock().unwrap();
                assert_eq!((trace.samples.len(), trace.infos), (1, 1));
                assert!(!trace.reopened);
                trace.reopened = true;
            }
            "store/sample" => self.sample(app, pin),
            _ => panic!("unexpected store command {command}"),
        }
    }

    fn sample(&self, app: &Node, pin: u64) {
        let mut trace = self.trace.lock().unwrap();
        let step = trace.samples.len();
        assert_eq!(trace.infos, [0, 1, 3, 4][step]);
        assert_eq!(trace.reopened, step > 0);
        assert_eq!(trace.saved, self.stop == 3);
        let disk = app.store.load().unwrap().unwrap();
        let retained = app.store.state_heights().unwrap();
        let floor = retained[0];
        assert_eq!(retained, (floor..=disk.last_height).collect::<Vec<_>>());
        assert!(app.store.fatal_evidence().unwrap().is_none());
        let local = app.state().unwrap();
        if step == 0 && trace.saved {
            assert_eq!(app.pending.as_ref(), Some(&disk));
            assert_eq!(app.store.load_at(LIMIT).unwrap().as_ref(), Some(local));
        } else {
            assert_eq!(local, &disk);
        }
        if step > 0 {
            assert!(app.pending.is_none() && app.verdicts.0.is_empty());
        }
        let engine = app.engine().state();
        let (&el, header) = engine.chain.last_key_value().unwrap();
        let executed = if el == LAST { &trace.decided.as_ref().unwrap().2 } else { local };
        assert_eq!((el, header.hash_slow()), (executed.last_height, executed.parent.hash));
        let target = app.trust.target.as_ref().unwrap();
        let offset = u64::from(step == 3);
        check_target(app, pin + 1 + offset, FIRST + offset);
        trace.samples.push([
            disk.last_height,
            local.last_height,
            app.pending.as_ref().map_or(0, |state| state.last_height),
            el,
            disk.anchor.inbox.last_checkpoint_height,
            floor,
            target.height,
            code(&disk),
        ]);
    }

    pub(super) fn check_floor(&self, app: &Node, bit: u64) {
        // An interrupted save can leave one extra state until a later
        // Commit moves the retained floor again.
        let floor = if bit == self.target && self.stop == 3 { CHECKPOINT } else { FIRST };
        assert_eq!(app.store.state_heights().unwrap(), (floor..=LAST).collect::<Vec<_>>());
    }

    async fn advance(&self, app: &mut Node, bit: u64, pin: u64) {
        self.check_floor(app, bit);
        let disk = app.store.load().unwrap().unwrap();
        assert_eq!(app.state(), Some(&disk));
        assert!(app.pending.is_none() && app.verdicts.0.is_empty());
        assert_eq!(app.l1().state().finalized, pin + 1);
        check_target(app, pin + 1, FIRST);
        let first = app.store.load_at(FIRST).unwrap().unwrap();
        {
            let mut trace = self.trace.lock().unwrap();
            assert_eq!((trace.samples.len(), trace.infos), (3, 4));
            assert_eq!(disk, trace.decided.as_ref().unwrap().2);
            assert_eq!(trace.first.get_or_insert_with(|| first.clone()), &first);
            assert_eq!(trace.advanced & bit, 0);
            trace.advanced |= bit;
        }
        let next = app.store.load_at(EPOCH_BOUNDARY).unwrap().unwrap();
        include(app, pin + 1, &next);
        app.l1().set_finalized(pin + 2);
        read_record(app, false, EPOCH_BOUNDARY, pin + 2).await.unwrap();
        check_target(app, pin + 2, EPOCH_BOUNDARY);
        self.check_floor(app, bit);
    }

    pub(super) fn rows(&self, samples: Vec<Vec<u64>>, events: &[Events]) -> Vec<Vec<u64>> {
        let trace = self.trace.lock().unwrap();
        assert_eq!((samples.len(), trace.samples.len(), trace.infos), (4, 4, 5));
        assert_eq!(trace.advanced, 7);
        assert_eq!(trace.live, if self.stop == 0 { 7 ^ self.target } else { 7 });
        assert_eq!(trace.replayed, if self.stop <= 2 { self.target } else { 0 });
        let mut rows = Vec::new();
        for (step, (sample, app)) in samples.into_iter().zip(&trace.samples).enumerate() {
            assert_eq!(sample.len(), 17);
            assert_eq!(sample[0], step as u64);
            assert_eq!(sample[4], app[1]);
            if step == 0 {
                let commits = if self.stop == 3 { 7 ^ self.target } else { 7 };
                let actor = sample[14];
                assert_eq!(events[5].masks, [0, actor, 7, commits, 7, actor, 7]);
            } else if step == 3 {
                assert_eq!(events[6].masks, [0, sample[14], 7, 7, 0, 0, 0]);
            }
            let mut row = vec![self.mode, self.target, self.stop];
            row.extend(sample);
            row.extend(app);
            rows.push(row);
        }
        rows
    }
}
