//! Observe the same new fallback hash on proposal and cold decision paths.
use std::{pin::pin, time::Duration};

use super::*;
use crate::{
    app::validate::Rejection,
    committee::SignerSource,
    envelope::EtnaEnvelope,
    fallback::{FALLBACK_KEYS_UPDATED, FallbackKeys, getFallbackKeysCall},
    key::ConsensusKey,
    store::{AppState, FallbackReason},
    test_utils::{commit_info, extended_commit_info, fallback_list, serve_fallback_keys, test_key},
};
use alloy_sol_types::SolCall;
use tendermint::block::BlockIdFlag;
use tokio::time::timeout;

const WINDOW: Duration = Duration::from_secs(30);

// The sets signing 44 and 45 have the same members. Rotate at 46 so
// removing the signers of 45 instead would produce a different update.
pub(super) fn first_candidate() -> Vec<(ConsensusKey, u64)> {
    let mut members = vec![(test_key(11), 5), (test_key(12), 7)];
    members.sort();
    members
}

pub(super) fn candidate_46() -> Vec<(ConsensusKey, u64)> {
    let mut members = vec![(test_key(13), 4), (test_key(14), 6), (test_key(15), 8)];
    members.sort();
    members
}

fn signer_tag(state: &AppState) -> u64 {
    match state.signers.after.source {
        SignerSource::Fallback => 1,
        SignerSource::Candidate if state.next_validators == candidate_46() => 3,
        SignerSource::Candidate => {
            assert_eq!(state.next_validators, first_candidate());
            2
        }
    }
}

pub(super) fn list_calls(l1: &MockL1) -> Vec<L1Call> {
    l1.calls()
        .into_iter()
        .filter(|call| match call {
            L1Call::CallAt { input, .. } => input.starts_with(&getFallbackKeysCall::SELECTOR),
            L1Call::InboxLogs { topic0, .. } => *topic0 == FALLBACK_KEYS_UPDATED,
            _ => false,
        })
        .collect()
}

pub(super) fn list_reads(l1: &MockL1) -> usize {
    list_calls(l1).len()
}

pub(super) fn withdraw(app: &Node, keys: &FallbackKeys) {
    let input = getFallbackKeysCall {}.abi_encode().into();
    let answer = app.l1().state().call_answers.remove(&(app.params.inbox, input)).unwrap();
    assert_eq!(answer.as_ref(), keys.abi_encode());
}

pub(super) async fn replay(
    app: &mut Node,
    fx: &Fixture,
    mode: u64,
    steps: &[u64],
) -> Vec<[u64; 8]> {
    let cold = matches!(mode, 15 | 17..=24);
    let candidate = matches!(mode, 16..=24);
    let keys = fallback_list(&[5, 6, 7]);
    let members = first_candidate();
    let facts = InboxStorage {
        fallback_keys_hash: keys.hash(),
        min_total_stake: if candidate { U256::from(signers::MIN_STAKE) } else { U256::MAX },
        ..landed(app, fx, 1)
    };
    let (l1, engine, store) = (app.l1.clone(), app.engine.clone(), app.store.clone());
    let parent = store.load().unwrap().unwrap();
    assert!(!parent.fallback_keys.contains_key(&keys.hash()));
    let anchor = fx.plant_l1_block(&l1, 66, &facts);
    let x = hand_envelope(app, Some(fx.anchor_witness(&l1, 66)));
    let hash = x.block.header.hash_slow();
    let height = next_height(app);
    if candidate {
        engine.set_staking_words(
            hash,
            fx.params.staking,
            &signers::snapshot(height, signers::MIN_STAKE, &members),
        );
    }
    let sample = |step, status, pending, source, held: bool| {
        let disk = store.load().unwrap().unwrap();
        let el = engine.state();
        let (number, head) = el.chain.last_key_value().unwrap();
        let expected = if *number == height { hash } else { disk.parent.hash };
        assert_eq!(head.hash_slow(), expected);
        assert!(store.fatal_evidence().unwrap().is_none());
        [step, status, disk.last_height + 39, *number + 39, pending, source, u64::from(held), 0]
    };
    let check_reads = || {
        let calls = l1.calls();
        assert!(calls.iter().any(|call| matches!(call, L1Call::CallAt { hash, address, .. }
            if *hash == anchor.hash() && *address == fx.params.inbox)));
        assert!(calls.iter().any(|call| matches!(call, L1Call::InboxLogs { topic1, .. }
            if *topic1 == keys.hash())));
        assert_eq!(store.load().unwrap().unwrap(), parent);
    };
    let mut rows = Vec::new();
    if !cold {
        l1.set_finalized(66);
        // Probe the builder separately. X below comes from another proposer.
        l1.state().log_fail = Some(L1Error::Rpc("list unavailable".into()));
        let req = prepare_req(app, height, bft_time(app));
        assert!(timeout(WINDOW, prepare(app, req)).await.unwrap().is_empty());
        assert_eq!(app.halt.as_deref(), Some("fallback_keys_unavailable"));
        assert!(app.prefetched_fallback_keys(keys.hash()).is_none());
    }
    l1.state().calls.clear();
    let (verdict, proposal) = {
        let mut call = pin!(judge(app, &x));
        if !cold {
            // Keep one call open across an RPC error and a successful empty log query.
            assert!(timeout(WINDOW, call.as_mut()).await.is_err());
            check_reads();
            l1.state().log_fail = None;
            l1.state().calls.clear();
            assert!(timeout(WINDOW, call.as_mut()).await.is_err());
            check_reads();
            rows.push(sample(15, 0, 0, 0, false));
            if mode == 14 {
                l1.insert_log(
                    66,
                    fx.params.inbox,
                    [FALLBACK_KEYS_UPDATED, keys.hash()],
                    keys.abi_encode().into(),
                );
            } else {
                serve_fallback_keys(&l1, fx.params.inbox, &keys);
            }
        }
        timeout(WINDOW, call).await.unwrap()
    };
    let accepted = verdict == response::ProcessProposal::Accept;
    assert_eq!(app.verdicts.get(&proposal.hash).is_some(), accepted);
    assert!(app.pending.is_none());
    let held = app.prefetched_fallback_keys(keys.hash());
    rows.push(sample(16, if accepted { 1 } else { 2 }, 0, 0, held.as_ref() == Some(&keys)));
    if cold {
        assert_eq!(app.halt.as_deref(), Some("anchor_not_final"));
        assert_eq!(list_reads(&l1), 0);
        l1.set_finalized(66);
    }
    l1.state().calls.clear();
    let response = {
        let mut call = pin!(finalize(app, finalize_req(&proposal)));
        if cold && !candidate {
            assert!(timeout(WINDOW, call.as_mut()).await.is_err());
            check_reads();
            rows.push(sample(17, 0, 0, 0, false));
            serve_fallback_keys(&l1, fx.params.inbox, &keys);
        }
        timeout(WINDOW, call).await.unwrap().unwrap()
    };
    if !cold || candidate {
        assert_eq!(list_reads(&l1), 0);
    }
    let mut chosen = if candidate { members } else { keys.validator_set() };
    chosen.sort();
    let mut updates = chosen.clone();
    updates.extend(parent.next_validators.iter().map(|&(key, _)| (key, 0)));
    updates.sort();
    assert_eq!(super::super::finalize::updates_of(&response), updates);
    let pending = app.pending.clone().unwrap();
    assert_eq!(pending.parent.hash, hash);
    assert_eq!(pending.next_validators, chosen);
    assert_eq!(pending.signers.next, Some(parent.signers.after));
    for step in [18, 19] {
        if step == 19 {
            commit(app).await.unwrap();
            assert!(app.pending.is_none());
        }
        let disk = store.load().unwrap().unwrap();
        assert_eq!(&disk, if step == 18 { &parent } else { &pending });
        assert_eq!(app.state(), Some(&disk));
        let state = app.pending.as_ref().unwrap_or(&disk);
        let source = signer_tag(state);
        let held = state.fallback_keys.get(&keys.hash()) == Some(&keys);
        rows.push(sample(
            step,
            0,
            app.pending.as_ref().map_or(0, |s| s.last_height + 39),
            source,
            held,
        ));
    }
    if mode >= 17 {
        // The peers can also decide 43 without A. Give it another usable
        // candidate, still without serving the list inherited from X.
        let next = hand_envelope(app, None);
        let h = next_height(app);
        let child = next.block.header.hash_slow();
        engine.set_staking_words(
            child,
            fx.params.staking,
            &signers::snapshot(h, signers::MIN_STAKE, &chosen),
        );
        let req = process_req(app, h, bft_time(app), vec![next.encode()]);
        timeout(WINDOW, finalize(app, finalize_req(&req))).await.unwrap().unwrap();
        commit(app).await.unwrap();
        let state = store.load().unwrap().unwrap();
        assert_eq!(state.parent.hash, child);
        assert_eq!(state.anchor, pending.anchor);
        assert_eq!(state.signers.next, Some(pending.signers.after));
        assert_eq!(state.signers.after.source, SignerSource::Candidate);
        assert_eq!(state.next_validators, chosen);
        assert_eq!(state.signers.after.snapshot_height, Some(h));
        assert_eq!(list_reads(&l1), 0);
        let retained = state.fallback_keys.contains_key(&keys.hash());
        rows.push(sample(20, 0, 0, 2, retained));

        let end = steps.iter().position(|&step| step >= 30).unwrap_or(steps.len());
        inherited(app, &keys, mode >= 21, &steps[rows.len()..end], &mut rows).await;
        if mode >= 21 {
            fallback_45(app, &keys, mode, &mut rows).await;
        }
    }
    assert!(rows.iter().map(|row| row[0]).eq(steps.iter().copied()));
    rows
}

// At 43 the committed anchor names the new list, but the two candidate
// decisions have not needed it. Exercise the next proposal across a restart.
async fn inherited(
    app: &mut Node,
    keys: &FallbackKeys,
    rotate: bool,
    steps: &[u64],
    rows: &mut Vec<[u64; 8]>,
) {
    let mut disk = app.store.load().unwrap().unwrap();
    let mut accepted = None;
    let mut decision = None;
    let hash = keys.hash();
    assert_eq!(disk.anchor.inbox.fallback_keys_hash, hash);
    assert!(!disk.fallback_keys.contains_key(&hash));
    for &step in steps {
        app.l1().state().calls.clear();
        app.engine().state().calls.clear();
        let ready = app.trust.is_ready();
        let mut status = 0;
        let mut pin = 0;
        match step {
            21 | 22 => {
                if step == 22 {
                    serve_fallback_keys(app.l1(), app.params.inbox, keys);
                }
                let req = prepare_req(app, next_height(app), bft_time(app));
                let txs = timeout(WINDOW, prepare(app, req)).await.unwrap();
                assert!(app.l1().calls().contains(&L1Call::CallAt {
                    address: app.params.inbox,
                    input: getFallbackKeysCall {}.abi_encode().into(),
                    hash: disk.anchor.hash,
                }));
                if txs.is_empty() {
                    assert_eq!(app.halt.as_deref(), Some("fallback_keys_unavailable"));
                    assert!(app.prefetched_fallback_keys(hash).is_none());
                    status = 2;
                } else {
                    assert_eq!(txs.len(), 1);
                    let block = EtnaEnvelope::decode(&txs[0]).unwrap();
                    assert!(block.anchor.is_none());
                    app.l1().state().calls.clear();
                    let (result, req) = timeout(WINDOW, judge(app, &block)).await.unwrap();
                    assert_eq!(result, response::ProcessProposal::Accept);
                    assert!(app.verdicts.get(&req.hash).is_some());
                    assert_eq!(list_reads(app.l1()), 0);
                    assert_eq!(app.prefetched_fallback_keys(hash).as_ref(), Some(keys));
                    accepted = Some((req, block.block.header.hash_slow()));
                    withdraw(app, keys);
                    status = 1;
                }
            }
            23 => {
                accepted = None;
                *app = restart::reopen_committed(app).await;
            }
            24 | 25 => {
                let missing = step == 24;
                let pending = app.pending.clone();
                read_record(app, missing, 1, 66).await.unwrap();
                assert_eq!(app.pending, pending);
                let target = app.trust.target.as_ref().unwrap();
                pin = target.l1_number + 35;
                let local = app.store.load_at(1).unwrap().unwrap();
                assert_eq!(
                    (target.height, target.l1_number, target.l1_hash),
                    (1, 66, disk.anchor.hash)
                );
                assert_eq!(target.hash, local.parent.hash);
                assert_eq!(target.comet_hash, (!missing).then_some(local.last_comet_hash));
                if missing {
                    assert!(app.trust.reason.as_ref().unwrap().contains("record unavailable"));
                }
            }
            26 => {
                let (req, child) = accepted.take().unwrap();
                assert!(app.verdicts.get(&req.hash).is_some());
                let members = if rotate { candidate_46() } else { first_candidate() };
                app.engine().set_staking_words(
                    child,
                    app.params.staking,
                    &signers::snapshot(req.height.value(), signers::MIN_STAKE, &members),
                );
                let req = finalize_req(&req);
                let reply = timeout(WINDOW, finalize(app, req.clone())).await.unwrap().unwrap();
                let pending = app.pending.as_ref().unwrap();
                assert_eq!(pending.parent.hash, child);
                assert_eq!(pending.anchor, disk.anchor);
                assert_eq!(pending.next_validators, members);
                assert_eq!(pending.signers.after.snapshot_height, Some(req.height.value()));
                let mut updates = Vec::new();
                if rotate {
                    updates = members;
                    updates.extend(first_candidate().into_iter().map(|(key, _)| (key, 0)));
                    updates.sort();
                }
                assert_eq!(super::super::finalize::updates_of(&reply), updates);
                assert_eq!(pending.signers.next, Some(disk.signers.after));
                assert_eq!(pending.fallback_keys.get(&hash), Some(keys));
                assert!(!disk.fallback_keys.contains_key(&hash));
                decision = Some((req, reply, pending.clone()));
            }
            27 => {
                disk = app.pending.clone().unwrap();
                commit(app).await.unwrap();
                decision = None;
            }
            28 => {
                let state = app.state().unwrap();
                match app.prefetch_fallback_keys(state, &state.anchor).await {
                    Ok(()) => {
                        assert_eq!(state.fallback_keys.get(&hash), Some(keys));
                        assert_eq!(list_reads(app.l1()), 0);
                        status = 1;
                    }
                    Err(Rejection::FallbackKeysUnavailable(missing)) => {
                        assert_eq!(missing, hash);
                        assert!(app.l1().calls().contains(&L1Call::CallAt {
                            address: app.params.inbox,
                            input: getFallbackKeysCall {}.abi_encode().into(),
                            hash: state.anchor.hash,
                        }));
                        status = 2;
                    }
                    other => panic!("unexpected prefetch result {other:?}"),
                }
            }
            29 => {
                // Only the decided request goes back to the app. The EL retained
                // the staking snapshot, but the app lost its prefetched list.
                let (req, first, mut expected) = decision.take().unwrap();
                assert!(app.verdicts.get(&req.hash).is_none());
                let reply = timeout(WINDOW, finalize(app, req)).await.unwrap().unwrap();
                assert_eq!(reply, first);
                assert_eq!(expected.fallback_keys.remove(&hash).as_ref(), Some(keys));
                assert_eq!(app.pending.as_ref(), Some(&expected));
            }
            _ => panic!("unexpected inherited proposal step {step}"),
        }
        if matches!(step, 23..=25) {
            status = u64::from(app.trust.is_ready());
        } else {
            assert_eq!(app.trust.is_ready(), ready);
        }
        if step >= 23 && step != 28 {
            assert_eq!(list_reads(app.l1()), 0);
        }
        let cached = app.prefetched_fallback_keys(hash);
        if matches!(step, 23..=25 | 27..=29) {
            assert!(cached.is_none());
        }
        assert_eq!(app.store.load().unwrap().as_ref(), Some(&disk));
        assert_eq!(app.state(), Some(&disk));
        assert!(app.store.fatal_evidence().unwrap().is_none());
        if !matches!(step, 24 | 25) {
            assert_eq!(app.pending.is_some(), matches!(step, 26 | 29));
        }
        let state = app.pending.as_ref().unwrap_or(&disk);
        assert_eq!(state.signers.after.source, SignerSource::Candidate);
        if matches!(step, 26 | 29) {
            let updates: Vec<_> = app
                .engine()
                .calls()
                .into_iter()
                .filter_map(|call| match call {
                    EngineCall::Forkchoice { head, safe, finalized } => {
                        Some((head, safe, finalized))
                    }
                    _ => None,
                })
                .collect();
            let &[(head, safe, finalized)] = updates.as_slice() else {
                panic!("expected one forkchoice update, got {updates:?}");
            };
            assert_eq!(head, state.parent.hash);
            assert_eq!(finalized, disk.anchor.inbox.last_checkpoint_hash);
            if safe != B256::ZERO {
                assert_eq!(safe, head);
                status = state.last_height + 39;
            }
        }
        let held = state.fallback_keys.get(&hash).or(cached.as_ref()) == Some(keys);
        let el = app.engine().state();
        let (number, head) = el.chain.last_key_value().unwrap();
        // The EL remains at the decided block even across a pre-Commit restart.
        let executed = decision.as_ref().map_or(state, |(_, _, first)| first);
        assert_eq!((*number, head.hash_slow()), (executed.last_height, executed.parent.hash));
        rows.push([
            step,
            status,
            disk.last_height + 39,
            *number + 39,
            app.pending.as_ref().map_or(0, |s| s.last_height + 39),
            signer_tag(state),
            u64::from(held),
            pin,
        ]);
    }
}

// At 45 the candidate falls below the minimum. Compare a local build, a
// peer proposal and a cold decision, with or without the list saved at 44.
async fn fallback_45(app: &mut Node, keys: &FallbackKeys, mode: u64, rows: &mut Vec<[u64; 8]>) {
    let (l1, engine, store) = (app.l1.clone(), app.engine.clone(), app.store.clone());
    let parent = store.load().unwrap().unwrap();
    let inbox = app.params.inbox;
    let hash = keys.hash();
    assert_eq!(committed(app), [44, 101, 40]);
    assert_eq!(parent.next_validators, candidate_46());
    assert_eq!(parent.anchor.inbox.fallback_keys_hash, hash);
    assert_eq!(parent.fallback_keys.get(&hash), (mode == 24).then_some(keys));
    assert!(app.trust.is_ready() && app.prefetched_fallback_keys(hash).is_none());
    let fetch = L1Call::CallAt {
        address: inbox,
        input: getFallbackKeysCall {}.abi_encode().into(),
        hash: parent.anchor.hash,
    };
    let scan = L1Call::InboxLogs {
        inbox,
        topic0: FALLBACK_KEYS_UPDATED,
        topic1: hash,
        from: 0,
        to: parent.anchor.number,
    };
    let supply = || {
        let calls = list_calls(&l1);
        assert!(!calls.is_empty());
        for pair in calls.chunks(2) {
            assert_eq!(pair, [fetch.clone(), scan.clone()]);
        }
        l1.state().calls.clear();
        serve_fallback_keys(&l1, inbox, keys);
    };
    // During an outstanding call the caller sees no new pending result.
    // Read the store and canonical EL independently while the call is pinned.
    let sample = |step, status, pending: Option<&AppState>, cached: bool, head: B256| {
        let disk = store.load().unwrap().unwrap();
        if step != 36 {
            assert_eq!(disk, parent);
        }
        assert!(store.fatal_evidence().unwrap().is_none());
        let el = engine.state();
        let (number, tip) = el.chain.last_key_value().unwrap();
        assert_eq!(tip.hash_slow(), head);
        let state = pending.unwrap_or(&disk);
        let source = signer_tag(state);
        let held = cached || state.fallback_keys.get(&hash) == Some(keys);
        [
            step,
            status,
            disk.last_height + 39,
            *number + 39,
            pending.map_or(0, |s| s.last_height + 39),
            source,
            u64::from(held),
            0,
        ]
    };
    l1.state().calls.clear();
    engine.state().calls.clear();
    // The proposal helper normally reuses next_validators for LastCommit.
    // Supply the actual signers of 44 even though the header now binds 46.
    let signed = first_candidate();
    let last_commit = commit_info(&signed, &vec![BlockIdFlag::Commit; signed.len()]);
    let block = if mode == 21 {
        let mut req = prepare_req(app, next_height(app), bft_time(app));
        req.local_last_commit = Some(extended_commit_info(&last_commit));
        assert!(timeout(WINDOW, prepare(app, req.clone())).await.unwrap().is_empty());
        assert_eq!(app.halt.as_deref(), Some("fallback_keys_unavailable"));
        assert!(app.pending.is_none() && app.prefetched_fallback_keys(hash).is_none());
        assert!(!engine.calls().iter().any(|c| matches!(c, EngineCall::BuildBlock { .. })));
        rows.push(sample(30, 2, None, false, parent.parent.hash));
        supply();
        let txs = timeout(WINDOW, prepare(app, req)).await.unwrap();
        assert_eq!(txs.len(), 1);
        assert_eq!(list_calls(&l1), [fetch.clone()]);
        assert_eq!(app.prefetched_fallback_keys(hash).as_ref(), Some(keys));
        withdraw(app, keys);
        l1.state().calls.clear();
        EtnaEnvelope::decode(&txs[0]).unwrap()
    } else {
        hand_envelope(app, None)
    };
    assert!(block.anchor.is_none());
    let head = block.block.header.hash_slow();
    let mut proposal = process_req(app, next_height(app), bft_time(app), vec![block.encode()]);
    proposal.proposed_last_commit = Some(last_commit);
    let warm = mode == 21 || mode == 22;
    if warm {
        let result = {
            let mut call = pin!(process(app, proposal.clone()));
            if mode == 22 {
                assert!(timeout(WINDOW, call.as_mut()).await.is_err());
                assert!(engine.calls().contains(&EngineCall::NewPayload(head)));
                rows.push(sample(32, 0, None, false, parent.parent.hash));
                supply();
            }
            timeout(WINDOW, call).await.unwrap()
        };
        assert_eq!(result, response::ProcessProposal::Accept);
        assert!(app.pending.is_none());
        if mode == 22 {
            assert_eq!(list_calls(&l1), [fetch.clone()]);
            withdraw(app, keys);
        } else {
            assert_eq!(list_reads(&l1), 0);
        }
        assert_eq!(app.prefetched_fallback_keys(hash).as_ref(), Some(keys));
        rows.push(sample(if mode == 21 { 31 } else { 33 }, 1, None, true, parent.parent.hash));
    }
    assert_eq!(app.verdicts.get(&proposal.hash).is_some(), warm);
    let staking = app.params.staking;
    let stake = signers::MIN_STAKE - 1;
    engine.set_staking_words(
        head,
        staking,
        &signers::snapshot(next_height(app), stake, &parent.next_validators),
    );
    engine.state().calls.clear();
    l1.state().calls.clear();
    let reply = {
        let mut call = pin!(finalize(app, finalize_req(&proposal)));
        if mode == 23 {
            assert!(timeout(WINDOW, call.as_mut()).await.is_err());
            rows.push(sample(34, 0, None, false, head));
            supply();
        }
        timeout(WINDOW, call).await.unwrap().unwrap()
    };
    if mode == 23 {
        assert_eq!(list_calls(&l1), [fetch]);
        withdraw(app, keys);
        l1.state().calls.clear();
    } else {
        assert_eq!(list_reads(&l1), 0);
    }
    let mut calls = Vec::new();
    if !warm {
        calls.push(EngineCall::NewPayload(head));
    }
    calls.push(EngineCall::Forkchoice {
        head,
        safe: head,
        finalized: parent.anchor.inbox.last_checkpoint_hash,
    });
    calls.push(EngineCall::StorageAt {
        address: staking,
        slots: etna_core::staking::snapshot_slots()[..2].to_vec(),
        hash: head,
    });
    assert_eq!(engine.calls(), calls);
    let pending = app.pending.clone().unwrap();
    assert_eq!(app.state(), Some(&parent));
    assert_eq!(reply.app_hash.as_bytes(), head.as_slice());
    assert_eq!(pending.parent.hash, head);
    assert_eq!(pending.last_comet_hash.as_slice(), proposal.hash.as_bytes());
    assert_eq!(pending.anchor, parent.anchor);
    assert_eq!(pending.signers.next, Some(parent.signers.after));
    assert_eq!(pending.signers.after.fallback_reason, Some(FallbackReason::BelowMinTotalStake));
    assert_eq!(pending.signers.after.fallback_keys_hash, Some(hash));
    assert_eq!(pending.signers.after.total_stake, Some(U256::from(stake)));
    assert_eq!(pending.fallback_keys.get(&hash), Some(keys));
    // Derive unit power directly from the fixture, independently of validator_set().
    let mut updates = vec![(test_key(5), 1), (test_key(6), 1), (test_key(7), 1)];
    updates.sort();
    assert_eq!(pending.next_validators, updates);
    updates.extend(candidate_46().into_iter().map(|(key, _)| (key, 0)));
    updates.sort();
    assert_eq!(super::super::finalize::updates_of(&reply), updates);
    rows.push(sample(35, 0, Some(&pending), false, head));
    commit(app).await.unwrap();
    assert_eq!(app.state(), Some(&pending));
    assert_eq!(store.load().unwrap().as_ref(), Some(&pending));
    assert!(app.pending.is_none() && app.prefetched_fallback_keys(hash).is_none());
    assert_eq!(list_reads(&l1), 0);
    rows.push(sample(36, 0, None, false, head));
}
