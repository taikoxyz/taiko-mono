//! Compare an inconclusive proposal check with the later decision on X or its replacement Y.

use std::{pin::pin, time::Duration};

use alloy_primitives::B256;
use tokio::time::{Instant, timeout, timeout_at};

use super::*;
use crate::{app::FINALIZE_RETRY_INITIAL, l1::L1Error, test_utils::L1Call};

pub(super) async fn replay(app: &mut Node, fx: &Fixture, mode: u64, steps: &[u64]) -> Vec<Row> {
    let &[1, action @ 2..=6] = steps else { panic!("unexpected anchor schedule {steps:?}") };
    let l1 = app.l1.clone();
    let limit = app.opts.l1_timeout;
    let checkpoint = landed(app, fx, 1);
    let witness = fx.plant_l1_block(&l1, 66, &checkpoint);
    let x = hand_envelope(app, Some(fx.anchor_witness(&l1, 66)));
    let calls = match mode {
        1 => vec![L1Call::Finalized],
        2 => {
            l1.state().fail = Some(L1Error::Rpc("unreachable".into()));
            vec![L1Call::Finalized]
        }
        3 => {
            l1.state().delay = Some(limit + Duration::from_secs(1));
            vec![] // MockL1 logs calls only after the delay.
        }
        _ => panic!("unexpected L1 mode {mode}"),
    };
    assert_eq!(l1.state().finalized, 65);
    l1.state().calls.clear();
    let engine = app.engine.clone();
    let before = engine.calls();
    let start = Instant::now();
    let (verdict, proposal) =
        timeout(limit + Duration::from_secs(1), judge(app, &x)).await.unwrap();
    assert_eq!(verdict, response::ProcessProposal::Reject);
    assert_eq!(app.halt.as_deref(), Some("anchor_not_final"));
    assert!(app.verdicts.0.is_empty() && app.pending.is_none());
    assert!(app.store.fatal_evidence().unwrap().is_none());
    assert_eq!(engine.calls(), before);
    assert_eq!(l1.calls(), calls);
    if mode == 3 {
        assert!(start.elapsed() >= limit);
    } else {
        assert_eq!(start.elapsed(), Duration::ZERO);
    }
    let first = snapshot(app, 1, 2);
    l1.state().calls.clear();
    let after_rejection = Instant::now();

    let (envelope, request) = if action == 6 {
        let y = hand_envelope(app, None);
        let (verdict, other) = timeout(limit, judge(app, &y)).await.unwrap();
        assert_eq!(verdict, response::ProcessProposal::Accept);
        assert_ne!(other.hash, proposal.hash);
        (y, other)
    } else {
        (x, proposal)
    };
    let conflict = matches!(action, 3 | 5);
    let canonical = if conflict { landed(app, fx, 2) } else { checkpoint };
    let result = {
        // Keep the same FinalizeBlock future alive across the change in finality.
        let mut decision = pin!(finalize(app, finalize_req(&request)));
        let retry = Instant::now() + limit + FINALIZE_RETRY_INITIAL;
        let margin = Duration::from_millis(5);
        if matches!(action, 4 | 5) {
            if mode == 3 {
                // Remove the delay for new reads halfway through the first one.
                // That read still has to time out and incur the initial backoff.
                assert!(timeout(limit / 2, decision.as_mut()).await.is_err());
                l1.state().delay = None;
                assert!(timeout_at(retry - margin, decision.as_mut()).await.is_err());
                assert!(l1.calls().is_empty());
            } else {
                assert!(timeout(Duration::from_millis(50), decision.as_mut()).await.is_err());
                let mut reads = calls;
                if mode == 1 {
                    reads.push(L1Call::Header(65));
                }
                assert_eq!(l1.calls(), reads);
            }
            assert_eq!(engine.calls(), before);
            l1.state().calls.clear();
        }
        if action != 6 {
            l1.state().fail = None;
            l1.state().delay = None;
            let own = advance(&l1, fx, 66, &canonical, None);
            assert_eq!(own.hash() != witness.hash(), conflict);
            advance(&l1, fx, 67, &canonical, None);
        }
        let start = Instant::now();
        let result = if mode == 3 && matches!(action, 4 | 5) {
            let first = timeout_at(retry + margin, decision.as_mut()).await;
            assert_eq!(l1.calls(), [L1Call::Finalized, L1Call::CanonicalHash(66)]);
            assert_eq!(first.is_err(), conflict);
            match first {
                Ok(answer) => answer,
                Err(_) => timeout(Duration::from_secs(15), decision).await.unwrap(),
            }
        } else {
            timeout(Duration::from_secs(15), decision).await.unwrap()
        };
        if conflict {
            assert!(start.elapsed() >= Duration::from_secs(5));
        }
        result
    };
    if action == 6 {
        assert!(l1.calls().is_empty(), "an inherited anchor needs no new L1 check");
        assert_eq!(after_rejection.elapsed(), Duration::ZERO);
    } else {
        let reads = l1.calls();
        assert!(reads.len() >= if conflict { 4 } else { 2 });
        assert!(reads.chunks(2).all(|pair| pair == [L1Call::Finalized, L1Call::CanonicalHash(66)]));
    }
    let status = match result {
        Ok(_) => {
            commit(app).await.unwrap();
            let state = app.state().unwrap();
            assert_eq!(state.parent.hash, envelope.block.header.hash_slow());
            assert_eq!(state.last_comet_hash, B256::from_slice(request.hash.as_bytes()));
            assert!(app.store.fatal_evidence().unwrap().is_none());
            if action == 6 { 1 } else { 3 }
        }
        Err(AbciError::SafetyHalt(reason)) => {
            assert!(
                reason.contains("anchor L1 block 66") && reason.contains("not on the own L1 chain")
            );
            assert!(app.store.fatal_evidence().unwrap().unwrap().contains(&reason));
            assert!(app.pending.is_none());
            assert_eq!(engine.calls(), before);
            4
        }
        other => panic!("unexpected FinalizeBlock result {other:?}"),
    };
    vec![first, snapshot(app, action, status)]
}
