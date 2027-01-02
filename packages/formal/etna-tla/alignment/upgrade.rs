//! Apply the Inbox schedule at the first anchor, then inherit it across blocks and restart.
use super::*;
use crate::{app::FINALIZE_RETRY_MAX, envelope::EtnaEnvelope, test_utils::test_options};
use alloy_primitives::hex;
use tokio::time::timeout;

const PIN: u64 = 666;

fn refusal(app: &Node) -> u64 {
    match app.halt.as_deref() {
        Some("unsupported_ruleset") => 2,
        Some("planned_stop") => 3,
        other => panic!("unexpected schedule refusal: {other:?}"),
    }
}

// The rejected proposal is a hypothetical peer decision. It has no cached
// verdict. Observe the unknown-rules wait for three retry intervals.
async fn cold_decision(app: &mut Node, req: &request::ProcessProposal) -> u64 {
    assert!(app.verdicts.0.is_empty() && app.pending.is_none());
    let before = app.store.load().unwrap().unwrap();
    assert!(app.store.fatal_evidence().unwrap().is_none());
    let outcome = match timeout(FINALIZE_RETRY_MAX * 3, finalize(app, finalize_req(req))).await {
        Err(_) => 2,
        Ok(Err(AbciError::SafetyHalt(reason))) if reason.contains("planned stop") => {
            assert!(app.store.fatal_evidence().unwrap().unwrap().contains(&reason));
            3
        }
        other => panic!("unexpected cold decision: {other:?}"),
    };
    assert_eq!(app.store.load().unwrap().as_ref(), Some(&before));
    assert!(app.pending.is_none());
    outcome
}

async fn run(case: u64, word: U256) -> Vec<[u64; 12]> {
    let dir = tempfile::tempdir().unwrap();
    let fx = Fixture::genesis(1);
    let store = crate::store::Store::new(dir.path().to_path_buf());
    let mut app = App::new(fx.l1(), fx.engine(), fx.params.clone(), store, test_options()).unwrap();
    init_chain(&mut app, fx.request.clone()).await.unwrap();
    assert_eq!(app.state().unwrap().max_anchor_age, 7200);
    let mut slots = fx.inbox.slots();
    slots.push((inbox::slot(260), word));
    app.l1().insert_block(
        l1_header(PIN, Fixture::l1_timestamp(PIN)),
        inbox_words_state(fx.params.inbox, slots),
    );
    app.l1().set_finalized(PIN);
    let mut rows = Vec::new();
    for h in 1..=9 {
        assert_eq!(next_height(&app), h);
        let parent = app.state().unwrap().parent.timestamp;
        let (request, time) = timed_proposal(&app);
        if h == 1 {
            assert_eq!(time, fx.l1_header.timestamp());
        }
        let txs = prepare(&mut app, request).await;
        let (prepared, env) = match txs.as_slice() {
            [tx] => (1, EtnaEnvelope::decode(tx).unwrap()),
            [] => {
                let why = refusal(&app);
                // A placeholder rejection preserves the last status label. Require
                // ProcessProposal to report its own reason for this nonempty envelope.
                app.clear_halt();
                (why, hand_envelope(&app, None))
            }
            _ => panic!("expected one envelope or a placeholder"),
        };
        assert_eq!(env.anchor.is_some(), h == 1);
        let timestamp = env.block.header.timestamp;
        assert!(app.halt.is_none());
        let req = process_req(&app, h, time, vec![env.encode()]);
        let verdict = process(&mut app, req.clone()).await;
        let (processed, finalized) = if verdict == response::ProcessProposal::Accept {
            decide(&mut app, &req).await;
            (1, 1)
        } else {
            assert_eq!(verdict, response::ProcessProposal::Reject);
            (refusal(&app), cold_decision(&mut app, &req).await)
        };
        assert_eq!((prepared, processed), (finalized, finalized));
        let state = app.store.load().unwrap().unwrap();
        assert_eq!(app.state(), Some(&state));
        assert!(app.pending.is_none());
        assert_eq!(state.anchor.number, PIN);
        assert_eq!(state.anchor.timestamp, Fixture::l1_timestamp(PIN));
        let actual = state.anchor.inbox.rules_schedule;
        assert_eq!(actual, word);
        let selected = inbox::RulesSchedule::decode(actual).rules_at(timestamp);
        let fatal = app.store.fatal_evidence().unwrap().is_some();
        assert_eq!(fatal, finalized == 3);
        rows.push([
            case,
            h + 2,
            h,
            parent,
            timestamp,
            selected,
            prepared,
            processed,
            finalized,
            state.last_height,
            state.anchor.number,
            u64::from(fatal),
        ]);
        if finalized != 1 {
            break;
        }
        assert_eq!(state.parent.hash, env.block.header.hash_slow());
        if case > 10 && h == 6 {
            app = restart::reopen_committed(&app).await;
            let disk = app.store.load().unwrap().unwrap();
            assert_eq!(app.state(), Some(&disk));
            assert_eq!(disk, state);
            let fatal = app.store.fatal_evidence().unwrap().is_some();
            assert!(!fatal);
            rows.push([
                case,
                90,
                0,
                0,
                0,
                0,
                0,
                0,
                0,
                disk.last_height,
                disk.anchor.number,
                u64::from(fatal),
            ]);
        }
    }
    rows
}

#[tokio::test(start_paused = true)]
#[ignore = "requires schedules.json from the Inbox proxy"]
async fn schedule() {
    let input = std::fs::read("schedules.json").unwrap();
    let mut schedules: Vec<(u64, String)> = serde_json::from_slice(&input).unwrap();
    schedules.sort_by_key(|(mode, _)| *mode);
    assert_eq!(schedules.len(), 10);
    for (expected, (mode, raw)) in (1..=10).zip(schedules) {
        assert_eq!(mode, expected);
        let bytes = hex::decode(raw.strip_prefix("0x").unwrap()).unwrap();
        assert_eq!(bytes.len(), 32);
        let word = U256::from_be_slice(&bytes);
        for case in [mode, mode + 10] {
            println!("ETNA {}", serde_json::to_string(&run(case, word).await).unwrap());
        }
    }
}
