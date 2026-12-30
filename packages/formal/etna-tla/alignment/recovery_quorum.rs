//! Deliver a G0 block, release three trust polls separately, then reuse each EL on G1.
use super::*;
use crate::{
    AppState,
    server::{AbciHandler, ServerError, serve_with},
    test_utils::{commit_info, init_chain_request, test_key},
};
use etna_core::comet::validators::Validators;
use std::{fs, time::Duration};
use tendermint::block::BlockIdFlag;
use tokio::{process::Command, task::JoinSet, time::timeout};

async fn prefix(fx: &Fixture, root: &Path, profile: u64) -> Node {
    let store = Store::new(root.to_path_buf());
    let mut app = App::new(fx.l1(), fx.engine(), fx.params.clone(), store, test_options()).unwrap();
    init_chain(&mut app, fx.request.clone()).await.unwrap();
    for _ in 0..3 {
        step(&mut app).await;
    }
    // The snapshot at 4 sets the committee for 6. Only A signs 4 and 5.
    let powers = match profile {
        1 => [1, 1, 1],
        2 => [1, 2, 3],
        _ => panic!("unknown committee"),
    };
    let mut members =
        vec![(test_key(1), powers[0]), (test_key(2), powers[1]), (test_key(3), powers[2])];
    members.sort();
    let checkpoint = InboxStorage { min_total_stake: U256::from(1), ..landed(&app, fx, 1) };
    advance(app.l1(), fx, 66, &checkpoint, None);
    for h in 4..=5 {
        let before = app.state().unwrap().next_validators.clone();
        let env = hand_envelope(&app, (h == 4).then(|| fx.anchor_witness(app.l1(), 66)));
        app.engine().set_staking_words(
            env.block.header.hash_slow(),
            app.params.staking,
            &signers::snapshot(h, powers.iter().sum(), &members),
        );
        let mut p = process_req(&app, h, bft_time(&app), vec![env.encode()]);
        p.proposed_last_commit =
            Some(commit_info(&fx.fallback_keys.validator_set(), &[BlockIdFlag::Commit]));
        assert_eq!(process(&mut app, p.clone()).await, response::ProcessProposal::Accept);
        let delta = finalize::updates_of(&decide(&mut app, &p).await);
        snapshot::check_updates(&before, &members, &delta);
    }
    assert_eq!(app.store.load_at(4).unwrap().unwrap().next_validators, members);
    assert_eq!(app.state().unwrap().next_validators, members);
    poll(&mut app, false, 1).await;
    assert!(app.trust.is_ready());
    let landed = InboxStorage { min_total_stake: U256::from(1), ..landed(&app, fx, 3) };
    advance(app.l1(), fx, 68, &landed, None);
    app
}

// Echo schedules the finalized view and the next worker read independently.
// No wall-clock polling or launcher timing enters this comparison.
struct Peer {
    app: Node,
    fx: Fixture,
    proposal_pin: u64,
    branches: Option<[u64; 2]>,
    accepted: Option<(B256, B256)>,
}

fn child(app: &Node, fx: &Fixture, generation: u64, branch: Option<u8>) -> RawL1Header {
    let facts = InboxStorage { min_total_stake: U256::from(1), ..landed(app, fx, 3) };
    let mut words = facts.slots();
    words.push((inbox::landing_record_slots(3)[0], U256::from(1)));
    if generation == 1 {
        generation::mark_recovery(&mut words, 3, 69, fx.fallback_keys.hash());
    }
    let mut header = l1_header(69, Fixture::l1_timestamp(69));
    if let Some(tag) = branch {
        header.parent_hash = app.l1().state().headers[&68].hash();
        header.beneficiary = alloy_primitives::Address::repeat_byte(tag);
    }
    app.l1().insert_block(header, inbox_words_state(app.params.inbox, words))
}

// The fixture can prove the tip without finalizing it. Ask the app
// separately whether it can use that same header as an own-L1 anchor.
async fn view(app: &Node, fx: &Fixture, child: &RawL1Header) -> [u64; 4] {
    let pin = app.l1().state().finalized;
    let latest = fx.anchor_state(app.l1(), 69);
    // Siblings carrying the same generation can also have identical state roots.
    assert_eq!(latest.hash, child.hash());
    let confirmed = fx.anchor_state(app.l1(), pin);
    let cut = app.store.load_at(3).unwrap().unwrap();
    for anchor in [&latest, &confirmed] {
        assert_eq!(anchor.inbox.last_checkpoint_height, 3);
        assert_eq!(anchor.inbox.last_checkpoint_hash, cut.parent.hash);
    }
    let pending = match app.own_anchor(69).await {
        Ok(adopted) => {
            assert_eq!(adopted, latest);
            0
        }
        Err(AbciError::L1Pending(_)) => 1,
        Err(error) => panic!("reading the selected child: {error}"),
    };
    [latest.inbox.recovery_generation, pin - 68, confirmed.inbox.recovery_generation, pending]
}

async fn replace(app: &mut Node, fx: &Fixture, [old, new]: [u64; 2]) -> String {
    let a = child(app, fx, old, Some(1));
    let first = view(app, fx, &a).await;
    poll(app, false, 3).await;
    let prior = app.trust.target.clone().unwrap();
    assert!(app.trust.is_ready());
    let b = child(app, fx, new, Some(2));
    assert_ne!(a.hash(), b.hash());
    assert_eq!(a.state_root() == b.state_root(), old == new);
    let second = view(app, fx, &b).await;
    app.l1().state().calls.clear();
    app.refresh_trust().await.unwrap();
    assert_eq!(app.l1().calls(), [L1Call::Finalized]);
    assert_eq!(app.trust.target.as_ref(), Some(&prior));
    assert!(app.trust.is_ready());
    app.l1().set_finalized(69);
    let third = view(app, fx, &b).await;
    json!([first, second, third]).to_string()
}

impl AbciHandler for Peer {
    async fn handle_request(&mut self, req: Request) -> Result<Response, AbciError> {
        let app = &mut self.app;
        match &req {
            Request::Echo(e) => {
                let message = match e.message.as_str() {
                    "replace" => {
                        let message = replace(app, &self.fx, self.branches.unwrap()).await;
                        return Ok(Response::Echo(response::Echo { message }));
                    }
                    "recover" => {
                        assert!(self.branches.is_none());
                        assert_eq!(app.l1().state().finalized, 68);
                        child(app, &self.fx, 1, None);
                        app.l1().set_finalized(69);
                        "1"
                    }
                    "poll" => {
                        let old = app.store.load().unwrap().unwrap();
                        assert_eq!(app.state(), Some(&old));
                        check_old_head(app, &old);
                        let prior = app.trust.target.clone().unwrap();
                        let previous =
                            if self.branches.is_some() { (68, 3, 0) } else { (66, 1, 0) };
                        assert_eq!((prior.l1_number, prior.height, prior.generation), previous);
                        let pin = app.l1().state().finalized;
                        if matches!(self.branches, Some([_, 0])) {
                            // The selected sibling keeps G0 and the same landing.
                            assert_eq!(pin, 69);
                            app.refresh_trust().await.unwrap();
                            let current = app.trust.target.as_ref().unwrap();
                            assert_eq!(current.l1_number, 69);
                            assert_eq!(current.l1_hash, app.l1().state().headers[&69].hash());
                            assert_eq!(
                                (current.height, current.hash, current.comet_hash),
                                (prior.height, prior.hash, prior.comet_hash)
                            );
                        } else if pin == 69 {
                            // Inspect the read that actually halts the worker, separately
                            // from the proposal's G0 anchor and the command publishing G1.
                            app.l1().state().calls.clear();
                            let result = app.refresh_trust().await;
                            let calls = app.l1().calls();
                            assert_eq!(calls.first(), Some(&L1Call::Finalized));
                            assert!(calls.iter().any(|call| matches!(call,
                                L1Call::AccountWitness { address, slots, block }
                                if *address == app.params.inbox && *block == pin
                                    && inbox::anchor_slots().iter().all(|s| slots.contains(s)))));
                            assert_eq!(app.trust.target.as_ref(), Some(&prior));
                            assert!(matches!(&result, Err(AbciError::SafetyHalt(reason))
                                if reason.contains(SUPERSEDED)));
                            result?;
                        } else {
                            assert_eq!(pin, 68);
                            poll(app, false, 3).await;
                        }
                        assert!(app.trust.is_ready());
                        assert_eq!(app.trust.target.as_ref().unwrap().generation, 0);
                        "ready"
                    }
                    _ => panic!("unexpected command {e:?}"),
                };
                Ok(Response::Echo(response::Echo { message: message.into() }))
            }
            Request::ProcessProposal(p) => {
                assert_eq!(p.height.value(), 6);
                assert_eq!(app.l1().state().finalized, self.proposal_pin);
                let hash = p.hash;
                let reply = app.handle(req).await?;
                assert!(
                    matches!(reply, Response::ProcessProposal(response::ProcessProposal::Accept)),
                    "{:?}",
                    app.halt
                );
                let block = app.verdicts.get(&hash).unwrap();
                assert_eq!(block.anchor.number, 68);
                assert_eq!(block.anchor.inbox.recovery_generation, 0);
                assert_eq!(block.anchor.inbox.last_checkpoint_height, 3);
                assert_eq!(
                    block.anchor.inbox.last_checkpoint_hash,
                    app.store.load_at(3).unwrap().unwrap().parent.hash
                );
                let el = block.block.header.hash_slow();
                assert!(self.accepted.replace((B256::from_slice(hash.as_bytes()), el)).is_none());
                let members = &app.state().unwrap().next_validators;
                app.engine().set_staking_words(
                    el,
                    app.params.staking,
                    &signers::snapshot(6, members.iter().map(|p| p.1).sum(), members),
                );
                Ok(reply)
            }
            Request::FinalizeBlock(p) => {
                let (id, el) = self.accepted.unwrap();
                assert_eq!(p.hash.as_bytes(), id.as_slice());
                let reply = app.handle(req).await?;
                let Response::FinalizeBlock(ref result) = reply else { unreachable!() };
                assert!(result.validator_updates.is_empty());
                assert_eq!(result.app_hash.as_bytes(), el.as_slice());
                assert_eq!(app.store.load().unwrap().unwrap().last_height, 5);
                Ok(reply)
            }
            Request::Commit => {
                let result = app.handle(req).await?;
                let disk = app.store.load().unwrap().unwrap();
                assert_eq!(app.state(), Some(&disk));
                assert_eq!((disk.last_height, disk.generation), (6, 0));
                assert_eq!((disk.last_comet_hash, disk.parent.hash), self.accepted.unwrap());
                assert_eq!(app.engine().state().chain[&6].hash_slow(), disk.parent.hash);
                Ok(result)
            }
            Request::PrepareProposal(_) | Request::Flush => app.handle(req).await,
            _ => panic!("unexpected ABCI request {req:?}"),
        }
    }
}

fn check_old_head(app: &Node, old: &AppState) {
    let el = app.engine().state();
    let (h, head) = el.chain.last_key_value().unwrap();
    assert_eq!((*h, head.hash_slow()), (old.last_height, old.parent.hash));
}

// Measure the new stores together, keeping the old EL head of each peer
// distinct. A known payload alone does not count as a canonical block.
fn sample_fresh(nodes: &[Node], stores: &[Store]) -> [u64; 5] {
    assert_eq!(nodes.len(), 3);
    let common = nodes[0].state().unwrap();
    let mut row = [common.last_height + 39, 0, 0, 0, 0];
    for (i, app) in nodes.iter().enumerate() {
        assert_eq!(app.state(), Some(common));
        assert_eq!(app.store.load().unwrap().as_ref(), Some(common));
        assert_eq!(app.pending, nodes[0].pending);
        let bit = 1 << i;
        if app.trust.is_ready() {
            row[1] |= bit;
        }
        if app.pending.is_some() {
            row[4] |= bit;
        }
        let el = app.engine().state();
        let (h, head) = el.chain.last_key_value().unwrap();
        if *h == 4 {
            let next = app.pending.as_ref().unwrap_or(common);
            assert_eq!((next.generation, next.last_height), (1, 4));
            assert_eq!(head.hash_slow(), next.parent.hash);
            assert_eq!(head.parent_hash, stores[i].load_at(3).unwrap().unwrap().parent.hash);
            assert_ne!(next.parent.hash, stores[i].load_at(4).unwrap().unwrap().parent.hash);
            row[3] |= bit;
        } else {
            let old = stores[i].load().unwrap().unwrap();
            assert_eq!((*h, head.hash_slow()), (old.last_height, old.parent.hash));
            if *h == 6 {
                row[2] |= bit;
            }
        }
    }
    row
}

async fn start_fresh(fx: &Fixture, old: &Store, root: &Path, l1: MockL1, el: MockEngine) -> Node {
    let target = Store::new(root.to_owned());
    let mut app = generation::boot(l1, el, fx.params.clone(), target).await;
    let cut = old.load_at(3).unwrap().unwrap();
    let state = app.state().unwrap();
    assert_eq!((state.generation, state.last_height, state.start_height()), (1, 3, 3));
    assert_ne!(state.chain_id, cut.chain_id);
    assert_eq!(state.last_comet_hash, B256::ZERO);
    assert_eq!(state.parent.hash, cut.parent.hash);
    assert_eq!(state.next_validators, fx.fallback_keys.validator_set());
    let retained = state.recovery.as_ref().unwrap();
    assert_eq!((retained.generation, retained.height, retained.l1_number), (1, 3, 69));
    assert_eq!((retained.el_hash, retained.comet_hash), (cut.parent.hash, cut.last_comet_hash));
    let doc = app.store.load_original_genesis().unwrap().unwrap();
    assert_eq!(doc.initial_height, "4");
    assert_eq!(doc.chain_id, state.chain_id);
    let init = init_chain(&mut app, init_chain_request(&doc)).await.unwrap();
    assert_eq!(init.app_hash.as_bytes(), cut.parent.hash.as_slice());
    check_old_head(&app, &old.load().unwrap().unwrap());
    app
}

// The decision at the first G1 height is an input here. Drive one real
// proposal through all three ABCI apps without simulating a second signer set.
async fn follow_fresh(nodes: &mut [Node], stores: &[Store]) -> [[u64; 5]; 4] {
    let installed = sample_fresh(nodes, stores);
    for (i, app) in nodes.iter_mut().enumerate() {
        read_record(app, false, 3, 69).await.unwrap();
        let target = app.trust.target.as_ref().unwrap();
        let cut = stores[i].load_at(3).unwrap().unwrap();
        assert_eq!((target.generation, target.l1_number, target.height), (1, 69, 3));
        assert_eq!(target.l1_hash, app.l1().state().headers[&69].hash());
        assert_eq!((target.hash, target.comet_hash), (cut.parent.hash, Some(cut.last_comet_hash)));
    }
    let matched = sample_fresh(nodes, stores);
    let request = first_request(&mut nodes[0]).await;
    for node in &mut nodes[1..] {
        assert_eq!(process(node, request.clone()).await, response::ProcessProposal::Accept);
    }
    assert_eq!(sample_fresh(nodes, stores), matched);
    let id = B256::from_slice(request.hash.as_bytes());
    assert_ne!(id, B256::ZERO);
    let env = crate::envelope::EtnaEnvelope::decode(&request.txs[0]).unwrap();
    let hash = env.block.header.hash_slow();
    for node in nodes.iter_mut() {
        let accepted = node.verdicts.get(&request.hash).unwrap();
        assert_eq!(accepted.block.header.hash_slow(), hash);
        assert_eq!(accepted.anchor.inbox.recovery_generation, 1);
        let reply = finalize(node, finalize_req(&request)).await.unwrap();
        assert_eq!(reply.app_hash.as_bytes(), hash.as_slice());
        assert_eq!(reply.tx_results.len(), 1);
        assert_eq!(reply.tx_results[0].code, Code::Ok);
        let next = node.pending.as_ref().unwrap();
        assert_eq!((next.last_comet_hash, next.parent.hash), (id, hash));
    }
    let finalized = sample_fresh(nodes, stores);
    let expected = nodes[0].pending.clone().unwrap();
    for node in nodes.iter_mut() {
        commit(node).await.unwrap();
        assert_eq!(node.state(), Some(&expected));
        assert_eq!(node.store.state_heights().unwrap(), [3, 4]);
    }
    [installed, matched, finalized, sample_fresh(nodes, stores)]
}

async fn compare(fx: &Fixture, root: &Path, plan: &[u64], orphan: Option<u64>) {
    assert_eq!(plan.len(), 5);
    let stable = plan[1..4] == [4, 4, 4];
    let branches = orphan.map(|old| [old, u64::from(!stable)]);
    let mut nodes = Vec::new();
    for i in 0..3 {
        nodes.push(prefix(fx, &root.join(i.to_string()), plan[0]).await);
    }
    let a = &nodes[0];
    let parent = a.state().unwrap();
    let current = a.store.load_at(4).unwrap().unwrap();
    assert_eq!(
        a.store.load_at(3).unwrap().unwrap().next_validators,
        fx.fallback_keys.validator_set()
    );
    let ports = [AbciPort::reserve(), AbciPort::reserve(), AbciPort::reserve()];
    let sockets = ports.each_ref().map(AbciPort::address);
    let case = json!({
        "plan": plan, "replace": branches.is_some(), "sockets": sockets, "chain": fx.request.chain_id.to_string(),
        "parentHash": parent.parent.hash.as_slice(), "parentID": parent.last_comet_hash.as_slice(),
        "time": bft_time(a), "current": Validators::from_members(&current.next_validators).unwrap().hash().as_bytes(),
        "next": Validators::from_members(&parent.next_validators).unwrap().hash().as_bytes(),
    });
    let input = root.join("case.json");
    fs::write(&input, case.to_string()).unwrap();
    let mut workers = JoinSet::new();
    let parent = parent.clone();
    let mut stores = vec![];
    let mut backends = vec![];
    for (i, (app, port)) in nodes.into_iter().zip(ports).enumerate() {
        assert_eq!(app.state(), Some(&parent));
        assert_eq!(app.store.load_at(4).unwrap().as_ref(), Some(&current));
        stores.push(app.store.clone());
        backends.push((app.l1.clone(), app.engine.clone()));
        let marker = root.join(format!("halt-{i}"));
        let proposal_pin = if i == 0 || (stable && branches.is_none()) { 68 } else { 69 };
        let peer = Peer { app, fx: fx.clone(), proposal_pin, branches, accepted: None };
        let addr = port.address();
        drop(port);
        workers.spawn(async move {
            let stop = serve_with(peer, &addr, |msg: &str| assert!(msg.contains(SUPERSEDED))).await;
            assert!(
                matches!(stop, Err(ServerError::WorkerStopped(ref e)) if e.contains(SUPERSEDED)),
                "{stop:?}"
            );
            fs::write(marker, "1").unwrap();
        });
    }
    for addr in &sockets {
        wait_abci(addr).await;
    }
    let output = Command::new("./etna-wire.test")
        .args(["-test.run=^TestEtnaRecoveryQuorum$", "-test.v", "-test.timeout=15s"])
        .env("ETNA_BALLOT_INPUT", input)
        .kill_on_drop(true)
        .output()
        .await
        .unwrap();
    let stdout = String::from_utf8(output.stdout).unwrap();
    assert!(
        output.status.success() &&
            stdout.lines().any(|s| s.starts_with("--- PASS: TestEtnaRecoveryQuorum (")),
        "{plan:?}: {stdout} {}",
        String::from_utf8_lossy(&output.stderr)
    );
    let mut traces = stdout.lines().filter_map(|s| s.strip_prefix("ETNA "));
    let rows: [[u64; 20]; 8] = serde_json::from_str(traces.next().unwrap()).unwrap();
    assert!(traces.next().is_none());
    assert!(rows.iter().all(|row| &row[..5] == plan));
    if stable {
        assert!(workers.try_join_next().is_none());
        workers.shutdown().await;
    } else {
        while let Some(done) = workers.join_next().await {
            done.unwrap();
        }
    }
    let mut applied = 0;
    let mut first = None;
    for (i, store) in stores.iter().enumerate() {
        let state = if stable {
            assert!(store.fatal_evidence().unwrap().is_none());
            store.load().unwrap().unwrap()
        } else {
            handshake::check_persisted_halt(fx, store, SUPERSEDED).await
        };
        if let Some(disk) = store.load_at(6).unwrap() {
            applied |= 1 << i;
            assert_eq!(disk, state);
            assert_eq!(first.get_or_insert(disk), &state);
        } else {
            assert_eq!(state, parent);
        }
    }
    assert_eq!(rows[7][13], applied);
    let mut trace: Vec<_> = rows.iter().map(|row| [row.as_slice(), &[0; 5]].concat()).collect();
    if !stable {
        let mut fresh = Vec::new();
        for (i, (source, engine)) in backends.into_iter().enumerate() {
            let l1 = MockL1::default();
            *l1.state() = std::mem::take(&mut *source.state());
            let dir = root.join(format!("fresh-{i}"));
            fresh.push(start_fresh(fx, &stores[i], &dir, l1, engine.reopen()).await);
        }
        for extra in follow_fresh(&mut fresh, &stores).await {
            let mut row = rows[7];
            row[5] = trace.len() as u64 + 1;
            trace.push([row.as_slice(), &extra].concat());
        }
    }
    let mut views = stdout.lines().filter_map(|s| s.strip_prefix("ETNA-VIEWS "));
    if let Some(old) = orphan {
        let samples: [[u64; 4]; 3] = serde_json::from_str(views.next().unwrap()).unwrap();
        println!("ETNA {}", json!([old, samples, trace]));
    } else {
        println!("ETNA {}", json!(trace));
    }
    assert!(views.next().is_none());
}

#[tokio::test]
#[ignore = "requires the stock CometBFT test built by recovery_quorum.py"]
async fn replay() {
    let fx = handshake::fixture();
    let mut native = vec![];
    for profile in [1, 2] {
        native.push(vec![profile, 4, 4, 4, 0]);
        for a in 1..=3 {
            for b in 0..=3 {
                for c in 0..=3 {
                    native.push(vec![profile, a, b, c, 0]);
                    if [a, b, c].iter().any(|&p| p == 1 || p == 2) {
                        native.push(vec![profile, a, b, c, 1]);
                    }
                    if a >= 2 && b >= 2 && c >= 2 {
                        native.push(vec![profile, a, b, c, 2]);
                        for order in 5..=9 {
                            native.push(vec![profile, a, b, c, order]);
                        }
                        if a == 3 {
                            native.push(vec![profile, a, b, c, 3]);
                            native.push(vec![profile, a, b, c, 4]);
                        }
                    }
                }
            }
        }
    }
    for plan in schedules(native) {
        let dir = tempfile::tempdir().unwrap();
        timeout(Duration::from_secs(30), compare(&fx, dir.path(), &plan, None))
            .await
            .expect("three-node timeout");
    }
}

#[tokio::test]
#[ignore = "requires the stock CometBFT test built by recovery_quorum.py"]
async fn replace_children() {
    let fx = handshake::fixture();
    let mut native = vec![];
    for power in [1, 2] {
        for old in [0, 1] {
            for [a, b, c, route] in [
                [1, 0, 0, 0],
                [1, 2, 2, 0],
                [2, 1, 0, 1],
                [3, 2, 2, 2],
                [3, 2, 2, 4],
                [3, 3, 3, 0],
                [3, 3, 3, 9],
                [4, 4, 4, 0],
            ] {
                native.push(vec![power, a, b, c, route, old]);
            }
        }
    }
    for mut plan in schedules(native) {
        let dir = tempfile::tempdir().unwrap();
        let old = plan.pop().unwrap();
        assert!(old <= 1);
        timeout(Duration::from_secs(30), compare(&fx, dir.path(), &plan, Some(old)))
            .await
            .expect("sibling replacement timeout");
    }
}
