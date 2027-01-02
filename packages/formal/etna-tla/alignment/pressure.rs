//! Observe the next inherited proposal and the local build after each L1 or L2 step.

use super::*;
use crate::envelope::EtnaEnvelope;

pub(super) async fn check(
    app: &mut Node,
    env: &EtnaEnvelope,
    refusal: &str,
) -> Option<request::ProcessProposal> {
    let before = app.engine().calls().len();
    let (verdict, req) = judge(app, env).await;
    match (verdict, app.halt.as_deref()) {
        (response::ProcessProposal::Accept, None) => Some(req),
        (response::ProcessProposal::Reject, Some(reason)) if reason == refusal => {
            assert_eq!(app.engine().calls().len(), before);
            assert!(app.verdicts.get(&req.hash).is_none());
            None
        }
        other => panic!("unexpected ProcessProposal {other:?}"),
    }
}

pub(super) async fn apply(app: &mut Node, env: &EtnaEnvelope, req: &request::ProcessProposal) {
    assert_eq!(req.txs.as_slice(), &[env.encode().0]);
    assert_eq!(req.height.value(), env.block.header.number);
    decide(app, req).await;
    let state = app.state().unwrap();
    assert_eq!(state.parent.hash, env.block.header.hash_slow());
    assert_eq!(state.last_comet_hash, B256::from_slice(req.hash.as_bytes()));
}

// The inherited proposal tests admission even when the local proposer can move.
// Keep the actual prepared envelope for the next commit unless L1 changes first.
pub(super) async fn probe(
    app: &mut Node,
    fx: &Fixture,
    finalized: u64,
) -> (u64, u64, Option<EtnaEnvelope>) {
    let inherited = hand_envelope(app, None);
    let accepted = check(app, &inherited, "back_pressure").await.is_some();
    let before = app.engine().calls().len();
    let req = prepare_req(app, next_height(app), bft_time(app));
    let txs = prepare(app, req.clone()).await;
    if txs.is_empty() {
        assert!(!accepted);
        assert_eq!(app.halt.as_deref(), Some("back_pressure"));
        // ProcessProposal left the same diagnostic. Retry without that
        // label to verify that PrepareProposal reports its own refusal.
        app.clear_halt();
        assert!(prepare(app, req).await.is_empty());
        assert_eq!(app.halt.as_deref(), Some("back_pressure"));
        assert_eq!(app.engine().calls().len(), before);
        return (2, 0, None);
    }
    assert_eq!(txs.len(), 1);
    assert!(app.halt.is_none());
    let env = EtnaEnvelope::decode(&txs[0]).unwrap();
    let (status, cut) = if accepted {
        assert_eq!(env, inherited);
        (1, app.state().unwrap().anchor.inbox.last_checkpoint_height)
    } else {
        let witness = fx.anchor_witness(app.l1(), finalized);
        assert_eq!(env, hand_envelope(app, Some(witness)));
        (3, fx.anchor_state(app.l1(), finalized).inbox.last_checkpoint_height)
    };
    (status, cut + 39, Some(env))
}

// A peer may move earlier than the local proposer. Submit a proposal with
// the latest landing witness even when the parent is still usable.
pub(super) async fn peer_proposal(app: &mut Node, fx: &Fixture, included: u64) -> u64 {
    let env = hand_envelope(app, Some(fx.anchor_witness(app.l1(), included)));
    if check(app, &env, "anchor_not_final").await.is_some() { 1 } else { 2 }
}

pub(super) async fn replay(
    app: &mut Node,
    fx: &Fixture,
    mode: u64,
    steps: &[u64],
) -> Vec<[u64; 9]> {
    // The setup fixture moves every block. Restore the ordinary off-interval policy.
    app.opts.anchor_interval = AppOptions::default().anchor_interval;
    app.opts.anchor_hold = AppOptions::default().anchor_hold;
    assert_eq!(steps.first(), Some(&11));
    let mut rows = Vec::new();
    let mut prepared = None;
    let mut included = 66;
    for &action in steps {
        match action {
            11 if rows.is_empty() => {
                let height = if mode == 13 { 2 } else { 1 };
                advance(app.l1(), fx, included, &landed(app, fx, height), None);
                let x = hand_envelope(app, Some(fx.anchor_witness(app.l1(), included)));
                if let Some(req) = check(app, &x, "back_pressure").await {
                    apply(app, &x, &req).await;
                }
            }
            12 => {
                let previous = fx.anchor_state(app.l1(), included).inbox.last_checkpoint_height;
                let height = app.state().unwrap().last_height;
                assert!(height > previous);
                included = 65 + height;
                insert(app.l1(), fx, included, &landed(app, fx, height), previous, None);
            }
            13 => app.l1().set_finalized(included),
            14 => {
                let env = prepared.take().expect("no prepared proposal");
                let req =
                    check(app, &env, "back_pressure").await.expect("prepared proposal rejected");
                apply(app, &env, &req).await;
            }
            _ => panic!("unexpected pressure action {action}"),
        }
        let finalized = app.l1().state().finalized;
        let peer =
            if matches!(action, 12 | 13) { peer_proposal(app, fx, included).await } else { 0 };
        let (status, proposed, next) = if app.state().unwrap().last_height == 5 {
            (4, 0, None)
        } else {
            probe(app, fx, finalized).await
        };
        prepared = next;
        assert!(app.store.fatal_evidence().unwrap().is_none());
        let [head, anchor, cut] = committed(app);
        let checkpoint = |n| fx.anchor_state(app.l1(), n).inbox.last_checkpoint_height + 39;
        rows.push([
            action,
            status,
            head,
            anchor,
            cut,
            checkpoint(included),
            checkpoint(finalized),
            proposed,
            peer,
        ]);
    }
    rows
}
