//! Check two real ABCI applications at a shared height while one is awaiting the EL.
use super::*;
use crate::{
    config::SwitchConfig,
    engine::PayloadVerdict,
    server::{AbciHandler, serve_with},
    test_utils::{commit_info, test_key},
};
use alloy_primitives::Address;
use etna_core::comet::validators::Validators;
use roster_wire::Roster;
use serde_json::json;
use std::{future::poll_fn, pin::pin, task::Poll, time::Duration};
use tendermint::block::BlockIdFlag;
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::UnixListener,
    time::timeout,
};

// Only A signs the first three heights. The second snapshot adds B
// two heights later. Always use the previous committee for LastCommit.
async fn prefix(fx: &Fixture, dir: &Path, power: u64, roster: Option<&Roster>) -> Node {
    let mut app = initialized(fx, dir).await;
    let fork = fx.params.switch.as_ref().unwrap().fork_timestamp;
    app.l1().state().etna_fork_time = Some((fx.params.inbox, fork));
    let boundary = fx.genesis.genesis_height + 2;
    if let Some(r) = roster {
        let env = propose(&mut app).await;
        let extra = crate::rules::decode_extra_data(&env.block.header.extra_data).unwrap();
        assert_eq!((extra.generation, extra.miss_bitmap), (0, 0));
        r.install(&app, boundary - 1, extra.miss_bitmap, env.block.header.hash_slow());
        let (response, req) = judge(&mut app, &env).await;
        assert_eq!(response, response::ProcessProposal::Accept);
        assert!(decide(&mut app, &req).await.validator_updates.is_empty());
        assert_eq!(app.state().unwrap().next_validators, fx.fallback_keys.validator_set());
        assert_eq!(
            app.state().unwrap().signers.after,
            crate::store::SignerStatus::min_total_stake_max(&fx.fallback_keys)
        );
    } else {
        step(&mut app).await;
    }
    for (h, pin) in [(boundary, 65), (boundary + 1, 66)] {
        let b_power = if h == boundary || roster.is_some() { power } else { 2 };
        let mut members = vec![(test_key(1), 1), (test_key(2), b_power)];
        members.sort();
        let target = InboxStorage { min_total_stake: U256::from(1), ..landed(&app, fx, h - 1) };
        insert(app.l1(), fx, pin, &target, h - 2, None);
        app.l1().set_finalized(pin);
        let env = hand_envelope(&app, Some(fx.anchor_witness(app.l1(), pin)));
        let hash = env.block.header.hash_slow();
        if let Some(r) = roster {
            let extra = crate::rules::decode_extra_data(&env.block.header.extra_data).unwrap();
            assert_eq!((extra.generation, extra.miss_bitmap), (0, 0));
            r.install(&app, h, extra.miss_bitmap, hash);
        } else {
            app.engine().set_staking_words(
                hash,
                app.params.staking,
                &signers::snapshot(h, b_power + 1, &members),
            );
        }
        let mut p = process_req(&app, h, bft_time(&app), vec![env.encode()]);
        p.proposed_last_commit =
            Some(commit_info(&fx.fallback_keys.validator_set(), &[BlockIdFlag::Commit]));
        assert_eq!(process(&mut app, p.clone()).await, response::ProcessProposal::Accept);
        let result = decide(&mut app, &p).await;
        let delta =
            if h == boundary || b_power != power { vec![(test_key(2), b_power)] } else { vec![] };
        assert_eq!(finalize::updates_of(&result), delta);
        assert_eq!(app.state().unwrap().next_validators, members);
        if let Some(r) = roster {
            r.check(app.state().unwrap(), h);
        }
    }
    read_record(&mut app, false, boundary, 66).await.unwrap();
    assert!(app.trust.is_ready(), "{:?}", app.trust.reason);
    app
}

struct Participant {
    app: Node,
    gate: Option<UnixListener>,
    cold: bool,
    x: B256,
    y: B256,
    height: u64,
    roster: Option<Arc<Roster>>,
    next: Option<successor::NextBlock>,
    probe: Option<limit::Probe>,
    progress: Option<progress::Probe>,
}

// Suspend the original future only after the failed newPayload and
// committed-head lookup. The other ABCI server keeps processing calls.
async fn wait_for_peer(
    app: &mut Node,
    gate: &UnixListener,
    req: Request,
    x: B256,
) -> Result<Response, AbciError> {
    use EngineCall::{HeaderByNumber, NewPayload};
    let engine = app.engine.clone();
    let store = app.store.clone();
    let parent = app.state().unwrap().clone();
    engine.state().new_payload_script.push_back(Ok(PayloadVerdict::Syncing));
    let mut call = pin!(app.handle(req));
    poll_fn(|cx| {
        assert!(call.as_mut().poll(cx).is_pending(), "X answered before the EL retry");
        if engine.calls().ends_with(&[NewPayload(x), HeaderByNumber(parent.last_height)]) {
            Poll::Ready(())
        } else {
            Poll::Pending
        }
    })
    .await;
    assert!(engine.state().new_payload_script.is_empty());
    let (mut channel, _) = gate.accept().await.unwrap();
    channel.write_u8(b'P').await.unwrap();
    assert_eq!(channel.read_u8().await.unwrap(), b'R');
    assert_eq!(store.load().unwrap().as_ref(), Some(&parent));
    call.await
}

impl AbciHandler for Participant {
    async fn handle_request(&mut self, req: Request) -> Result<Response, AbciError> {
        let app = &mut self.app;
        if let Some(probe) = &mut self.probe &&
            app.state().unwrap().last_height == 132 &&
            !matches!(&req, Request::Echo(e) if e.message == "header")
        {
            return probe.handle(app, req).await;
        }
        if let Some(progress) = &mut self.progress &&
            app.state().unwrap().last_height >= 132 &&
            !matches!(&req, Request::Echo(e) if e.message == "header")
        {
            return progress.handle(app, req, self.roster.as_deref().unwrap()).await;
        }
        if let Some(next) = &mut self.next &&
            app.state().unwrap().last_height >= self.height
        {
            return next.handle(app, req, self.roster.as_deref()).await;
        }
        match &req {
            Request::Flush | Request::PrepareProposal(_) => app.handle(req).await,
            Request::ProcessProposal(p) => {
                let hash = p.hash;
                let parent = app.state().unwrap().clone();
                app.engine().state().calls.clear();
                let (reply, expected) = if let Some(gate) = self.gate.take() {
                    (wait_for_peer(app, &gate, req, self.x).await?, self.x)
                } else {
                    assert!(!self.cold);
                    (app.handle(req).await?, self.y)
                };
                assert!(matches!(
                    reply,
                    Response::ProcessProposal(response::ProcessProposal::Accept)
                ));
                let cached = app.verdicts.get(&hash).unwrap();
                assert_eq!(cached.block.header.hash_slow(), expected);
                let payloads: Vec<_> = app
                    .engine()
                    .calls()
                    .into_iter()
                    .filter_map(|call| match call {
                        EngineCall::NewPayload(block) => Some(block),
                        _ => None,
                    })
                    .collect();
                assert_eq!(
                    payloads,
                    if expected == self.x { vec![self.x, self.x] } else { vec![self.y] }
                );
                assert!(app.pending.is_none());
                assert_eq!(app.store.load().unwrap().as_ref(), Some(&parent));
                Ok(reply)
            }
            Request::FinalizeBlock(p) => {
                let hash = p.hash;
                assert_eq!(app.verdicts.get(&hash).is_none(), self.cold);
                let parent = app.state().unwrap().clone();
                app.engine().state().calls.clear();
                let reply = app.handle(req).await?;
                let Response::FinalizeBlock(ref block) = reply else { unreachable!() };
                assert_eq!(block.app_hash.as_bytes(), self.y.as_slice());
                if self.roster.is_some() {
                    assert!(block.validator_updates.is_empty());
                } else {
                    assert_eq!(finalize::updates_of(block), [(test_key(2), 0)]);
                }
                let writes: Vec<_> = app
                    .engine()
                    .calls()
                    .into_iter()
                    .filter(|call| {
                        matches!(call, EngineCall::NewPayload(_) | EngineCall::Forkchoice { .. })
                    })
                    .collect();
                let mut expected = Vec::new();
                if self.cold {
                    expected.push(EngineCall::NewPayload(self.y));
                }
                expected.push(EngineCall::Forkchoice {
                    head: self.y,
                    safe: self.y,
                    finalized: parent.anchor.inbox.last_checkpoint_hash,
                });
                assert_eq!(writes, expected);
                let pending = app.pending.as_ref().unwrap();
                if let Some(roster) = &self.roster {
                    roster.check(pending, self.height);
                } else {
                    assert_eq!(pending.next_validators, [(test_key(1), 1)]);
                }
                assert_eq!(pending.last_comet_hash.as_slice(), hash.as_bytes());
                assert_eq!(pending.parent.hash, self.y);
                assert_eq!(pending.anchor, parent.anchor);
                assert_eq!(app.store.load().unwrap().as_ref(), Some(&parent));
                Ok(reply)
            }
            Request::Commit => {
                let pending = app.pending.clone().unwrap();
                let reply = app.handle(req).await?;
                assert!(app.pending.is_none() && app.verdicts.0.is_empty());
                assert_eq!(app.store.load_at(self.height).unwrap().as_ref(), Some(&pending));
                assert_eq!(app.state(), Some(&pending));
                let header = app.engine().state().chain[&self.height].clone();
                assert_eq!(header.hash_slow(), self.y);
                let extra = crate::rules::decode_extra_data(&header.extra_data).unwrap();
                assert_eq!((extra.generation, extra.miss_bitmap), (0, 0));
                Ok(reply)
            }
            _ => panic!("unexpected consensus request {req:?}"),
        }
    }
}

pub(super) fn fixture(genesis: u64) -> Fixture {
    let mut spec = GenesisSpec::new(1);
    spec.genesis_height = genesis;
    spec.params.unsettled_limit = 4;
    let mut fx = Fixture::build(spec);
    fx.params.switch = Some(SwitchConfig {
        unzen_inbox: Address::with_last_byte(1),
        fork_timestamp: fx.el_chain.last().unwrap().timestamp + 1,
        signal_service_implementation: Address::with_last_byte(2),
        staking_implementation: Address::with_last_byte(3),
    });
    fx
}

#[tokio::test]
#[ignore = "requires the stock CometBFT TestEtnaLateWire binary"]
async fn replay() {
    let fx = fixture(38);
    for case in schedules(vec![vec![2, 2], vec![3, 2], vec![3, 3], vec![3, 4]]) {
        let [power, route]: [u64; 2] = case.try_into().unwrap();
        let dir = tempfile::tempdir().unwrap();
        compare(&fx, dir.path(), power, route, Tail::Stop, None).await;
    }
}

pub(super) enum Tail {
    Stop,
    Together(u64),
    Ahead(u64),
    CatchUp(u64),
    Limit { path: u64, first: u64 },
    Progress { path: u64, schedule: u64 },
}

pub(super) async fn compare(
    fx: &Fixture,
    root: &Path,
    power: u64,
    route: u64,
    tail: Tail,
    roster: Option<Arc<Roster>>,
) {
    let height = fx.genesis.genesis_height + 4;
    let a = prefix(fx, &root.join("a"), power, roster.as_deref()).await;
    let b = prefix(fx, &root.join("b"), power, roster.as_deref()).await;
    let parent = a.state().unwrap();
    assert_eq!(b.state(), Some(parent));
    assert_eq!((parent.last_height, parent.anchor.number), (height - 1, 66));
    let input = InboxStorage { min_total_stake: U256::from(1), ..landed(&a, fx, height - 2) };
    insert(a.l1(), fx, 67, &input, height - 3, None);
    a.l1().set_finalized(67);
    let x = hand_envelope(&a, Some(fx.anchor_witness(a.l1(), 67)));
    let y = hand_envelope(&b, None);
    let x_el = x.block.header.hash_slow();
    let y_el = y.block.header.hash_slow();
    assert_ne!(x_el, y_el);
    let current = a.store.load_at(height - 2).unwrap().unwrap();
    let current = Validators::from_members(&current.next_validators).unwrap().hash();
    let next = process_req(&a, height, bft_time(&a), vec![]).next_validators_hash;
    let (left, right) = (a.store.clone(), b.store.clone());
    let finality = match tail {
        Tail::Limit { first, .. } => {
            assert!((1..=2).contains(&first));
            first
        }
        _ => 0,
    };
    let progress = match tail {
        Tail::Progress { schedule, .. } => {
            assert!((1..=10).contains(&schedule));
            schedule
        }
        _ => 0,
    };
    let (delivery, ahead, catch_up) = match tail {
        Tail::Stop => (None, 0, 0),
        Tail::Together(delivery) => (Some(delivery), 0, 0),
        Tail::Ahead(n) => {
            assert!(roster.is_some() && power == 3 && (1..=2).contains(&n));
            (None, n, 0)
        }
        Tail::CatchUp(order) |
        Tail::Limit { path: order, .. } |
        Tail::Progress { path: order, .. } => {
            assert!(roster.is_some() && power == 3 && (1..=4).contains(&order));
            (None, 2, order)
        }
    };
    let pin = (delivery.is_some() || ahead > 0)
        .then(|| successor::fresh_pin(if progress == 0 { 1 } else { 2 }));
    for app in [&a, &b] {
        if let Some(r) = &roster {
            r.install(app, height, 0, y_el);
        } else {
            app.engine().set_staking_words(
                y_el,
                fx.params.staking,
                &signers::snapshot(height, 1, &[(test_key(1), 1)]),
            );
        }
        if let Some(number) = pin {
            insert(app.l1(), fx, number, &input, height - 3, None);
            if roster.is_none() {
                successor::prepare_seat(app, fx, y_el);
            }
        }
    }
    let peer_path = root.join("peer.sock");
    let peer = format!("unix://{}", peer_path.display());
    let control = root.join("gate.sock");
    let gate = UnixListener::bind(&control).unwrap();
    let fixture = json!({
        "mode": power, "route": route, "delivery": delivery, "ahead": ahead,
        "catchUp": catch_up, "finality": finality, "progress": progress,
        "chain": fx.request.chain_id.to_string(),
        "profile": roster.as_ref().map_or(0, |r| r.profile), "current": current.as_bytes(),
        "time": bft_time(&a), "peer": peer, "control": control,
        "parentHash": parent.parent.hash.as_slice(), "parentID": parent.last_comet_hash.as_slice(),
        "next": next.as_bytes(), "x": x.encode().as_ref(), "y": y.encode().as_ref(),
        "xEL": x_el.as_slice(), "yEL": y_el.as_slice(),
    });
    let participant = |app, gate, cold, is_a| Participant {
        app,
        gate,
        cold,
        x: x_el,
        y: y_el,
        height,
        roster: roster.clone(),
        next: pin.map(|number| successor::NextBlock::new(number, height - 2)),
        probe: (finality != 0).then(|| limit::Probe::new(fx, pin.unwrap())),
        progress: (progress != 0)
            .then(|| progress::Probe::new(fx, pin.unwrap(), catch_up, progress, is_a)),
    };
    let first = participant(a, Some(gate), route == 3, true);
    let second = participant(b, None, false, false);
    let run = async {
        while !peer_path.exists() {
            tokio::task::yield_now().await;
        }
        ballot::run(first, root, fixture, "./etna-wire.test", "TestEtnaLateWire").await;
    };
    tokio::select! {
        stopped = serve_with(second, &peer, |msg: &str| panic!("{msg}")) =>
            panic!("peer ABCI stopped: {stopped:?}"),
        result = timeout(Duration::from_secs(30), run) => result.expect("two-node timeout"),
    }
    let result = left.load_at(height).unwrap().unwrap();
    assert_eq!(right.load_at(height).unwrap().as_ref(), Some(&result));
    assert_eq!((result.last_height, result.parent.hash, result.anchor.number), (height, y_el, 66));
    let tip = left.load().unwrap().unwrap();
    let peer_tip = right.load().unwrap().unwrap();
    if ahead > 0 {
        let extra = if progress == 0 { 0 } else { 2 };
        assert_eq!(peer_tip.last_height, height + ahead + extra);
        if catch_up == 0 {
            assert_eq!(tip, result);
            assert!(left.load_at(height + 1).unwrap().is_none());
        } else {
            assert_eq!(tip, peer_tip);
        }
        for h in height + 1..=height + ahead + extra {
            let state = right.load_at(h).unwrap().unwrap();
            if catch_up != 0 {
                assert_eq!(left.load_at(h).unwrap().as_ref(), Some(&state));
            }
            let advance = h.saturating_sub(height + ahead);
            assert_eq!(state.anchor.number, pin.unwrap() + advance);
            assert_eq!(state.anchor.inbox.last_checkpoint_height, height - 2 + advance);
            roster.as_ref().unwrap().check(&state, h);
        }
    } else if let Some(number) = pin {
        assert_eq!(tip, peer_tip);
        assert_eq!((tip.last_height, tip.anchor.number), (height + 1, number));
    } else {
        assert_eq!(tip, peer_tip);
        assert_eq!(tip, result);
    }
    for store in [left, right] {
        assert!(store.fatal_evidence().unwrap().is_none());
    }
}
