use std::time::Duration;

use alloy_primitives::{B256, U256};
use tendermint::block::BlockIdFlag;

use super::{
    proposal::{
        bft_time, commit, decide, finalize, finalize_req, judge, next_height, prepare, prepare_req,
        process_req, propose, step,
    },
    signers::{MIN_STAKE, node},
    *,
};
use crate::{
    EngineError, PayloadVerdict,
    store::AppState,
    test_utils::{commit_info, extended_commit_info},
};

fn lose_blocks_above(engine: &MockEngine, keep: u64) {
    let mut engine = engine.state();
    engine.chain.retain(|number, _| *number <= keep);
    engine.known.retain(|_, header| header.number <= keep);
    let held: Vec<_> = engine.chain.values().map(|header| header.hash_slow()).collect();
    engine.historical_state.extend(held);
    engine.require_payload_parent = true;
    engine.calls.clear();
}

async fn decide_next(app: &mut App<MockL1, MockEngine>) -> request::FinalizeBlock {
    let envelope = propose(app).await;
    let (accepted, req) = judge(app, &envelope).await;
    assert_eq!(accepted, response::ProcessProposal::Accept);
    let req = finalize_req(&req);
    finalize(app, req.clone()).await.unwrap();
    commit(app).await.unwrap();
    req
}

#[tokio::test]
async fn startup_resumes_at_the_highest_held_state_and_a_replay_restores_the_rest() {
    let fx = Fixture::genesis(1);
    for keep in 0..=4 {
        let dir = tempfile::tempdir().unwrap();
        let mut app = initialized(&fx, dir.path()).await;
        let mut decided = Vec::new();
        let mut states: Vec<AppState> = vec![app.state().unwrap().clone()];
        for _ in 0..4 {
            decided.push(decide_next(&mut app).await);
            states.push(app.state().unwrap().clone());
        }
        let engine = app.engine().reopen();
        lose_blocks_above(&engine, keep);
        drop(app);
        let options = crate::test_utils::test_options();
        let mut app = app_with(fx.l1(), engine, fx.params.clone(), dir.path(), options);

        let resumed = start_and_info(&mut app).await.unwrap();
        assert_eq!(resumed.last_block_height.value(), keep);
        assert_eq!(app.state(), Some(&states[keep as usize]));
        for req in decided.split_off(keep as usize) {
            finalize(&mut app, req).await.unwrap();
            commit(&mut app).await.unwrap();
        }
        assert_eq!(app.state(), states.last());
        assert_eq!(app.store.load().unwrap().as_ref(), states.last());
        assert!(app.store.fatal_evidence().unwrap().is_none());
    }
}

#[tokio::test(start_paused = true)]
async fn a_running_app_stops_without_fatal_evidence_once_the_el_lost_its_head() {
    let fx = Fixture::genesis(1);
    for call in ["prepare", "process", "cached finalize", "cold finalize", "info", "trust"] {
        let dir = tempfile::tempdir().unwrap();
        let mut app = initialized(&fx, dir.path()).await;
        for _ in 0..3 {
            step(&mut app).await;
        }
        let committed = app.state().unwrap().clone();
        let envelope = propose(&mut app).await;
        let req = if call == "cached finalize" {
            judge(&mut app, &envelope).await.1
        } else {
            process_req(&app, next_height(&app), bft_time(&app), vec![envelope.encode()])
        };
        lose_blocks_above(app.engine(), 1);
        let prepare = prepare_req(&app, next_height(&app), bft_time(&app));
        let stopped = tokio::time::timeout(Duration::from_secs(60), async {
            match call {
                "prepare" => app.handle(Request::PrepareProposal(prepare)).await.map(drop),
                "process" => app.handle(Request::ProcessProposal(req)).await.map(drop),
                "info" => info(&mut app).await.map(drop),
                "trust" => {
                    app.l1().set_finalized(fx.genesis.l1_0);
                    app.refresh_trust().await
                }
                _ => finalize(&mut app, finalize_req(&req)).await.map(drop),
            }
        })
        .await
        .unwrap_or_else(|_| panic!("{call} keeps waiting for the lost block"));
        assert!(
            matches!(stopped, Err(AbciError::ExecutionLost(height)) if height == committed.last_height),
            "{call}: {stopped:?}"
        );
        assert_eq!(app.state(), Some(&committed));
        assert!(app.store.fatal_evidence().unwrap().is_none(), "{call}");
    }
}

#[tokio::test(start_paused = true)]
async fn an_el_that_cannot_answer_now_is_waited_for() {
    let fx = Fixture::genesis(1);
    let dir = tempfile::tempdir().unwrap();
    let mut app = initialized(&fx, dir.path()).await;
    step(&mut app).await;
    let envelope = propose(&mut app).await;
    let req = process_req(&app, next_height(&app), bft_time(&app), vec![envelope.encode()]);
    let down = || EngineError::Transport("connection refused".into());
    {
        let mut engine = app.engine().state();
        engine.header_script.push_back(Err(down()));
        engine.new_payload_script.extend([Err(down()), Ok(PayloadVerdict::Syncing), Err(down())]);
    }
    let slow = app.opts.engine_timeout + Duration::from_secs(1);
    app.engine().state().delay_script.push_back(slow);
    finalize(&mut app, finalize_req(&req)).await.expect("the block waits for the EL");
    commit(&mut app).await.unwrap();
    assert_eq!(app.state().unwrap().last_height, 2);
    let engine = app.engine().state();
    let left = (&engine.header_script, &engine.new_payload_script);
    assert!(left.0.is_empty() && left.1.is_empty(), "{left:?}");
}

#[tokio::test(start_paused = true)]
async fn an_unjudged_block_over_a_lost_tail_stops_the_app() {
    let fx = Fixture::genesis(4);
    for (lost, absent) in [(false, true), (true, false), (true, true)] {
        let dirs = [(); 2].map(|()| tempfile::tempdir().unwrap());
        let mut proposer = initialized(&fx, dirs[0].path()).await;
        let mut app = initialized(&fx, dirs[1].path()).await;
        for _ in 0..3 {
            let (accepted, req) = {
                let env = step(&mut proposer).await;
                judge(&mut app, &env).await
            };
            assert_eq!(accepted, response::ProcessProposal::Accept);
            decide(&mut app, &req).await;
        }
        let mut flags = [BlockIdFlag::Commit; 4];
        if absent {
            flags[3] = BlockIdFlag::Absent;
        }
        let signers = proposer.state().unwrap().next_validators.clone();
        let last_commit = commit_info(&signers, &flags);
        let mut request = prepare_req(&proposer, next_height(&proposer), bft_time(&proposer));
        request.local_last_commit = Some(extended_commit_info(&last_commit));
        let txs = prepare(&mut proposer, request).await;
        let mut req = finalize_req(&process_req(&app, next_height(&app), bft_time(&app), txs));
        req.decided_last_commit = last_commit;
        if lost {
            lose_blocks_above(app.engine(), 0);
        }
        let done = tokio::time::timeout(Duration::from_secs(60), finalize(&mut app, req)).await;
        let done = done.unwrap_or_else(|_| panic!("lost {lost}, absent {absent}: still waiting"));
        if lost {
            assert!(matches!(done, Err(AbciError::ExecutionLost(3))), "{done:?}");
        } else {
            done.unwrap();
        }
    }
}

#[tokio::test(start_paused = true)]
async fn a_decided_block_lost_before_its_staking_read_stops_the_app() {
    let fx = Fixture::genesis(1);
    for keep in [3, 0] {
        let dir = tempfile::tempdir().unwrap();
        let mut app = node(&fx, dir.path(), U256::from(MIN_STAKE)).await;
        for _ in 0..3 {
            step(&mut app).await;
        }
        let env = propose(&mut app).await;
        let block = env.block.header.hash_slow();
        let (accepted, req) = judge(&mut app, &env).await;
        assert_eq!(accepted, response::ProcessProposal::Accept);
        let engine = app.engine.clone();
        engine.state().calls.clear();
        engine
            .state()
            .storage_script
            .push_back(Err(EngineError::Transport("connection refused".into())));
        let read = |calls: &[EngineCall], hash: B256| {
            calls
                .iter()
                .any(|call| matches!(call, EngineCall::StorageAt { hash: h, .. } if *h == hash))
        };
        let crash = async {
            while !read(&engine.calls(), block) {
                tokio::time::sleep(Duration::from_millis(1)).await;
            }
            lose_blocks_above(&engine, keep);
        };
        let (done, ()) = tokio::join!(
            tokio::time::timeout(Duration::from_secs(60), finalize(&mut app, finalize_req(&req))),
            crash
        );
        let done = done.unwrap_or_else(|_| panic!("kept {keep}: still waiting"));
        assert!(matches!(done, Err(AbciError::ExecutionLost(4))), "{done:?}");
    }
}
