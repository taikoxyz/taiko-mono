//! Tests of a block's `missBitmap` against its LastCommit in every handler.
//!
//! Unless a test says otherwise, the next height is S + 6 and its parent is signed by the four
//! origin fallback keys; each test sets one key-to-seat word per parent signer.

use std::time::Duration;

use alloy_primitives::{Address, U256};
use etna_core::staking::{key_to_seat_slot, snapshot_slots};
use proptest::prelude::*;
use tendermint::{abci::types::CommitInfo, block::BlockIdFlag, vote::Power};

use super::{
    proposal::{
        bft_time, commit, finalize, finalize_req, hand_envelope, hand_envelope_with_bitmap, judge,
        mid_epoch, next_height, prepare, prepare_req, process, process_req, propose, step,
    },
    recovery_init::document,
    *,
};
use crate::{
    app::{LastCommitError, validate::Rejection},
    engine::EngineError,
    envelope::EtnaEnvelope,
    rules::{self, RuleViolation},
    test_utils::{
        commit_info, committed_block, extended_commit_info, init_chain_request,
        recovery_fallback_keys, recovery_fixture, test_key, test_options,
    },
    valstate::{ValEntry, comet_order},
};

/// A committed vote for the parent.
const C: BlockIdFlag = BlockIdFlag::Commit;
/// An absent vote.
const A: BlockIdFlag = BlockIdFlag::Absent;
/// A nil vote.
const N: BlockIdFlag = BlockIdFlag::Nil;

fn fixture() -> Fixture {
    Fixture::genesis(4)
}

/// The set that signs the parent of `app`'s next height, in CometBFT order.
fn parent_signers(app: &App<MockL1, MockEngine>) -> Vec<ValEntry> {
    app.state().expect("initialized").parent_signers.clone()
}

fn parent_members(app: &App<MockL1, MockEngine>) -> Vec<(crate::key::ConsensusKey, i64)> {
    parent_signers(app).iter().map(|entry| (entry.key, entry.power)).collect()
}

fn members(set: &[ValEntry]) -> Vec<(crate::key::ConsensusKey, i64)> {
    set.iter().map(|entry| (entry.key, entry.power)).collect()
}

/// The address of the `i`-th parent signer.
fn signer(app: &App<MockL1, MockEngine>, i: usize) -> Address {
    parent_signers(app)[i].key.address()
}

/// Sets `address`'s key-to-seat word in the post-state of block `hash` of `app`'s EL.
fn set_seat_word_at(
    app: &App<MockL1, MockEngine>,
    hash: alloy_primitives::B256,
    address: Address,
    word: U256,
) {
    app.engine().set_storage(hash, app.params.staking, key_to_seat_slot(address), word);
}

/// Sets `address`'s key-to-seat word in the post-state of `app`'s committed parent.
fn set_seat_word(app: &App<MockL1, MockEngine>, address: Address, word: U256) {
    set_seat_word_at(app, app.state().expect("initialized").parent.hash, address, word);
}

/// A node at S + 5 whose parent's post-state gives the i-th parent signer `words[i]`.
async fn node(fx: &Fixture, dir: &std::path::Path, words: &[U256]) -> App<MockL1, MockEngine> {
    let app = mid_epoch(fx, dir, 5).await;
    for (i, word) in words.iter().enumerate() {
        set_seat_word(&app, signer(&app, i), *word);
    }
    app
}

fn words(words: &[u64]) -> Vec<U256> {
    words.iter().copied().map(U256::from).collect()
}

/// The LastCommit of `app`'s next height in which the i-th parent signer has `flags[i]`.
fn last_commit(app: &App<MockL1, MockEngine>, flags: &[BlockIdFlag]) -> CommitInfo {
    commit_info(&parent_signers(app), flags)
}

async fn propose_with(app: &mut App<MockL1, MockEngine>, commit: &CommitInfo) -> EtnaEnvelope {
    let mut req = prepare_req(app, next_height(app), bft_time(app));
    req.local_last_commit = Some(extended_commit_info(commit));
    let txs = prepare(app, req).await;
    assert_eq!(txs.len(), 1, "one envelope; halt = {:?}", app.halt);
    EtnaEnvelope::decode(&txs[0]).expect("the envelope decodes")
}

fn process_with(
    app: &App<MockL1, MockEngine>,
    env: &EtnaEnvelope,
    commit: &CommitInfo,
) -> request::ProcessProposal {
    let mut req = process_req(app, next_height(app), bft_time(app), vec![env.encode()]);
    req.proposed_last_commit = Some(commit.clone());
    req
}

fn bitmap_of(env: &EtnaEnvelope) -> u128 {
    rules::decode_extra_data(&env.block.header.extra_data).expect("Etna extraData").miss_bitmap
}

/// The storage reads `app`'s EL answered, except the candidate snapshot reads.
fn storage_reads(
    app: &App<MockL1, MockEngine>,
) -> Vec<(alloy_primitives::B256, Vec<alloy_primitives::B256>)> {
    let snapshot = snapshot_slots();
    app.engine()
        .calls()
        .into_iter()
        .filter_map(|call| match call {
            EngineCall::StorageAt { hash, slots, .. }
                if !slots.iter().all(|slot| snapshot.contains(slot)) =>
            {
                Some((hash, slots))
            }
            _ => None,
        })
        .collect()
}

/// The `missBitmap` the proposer builds, after a validator accepts and a cold node finalizes it.
async fn built(fx: &Fixture, words: &[U256], flags: &[BlockIdFlag]) -> u128 {
    let dirs = [(); 3].map(|()| tempfile::tempdir().unwrap());
    let mut proposer = node(fx, dirs[0].path(), words).await;
    let commit = last_commit(&proposer, flags);
    let env = propose_with(&mut proposer, &commit).await;

    let mut validator = node(fx, dirs[1].path(), words).await;
    let req = process_with(&validator, &env, &commit);
    assert_eq!(
        process(&mut validator, req.clone()).await,
        response::ProcessProposal::Accept,
        "halt = {:?}",
        validator.halt
    );

    let mut cold = node(fx, dirs[2].path(), words).await;
    finalize(&mut cold, finalize_req(&req)).await.expect("the cold node finalizes the block");
    bitmap_of(&env)
}

/// Checks that a block carrying `bitmap` instead of `expected` is rejected live and halts cold.
async fn refused(
    fx: &Fixture,
    words: &[U256],
    flags: &[BlockIdFlag],
    bitmap: u128,
    expected: u128,
) {
    let violation = RuleViolation::MissBitmap { expected, got: bitmap };
    let dirs = [(); 2].map(|()| tempfile::tempdir().unwrap());
    let mut validator = node(fx, dirs[0].path(), words).await;
    let env = hand_envelope_with_bitmap(&validator, bitmap);
    let state = validator.state().unwrap();
    assert_eq!(
        crate::app::validate_block(
            &state.chain_context(),
            &validator.params,
            &env,
            next_height(&validator),
            bft_time(&validator),
            super::proposal::proposer(),
            expected,
        )
        .unwrap_err(),
        Rejection::Rule(violation.clone())
    );
    let commit = last_commit(&validator, flags);
    let req = process_with(&validator, &env, &commit);
    assert_eq!(process(&mut validator, req.clone()).await, response::ProcessProposal::Reject);
    assert_eq!(validator.halt.as_deref(), Some("miss_bitmap"));

    let mut cold = node(fx, dirs[1].path(), words).await;
    let err = finalize(&mut cold, finalize_req(&req)).await.expect_err("a safety halt");
    assert!(
        matches!(&err, AbciError::SafetyHalt(m) if m.contains(&violation.to_string())),
        "{err:?}"
    );
}

#[tokio::test]
async fn absent_and_nil_both_set_the_seat_bit() {
    let fx = fixture();
    for flag in [A, N] {
        assert_eq!(built(&fx, &words(&[0, 0x0301, 0, 0]), &[C, flag, C, C]).await, 8, "{flag:?}");
    }
    assert_eq!(built(&fx, &words(&[0x0001, 0, 0x0301, 0]), &[A, C, N, C]).await, 9);
    assert_eq!(built(&fx, &words(&[0x0001, 0x0101, 0x0201, 0x0301]), &[C; 4]).await, 0);
}

#[tokio::test]
async fn missing_fallback_key_without_a_bond_sets_nothing() {
    let fx = fixture();
    assert_eq!(built(&fx, &words(&[0, 0, 0, 0]), &[A, C, C, C]).await, 0);
}

#[tokio::test]
async fn missing_fallback_key_with_a_seated_bond_sets_its_bit() {
    let fx = fixture();
    assert_eq!(built(&fx, &words(&[0x0701, 0, 0, 0]), &[A, C, C, C]).await, 1 << 7);
}

/// Only the parent's post-state counts: not the grandparent's word, the snapshot records, or a
/// non-signer that took the seat.
#[tokio::test]
async fn seat_vacated_in_the_parent_sets_nothing() {
    let fx = fixture();
    let newcomer = test_key(9).address();
    let dirs = [(); 3].map(|()| tempfile::tempdir().unwrap());
    let setup = |app: &App<MockL1, MockEngine>| {
        let state = app.state().unwrap();
        let grandparent = committed_block(state.last_height - 1).hash_slow();
        set_seat_word_at(app, grandparent, signer(app, 0), U256::from(0x0401));
        set_seat_word(app, newcomer, U256::from(0x0401));
        for slot in snapshot_slots() {
            app.engine().set_storage(state.parent.hash, app.params.staking, slot, U256::MAX);
        }
    };
    let mut proposer = node(&fx, dirs[0].path(), &[]).await;
    setup(&proposer);
    let commit = last_commit(&proposer, &[A, C, C, C]);
    let env = propose_with(&mut proposer, &commit).await;
    assert_eq!(bitmap_of(&env), 0);
    let parent = proposer.state().unwrap().parent.hash;
    assert_eq!(storage_reads(&proposer), [(parent, vec![key_to_seat_slot(signer(&proposer, 0))])]);

    let mut validator = node(&fx, dirs[1].path(), &[]).await;
    setup(&validator);
    let req = process_with(&validator, &env, &commit);
    assert_eq!(process(&mut validator, req.clone()).await, response::ProcessProposal::Accept);
    let mut cold = node(&fx, dirs[2].path(), &[]).await;
    setup(&cold);
    finalize(&mut cold, finalize_req(&req)).await.expect("the cold node finalizes the block");

    refused(&fx, &[], &[A, C, C, C], 1 << 4, 0).await;
}

/// The third word masked to its low 16 bits would set bit 3; that block is refused.
#[tokio::test]
async fn malformed_seat_words_set_nothing() {
    let fx = fixture();
    let malformed = words(&[0x0302, 0x8001, 0x10301, 0x0500]);
    assert_eq!(built(&fx, &malformed, &[A, A, A, A]).await, 0);
    let full_width = [U256::MAX, U256::MAX - U256::from(0xfeff), U256::ZERO, U256::ZERO];
    assert_eq!(built(&fx, &full_width, &[A, N, C, C]).await, 0);
    refused(&fx, &malformed, &[C, C, A, C], 1 << 3, 0).await;
}

#[tokio::test]
async fn bit_for_an_empty_seat_is_rejected() {
    let fx = fixture();
    let none = words(&[0, 0, 0, 0]);
    assert_eq!(built(&fx, &none, &[C; 4]).await, 0);
    refused(&fx, &none, &[C; 4], 4, 0).await;
}

#[tokio::test]
async fn cleared_bit_for_a_missing_seat_is_rejected() {
    let fx = fixture();
    let seat_3 = words(&[0, 0x0301, 0, 0]);
    assert_eq!(built(&fx, &seat_3, &[C, A, C, C]).await, 8);
    refused(&fx, &seat_3, &[C, A, C, C], 0, 8).await;
}

/// Seat 100 is above a 64-seat cap; seat 127 is the highest.
#[tokio::test]
async fn seat_at_or_above_n_max_sets_its_bit() {
    let fx = fixture();
    assert_eq!(built(&fx, &words(&[0x6401, 0, 0, 0]), &[A, C, C, C]).await, 1 << 100);
    assert_eq!(built(&fx, &words(&[0, 0, 0, 0x7f01]), &[C, C, C, N]).await, 1 << 127);
}

/// A nonempty LastCommit on the first block contradicts the replica.
#[tokio::test]
async fn first_block_after_init_chain_has_an_empty_commit_and_bitmap_zero() {
    let fx = fixture();
    let dirs = [(); 4].map(|()| tempfile::tempdir().unwrap());
    let mut proposer = initialized(&fx, dirs[0].path()).await;
    assert!(parent_signers(&proposer).is_empty());
    let env = propose(&mut proposer).await;
    assert_eq!(bitmap_of(&env), 0);

    let mut validator = initialized(&fx, dirs[1].path()).await;
    let (resp, req) = judge(&mut validator, &env).await;
    assert_eq!(resp, response::ProcessProposal::Accept, "halt = {:?}", validator.halt);
    assert!(req.proposed_last_commit.as_ref().unwrap().votes.is_empty());

    let mut cold = initialized(&fx, dirs[2].path()).await;
    finalize(&mut cold, finalize_req(&req)).await.expect("the cold node finalizes the block");
    commit(&mut cold).await.expect("commits");
    for app in [&proposer, &validator, &cold] {
        assert!(storage_reads(app).is_empty(), "nobody is missing");
    }
    let origin_set = comet_order(&fx.fallback_keys.validator_set()).unwrap();
    assert_eq!(parent_members(&cold), members(&origin_set));

    let mut other = initialized(&fx, dirs[3].path()).await;
    let mut req = prepare_req(&other, next_height(&other), bft_time(&other));
    req.local_last_commit = Some(extended_commit_info(&commit_info(&origin_set, &[C; 4])));
    let err = other.handle(Request::PrepareProposal(req)).await.expect_err("a safety halt");
    let expected = Rejection::LastCommit(LastCommitError::Length { expected: 0, got: 4 });
    assert!(matches!(&err, AbciError::SafetyHalt(m) if *m == expected.to_string()), "{err:?}");
}

#[tokio::test]
async fn recovery_generation_first_block_has_an_empty_commit_and_bitmap_zero() {
    use super::proposal::decide;
    let recovered = |dir: &std::path::Path| {
        let (fx, l1, engine, w) = recovery_fixture(1, 6, 1);
        let app = app_with(l1, engine, fx.params.clone(), dir, test_options());
        (fx, w, app)
    };
    let dirs = [(); 2].map(|()| tempfile::tempdir().unwrap());
    let mut nodes = Vec::new();
    for dir in &dirs {
        let (fx, w, mut app) = recovered(dir.path());
        init_chain(&mut app, init_chain_request(&document(&fx, &w))).await.unwrap();
        assert!(parent_signers(&app).is_empty());
        let mut inbox = fx.inbox_at_checkpoint(6, w.el_header.hash_slow());
        inbox.recovery_generation = 1;
        inbox.forced_inclusion_head = 3;
        inbox.forced_inclusion_tail = 3;
        fx.advance_l1(app.l1(), 111, &inbox);
        nodes.push(app);
    }
    let [mut proposer, mut cold] = <[_; 2]>::try_from(nodes).ok().unwrap();
    let env = propose(&mut proposer).await;
    assert_eq!(env.block.header.number, 7, "c + 1");
    assert_eq!(bitmap_of(&env), 0);
    let (resp, req) = judge(&mut proposer, &env).await;
    assert_eq!(resp, response::ProcessProposal::Accept, "halt = {:?}", proposer.halt);
    assert!(req.proposed_last_commit.as_ref().unwrap().votes.is_empty());
    finalize(&mut cold, finalize_req(&req)).await.expect("the cold node finalizes the block");
    decide(&mut proposer, &req).await;
    let origin_set = comet_order(&recovery_fallback_keys().validator_set()).unwrap();
    assert_eq!(parent_members(&proposer), members(&origin_set));
}

/// RECOV-8-20a (8.md 20a.b): B's LastCommit lists the candidate that signed B − 1; B + 1's
/// lists the fallback keys, so its bitmap is 0.
#[tokio::test]
async fn first_fallback_block_counts_its_candidate_signed_parent() {
    use super::signers::{self, MIN_STAKE, snapshot};
    let fx = fixture();
    let dir = tempfile::tempdir().unwrap();
    let mut app = signers::node(&fx, dir.path(), U256::from(MIN_STAKE)).await;
    let bonds = [(test_key(11), 2), (test_key(12), 3), (test_key(13), 4)];
    let seat_word = |seat: u64| U256::from((seat << 8) | 1);
    let sorted = |mut set: Vec<(crate::key::ConsensusKey, i64)>| {
        set.sort();
        set
    };
    let fallback = sorted(fx.fallback_keys.keys().iter().map(|&key| (key, 1)).collect());
    let h = next_height(&app);
    // The candidate signs h + 2 = B − 1; h + 1's low total hands B to the fallback keys.
    signers::step(&mut app, Some(snapshot(h, MIN_STAKE, &bonds))).await;
    signers::step(&mut app, Some(snapshot(h + 1, MIN_STAKE - 1, &bonds))).await;
    signers::step(&mut app, None).await;
    assert_eq!(next_height(&app), h + 3, "B");
    let candidate = sorted(bonds.iter().map(|&(key, power)| (key, power as i64)).collect());
    assert_eq!(sorted(parent_members(&app)), candidate, "the candidate signed B − 1");
    let signing_b = members(&app.state().unwrap().val_state.current.entries);
    assert_eq!(sorted(signing_b), fallback, "the fallback keys sign B");

    for (seat, (key, _)) in (0..).zip(&bonds) {
        set_seat_word(&app, key.address(), seat_word(seat));
    }
    set_seat_word(&app, test_key(9).address(), seat_word(5));
    let flags: Vec<_> =
        parent_signers(&app).iter().map(|e| if e.key == test_key(12) { A } else { C }).collect();
    let lacking = last_commit(&app, &flags);
    let env = propose_with(&mut app, &lacking).await;
    assert_eq!(bitmap_of(&env), 1 << 1, "the bond in seat 1 missed B − 1");
    let req = process_with(&app, &env, &lacking);
    assert_eq!(process(&mut app, req.clone()).await, response::ProcessProposal::Accept);
    finalize(&mut app, finalize_req(&req)).await.expect("finalizes B");
    commit(&mut app).await.expect("commits B");

    for (seat, (key, _)) in (0..).zip(&bonds) {
        set_seat_word(&app, key.address(), seat_word(seat));
    }
    assert_eq!(sorted(parent_members(&app)), fallback, "the fallback keys signed B");
    let mut flags = vec![C; fallback.len()];
    flags[fallback.len() - 1] = A;
    let lacking = last_commit(&app, &flags);
    let env = propose_with(&mut app, &lacking).await;
    assert_eq!(bitmap_of(&env), 0);
    let req = process_with(&app, &env, &lacking);
    assert_eq!(process(&mut app, req).await, response::ProcessProposal::Accept);
}

/// The halt comes before any entry is paired with a validator.
#[tokio::test]
async fn vote_info_that_disagrees_with_the_replica_halts() {
    let fx = fixture();
    let dir = tempfile::tempdir().unwrap();
    let reference = node(&fx, dir.path(), &[]).await;
    let full = last_commit(&reference, &[C, A, C, C]);
    let edit = |f: fn(&mut CommitInfo)| {
        let mut commit = full.clone();
        f(&mut commit);
        commit
    };
    let cases = [
        (
            edit(|c| c.votes[1].validator.address = test_key(9).address().into_array()),
            LastCommitError::Validator { index: 1 },
        ),
        (
            edit(|c| c.votes[1].validator.power = Power::from(2u32)),
            LastCommitError::Power { index: 1 },
        ),
        (edit(|c| c.votes.swap(0, 1)), LastCommitError::Validator { index: 0 }),
        (edit(|c| c.votes.truncate(3)), LastCommitError::Length { expected: 4, got: 3 }),
        (
            edit(|c| {
                let extra = c.votes[0].clone();
                c.votes.push(extra);
            }),
            LastCommitError::Length { expected: 4, got: 5 },
        ),
    ];
    let env = hand_envelope(&reference, None);
    for (commit, error) in cases {
        let halt = Rejection::LastCommit(error).to_string();
        let is_halt =
            |err: &AbciError| matches!(err, AbciError::SafetyHalt(m) if m.contains(&halt));

        let dir = tempfile::tempdir().unwrap();
        let mut app = node(&fx, dir.path(), &[]).await;
        let mut req = prepare_req(&app, next_height(&app), bft_time(&app));
        req.local_last_commit = Some(extended_commit_info(&commit));
        let err = app.handle(Request::PrepareProposal(req)).await.expect_err("halts");
        assert!(is_halt(&err), "{error:?}: {err:?}");

        let dir = tempfile::tempdir().unwrap();
        let mut app = node(&fx, dir.path(), &[]).await;
        let req = process_with(&app, &env, &commit);
        let err = app.handle(Request::ProcessProposal(req.clone())).await.expect_err("halts");
        assert!(is_halt(&err), "{error:?}: {err:?}");

        let dir = tempfile::tempdir().unwrap();
        let mut app = node(&fx, dir.path(), &[]).await;
        let err = finalize(&mut app, finalize_req(&req)).await.expect_err("halts");
        assert!(is_halt(&err), "{error:?}: {err:?}");
        assert!(storage_reads(&app).is_empty(), "{error:?}: nothing is paired or read");
    }
}

/// A word read once at the parent's hash is reused across LastCommits.
#[tokio::test]
async fn prepare_uses_local_last_commit() {
    let fx = fixture();
    let dir = tempfile::tempdir().unwrap();
    let mut app = node(&fx, dir.path(), &words(&[0, 0x0301, 0x0501, 0])).await;
    let parent = app.state().unwrap().parent.hash;
    let missing_1 = last_commit(&app, &[C, A, C, C]);
    assert_eq!(bitmap_of(&propose_with(&mut app, &missing_1).await), 1 << 3);
    let everyone = last_commit(&app, &[C; 4]);
    assert_eq!(bitmap_of(&propose_with(&mut app, &everyone).await), 0);
    let missing_both = last_commit(&app, &[C, A, N, C]);
    assert_eq!(bitmap_of(&propose_with(&mut app, &missing_both).await), (1 << 3) | (1 << 5));
    assert_eq!(bitmap_of(&propose_with(&mut app, &missing_1).await), 1 << 3);
    assert_eq!(
        storage_reads(&app),
        [
            (parent, vec![key_to_seat_slot(signer(&app, 1))]),
            (parent, vec![key_to_seat_slot(signer(&app, 2))]),
        ],
        "each word is read once"
    );
}

#[tokio::test]
async fn cold_finalize_matches_the_live_verdict() {
    let fx = fixture();
    let seat_3 = words(&[0, 0x0301, 0, 0]);
    let dirs = [(); 3].map(|()| tempfile::tempdir().unwrap());
    let mut proposer = node(&fx, dirs[0].path(), &seat_3).await;
    let commit_flags = last_commit(&proposer, &[C, A, C, C]);
    let env = propose_with(&mut proposer, &commit_flags).await;
    assert_eq!(bitmap_of(&env), 8);

    let mut live = node(&fx, dirs[1].path(), &seat_3).await;
    let req = process_with(&live, &env, &commit_flags);
    assert_eq!(process(&mut live, req.clone()).await, response::ProcessProposal::Accept);
    let mut cold = node(&fx, dirs[2].path(), &seat_3).await;
    let reads_before = storage_reads(&live).len();
    let live_resp = finalize(&mut live, finalize_req(&req)).await.unwrap();
    assert_eq!(storage_reads(&live).len(), reads_before, "the verdict stands");
    let cold_resp = finalize(&mut cold, finalize_req(&req)).await.unwrap();
    assert_eq!(cold_resp, live_resp);
    assert_eq!(cold.pending, live.pending);
    commit(&mut live).await.unwrap();
    commit(&mut cold).await.unwrap();
    assert_eq!(cold.state(), live.state());
}

/// A replay after a crash before `Commit` ignores the block's own post-state.
#[tokio::test]
async fn seat_words_are_read_at_the_parent_hash_after_the_el_moved_past_it() {
    let fx = fixture();
    let dir = tempfile::tempdir().unwrap();
    let mut app = initialized(&fx, dir.path()).await;
    step(&mut app).await; // S + 1
    let committed = app.state().unwrap().clone();
    let missing = signer(&app, 2);
    set_seat_word(&app, missing, U256::from(0x0301));
    let flags = last_commit(&app, &[C, C, A, C]);
    let env = propose_with(&mut app, &flags).await;
    assert_eq!(bitmap_of(&env), 8);
    let req = finalize_req(&process_with(&app, &env, &flags));
    let first = finalize(&mut app, req.clone()).await.expect("finalizes");
    let hash = env.block.header.hash_slow();
    assert_eq!(
        app.engine().state().chain.get(&(committed.last_height + 1)).map(|h| h.hash_slow()),
        Some(hash),
        "the EL moved on"
    );
    set_seat_word_at(&app, hash, missing, U256::from(0x0501));

    // Crash before Commit: the EL keeps the block, the store the previous height.
    let engine = app.engine().reopen();
    drop(app);
    let mut app = app_with(fx.l1(), engine, fx.params.clone(), dir.path(), test_options());
    assert_eq!(app.state(), Some(&committed));
    info(&mut app).await.expect("Info reconciles with an EL ahead");
    let replayed = finalize(&mut app, req).await.expect("the replay finalizes");
    assert_eq!(replayed, first);
    assert_eq!(
        storage_reads(&app),
        [(committed.parent.hash, vec![key_to_seat_slot(missing)])],
        "read at the parent's hash, never at the block's"
    );
}

/// Transport errors and timeouts make process and finalize wait and prepare propose nothing.
#[tokio::test(start_paused = true)]
async fn unavailable_el_waits_in_process_and_placeholders_prepare() {
    let fx = fixture();
    let seat_3 = words(&[0, 0x0301, 0, 0]);
    let down = || EngineError::Transport("eth_getStorageAt answered JSON-RPC error -32000".into());
    let dirs = [(); 3].map(|()| tempfile::tempdir().unwrap());

    let mut proposer = node(&fx, dirs[0].path(), &seat_3).await;
    let flags = last_commit(&proposer, &[C, A, C, C]);
    proposer.engine().state().storage_script.push_back(Err(down()));
    let mut req = prepare_req(&proposer, next_height(&proposer), bft_time(&proposer));
    req.local_last_commit = Some(extended_commit_info(&flags));
    assert!(prepare(&mut proposer, req).await.is_empty(), "a placeholder proposal");
    assert_eq!(proposer.halt.as_deref(), Some("el_state_unavailable"));
    let env = propose_with(&mut proposer, &flags).await;
    assert_eq!(bitmap_of(&env), 8);

    let mut validator = node(&fx, dirs[1].path(), &seat_3).await;
    {
        let mut engine = validator.engine().state();
        engine.delay_script.push_back(validator.opts.engine_timeout + Duration::from_secs(1));
        engine.storage_script.extend([Err(down()), Err(down())]);
    }
    let req = process_with(&validator, &env, &flags);
    let logs = crate::test_utils::LogCapture::start();
    assert_eq!(process(&mut validator, req.clone()).await, response::ProcessProposal::Accept);
    // The mock records a read once its delay ends, so the timed-out one is not listed.
    assert_eq!(storage_reads(&validator).len(), 3, "down twice, then answered");
    let warned = logs.at("WARN");
    assert!(warned.iter().any(|line| line.contains("-32000")), "the cause is logged: {warned:?}");

    let mut cold = node(&fx, dirs[2].path(), &seat_3).await;
    cold.engine().state().storage_script.extend([Err(down()), Err(down())]);
    finalize(&mut cold, finalize_req(&req)).await.expect("the cold node finalizes the block");
    assert_eq!(storage_reads(&cold).len(), 3, "down twice, then answered");
}

/// A wrong word count or malformed reply halts every handler; it is never read as zero.
#[tokio::test]
async fn malformed_el_reply_halts() {
    let fx = fixture();
    let seat_3 = words(&[0, 0x0301, 0, 0]);
    let dir = tempfile::tempdir().unwrap();
    let reference = node(&fx, dir.path(), &seat_3).await;
    let flags = last_commit(&reference, &[C, A, C, C]);
    let env = hand_envelope_with_bitmap(&reference, 8);
    for reply in [Ok(vec![]), Ok(vec![U256::ZERO; 2]), Err(EngineError::BadReply("null".into()))] {
        let case = format!("{reply:?}");
        let halts = |err: &AbciError| matches!(err, AbciError::SafetyHalt(_));

        let dir = tempfile::tempdir().unwrap();
        let mut app = node(&fx, dir.path(), &seat_3).await;
        app.engine().state().storage_script.push_back(reply.clone());
        let mut req = prepare_req(&app, next_height(&app), bft_time(&app));
        req.local_last_commit = Some(extended_commit_info(&flags));
        let err = app.handle(Request::PrepareProposal(req)).await.expect_err("halts");
        assert!(halts(&err), "{case}: {err:?}");

        let dir = tempfile::tempdir().unwrap();
        let mut app = node(&fx, dir.path(), &seat_3).await;
        app.engine().state().storage_script.push_back(reply.clone());
        let req = process_with(&app, &env, &flags);
        let err = app.handle(Request::ProcessProposal(req.clone())).await.expect_err("halts");
        assert!(halts(&err), "{case}: {err:?}");

        let dir = tempfile::tempdir().unwrap();
        let mut app = node(&fx, dir.path(), &seat_3).await;
        app.engine().state().storage_script.push_back(reply);
        let err = finalize(&mut app, finalize_req(&req)).await.expect_err("halts");
        assert!(halts(&err), "{case}: {err:?}");
    }
}

/// A key-to-seat word: well formed, zero, any low 16 bits, one stray high bit, or any word.
fn seat_word() -> impl Strategy<Value = U256> {
    prop_oneof![
        3 => (0u64..128).prop_map(|seat| U256::from((seat << 8) | 1)),
        1 => Just(U256::ZERO),
        2 => (0u64..=0xffff).prop_map(U256::from),
        1 => ((0u64..128), 16usize..256)
            .prop_map(|(seat, bit)| U256::from((seat << 8) | 1) | (U256::from(1) << bit)),
        1 => any::<[u8; 32]>().prop_map(U256::from_be_bytes),
    ]
}

fn flag() -> impl Strategy<Value = BlockIdFlag> {
    prop_oneof![Just(C), Just(A), Just(N)]
}

/// The bitmap the rule gives, written independently from its text.
fn reference_bitmap(flags: &[BlockIdFlag], words: &[U256]) -> u128 {
    let mut bitmap = 0;
    for (flag, &word) in flags.iter().zip(words) {
        let holds_seat = word & U256::from(0xff);
        let seat: U256 = (word >> 8) & U256::from(0xff);
        if *flag != C &&
            holds_seat == U256::from(1) &&
            seat < U256::from(128) &&
            word >> 16 == U256::ZERO
        {
            bitmap |= 1u128 << seat.to::<u32>();
        }
    }
    bitmap
}

proptest! {
    #![proptest_config(ProptestConfig { cases: 32, ..ProptestConfig::default() })]

    #[test]
    fn bitmap_matches_a_reference_model(
        flags in prop::collection::vec(flag(), 4),
        words in prop::collection::vec(seat_word(), 4),
    ) {
        let runtime = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .expect("a current-thread runtime");
        let (built, accepted) = runtime.block_on(async {
            let fx = fixture();
            let dir = tempfile::tempdir().unwrap();
            let mut app = node(&fx, dir.path(), &words).await;
            let commit = last_commit(&app, &flags);
            let env = propose_with(&mut app, &commit).await;
            let req = process_with(&app, &env, &commit);
            (bitmap_of(&env), process(&mut app, req).await)
        });
        prop_assert_eq!(built, reference_bitmap(&flags, &words));
        prop_assert_eq!(accepted, response::ProcessProposal::Accept);
    }
}

/// Finalizes L1 block 66 with `inbox` and rules `schedule`; returns its anchor witness.
fn install_schedule_at_66(
    fx: &Fixture,
    app: &App<MockL1, MockEngine>,
    inbox: &crate::test_utils::InboxStorage,
    schedule: U256,
) -> crate::AnchorWitness {
    use crate::test_utils::{
        TestState, anchor_witness_in, filler_accounts, inbox_account, l1_header,
    };
    let mut accounts = filler_accounts();
    let mut account = inbox_account(fx.params.inbox, inbox);
    account.4.push((crate::l1::layout::inbox::slot(293), schedule));
    accounts.push(account);
    let state = TestState::new(accounts);
    let header = l1_header(66, Fixture::l1_timestamp(66));
    app.l1().insert_block(header.clone(), state.clone());
    app.l1().set_finalized(66);
    anchor_witness_in(&state, fx.params.inbox, header)
}

/// The number of key-to-seat reads `app`'s EL was asked for.
fn seat_reads(app: &App<MockL1, MockEngine>) -> usize {
    let snapshot = snapshot_slots();
    app.engine()
        .calls()
        .into_iter()
        .filter(|call| {
            matches!(call, EngineCall::StorageAt { slots, .. }
                if !slots.iter().all(|slot| snapshot.contains(slot)))
        })
        .count()
}

/// Under an unknown ruleset no seat word is read, so EL failures on that read have no effect;
/// under ruleset 0 they still wait or halt.
#[tokio::test]
async fn the_ruleset_is_selected_before_the_seat_word_read() {
    let fx = fixture();
    let seat_3 = words(&[0, 0x0301, 0, 0]);
    let down = || EngineError::Transport("eth_getStorageAt answered JSON-RPC error -32000".into());
    for unsupported in [true, false] {
        let schedule = if unsupported { U256::from(1) << 48 } else { U256::ZERO };

        let dir = tempfile::tempdir().unwrap();
        let mut app = node(&fx, dir.path(), &seat_3).await;
        let flags = last_commit(&app, &[C, A, C, C]);
        let witness = install_schedule_at_66(&fx, &app, &fx.inbox, schedule);
        let env = super::proposal::hand_built(&app, Some(witness), None, 8);
        app.engine().state().storage_script.extend((0..64).map(|_| Err(down())));
        let req = process_with(&app, &env, &flags);
        let verdict =
            tokio::time::timeout(Duration::from_millis(300), process(&mut app, req.clone())).await;
        if unsupported {
            assert_eq!(verdict.ok(), Some(response::ProcessProposal::Reject));
            assert_eq!(app.halt.as_deref(), Some("unsupported_ruleset"));
            assert_eq!(seat_reads(&app), 0, "no seat word is read");
        } else {
            assert!(verdict.is_err(), "ruleset 0 waits on the EL: {verdict:?}");
            assert!(seat_reads(&app) > 0);
        }

        let dir = tempfile::tempdir().unwrap();
        let mut cold = node(&fx, dir.path(), &seat_3).await;
        install_schedule_at_66(&fx, &cold, &fx.inbox, schedule);
        cold.engine().state().storage_script.push_back(Err(EngineError::BadReply("null".into())));
        let decided = tokio::time::timeout(
            Duration::from_millis(50),
            finalize(&mut cold, finalize_req(&req)),
        )
        .await;
        if unsupported {
            assert!(decided.is_err(), "FinalizeBlock waits for ruleset support: {decided:?}");
            assert_eq!(seat_reads(&cold), 0, "no seat word is read");
            assert!(cold.pending.is_none());
            assert!(!dir.path().join("fatal-evidence.txt").exists());
        } else {
            assert!(
                matches!(&decided, Ok(Err(AbciError::SafetyHalt(m))) if m.contains("key-to-seat")),
                "ruleset 0 halts on a malformed seat word reply: {decided:?}"
            );
        }
    }
}

/// Under an unknown ruleset a malformed checkpoint ancestry answer is never read; under ruleset
/// 0 it halts.
#[tokio::test]
async fn prepare_selects_the_ruleset_before_any_el_read() {
    let fx = fixture();
    let seat_3 = words(&[0, 0x0301, 0, 0]);
    for unsupported in [true, false] {
        let schedule = if unsupported { U256::from(1) << 48 } else { U256::ZERO };
        let dir = tempfile::tempdir().unwrap();
        let mut app = node(&fx, dir.path(), &seat_3).await;
        let flags = last_commit(&app, &[C, A, C, C]);
        // The moved anchor proves a checkpoint at 3; the EL answers it with another number.
        install_schedule_at_66(&fx, &app, &fx.inbox_with(3), schedule);
        let wrong = committed_block(4);
        app.engine().state().chain.insert(3, wrong);
        let mut req = prepare_req(&app, next_height(&app), bft_time(&app));
        req.local_last_commit = Some(extended_commit_info(&flags));
        let result = app.handle(Request::PrepareProposal(req)).await;
        if unsupported {
            assert!(
                matches!(&result, Ok(Response::PrepareProposal(r)) if r.txs.is_empty()),
                "{result:?}"
            );
            assert_eq!(app.halt.as_deref(), Some("unsupported_ruleset"));
            assert!(
                !app.engine().calls().contains(&EngineCall::HeaderByNumber(3)),
                "no checkpoint ancestry read"
            );
            assert_eq!(seat_reads(&app), 0, "no seat word is read");
        } else {
            assert!(matches!(result, Err(AbciError::SafetyHalt(_))), "{result:?}");
        }
    }
}

/// Under an unknown ruleset the EL is not asked for the parent; under ruleset 0 a bad parent
/// answer halts.
#[tokio::test]
async fn prepare_selects_the_ruleset_before_the_parent_read() {
    let fx = fixture();
    let seat_3 = words(&[0, 0x0301, 0, 0]);
    for unsupported in [true, false] {
        let schedule = if unsupported { U256::from(1) << 48 } else { U256::ZERO };
        for contradicting in [false, true] {
            let case = format!("unsupported {unsupported}, contradicting {contradicting}");
            let dir = tempfile::tempdir().unwrap();
            let mut app = node(&fx, dir.path(), &seat_3).await;
            let flags = last_commit(&app, &[C, A, C, C]);
            install_schedule_at_66(&fx, &app, &fx.inbox, schedule);
            let last = app.state().unwrap().last_height;
            {
                let mut engine = app.engine().state();
                let answer = if contradicting {
                    let mut other = engine.chain[&last].clone();
                    other.gas_used += 1;
                    Ok(Some(other))
                } else {
                    Err(EngineError::BadReply("null".into()))
                };
                engine.header_script.push_back(answer);
                engine.calls.clear();
            }
            let mut req = prepare_req(&app, next_height(&app), bft_time(&app));
            req.local_last_commit = Some(extended_commit_info(&flags));
            let result = app.handle(Request::PrepareProposal(req)).await;
            if unsupported {
                assert!(
                    matches!(&result, Ok(Response::PrepareProposal(r)) if r.txs.is_empty()),
                    "{case}: {result:?}"
                );
                assert_eq!(app.halt.as_deref(), Some("unsupported_ruleset"), "{case}");
                assert_eq!(app.engine().calls(), vec![], "{case}: the EL is asked nothing");
                assert!(!dir.path().join("fatal-evidence.txt").exists(), "{case}");
            } else {
                assert!(matches!(result, Err(AbciError::SafetyHalt(_))), "{case}: {result:?}");
                assert_eq!(app.engine().calls(), vec![EngineCall::HeaderByNumber(last)], "{case}");
            }
        }
    }
}
