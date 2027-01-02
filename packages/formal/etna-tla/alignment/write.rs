//! RECOV-8-7 through a real ABCI connection and two launcher processes.
use super::*;
use crate::{
    server::{AbciHandler, serve_with},
    store::AppState,
};
use std::time::Duration;
use tokio::time::timeout;

struct Write {
    app: Node,
    fx: Fixture,
    mode: u64,
    reopen: bool,
    refresh_after: u64,
    accepted: Option<request::ProcessProposal>,
    first: Option<(request::FinalizeBlock, response::FinalizeBlock, AppState)>,
    rows: Vec<[u64; 9]>,
}

impl Write {
    fn sample(&mut self, event: u64, comet: u64) {
        let app = &self.app;
        let state = app.state().unwrap();
        let disk = app.store.load().unwrap().unwrap();
        assert_eq!(state, &disk);
        // The EL keeps the original execution even when a fresh app has
        // neither a pending state nor a durable state for that block.
        let executed = self.first.as_ref().map_or(state, |(_, _, next)| next);
        let engine = app.engine().state();
        let (height, header) = engine.chain.last_key_value().unwrap();
        assert_eq!((*height, header.hash_slow()), (executed.last_height, executed.parent.hash));
        self.rows.push([
            self.mode,
            event,
            state.last_height + 39,
            disk.last_height + 39,
            app.pending.as_ref().map_or(0, |s| s.last_height + 39),
            height + 39,
            app.store.fatal_evidence().unwrap().is_some() as u64,
            app.trust.is_ready() as u64,
            comet,
        ]);
    }
}

impl AbciHandler for Write {
    async fn handle_request(&mut self, req: Request) -> Result<Response, AbciError> {
        // Schedule one worker poll between app calls, without relying on
        // wall-clock ticks. Commit's Flush precedes the Comet state save.
        if self.refresh_after != 0 && self.rows.last().unwrap()[1] == self.refresh_after {
            assert!(self.app.trust.target.is_none() && !self.app.trust.is_ready());
            // Verify both local hashes and the record read at finalized L1 block 68.
            poll(&mut self.app, false, 3).await;
            assert!(self.app.trust.is_ready());
            self.sample(10, 0);
        }
        let app = &mut self.app;
        match req {
            Request::Echo(e) if e.message == "next" => {
                let message = resume::next_block(app, &self.fx).await;
                Ok(Response::Echo(response::Echo { message }))
            }
            Request::ProcessProposal(p) => {
                assert!(self.accepted.replace(p.clone()).is_none());
                app.handle(Request::ProcessProposal(p)).await
            }
            // The launcher supervisor sends these only after Wait and an
            // independent read of Comet's state and block databases.
            Request::Echo(e) => {
                let (phase, head) = e.message.split_once(' ').unwrap();
                let event = match phase {
                    "exited" => 4,
                    "saved" => 8,
                    _ => panic!("unexpected barrier {phase}"),
                };
                self.sample(event, head.parse().unwrap());
                if event == 4 && self.reopen {
                    self.app = reopen_committed(&self.app).await;
                }
                let message = if event == 8 { json!(self.rows).to_string() } else { e.message };
                Ok(Response::Echo(response::Echo { message }))
            }
            _ if self.accepted.is_none() => app.handle(req).await,
            Request::Flush => app.handle(req).await,
            Request::Info(r) => {
                let reply = app.handle(Request::Info(r)).await?;
                let Response::Info(info) = &reply else { unreachable!() };
                let state = app.state().unwrap();
                assert_eq!(info.last_block_height.value(), state.last_height);
                assert_eq!(info.last_block_app_hash.as_bytes(), state.parent.hash.as_slice());
                self.sample(if self.first.is_some() { 5 } else { 1 }, 0);
                Ok(reply)
            }
            Request::FinalizeBlock(r) => {
                assert_eq!(r.hash, self.accepted.as_ref().unwrap().hash);
                assert_eq!(app.verdicts.get(&r.hash).is_some(), self.first.is_none());
                let before = app.engine().calls().len();
                let ready = app.trust.is_ready();
                let reply = finalize(app, r.clone()).await?;
                let pending = app.pending.as_ref().unwrap();
                // Only a refresh before replay execution can restore its safe hash.
                let updates: Vec<_> = app
                    .engine()
                    .calls()
                    .into_iter()
                    .skip(before)
                    .filter(|call| matches!(call, EngineCall::Forkchoice { .. }))
                    .collect();
                let head = pending.parent.hash;
                let safe = if ready { head } else { B256::ZERO };
                let finalized = app.store.load_at(3).unwrap().unwrap().parent.hash;
                assert_eq!(updates, [EngineCall::Forkchoice { head, safe, finalized }]);
                if let Some((req, expected, state)) = &self.first {
                    assert_eq!((&r, &reply, pending), (req, expected, state));
                    self.sample(6, 0);
                } else {
                    self.first = Some((r, reply.clone(), pending.clone()));
                    self.sample(2, 0);
                }
                Ok(Response::FinalizeBlock(reply))
            }
            Request::Commit if matches!(self.rows.last().unwrap()[1], 2 | 4) => {
                let error = storage::fail_create(app).await;
                assert_eq!(app.pending.as_ref(), Some(&self.first.as_ref().unwrap().2));
                self.sample(if self.rows.last().unwrap()[1] == 2 { 3 } else { 9 }, 0);
                Err(error)
            }
            Request::Commit => {
                let reply = commit(app).await?;
                assert_eq!(app.state(), Some(&self.first.as_ref().unwrap().2));
                self.sample(7, 0);
                Ok(Response::Commit(reply))
            }
            other => panic!("unexpected handshake request: {other:?}"),
        }
    }
}

#[tokio::test]
#[ignore = "requires the staged etna-comet test binary built by execution.py"]
async fn replay() {
    let fx = handshake::fixture();
    // Mode, fresh app, extra failed Commit, refresh after event (0 disables it).
    for case in schedules(vec![
        vec![1, 0, 0, 0],
        vec![2, 1, 0, 0],
        vec![3, 0, 1, 0],
        vec![4, 1, 0, 4],
        vec![5, 1, 0, 5],
        vec![6, 1, 0, 6],
        vec![7, 1, 0, 7],
    ]) {
        let &[mode, cold, probe, refresh_after] = case.as_slice() else {
            panic!("invalid write schedule")
        };
        assert!(matches!((cold, probe, refresh_after), (0, 0 | 1, 0) | (1, 0, 0 | 4..=7)));
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        let (app, first, second) = reopen(&fx, root, 61).await;
        let socket = handshake::write_case(
            &fx,
            root,
            mode,
            &[probe],
            app.state().unwrap(),
            &first,
            &second,
            None,
        );
        let worker = Write {
            app,
            fx: fx.clone(),
            mode,
            reopen: cold == 1,
            refresh_after,
            accepted: None,
            first: None,
            rows: vec![[mode, 0, cold, probe, refresh_after, 0, 0, 0, 0]],
        };
        let output = tokio::select! {
            done = serve_with(worker, &socket, |reason: &str| panic!("{reason}")) =>
                panic!("unexpected worker exit: {done:?}"),
            output = timeout(Duration::from_secs(35), handshake::run_launcher(root, &case, "TestEtnaWrite")) =>
                output.expect("launcher timeout"),
        };
        let stdout = String::from_utf8(output.stdout).unwrap();
        let mut histories = stdout.lines().filter_map(|line| line.strip_prefix("WRITE "));
        println!("ETNA {}", histories.next().unwrap());
        assert!(histories.next().is_none());
    }
}
