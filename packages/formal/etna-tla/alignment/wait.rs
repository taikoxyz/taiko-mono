//! Observe proposal waits and the independently decided block through Commit.
use super::*;
use crate::{
    app::FINALIZE_RETRY_INITIAL,
    engine::{EngineError, PayloadVerdict},
};
use std::pin::pin;
use tokio::time::{Duration, Instant, timeout};

#[tokio::test(start_paused = true)]
async fn replay() {
    let cases = schedules(vec![
        vec![1, 1],
        vec![1, 2],
        vec![1, 3],
        vec![2, 1],
        vec![2, 2],
        vec![2, 3],
        vec![3, 1],
        vec![3, 2],
        vec![3, 3],
        vec![4, 2],
        vec![4, 3],
        vec![5, 2],
        vec![5, 3],
        vec![6, 1],
        vec![7, 1],
    ]);
    let fx = fixture();
    for case in cases {
        let [mode, route]: [u64; 2] = case.try_into().unwrap();
        let dir = tempfile::tempdir().unwrap();
        let mut app = trusted_prefix(&fx, dir.path()).await;
        let rows = observe(&mut app, &fx, mode, route).await;
        assert_eq!(rows.last().unwrap()[1], 4);
        println!("ETNA {}", serde_json::to_string(&rows).unwrap());
    }
}

pub(super) fn fixture() -> Fixture {
    let mut spec = GenesisSpec::new(1);
    spec.params.unsettled_limit = 4;
    Fixture::build(spec)
}

pub(super) fn proposal(app: &Node, fx: &Fixture, mode: u64) -> crate::envelope::EtnaEnvelope {
    let engine = app.engine();
    let l1 = app.l1();
    let checkpoint = landed(app, fx, 1);
    fx.plant_l1_block(l1, 66, &checkpoint);
    if mode != 5 {
        l1.set_finalized(66);
    }
    let x = hand_envelope(app, Some(fx.anchor_witness(l1, 66)));
    // A witnessed checkpoint at 1 needs an EL ancestry read before newPayload.
    // MockEngine records calls only after delay_script sleeps finish.
    let limit = app.opts.engine_timeout;
    let transient = || Err(EngineError::Transport("EL unavailable".into()));
    {
        let mut el = engine.state();
        el.calls.clear();
        match mode {
            1 => el.delay_script.extend([Duration::ZERO, limit + Duration::from_secs(1)]),
            2 => el.new_payload_script.push_back(transient()),
            3 | 7 => el.new_payload_script.push_back(Ok(PayloadVerdict::Syncing)),
            4 => el.new_payload_script.push_back(Ok(PayloadVerdict::Invalid("bad root".into()))),
            5 | 6 => {}
            _ => panic!("unexpected mode {mode}"),
        }
    }
    l1.state().calls.clear();
    if matches!(mode, 6 | 7) {
        engine.state().forkchoice_script.push_back(transient());
    }
    x
}

async fn observe(app: &mut Node, fx: &Fixture, mode: u64, route: u64) -> Vec<Row> {
    use EngineCall::{Forkchoice, HeaderByNumber, NewPayload};

    let parent = app.state().unwrap().clone();
    let store = app.store.clone();
    let engine = app.engine.clone();
    let l1 = app.l1.clone();
    let checkpoint = landed(app, fx, 1);
    let x = proposal(app, fx, mode);
    let y = hand_envelope(app, None);
    let x_el = x.block.header.hash_slow();
    let y_el = y.block.header.hash_slow();
    let x = process_req(app, next_height(app), bft_time(app), vec![x.encode()]);
    let y = process_req(app, next_height(app), bft_time(app), vec![y.encode()]);
    assert_ne!(x_el, y_el);
    assert_ne!(x.hash, y.hash);

    let mut rows = Vec::new();
    let mut record = |event, req: &request::ProcessProposal, result| {
        let subject = if req.hash == x.hash {
            1
        } else {
            assert_eq!(req.hash, y.hash);
            2
        };
        let disk = store.load().unwrap().unwrap();
        assert!(store.fatal_evidence().unwrap().is_none());
        assert_eq!(store.load_at(2).unwrap().as_ref(), Some(&parent));
        if event != 4 {
            assert_eq!(disk, parent);
            assert!(store.load_at(3).unwrap().is_none());
        }
        let selected = if disk.parent.hash == parent.parent.hash {
            0
        } else if disk.parent.hash == x_el {
            1
        } else {
            assert_eq!(disk.parent.hash, y_el);
            2
        };
        rows.push([
            mode,
            event,
            route,
            subject,
            result,
            disk.last_height + 39,
            selected,
            disk.anchor.number + 35,
        ]);
    };

    let limit = app.opts.engine_timeout;
    let mut calls = vec![];
    let mut reads = vec![];
    let retry = FINALIZE_RETRY_INITIAL;
    let mut proposals = vec![&x];
    if route == 2 {
        proposals.push(&y);
    }
    for req in proposals {
        let is_x = req.hash == x.hash;
        let hash = if is_x { x_el } else { y_el };
        let start = Instant::now();
        let delay = if is_x && mode == 1 { limit } else { Duration::ZERO };
        let verdict = {
            let mut call = pin!(process(app, req.clone()));
            match timeout(delay + retry / 2, &mut call).await {
                Ok(reply) => reply,
                Err(_) => {
                    assert!(is_x && matches!(mode, 1..=3 | 7));
                    calls.push(HeaderByNumber(1));
                    if mode != 1 {
                        calls.push(NewPayload(hash));
                    }
                    calls.push(HeaderByNumber(2));
                    reads.extend([L1Call::Finalized, L1Call::CanonicalHash(66)]);
                    assert_eq!(engine.calls(), calls);
                    assert_eq!(l1.calls(), reads);
                    assert!(engine.state().delay_script.is_empty());
                    assert!(!engine.state().known.contains_key(&hash));
                    record(1, req, 0);
                    timeout(retry, call).await.unwrap()
                }
            }
        };
        let waited = is_x && matches!(mode, 1..=3 | 7);
        assert_eq!(start.elapsed(), if waited { delay + retry } else { Duration::ZERO });
        if is_x {
            reads.push(L1Call::Finalized);
            if mode != 5 {
                reads.push(L1Call::CanonicalHash(66));
                calls.push(HeaderByNumber(1));
            }
        }
        if !is_x || mode != 5 {
            calls.push(NewPayload(hash));
        }
        assert_eq!(engine.calls(), calls);
        assert_eq!(l1.calls(), reads);
        assert_eq!(app.state(), Some(&parent));
        assert!(app.pending.is_none());
        let result = match verdict {
            response::ProcessProposal::Unknown => panic!("missing proposal verdict"),
            response::ProcessProposal::Accept => {
                assert!(app.halt.is_none());
                let cached = app.verdicts.get(&req.hash).unwrap();
                assert_eq!(cached.block.header.hash_slow(), hash);
                1
            }
            response::ProcessProposal::Reject => {
                assert!(app.verdicts.get(&req.hash).is_none());
                2
            }
        };
        let reason = match (is_x, mode) {
            (true, 4) => Some("payload_invalid"),
            (true, 5) => Some("anchor_not_final"),
            _ => None,
        };
        assert_eq!(app.halt.as_deref(), reason);
        assert_eq!(result == 2, reason.is_some());
        record(2, req, result);
    }

    // Route 3 delivers the other decision cold, even if X is still cached.
    let decided = match route {
        1 => &x,
        2 | 3 => &y,
        _ => panic!("unexpected route {route}"),
    };
    let hash = if decided.hash == x.hash { x_el } else { y_el };
    assert_eq!(app.verdicts.get(&decided.hash).is_none(), route == 3);
    if route == 3 {
        assert!(!engine.state().known.contains_key(&hash));
        calls.push(NewPayload(hash));
    }
    let fcu = Forkchoice { head: hash, safe: hash, finalized: checkpoint.last_checkpoint_hash };
    let start = Instant::now();
    let reply = {
        let mut call = pin!(finalize(app, finalize_req(decided)));
        match timeout(retry / 2, &mut call).await {
            Ok(answer) => answer,
            Err(_) => {
                calls.extend([fcu.clone(), HeaderByNumber(3)]);
                assert_eq!(engine.calls(), calls);
                assert!(!engine.state().chain.contains_key(&3));
                record(3, decided, 0);
                timeout(retry, call).await.unwrap()
            }
        }
        .unwrap()
    };
    assert_eq!(start.elapsed(), if matches!(mode, 6 | 7) { retry } else { Duration::ZERO });
    calls.push(fcu);
    assert_eq!(engine.calls(), calls);
    assert_eq!(l1.calls(), reads);
    assert_eq!(reply.app_hash.as_bytes(), hash.as_slice());
    let pending = app.pending.clone().unwrap();
    assert_eq!((pending.last_height, pending.parent.hash), (3, hash));
    assert_eq!(pending.last_comet_hash.as_slice(), decided.hash.as_bytes());
    assert_eq!(
        pending.anchor,
        if hash == x_el { fx.anchor_state(&l1, 66) } else { parent.anchor.clone() }
    );
    assert_eq!(app.state(), Some(&parent));
    assert_eq!(store.load().unwrap().as_ref(), Some(&parent));
    assert!(store.load_at(3).unwrap().is_none());
    assert!(store.fatal_evidence().unwrap().is_none());
    commit(app).await.unwrap();
    assert_eq!(app.state(), Some(&pending));
    assert_eq!(store.load_at(3).unwrap().as_ref(), Some(&pending));
    assert_eq!(store.load().unwrap().as_ref(), Some(&pending));
    assert!(app.pending.is_none() && app.verdicts.0.is_empty() && app.halt.is_none());
    let el = engine.state();
    assert_eq!(el.chain.last_key_value().unwrap().1.hash_slow(), hash);
    assert!(el.delay_script.is_empty());
    assert!(el.new_payload_script.is_empty());
    assert!(el.forkchoice_script.is_empty());
    record(4, decided, 1);
    rows
}
