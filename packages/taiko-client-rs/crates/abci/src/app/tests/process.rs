//! `ProcessProposal`: every rejection, and its effect on `/status`.

use std::time::Duration;

use alloy_consensus::Header;
use alloy_primitives::{Address, B256, Bytes, U256};

use super::{
    proposal::{
        bft_time, hand_envelope, hand_forced_envelope, incompressible, judge, jump, mid_epoch,
        next_height, plant_due_entry, prepare, prepare_req, process, process_req, propose,
        rejected, sample_tx_list, set_anchor_age, validate, with_extra_transaction,
    },
    *,
};
use crate::{
    app::validate::{Rejection, WitnessKind},
    engine::{EngineError, PayloadVerdict},
    envelope::{EnvelopeError, EtnaEnvelope},
    forced::ForcedError,
    l1::L1Error,
    rules::RuleViolation,
    test_utils::{GenesisSpec, edit_l1_header, sample_transactions, test_key},
};

/// One in-place header mutation.
type Mutation = dyn Fn(&mut Header);

/// Prove the scheduled word through a real account/storage trie; changing its value must
/// change proposal admission even when every ruleset-0 header field is otherwise valid.
#[tokio::test]
async fn authenticated_rules_schedule_controls_proposal_admission() {
    use crate::test_utils::{
        TestState, anchor_witness_in, filler_accounts, inbox_account, l1_header,
    };
    for (word, label) in
        [(U256::from(1) << 48, "unsupported_ruleset"), (U256::from(1) << 144, "planned_stop")]
    {
        let fx = Fixture::genesis(1);
        let dir = tempfile::tempdir().unwrap();
        let mut app = mid_epoch(&fx, dir.path(), 6).await;
        let mut accounts = filler_accounts();
        let mut account = inbox_account(fx.params.inbox, &fx.inbox);
        account.4.push((crate::l1::layout::inbox::slot(293), word));
        accounts.push(account);
        let state = TestState::new(accounts);
        let header = l1_header(66, Fixture::l1_timestamp(66));
        app.l1().insert_block(header.clone(), state.clone());
        app.l1().set_finalized(66);
        let witness = anchor_witness_in(&state, fx.params.inbox, header);
        let env = hand_envelope(&app, Some(witness));
        assert_eq!(rejected(&mut app, &env).await, label);
    }
}

/// A mid-epoch app (next height plain) and the valid envelope it proposes for that height.
async fn plain(fx: &Fixture, dir: &Path) -> (App<MockL1, MockEngine>, EtnaEnvelope) {
    let mut app = mid_epoch(fx, dir, 5).await;
    let env = propose(&mut app).await;
    assert!(env.anchor.is_none());
    (app, env)
}

/// Expects `env` to fail validation on `field` and to be rejected as `header_field`.
async fn assert_header_field(app: &mut App<MockL1, MockEngine>, env: &EtnaEnvelope, field: &str) {
    match validate(app, env) {
        Err(Rejection::Rule(RuleViolation::HeaderField { field: got, .. })) => {
            assert_eq!(got, field)
        }
        other => panic!("{field}: {other:?}"),
    }
    assert_eq!(rejected(app, env).await, "header_field", "{field}");
}

#[tokio::test]
async fn transaction_count_and_garbage_are_rejected() {
    let fx = Fixture::genesis(1);
    let dir = tempfile::tempdir().unwrap();
    let (mut app, env) = plain(&fx, dir.path()).await;
    let (h, t) = (next_height(&app), bft_time(&app));

    let cases: [(Vec<Bytes>, &str, &str); 4] = [
        (vec![], "zero txs", "placeholder_proposal"),
        (vec![env.encode(), env.encode()], "two txs", "envelope"),
        (vec![Bytes::from_static(&[0x01, 0xff, 0x00])], "garbage", "envelope"),
        (vec![Bytes::from_static(&[0x02, 0xc0])], "wrong version", "envelope"),
    ];
    for (txs, case, label) in cases {
        let req = process_req(&app, h, t, txs);
        let resp = process(&mut app, req).await;
        assert_eq!(resp, response::ProcessProposal::Reject, "{case}");
        assert_eq!(app.halt.as_deref(), Some(label), "{case}");
    }
    let txs = vec![env.encode()];
    let req = process_req(&app, h, t, txs.clone());
    let resp = process(&mut app, req).await;
    assert_eq!(resp, response::ProcessProposal::Accept, "the untouched envelope passes");
    assert_eq!(app.halt, None, "an accepted proposal clears the halt reason");
    assert_eq!(
        crate::envelope::single_envelope(&[]),
        Err(EnvelopeError::TxCount(0)),
        "zero txs is the envelope's tx-count error"
    );
}

/// A paused proposer proposes no block; rejecting that placeholder proposal must not mask
/// the reason this node recorded at the height, which `/status` reports.
#[tokio::test]
async fn placeholder_proposal_keeps_the_recorded_halt_reason() {
    let fx = Fixture::genesis(1);
    let dir = tempfile::tempdir().unwrap();
    let mut app = mid_epoch(&fx, dir.path(), 5).await;
    let (h, t) = (next_height(&app), bft_time(&app));
    let reject = response::ProcessProposal::Reject;

    // Nothing recorded yet: the placeholder proposal itself is the reason.
    let req = process_req(&app, h, t, vec![]);
    assert_eq!(process(&mut app, req).await, reject);
    assert_eq!(app.status().unwrap().halt_reason.as_deref(), Some("placeholder_proposal"));

    // The node's own build fails, so it proposes nothing; judging that placeholder proposal
    // keeps the build's reason.
    app.l1().state().fail = Some(L1Error::Rpc("down".into()));
    let req = prepare_req(&app, h, t);
    assert!(prepare(&mut app, req).await.is_empty());
    assert_eq!(app.halt.as_deref(), Some("l1_error"));
    let req = process_req(&app, h, t, vec![]);
    assert_eq!(process(&mut app, req).await, reject);
    assert_eq!(app.status().unwrap().halt_reason.as_deref(), Some("l1_error"));

    // A malformed, non-empty proposal is news and replaces it.
    let garbage = vec![Bytes::from_static(&[0x01, 0xff, 0x00])];
    let req = process_req(&app, h, t, garbage);
    assert_eq!(process(&mut app, req).await, reject);
    assert_eq!(app.halt.as_deref(), Some("envelope"));
}

#[tokio::test]
async fn wrong_height_number_and_parent_are_rejected() {
    let fx = Fixture::genesis(1);
    let dir = tempfile::tempdir().unwrap();
    let (mut app, env) = plain(&fx, dir.path()).await;

    // The request names another height than the committed head's successor.
    let req = process_req(&app, next_height(&app) + 1, bft_time(&app), vec![env.encode()]);
    assert_eq!(process(&mut app, req).await, response::ProcessProposal::Reject);
    assert_eq!(app.halt.as_deref(), Some("height_mismatch"));

    let mut bad = env.clone();
    bad.block.header.number += 1;
    assert_header_field(&mut app, &bad, "number").await;

    let mut bad = env.clone();
    bad.block.header.parent_hash = B256::repeat_byte(0x13);
    assert_header_field(&mut app, &bad, "parent_hash").await;
}

#[tokio::test]
async fn every_derived_header_field_is_checked() {
    let fx = Fixture::genesis(1);
    let dir = tempfile::tempdir().unwrap();
    let (mut app, env) = plain(&fx, dir.path()).await;
    let pctg = |h: &mut Header| {
        let mut extra = h.extra_data.to_vec();
        extra[0] = 99; // basefeeSharingPctg
        h.extra_data = extra.into();
    };
    let mutations: [(&str, &Mutation); 6] = [
        ("timestamp", &|h| h.timestamp += 1),
        ("extra_data", &pctg),
        ("gas_limit", &|h| h.gas_limit += 1),
        ("base_fee_per_gas", &|h| h.base_fee_per_gas = h.base_fee_per_gas.map(|f| f + 1)),
        ("mix_hash", &|h| h.mix_hash = B256::repeat_byte(0x43)),
        ("parent_beacon_block_root", &|h| h.parent_beacon_block_root = Some(B256::ZERO)),
    ];
    for (field, mutate) in mutations {
        let mut bad = env.clone();
        mutate(&mut bad.block.header);
        assert_header_field(&mut app, &bad, field).await;
    }
}

#[tokio::test]
async fn generation_mismatch_is_rejected() {
    let fx = Fixture::genesis(1);
    let dir = tempfile::tempdir().unwrap();
    let (mut app, env) = plain(&fx, dir.path()).await;
    let mut bad = env.clone();
    bad.block.header.extra_data = crate::test_utils::extra_data(1, fx.genesis.l1_0);
    assert_eq!(
        validate(&app, &bad),
        Err(Rejection::Rule(RuleViolation::GenerationMismatch { chain: 0, extra: 1 }))
    );
    assert_eq!(rejected(&mut app, &bad).await, "generation_mismatch");
    assert!(!app.superseded);
}

#[tokio::test]
async fn anchor_regression_is_rejected() {
    let fx = Fixture::genesis(1);
    let dir = tempfile::tempdir().unwrap();
    let mut app = initialized(&fx, dir.path()).await;
    fx.advance_l1(app.l1(), 66, &fx.inbox);
    let anchor = fx.anchor_state(app.l1(), 66);
    jump(&mut app, fx.genesis.genesis_height + 5, anchor);

    let witness = fx.anchor_witness(app.l1(), fx.genesis.l1_0);
    let env = hand_envelope(&app, Some(witness));
    assert_eq!(
        validate(&app, &env).map(|_| ()),
        Err(Rejection::Rule(RuleViolation::AnchorRegressed { parent: 66, anchor: 64 }))
    );
    assert_eq!(rejected(&mut app, &env).await, "anchor_regressed");
}

#[tokio::test]
async fn anchor_not_final_is_rejected() {
    let fx = Fixture::genesis(1);
    let dir = tempfile::tempdir().unwrap();
    let mut app = mid_epoch(&fx, dir.path(), 5).await;
    fx.plant_l1_block(app.l1(), 66, &fx.inbox); // canonical, not finalized
    let env = hand_envelope(&app, Some(fx.anchor_witness(app.l1(), 66)));
    assert!(validate(&app, &env).is_ok(), "deterministically valid");
    assert_eq!(rejected(&mut app, &env).await, "anchor_not_final");

    // Final but not canonical: the own L1 holds another block 66.
    let mut other = fx.anchor_witness(app.l1(), 66);
    app.l1().set_finalized(66);
    other.l1_header = edit_l1_header(&other.l1_header, |h| h.gas_used += 1);
    app.l1().insert_header(other.l1_header.clone());
    assert_eq!(rejected(&mut app, &env).await, "anchor_not_final");
}

/// `0x06 || rlp([block, [[raw]], [], []])`: an envelope whose anchor item starts with `raw`,
/// bytes no `RawL1Header` accepts, and whose block claims `anchor` in its `extraData`.
fn unparseable_anchor_envelope(env: &EtnaEnvelope, anchor: u64) -> Bytes {
    let mut block = env.block.clone();
    block.header.extra_data = crate::test_utils::extra_data(0, anchor);
    let raw = Bytes::from_static(&[0xc1, 0x80]);
    let item = |payload: Vec<u8>| {
        let mut out = Vec::new();
        alloy_rlp::Header { list: true, payload_length: payload.len() }.encode(&mut out);
        out.extend(payload);
        out
    };
    let mut payload = alloy_rlp::encode(&block);
    payload.extend(item(item(alloy_rlp::encode(&raw))));
    payload.extend(item(vec![]));
    payload.extend(item(vec![]));
    let mut tx = vec![crate::envelope::ENVELOPE_VERSION];
    tx.extend(item(payload));
    tx.into()
}

/// ProcessProposal rejects every unparseable anchor whatever the own L1 answers (RECOV-8-6), so
/// it never waits on a number the proposer chose: one above the own finalized head is not final
/// (CONS-3.3-5), and one the own L1 cannot serve (here block 1, as on a history-pruned node)
/// rejects as a malformed envelope. FinalizeBlock of such a decided block still waits for L1.
#[tokio::test(start_paused = true)]
async fn unparseable_anchor_the_own_l1_cannot_confirm_is_rejected_without_waiting() {
    let fx = Fixture::genesis(1);
    let dir = tempfile::tempdir().unwrap();
    let (mut app, env) = plain(&fx, dir.path()).await;
    let finalized = app.l1().state().finalized;
    let (h, t) = (next_height(&app), bft_time(&app));
    for (anchor, label) in
        [(finalized + 1, "anchor_not_final"), ((1 << 48) - 1, "anchor_not_final"), (1, "envelope")]
    {
        let req = process_req(&app, h, t, vec![unparseable_anchor_envelope(&env, anchor)]);
        let resp = tokio::time::timeout(Duration::from_secs(60), process(&mut app, req.clone()))
            .await
            .unwrap_or_else(|_| panic!("ProcessProposal waits forever for L1 block {anchor}"));
        assert_eq!(resp, response::ProcessProposal::Reject, "anchor {anchor}");
        assert_eq!(app.halt.as_deref(), Some(label), "anchor {anchor}");
        let decided = super::proposal::finalize(&mut app, super::proposal::finalize_req(&req));
        assert!(
            tokio::time::timeout(Duration::from_secs(60), decided).await.is_err(),
            "FinalizeBlock waits for L1 block {anchor}"
        );
    }
}

/// An own-L1 integrity failure while classifying an unparseable anchor still halts
/// ProcessProposal for repair rather than being folded into an ordinary rejection.
#[tokio::test]
async fn unparseable_anchor_with_an_own_l1_integrity_failure_halts() {
    let fx = Fixture::genesis(1);
    let dir = tempfile::tempdir().unwrap();
    let (mut app, env) = plain(&fx, dir.path()).await;
    let finalized = app.l1().state().finalized;
    let malformed = L1Error::MalformedResponse("block without `hash`".into());
    app.l1().state().canonical_script.push_back(Err(malformed));
    let tx = unparseable_anchor_envelope(&env, finalized);
    let req = process_req(&app, next_height(&app), bft_time(&app), vec![tx]);
    let result = app.handle(Request::ProcessProposal(req)).await;
    assert!(matches!(result, Err(AbciError::SafetyHalt(_))), "{result:?}");
}

#[tokio::test]
async fn wrong_inbox_proof_is_rejected() {
    let fx = Fixture::genesis(1);
    let dir = tempfile::tempdir().unwrap();
    let mut app = mid_epoch(&fx, dir.path(), 5).await;
    fx.advance_l1(app.l1(), 66, &fx.inbox_with(fx.genesis.genesis_height + 3));
    let env = propose(&mut app).await;

    let mut bad = env.clone();
    let w = bad.anchor.as_mut().expect("the anchor moved");
    w.inbox.storage[2].value += U256::from(1); // lastCheckpoint.height
    assert!(matches!(validate(&app, &bad), Err(Rejection::Witness(_))));
    assert_eq!(rejected(&mut app, &bad).await, "anchor_witness");

    // A witness of another account.
    let mut bad = env.clone();
    bad.anchor.as_mut().unwrap().inbox.address = Address::repeat_byte(0x22);
    assert_eq!(rejected(&mut app, &bad).await, "anchor_witness");
}

/// The EL header reads `app` made after its first `from` engine calls.
fn header_reads_since(app: &App<MockL1, MockEngine>, from: usize) -> Vec<u64> {
    app.engine().calls()[from..]
        .iter()
        .filter_map(|call| match call {
            EngineCall::HeaderByNumber(number) => Some(*number),
            _ => None,
        })
        .collect()
}

/// A moved anchor's proven `lastCheckpoint` names the local chain's block at its height: the
/// genesis and parent hashes come from the committed state, a height between them from the EL.
#[tokio::test]
async fn anchored_checkpoint_on_the_local_chain_is_accepted() {
    let fx = Fixture::genesis(1);
    let dir = tempfile::tempdir().unwrap();
    let mut app = mid_epoch(&fx, dir.path(), 5).await;
    let parent = app.state().unwrap().last_height;
    for (number, checkpoint, reads) in
        [(66, fx.genesis.genesis_height, vec![]), (67, 3, vec![3]), (68, parent, vec![])]
    {
        fx.advance_l1(app.l1(), number, &fx.inbox_with(checkpoint));
        let env = hand_envelope(&app, Some(fx.anchor_witness(app.l1(), number)));
        let before = app.engine().calls().len();
        let (resp, _) = judge(&mut app, &env).await;
        assert_eq!(resp, response::ProcessProposal::Accept, "checkpoint {checkpoint}");
        assert_eq!(header_reads_since(&app, before), reads, "checkpoint {checkpoint}");
    }
}

/// A moved anchor whose proven `lastCheckpoint` is above the committed parent, or names another
/// block than the local chain's at its height, is rejected under its own label before the EL
/// executes it, although it is deterministically valid.
#[tokio::test]
async fn anchored_checkpoint_conflicting_with_the_local_chain_is_rejected() {
    let fx = Fixture::genesis(1);
    let dir = tempfile::tempdir().unwrap();
    let mut app = mid_epoch(&fx, dir.path(), 5).await;
    let parent = app.state().unwrap().last_height;

    fx.advance_l1(app.l1(), 66, &fx.inbox_with(parent + 1));
    let env = hand_envelope(&app, Some(fx.anchor_witness(app.l1(), 66)));
    assert!(validate(&app, &env).is_ok(), "deterministically valid");
    let before = app.engine().calls().len();
    assert_eq!(rejected(&mut app, &env).await, "checkpoint_above_parent");
    assert!(app.engine().calls()[before..].is_empty(), "refused without any EL call");

    for (number, height) in [(67, 3), (68, parent)] {
        let inbox = fx.inbox_at_checkpoint(height, B256::repeat_byte(0xc4));
        fx.advance_l1(app.l1(), number, &inbox);
        let env = hand_envelope(&app, Some(fx.anchor_witness(app.l1(), number)));
        let before = app.engine().calls().len();
        assert_eq!(rejected(&mut app, &env).await, "checkpoint_conflict", "height {height}");
        assert!(
            !app.engine().calls()[before..]
                .iter()
                .any(|call| matches!(call, EngineCall::NewPayload(_))),
            "never executed"
        );
    }
    assert!(app.verdicts.is_empty());
}

/// An EL that does not serve the checkpoint's block yet, fails in transport or misses its
/// deadline keeps the proposal pending; it is accepted once the EL answers.
#[tokio::test(start_paused = true)]
async fn checkpoint_lookup_failures_wait_without_a_false_rejection() {
    let fx = Fixture::genesis(1);
    let dir = tempfile::tempdir().unwrap();
    let mut app = mid_epoch(&fx, dir.path(), 5).await;
    fx.advance_l1(app.l1(), 66, &fx.inbox_with(3));
    let env = propose(&mut app).await;
    assert!(env.anchor.is_some(), "the anchor moves");
    {
        let mut engine = app.engine().state();
        engine.delay_script.push_back(app.opts.engine_timeout + Duration::from_secs(1));
        engine.header_script.extend([Ok(None), Err(EngineError::Transport("down".into()))]);
    }
    let before = app.engine().calls().len();
    let (resp, _) = judge(&mut app, &env).await;
    assert_eq!(resp, response::ProcessProposal::Accept, "halt = {:?}", app.halt);
    assert!(app.engine().state().delay_script.is_empty(), "the first read ran out of time");
    // The mock records a read once its delay ends, so the timed-out one is not listed.
    assert_eq!(
        header_reads_since(&app, before),
        [5, 5, 5, 3],
        "timed-out checkpoint, missing parent, recovery read down, parent and checkpoint served"
    );
}

#[tokio::test]
async fn missing_required_witnesses_are_rejected() {
    let fx = Fixture::genesis(2);
    let dir = tempfile::tempdir().unwrap();

    // H_0 requires its anchor witness.
    let mut app = initialized(&fx, dir.path()).await;
    let env = propose(&mut app).await;
    let mut bad = env.clone();
    bad.anchor = None;
    assert_eq!(
        validate(&app, &bad).map(|_| ()),
        Err(Rejection::MissingWitness(WitnessKind::Anchor))
    );
    assert_eq!(rejected(&mut app, &bad).await, "missing_anchor_witness");

    // A moved anchor (per extraData) requires its witness.
    let other_dir = tempfile::tempdir().unwrap();
    let mut app = mid_epoch(&fx, other_dir.path(), 5).await;
    fx.advance_l1(app.l1(), 66, &fx.inbox);
    let mut bad = propose(&mut app).await;
    bad.anchor = None;
    assert_eq!(rejected(&mut app, &bad).await, "missing_anchor_witness");
}

#[tokio::test]
async fn unexpected_witnesses_are_rejected() {
    let fx = Fixture::genesis(2);
    let dir = tempfile::tempdir().unwrap();
    let (mut app, env) = plain(&fx, dir.path()).await;

    // An anchor witness that does not move the anchor, at a height that does not force one.
    let mut bad = env.clone();
    bad.anchor = Some(fx.anchor_witness(app.l1(), fx.genesis.l1_0));
    assert_eq!(
        validate(&app, &bad).map(|_| ()),
        Err(Rejection::UnexpectedWitness(WitnessKind::Anchor))
    );
    assert_eq!(rejected(&mut app, &bad).await, "unexpected_anchor_witness");
}

/// The certified proposer is looked up in the validator-state replica's current set, the set
/// that signs the block: a key outside it is unknown, and the same key is accepted once the
/// replica's current set holds it.
#[tokio::test]
async fn proposer_outside_the_replica_set_is_unknown() {
    let fx = Fixture::genesis(2);
    let dir = tempfile::tempdir().unwrap();
    let (mut app, env) = plain(&fx, dir.path()).await;
    let outsider = test_key(3);
    let id = tendermint::account::Id::new(outsider.address().into_array());
    let state = app.state().unwrap().clone();
    assert!(state.val_state.current.entries.iter().all(|entry| entry.key != outsider));
    let bft = bft_time(&app);
    let check = |state: &crate::store::AppState| {
        crate::app::validate_block(
            &state.chain_context(),
            &fx.params,
            &env,
            state.last_height + 1,
            bft,
            id,
            0,
        )
        .map(|_| ())
    };
    assert_eq!(check(&state), Err(Rejection::ProposerUnknown(id)));
    let mut req = process_req(&app, next_height(&app), bft_time(&app), vec![env.encode()]);
    req.proposer_address = id;
    assert_eq!(process(&mut app, req.clone()).await, response::ProcessProposal::Reject);
    assert_eq!(app.halt.as_deref(), Some("proposer_unknown"));

    let mut admitted = state.clone();
    let members = [(outsider, 1), (test_key(1), 1)];
    admitted.val_state = crate::valstate::ValState::genesis(state.last_height, &members).unwrap();
    assert_eq!(check(&admitted), Ok(()));
    app.state = Some(admitted);
    let mut req = process_req(&app, next_height(&app), bft_time(&app), vec![env.encode()]);
    req.proposer_address = id;
    assert_eq!(
        process(&mut app, req).await,
        response::ProcessProposal::Accept,
        "halt = {:?}",
        app.halt
    );
}

/// Back-pressure: `H − lastCheckpoint.height ≤ U`, the unsettled limit, inclusive.
#[tokio::test]
async fn back_pressure_boundary() {
    let fx = Fixture::genesis(1);
    let limit = fx.params.unsettled_limit;
    let dir = tempfile::tempdir().unwrap();

    // Depth exactly the limit (the anchored last checkpoint is the Etna start S).
    let mut app = mid_epoch(&fx, dir.path(), limit - 1).await;
    assert_eq!(next_height(&app) - fx.genesis.genesis_height, limit);
    let env = propose(&mut app).await;
    let (resp, _) = super::proposal::judge(&mut app, &env).await;
    assert_eq!(resp, response::ProcessProposal::Accept, "halt = {:?}", app.halt);

    // One more is over the limit.
    let other_dir = tempfile::tempdir().unwrap();
    let mut app = mid_epoch(&fx, other_dir.path(), limit).await;
    let env = hand_envelope(&app, None);
    assert_eq!(
        validate(&app, &env).map(|_| ()),
        Err(Rejection::Rule(RuleViolation::BackPressure { depth: limit + 1, limit }))
    );
    assert_eq!(rejected(&mut app, &env).await, "back_pressure");
}

/// Anchor freshness, inclusive: the derived timestamp is at most `maxAnchorAge` after the
/// anchor's.
#[tokio::test]
async fn stale_anchor_proposal_is_rejected() {
    let fx = Fixture::genesis(1);
    let max = fx.timing.max_anchor_age;
    let dir = tempfile::tempdir().unwrap();
    let mut app = mid_epoch(&fx, dir.path(), 5).await;

    // Exactly the maximum age.
    set_anchor_age(&mut app, max);
    let env = hand_envelope(&app, None);
    let (resp, _) = judge(&mut app, &env).await;
    assert_eq!(resp, response::ProcessProposal::Accept, "halt = {:?}", app.halt);

    // One second older: every header field is derived, but the anchor is stale.
    set_anchor_age(&mut app, max + 1);
    let env = hand_envelope(&app, None);
    assert_eq!(
        validate(&app, &env).map(|_| ()),
        Err(Rejection::Rule(RuleViolation::AnchorTooOld { age: max + 1, max }))
    );
    let req = process_req(&app, next_height(&app), bft_time(&app), vec![env.encode()]);
    assert_eq!(process(&mut app, req.clone()).await, response::ProcessProposal::Reject);
    assert_eq!(app.halt.as_deref(), Some("anchor_too_old"));
    fx.advance_l1(app.l1(), 10_066, &fx.inbox);
    assert_eq!(process(&mut app, req).await, response::ProcessProposal::Reject);
    assert_eq!(app.halt.as_deref(), Some("anchor_too_old"));
}

/// The freshness bound is the `maxAnchorAge` of the origin record of the block's generation,
/// never slot 282's, which an Inbox upgrade rewrote after the start write: under a record of
/// 7200 s and a slot 282 of 1152 s, an anchor 7200 s old serves and one 7201 s old does not.
#[tokio::test]
async fn anchor_freshness_uses_the_origin_records_max_anchor_age_not_slot_282() {
    let slot_282 =
        crate::types::GenerationTiming { forced_inclusion_delay: 3_600, max_anchor_age: 1_152 };
    let fx = Fixture::build(GenesisSpec { slot_282: Some(slot_282), ..GenesisSpec::new(1) });
    assert_eq!(fx.timing.max_anchor_age, 7_200);
    let dir = tempfile::tempdir().unwrap();
    let mut app = mid_epoch(&fx, dir.path(), 5).await;
    assert_eq!(app.state().unwrap().timing, fx.timing);
    set_anchor_age(&mut app, 7_200);
    let env = hand_envelope(&app, None);
    let (resp, _) = judge(&mut app, &env).await;
    assert_eq!(resp, response::ProcessProposal::Accept, "halt = {:?}", app.halt);
    set_anchor_age(&mut app, 7_201);
    let env = hand_envelope(&app, None);
    assert_eq!(
        validate(&app, &env).map(|_| ()),
        Err(Rejection::Rule(RuleViolation::AnchorTooOld { age: 7_201, max: 7_200 }))
    );
}

/// Due-ness uses the forced inclusion delay of the origin record of the block's generation,
/// never slot 282's: under a record of 1 h and a slot 282 of 5 s, an entry submitted 5 s before
/// the anchor is not due, so a block that carries its raw bytes without including it is an
/// ordinary block and the cursor stays, while the same entry submitted 1 h before is due.
#[tokio::test]
async fn due_ness_uses_the_origin_records_delay_not_slot_282() {
    let slot_282 =
        crate::types::GenerationTiming { forced_inclusion_delay: 5, max_anchor_age: 7_200 };
    let fx = Fixture::build(GenesisSpec { slot_282: Some(slot_282), ..GenesisSpec::new(1) });
    assert_eq!(fx.timing.forced_inclusion_delay, 3_600);
    let dir = tempfile::tempdir().unwrap();
    let mut app = mid_epoch(&fx, dir.path(), 5).await;
    let at = Fixture::l1_timestamp(66);
    let raw = super::proposal::plant_entries(
        &fx,
        app.l1(),
        66,
        fx.inbox.clone(),
        vec![(at - 5, sample_transactions())],
    )
    .remove(0);
    let mut peek = hand_envelope(&app, Some(fx.anchor_witness(app.l1(), 66)));
    peek.forced = Some(fx.forced_witness(app.l1(), 66, 0, raw));
    assert_eq!(validate(&app, &peek).unwrap().decision, crate::forced::ForcedDecision::Ordinary);
    let (resp, _) = judge(&mut app, &peek).await;
    assert_eq!(resp, response::ProcessProposal::Accept, "halt = {:?}", app.halt);

    let other_dir = tempfile::tempdir().unwrap();
    let app = mid_epoch(&fx, other_dir.path(), 5).await;
    let raw = super::proposal::plant_entries(
        &fx,
        app.l1(),
        66,
        fx.inbox.clone(),
        vec![(at - 3_600, sample_transactions())],
    )
    .remove(0);
    let mut skip = hand_envelope(&app, Some(fx.anchor_witness(app.l1(), 66)));
    skip.forced = Some(fx.forced_witness(app.l1(), 66, 0, raw));
    assert!(matches!(
        validate(&app, &skip).unwrap().decision,
        crate::forced::ForcedDecision::NeedsSkip { index: 0, .. }
    ));
}

/// A dynamic finalized-head freshness guard would make a retained proposal expire. Both an
/// inherited anchor and a newly witnessed anchor stay valid for the same parent and BFT time,
/// including on a validator that first receives the proposal after finality advances.
#[tokio::test]
async fn finalized_head_advance_does_not_expire_proposal_or_require_cached_acceptance() {
    let fx = Fixture::genesis(1);
    for moves_anchor in [false, true] {
        let (hot_dir, fresh_dir) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
        let mut hot = mid_epoch(&fx, hot_dir.path(), 5).await;
        if moves_anchor {
            fx.advance_l1(hot.l1(), 66, &fx.inbox);
        }
        let env = propose(&mut hot).await;
        assert_eq!(env.anchor.is_some(), moves_anchor);
        let parent = hot.state().unwrap().clone();
        let req = process_req(&hot, next_height(&hot), bft_time(&hot), vec![env.encode()]);
        assert_eq!(process(&mut hot, req.clone()).await, response::ProcessProposal::Accept);

        // Keep the entire request, parent and anchor fixed while finalized L1 advances by
        // 10,000 blocks (120,000 seconds), far beyond the origin record's maxAnchorAge of 7,200 s.
        fx.advance_l1(hot.l1(), 10_066, &fx.inbox);
        assert_eq!(process(&mut hot, req.clone()).await, response::ProcessProposal::Accept);
        assert_eq!(hot.state(), Some(&parent), "processing never commits a new parent");

        let mut fresh = mid_epoch(&fx, fresh_dir.path(), 5).await;
        if moves_anchor {
            fx.plant_l1_block(fresh.l1(), 66, &fx.inbox);
        }
        fx.advance_l1(fresh.l1(), 10_066, &fx.inbox);
        assert_eq!(fresh.state(), Some(&parent));
        assert!(fresh.verdicts.is_empty(), "no prior acceptance can authorize this vote");
        assert_eq!(process(&mut fresh, req).await, response::ProcessProposal::Accept);
        assert_eq!(fresh.halt, None);
        assert_eq!(fresh.state(), Some(&parent));
    }
}

/// A due canonical entry requires a witness. If absent from position zero, its authenticated
/// bytes require a singleton skip check; this fixture's Engine retains the transaction, so that
/// skip is rejected as `forced_skip_invalid`. Including the exact transaction is accepted.
#[tokio::test]
async fn ordinary_block_skipping_a_due_entry_is_rejected() {
    let fx = Fixture::genesis(1);
    let dir = tempfile::tempdir().unwrap();
    let mut app = mid_epoch(&fx, dir.path(), 5).await;
    let blob = plant_due_entry(&fx, app.l1(), 66, fx.inbox.clone());
    let ordinary = hand_envelope(&app, Some(fx.anchor_witness(app.l1(), 66)));

    assert_eq!(
        validate(&app, &ordinary).map(|_| ()),
        Err(Rejection::Forced(ForcedError::MissingWitness { index: 0 }))
    );
    assert_eq!(rejected(&mut app, &ordinary).await, "forced_inclusion");

    let mut peek = ordinary.clone();
    peek.forced = Some(fx.forced_witness(app.l1(), 66, 0, blob.clone()));
    assert!(matches!(
        validate(&app, &peek).unwrap().decision,
        crate::forced::ForcedDecision::NeedsSkip { .. }
    ));
    assert_eq!(rejected(&mut app, &peek).await, "forced_skip_invalid");

    let witness = fx.forced_witness(app.l1(), 66, 0, blob);
    let forced = hand_forced_envelope(&app, ordinary.anchor, witness, sample_tx_list());
    assert_eq!(
        validate(&app, &forced).unwrap().decision,
        crate::forced::ForcedDecision::Included(0)
    );
    let (resp, _) = judge(&mut app, &forced).await;
    assert_eq!(resp, response::ProcessProposal::Accept, "halt = {:?}", app.halt);
}

#[tokio::test]
async fn due_low_fee_cap_skip_requires_a_completed_singleton() {
    use alloy_consensus::{SignableTransaction, TxEnvelope, TxLegacy};
    let tx = TxEnvelope::Legacy(
        TxLegacy { gas_price: 999_999_999, gas_limit: 21_000, ..Default::default() }
            .into_signed(alloy_primitives::Signature::new(U256::from(1), U256::from(1), false)),
    );
    let fx = Fixture::genesis(1);
    let dir = tempfile::tempdir().unwrap();
    let mut app = mid_epoch(&fx, dir.path(), 5).await;
    let due = Fixture::l1_timestamp(66) - fx.timing.forced_inclusion_delay;
    let raw =
        super::proposal::plant_entries(&fx, app.l1(), 66, fx.inbox.clone(), vec![(due, vec![tx])])
            .remove(0);
    let witness = fx.forced_witness(app.l1(), 66, 0, raw);
    let env = hand_forced_envelope(
        &app,
        Some(fx.anchor_witness(app.l1(), 66)),
        witness,
        protocol::shasta::encode_transactions(&[]),
    );
    assert_eq!(
        validate(&app, &env).unwrap().decision,
        crate::forced::ForcedDecision::NeedsSkip {
            index: 0,
            tx: env.forced.as_ref().unwrap().tx.clone()
        }
    );
    app.engine().state().build_script.push_back(Ok(env.block.clone()));
    let before = app.engine().calls().len();
    assert_eq!(judge(&mut app, &env).await.0, response::ProcessProposal::Accept);
    assert!(matches!(
        &app.engine().calls()[before..],
        [EngineCall::BuildBlock { .. }, EngineCall::NewPayload(_)]
    ));
}

/// A mid-epoch app whose own L1 finalized block 66 holding one due entry, and the forced block
/// an honest proposer builds consuming it, anchored at 66.
async fn forced_block(fx: &Fixture, dir: &Path) -> (App<MockL1, MockEngine>, EtnaEnvelope) {
    let app = mid_epoch(fx, dir, 5).await;
    let blob = plant_due_entry(fx, app.l1(), 66, fx.inbox.clone());
    let anchor = Some(fx.anchor_witness(app.l1(), 66));
    let witness = fx.forced_witness(app.l1(), 66, 0, blob);
    let env = hand_forced_envelope(&app, anchor, witness, sample_tx_list());
    (app, env)
}

/// The EL rebuilds a forced inclusion block on the committed parent from the consumed entry's
/// transaction list, with the derived header's attributes; a proposed block equal to the rebuild
/// is then executed and accepted.
#[tokio::test]
async fn process_accepts_a_forced_block_equal_to_the_rebuild() {
    let fx = Fixture::genesis(1);
    let dir = tempfile::tempdir().unwrap();
    let (mut app, env) = forced_block(&fx, dir.path()).await;
    assert_eq!(env.block.transactions.len(), sample_transactions().len());

    let before = app.engine().calls().len();
    let (resp, req) = judge(&mut app, &env).await;
    assert_eq!(resp, response::ProcessProposal::Accept, "halt = {:?}", app.halt);

    let calls = app.engine().calls()[before..].to_vec();
    assert!(
        matches!(calls.as_slice(), [EngineCall::NewPayload(_)]),
        "included transaction requires no singleton build: {calls:?}"
    );
    let v = app.verdicts.get(&req.hash).expect("the verdict is cached");
    assert_eq!(v.forced, Some(0));
    assert!(v.executed);
}

/// Mixed inclusion permits an ordinary tail and requires no singleton probe.
#[tokio::test]
async fn process_accepts_a_forced_block_with_an_extra_transaction() {
    let fx = Fixture::genesis(1);
    let dir = tempfile::tempdir().unwrap();
    let (mut app, honest) = forced_block(&fx, dir.path()).await;
    let env = with_extra_transaction(honest);
    let before = app.engine().calls().len();
    let (resp, _) = judge(&mut app, &env).await;
    assert_eq!(resp, response::ProcessProposal::Accept);
    assert!(matches!(&app.engine().calls()[before..], [EngineCall::NewPayload(_)]));
}

/// A pending entry requires its authenticated proof and exact admission bytes even before it is
/// due. This fixture queues empty invalid input, so carrying its witness leaves the cursor
/// unchanged and omitting it is rejected. A canonical transaction at position zero may instead
/// consume its entry early.
#[tokio::test]
async fn pending_entry_is_peeked_by_ordinary_blocks() {
    let fx = Fixture::genesis(1);
    let dir = tempfile::tempdir().unwrap();
    let mut app = mid_epoch(&fx, dir.path(), 5).await;
    let mut inbox = fx.inbox.clone();
    inbox.forced_inclusion_tail = 1;
    inbox.forced_inclusion_queue = vec![crate::forced::ForcedEntry {
        index: 0,
        tx_hash: alloy_primitives::keccak256([]),
        l1_block: 66,
        // One second short of due at block 66.
        timestamp: Fixture::l1_timestamp(66) - fx.timing.forced_inclusion_delay + 1,
    }];
    fx.advance_l1(app.l1(), 66, &inbox);
    let mut env = hand_envelope(&app, Some(fx.anchor_witness(app.l1(), 66)));
    assert_eq!(rejected(&mut app, &env).await, "forced_inclusion");

    env.forced = Some(fx.forced_witness(app.l1(), 66, 0, Bytes::new()));
    assert_eq!(validate(&app, &env).map(|v| v.forced), Ok(None), "a peek consumes nothing");
    let (resp, _) = judge(&mut app, &env).await;
    assert_eq!(resp, response::ProcessProposal::Accept, "halt = {:?}", app.halt);
}

/// A block whose compressed envelope cannot fit one landing is refused before L1 and the EL are
/// asked; it is a liveness guard only, so the same block, once decided, still commits.
#[tokio::test]
async fn process_rejects_a_block_that_cannot_fit_one_landing() {
    use alloy_rlp::Encodable;
    let fx = Fixture::genesis(1);
    let dir = tempfile::tempdir().unwrap();
    let (mut app, mut env) = plain(&fx, dir.path()).await;
    env.block.transactions.push(incompressible(124_001));
    assert!(matches!(validate(&app, &env), Err(Rejection::BlockSizeBound { max: 124_000, .. })));
    assert!(env.block.length() > 124_000);
    let before = app.engine().calls().len();
    let (response, req) = judge(&mut app, &env).await;
    assert_eq!(response, response::ProcessProposal::Reject);
    assert_eq!(app.engine().calls().len(), before);
    assert!(matches!(
        super::proposal::finalize(&mut app, super::proposal::finalize_req(&req)).await,
        Err(AbciError::SafetyHalt(_))
    ));
}

/// 5 MB of zero calldata is far beyond one landing uncompressed, but compresses under the bound.
#[tokio::test]
async fn process_accepts_a_zero_heavy_block() {
    use alloy_rlp::Encodable;
    let fx = Fixture::genesis(1);
    let dir = tempfile::tempdir().unwrap();
    let (mut app, mut env) = plain(&fx, dir.path()).await;
    env.block.transactions.push(Bytes::from(vec![0; 123_000]));
    let padding = 124_000 - env.block.length();
    env.block.transactions[0] = Bytes::from(vec![0; 123_000 + padding]);
    assert_eq!(env.block.length(), 124_000);
    assert_eq!(judge(&mut app, &env).await.0, response::ProcessProposal::Accept);
    env.block.transactions[0] = Bytes::from(vec![0; 123_001 + padding]);
    assert_eq!(env.block.length(), 124_001);
    assert_eq!(rejected(&mut app, &env).await, "block_size_bound");
}

#[tokio::test]
async fn superseded_generation_rejects_every_proposal() {
    let fx = Fixture::genesis(1);
    let dir = tempfile::tempdir().unwrap();
    let mut app = mid_epoch(&fx, dir.path(), 5).await;
    let valid = propose(&mut app).await;
    let mut inbox = fx.inbox.clone();
    inbox.recovery_generation = 1;
    fx.advance_l1(app.l1(), 66, &inbox);

    let env = hand_envelope(&app, Some(fx.anchor_witness(app.l1(), 66)));
    assert_eq!(validate(&app, &env).map(|_| ()), Err(Rejection::Superseded { chain: 0, inbox: 1 }));
    assert_eq!(rejected(&mut app, &env).await, "superseded");
    assert!(app.superseded);
    let status = app.status().unwrap();
    assert!(status.superseded);
    assert_eq!(status.halt_reason.as_deref(), Some("superseded"));

    // From now on even a valid block is refused, without any I/O.
    app.l1().state().calls.clear();
    let engine_calls = app.engine().calls().len();
    assert_eq!(rejected(&mut app, &valid).await, "superseded");
    assert!(app.l1().calls().is_empty());
    assert_eq!(app.engine().calls().len(), engine_calls);
}

/// A forged (non-final) L1 header claiming a later generation must not supersede the chain.
#[tokio::test]
async fn superseding_anchor_must_be_final() {
    let fx = Fixture::genesis(1);
    let dir = tempfile::tempdir().unwrap();
    let mut app = mid_epoch(&fx, dir.path(), 5).await;
    let mut inbox = fx.inbox.clone();
    inbox.recovery_generation = 1;
    fx.plant_l1_block(app.l1(), 66, &inbox);

    let env = hand_envelope(&app, Some(fx.anchor_witness(app.l1(), 66)));
    assert_eq!(rejected(&mut app, &env).await, "anchor_not_final");
    assert!(!app.superseded);
}

#[tokio::test]
async fn invalid_execution_rejects_but_transient_execution_retries() {
    let fx = Fixture::genesis(1);
    let dir = tempfile::tempdir().unwrap();
    let (mut app, env) = plain(&fx, dir.path()).await;
    app.engine()
        .state()
        .new_payload_script
        .push_back(Ok(PayloadVerdict::Invalid("bad root".into())));
    assert_eq!(rejected(&mut app, &env).await, "payload_invalid");
    assert!(app.verdicts.is_empty());
    for script in [Ok(PayloadVerdict::Syncing), Err(EngineError::Transport("down".into()))] {
        app.engine().state().new_payload_script.push_back(script);
        assert_eq!(judge(&mut app, &env).await.0, response::ProcessProposal::Accept);
    }
}

#[tokio::test(start_paused = true)]
async fn engine_timeout_waits_without_a_false_rejection() {
    let fx = Fixture::genesis(1);
    let dir = tempfile::tempdir().unwrap();
    let (mut app, env) = plain(&fx, dir.path()).await;
    app.engine().state().delay = Some(app.opts.engine_timeout + Duration::from_secs(1));
    assert!(tokio::time::timeout(Duration::from_secs(60), judge(&mut app, &env)).await.is_err());
}

/// CONS-3.3-5, RECOV-8-5 5.e/5.f: an own L1 node that times out or is unreachable has not
/// finalized the anchor in this node's view either, so `ProcessProposal` rejects at once and
/// never waits; the node judges a later round's proposal against its view then.
#[tokio::test(start_paused = true)]
async fn l1_timeout_and_outage_reject_the_anchor_at_once() {
    let fx = Fixture::genesis(1);
    let dir = tempfile::tempdir().unwrap();
    let mut app = mid_epoch(&fx, dir.path(), 5).await;
    fx.advance_l1(app.l1(), 66, &fx.inbox);
    let env = propose(&mut app).await;
    assert!(env.anchor.is_some());
    app.l1().state().delay = Some(app.opts.l1_timeout + Duration::from_secs(1));
    let started = tokio::time::Instant::now();
    assert_eq!(rejected(&mut app, &env).await, "anchor_not_final");
    assert!(started.elapsed() < app.opts.l1_timeout + Duration::from_secs(1), "no wait");

    app.l1().state().delay = None;
    app.l1().state().fail = Some(L1Error::Rpc("down".into()));
    assert_eq!(rejected(&mut app, &env).await, "anchor_not_final");
    app.l1().state().fail = None;
    assert_eq!(judge(&mut app, &env).await.0, response::ProcessProposal::Accept);
}

/// RECOV-8-5 5.e: a proposal whose anchor the proposer's L1 node has finalized but this node's
/// has not yet is rejected without waiting, and the same proposal is accepted once this node's
/// view catches up, as in a later round.
#[tokio::test(start_paused = true)]
async fn an_anchor_the_own_l1_has_not_finalized_yet_is_rejected_without_waiting() {
    let fx = Fixture::genesis(1);
    let dir = tempfile::tempdir().unwrap();
    let mut app = mid_epoch(&fx, dir.path(), 5).await;
    fx.advance_l1(app.l1(), 66, &fx.inbox);
    let env = propose(&mut app).await;
    let finalized = app.l1().state().finalized;
    app.l1().set_finalized(finalized - 1);
    let started = tokio::time::Instant::now();
    assert_eq!(rejected(&mut app, &env).await, "anchor_not_final");
    assert_eq!(started.elapsed(), Duration::ZERO, "ProcessProposal never waits for finality");
    app.l1().set_finalized(finalized);
    assert_eq!(judge(&mut app, &env).await.0, response::ProcessProposal::Accept);
}

#[tokio::test]
async fn proposals_before_init_chain_are_errors() {
    let fx = Fixture::genesis(1);
    let dir = tempfile::tempdir().unwrap();
    let mut app = fx.app(dir.path());
    let req = process_req(&app, 1_001, 0, vec![]);
    let err = app.handle(Request::ProcessProposal(req)).await.expect_err("not initialized");
    assert!(matches!(err, AbciError::Uninitialized("ProcessProposal")), "{err:?}");
    let req = super::proposal::prepare_req(&app, 1_001, 0);
    let err = app.handle(Request::PrepareProposal(req)).await.expect_err("not initialized");
    assert!(matches!(err, AbciError::Uninitialized("PrepareProposal")), "{err:?}");
}

#[tokio::test]
async fn same_sender_nonce_replacement_and_later_position_cannot_skip_retained_forced_tx() {
    use alloy::signers::SignerSync;
    use alloy_consensus::{SignableTransaction, TxEnvelope, TxLegacy};
    use alloy_eips::eip2718::Encodable2718;
    let signer = crate::test_utils::tx_signer();
    let signed = |price| {
        let tx = TxLegacy {
            chain_id: Some(167001),
            nonce: 0,
            gas_limit: 21000,
            gas_price: price,
            ..Default::default()
        };
        let signature = signer.sign_hash_sync(&tx.signature_hash()).unwrap();
        TxEnvelope::Legacy(tx.into_signed(signature))
    };
    let forced = signed(1_000_000_000);
    let replacement = signed(2_000_000_000);
    for later in [false, true] {
        let fx = Fixture::genesis(1);
        let dir = tempfile::tempdir().unwrap();
        let mut app = mid_epoch(&fx, dir.path(), 5).await;
        let due = Fixture::l1_timestamp(66) - fx.timing.forced_inclusion_delay;
        let tx = super::proposal::plant_entries(
            &fx,
            app.l1(),
            66,
            fx.inbox.clone(),
            vec![(due, vec![forced.clone()])],
        )
        .remove(0);
        let witness = fx.forced_witness(app.l1(), 66, 0, tx);
        let mut txs = vec![replacement.clone()];
        if later {
            txs.push(forced.clone());
        }
        let env = hand_forced_envelope(
            &app,
            Some(fx.anchor_witness(app.l1(), 66)),
            witness,
            protocol::shasta::encode_transactions(&txs),
        );
        let before = app.engine().calls().len();
        assert_eq!(rejected(&mut app, &env).await, "forced_skip_invalid");
        assert!(matches!(&app.engine().calls()[before..], [EngineCall::BuildBlock { .. }]));
        assert_eq!(app.state().unwrap().forced_cursor, 0);
        assert_ne!(env.block.transactions[0], forced.encoded_2718());
    }
}

#[tokio::test]
async fn missing_due_preimage_rejects_before_any_engine_call() {
    let fx = Fixture::genesis(1);
    let dir = tempfile::tempdir().unwrap();
    let mut app = mid_epoch(&fx, dir.path(), 5).await;
    plant_due_entry(&fx, app.l1(), 66, fx.inbox.clone());
    let witness = fx.forced_witness(app.l1(), 66, 0, Bytes::new());
    let env = hand_forced_envelope(
        &app,
        Some(fx.anchor_witness(app.l1(), 66)),
        witness,
        protocol::shasta::encode_transactions(&[]),
    );
    let before = app.engine().calls().len();
    assert_eq!(rejected(&mut app, &env).await, "forced_inclusion");
    assert_eq!(app.engine().calls().len(), before);
    assert_eq!(app.state().unwrap().forced_cursor, 0);
}

#[tokio::test]
async fn historical_state_unavailable_halts_every_handler_and_survives_restart() {
    for method in ["prepare", "process", "finalize"] {
        let fx = Fixture::genesis(1);
        let dir = tempfile::tempdir().unwrap();
        let (mut app, env) = plain(&fx, dir.path()).await;
        app.store.save(app.state().unwrap()).unwrap();
        let error = EngineError::ErrorReply {
            call: "engine build/import".into(),
            code: -38100,
            message: "historical state unavailable".into(),
        };
        let request = process_req(&app, next_height(&app), bft_time(&app), vec![env.encode()]);
        let request = match method {
            "prepare" => {
                app.engine().state().build_script.push_back(Err(error));
                Request::PrepareProposal(prepare_req(&app, next_height(&app), bft_time(&app)))
            }
            "process" => {
                app.engine().state().new_payload_script.push_back(Err(error));
                Request::ProcessProposal(request)
            }
            _ => {
                app.engine().state().new_payload_script.push_back(Err(error));
                Request::FinalizeBlock(super::proposal::finalize_req(&request))
            }
        };
        assert!(matches!(app.handle(request).await, Err(AbciError::SafetyHalt(_))), "{method}");
        assert!(!app.trust.snapshot().is_ready());
        assert!(app.store.fatal_evidence().unwrap().unwrap().contains("-38100"));
        assert!(matches!(
            App::new(
                fx.l1(),
                fx.engine(),
                fx.params.clone(),
                app.store.clone(),
                crate::test_utils::test_options()
            ),
            Err(AbciError::SafetyHalt(_))
        ));
    }
}

#[tokio::test]
async fn arbitrary_certified_beneficiary_is_valid() {
    let fx = Fixture::genesis(1);
    let dir = tempfile::tempdir().unwrap();
    let (mut app, mut env) = plain(&fx, dir.path()).await;
    env.block.header.beneficiary = Address::repeat_byte(0x42);
    assert_eq!(judge(&mut app, &env).await.0, response::ProcessProposal::Accept);
}

#[tokio::test(start_paused = true)]
async fn canonical_unsupported_anchor_rejects_process_but_finalize_waits() {
    use super::proposal::{finalize, finalize_req};
    fn list(fields: &[Vec<u8>]) -> Vec<u8> {
        let payload: Vec<u8> = fields.concat();
        let mut out = Vec::new();
        alloy_rlp::Header { list: true, payload_length: payload.len() }.encode(&mut out);
        out.extend(payload);
        out
    }
    // A 30-byte extraData, as a later ruleset may write after the 13-byte prefix, still names
    // the anchor whose header the classification checks: only the prefix is read.
    for (canonical, extra_len) in [(true, 29), (true, 30), (false, 29)] {
        let fx = Fixture::genesis(1);
        let dir = tempfile::tempdir().unwrap();
        let mut app = initialized(&fx, dir.path()).await;
        let witness = fx.anchor_witness(app.l1(), fx.genesis.l1_0);
        let mut env = hand_envelope(&app, Some(witness.clone()));
        let mut extra = env.block.header.extra_data.to_vec();
        extra.resize(extra_len, 0xab);
        env.block.header.extra_data = extra.into();
        let raw = list(&vec![vec![0x80]; 11]);
        let anchor =
            list(&[alloy_rlp::encode(Bytes::from(raw.clone())), alloy_rlp::encode(&witness.inbox)]);
        let body = list(&[alloy_rlp::encode(&env.block), list(&[anchor]), list(&[]), list(&[])]);
        let tx: Bytes = [vec![crate::envelope::ENVELOPE_VERSION], body].concat().into();
        let req = process_req(&app, next_height(&app), bft_time(&app), vec![tx]);
        if canonical {
            app.l1().state().canonical_script.push_back(Ok(alloy_primitives::keccak256(&raw)));
            assert_eq!(
                tokio::time::timeout(Duration::from_millis(50), process(&mut app, req.clone()))
                    .await
                    .expect("canonical unsupported header must return control to Comet"),
                response::ProcessProposal::Reject
            );
            assert!(app.store.fatal_evidence().unwrap().is_none());
            assert!(app.pending.is_none());
            app.l1().state().canonical_script.push_back(Ok(alloy_primitives::keccak256(&raw)));
            assert!(
                tokio::time::timeout(
                    Duration::from_millis(50),
                    finalize(&mut app, finalize_req(&req))
                )
                .await
                .is_err()
            );
            assert!(app.store.fatal_evidence().unwrap().is_none());
            assert!(app.pending.is_none());
        } else {
            assert_eq!(process(&mut app, req.clone()).await, response::ProcessProposal::Reject);
            assert!(matches!(
                finalize(&mut app, finalize_req(&req)).await,
                Err(AbciError::SafetyHalt(_))
            ));
            assert!(app.store.fatal_evidence().unwrap().is_some());
        }
    }
}

#[tokio::test(start_paused = true)]
async fn malformed_own_l1_reply_is_a_safety_halt_in_process_and_finalize() {
    use super::proposal::{finalize, finalize_req};
    for cold in [false, true] {
        let fx = Fixture::genesis(1);
        let dir = tempfile::tempdir().unwrap();
        let mut app = initialized(&fx, dir.path()).await;
        let env = hand_envelope(&app, Some(fx.anchor_witness(app.l1(), fx.genesis.l1_0)));
        let req = process_req(&app, next_height(&app), bft_time(&app), vec![env.encode()]);
        app.l1()
            .state()
            .canonical_script
            .push_back(Err(L1Error::MalformedResponse("bad own-L1 hash".into())));
        let result = if cold {
            finalize(&mut app, finalize_req(&req)).await.map(|_| ())
        } else {
            app.handle(Request::ProcessProposal(req)).await.map(|_| ())
        };
        assert!(matches!(result, Err(AbciError::SafetyHalt(_))), "cold={cold}: {result:?}");
        assert!(app.store.fatal_evidence().unwrap().is_some());
    }
}

#[tokio::test(start_paused = true)]
async fn review_singleton_incomplete_results_wait_without_consuming_cursor() {
    let fx = Fixture::genesis(1);
    let dir = tempfile::tempdir().unwrap();
    let mut app = mid_epoch(&fx, dir.path(), 5).await;
    let tx = plant_due_entry(&fx, app.l1(), 66, fx.inbox.clone());
    let env = hand_forced_envelope(
        &app,
        Some(fx.anchor_witness(app.l1(), 66)),
        fx.forced_witness(app.l1(), 66, 0, tx),
        protocol::shasta::encode_transactions(&[]),
    );
    app.engine().state().build_script.extend([
        Err(EngineError::BuildNotStarted(crate::engine::PayloadVerdict::Syncing)),
        Err(EngineError::ErrorReply {
            call: "engine_getPayloadV5".into(),
            code: -38001,
            message: "unknown payload".into(),
        }),
        Err(EngineError::BuildNotStarted(crate::engine::PayloadVerdict::Valid)),
        Ok(env.block.clone()),
    ]);
    let req = process_req(&app, next_height(&app), bft_time(&app), vec![env.encode()]);
    let store = app.store.clone();
    {
        let pending = app.handle(Request::ProcessProposal(req));
        tokio::pin!(pending);
        assert!(
            tokio::time::timeout(Duration::from_millis(50), &mut pending).await.is_err(),
            "incomplete singleton must not reject"
        );
        assert_eq!(store.load().unwrap().unwrap().forced_cursor, 0);
        let result = tokio::time::timeout(Duration::from_secs(2), pending).await.unwrap().unwrap();
        assert!(matches!(result, Response::ProcessProposal(response::ProcessProposal::Accept)));
    }
    assert_eq!(app.state().unwrap().forced_cursor, 0);
    assert!(app.pending.is_none());
    assert_eq!(
        app.engine().calls().iter().filter(|c| matches!(c, EngineCall::BuildBlock { .. })).count(),
        4
    );
}

#[tokio::test]
async fn review_own_el_bad_reply_halts_durably_but_peer_proof_rejects() {
    for own_el in [true, false] {
        let fx = Fixture::genesis(1);
        let dir = tempfile::tempdir().unwrap();
        let mut app = initialized(&fx, dir.path()).await;
        app.refresh_trust().await.unwrap();
        assert!(app.trust.snapshot().is_ready());
        let mut env = hand_envelope(&app, Some(fx.anchor_witness(app.l1(), fx.genesis.l1_0)));
        if own_el {
            app.engine()
                .state()
                .new_payload_script
                .push_back(Err(EngineError::BadReply("null payload status".into())));
        } else {
            env.anchor.as_mut().unwrap().inbox.storage[0].value += U256::from(1);
        }
        let req = process_req(&app, next_height(&app), bft_time(&app), vec![env.encode()]);
        let result = app.handle(Request::ProcessProposal(req)).await;
        if own_el {
            assert!(matches!(result, Err(AbciError::SafetyHalt(_))), "{result:?}");
            assert!(!app.trust.snapshot().is_ready());
            assert!(app.store.fatal_evidence().unwrap().is_some());
            assert!(matches!(
                App::new(
                    fx.l1(),
                    fx.engine(),
                    fx.params.clone(),
                    app.store.clone(),
                    crate::test_utils::test_options()
                ),
                Err(AbciError::SafetyHalt(_))
            ));
        } else {
            assert!(matches!(
                result,
                Ok(Response::ProcessProposal(response::ProcessProposal::Reject))
            ));
            assert!(app.store.fatal_evidence().unwrap().is_none());
            assert!(app.trust.snapshot().is_ready());
        }
    }
}

/// A completed INVALID build is definitive in both handlers; it must not enter the retry loop.
#[tokio::test(start_paused = true)]
async fn review_singleton_invalid_is_definitive_in_process_and_finalize() {
    use super::proposal::finalize_req;
    for cold in [false, true] {
        let fx = Fixture::genesis(1);
        let dir = tempfile::tempdir().unwrap();
        let mut app = mid_epoch(&fx, dir.path(), 5).await;
        let tx = plant_due_entry(&fx, app.l1(), 66, fx.inbox.clone());
        let env = hand_forced_envelope(
            &app,
            Some(fx.anchor_witness(app.l1(), 66)),
            fx.forced_witness(app.l1(), 66, 0, tx),
            protocol::shasta::encode_transactions(&[]),
        );
        app.engine().state().build_script.push_back(Err(EngineError::BuildNotStarted(
            crate::engine::PayloadVerdict::Invalid("bad parent".into()),
        )));
        let req = process_req(&app, next_height(&app), bft_time(&app), vec![env.encode()]);
        let request = if cold {
            Request::FinalizeBlock(finalize_req(&req))
        } else {
            Request::ProcessProposal(req)
        };
        let result = tokio::time::timeout(Duration::from_millis(50), app.handle(request))
            .await
            .expect("a completed INVALID must not retry");
        if cold {
            assert!(matches!(result, Err(AbciError::SafetyHalt(_))), "{result:?}");
            assert!(app.store.fatal_evidence().unwrap().is_some());
        } else {
            assert!(
                matches!(result, Ok(Response::ProcessProposal(response::ProcessProposal::Reject))),
                "{result:?}"
            );
            assert!(app.store.fatal_evidence().unwrap().is_none());
        }
        assert_eq!(app.state().unwrap().forced_cursor, 0);
        assert!(app.pending.is_none());
        assert_eq!(
            app.engine()
                .calls()
                .iter()
                .filter(|c| matches!(c, EngineCall::BuildBlock { .. }))
                .count(),
            1
        );
    }
}
