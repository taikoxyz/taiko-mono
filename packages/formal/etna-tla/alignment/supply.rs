//! Commit an ABCI prefix, replay the lander's observations against the same prefix,
//! then separate inclusion, finality, anchor adoption and the next inherited proposal.
use super::{
    exchange::{Poll, Prefix},
    *,
};
use crate::envelope::EtnaEnvelope;

// A successful landing appends a record. InboxStorage::slots supplies the
// new checkpoint and genesis. Keep the previous record under the same root.
fn success(l1: &MockL1, fx: &Fixture, old: &InboxStorage, new: &InboxStorage) -> RawL1Header {
    let prior = inbox::landing_record_slots(1);
    let parent = inbox::landing_record_slots(3)[0];
    let mut words = new.slots();
    words.iter_mut().find(|(k, _)| *k == parent).unwrap().1 = U256::from(1);
    words.extend(old.slots().into_iter().filter(|(k, _)| prior.contains(k)));
    let header = l1.insert_block(
        l1_header(69, Fixture::l1_timestamp(69)),
        inbox_words_state(fx.params.inbox, words),
    );
    for (height, previous, input) in [(0, 0, &fx.inbox), (1, 0, old), (3, 1, new)] {
        let slots = inbox::landing_record_slots(height);
        let witness = l1.state().states[&69].witness(fx.params.inbox, &slots);
        let proof =
            crate::l1::verify_account_witness(header.state_root(), &witness, &slots).unwrap();
        let record = inbox::LandingRecord::decode(slots.map(|k| proof.get(k).unwrap())).unwrap();
        assert!(record.valid_at(height, 0));
        assert_eq!((record.parent_height, record.generation), (previous, 0));
        assert_eq!(record.el_hash, input.last_checkpoint_hash);
        assert_eq!(record.comet_hash, input.last_checkpoint_comet_hash);
    }
    header
}

async fn start(dir: &std::path::Path) -> (Node, Fixture, Prefix) {
    let mut spec = GenesisSpec::new(1);
    spec.params.unsettled_limit = 2;
    let fx = Fixture::build(spec);
    let mut app = initialized(&fx, dir).await;

    let req1 = first_request(&mut app).await;
    let first = EtnaEnvelope::decode(&req1.txs[0]).unwrap();
    pressure::apply(&mut app, &first, &req1).await;
    let old = landed(&app, &fx, 1);
    advance(app.l1(), &fx, 65, &old, None);
    let second = propose(&mut app).await;
    let req2 = pressure::check(&mut app, &second, "back_pressure").await.unwrap();
    pressure::apply(&mut app, &second, &req2).await;
    app.refresh_trust().await.unwrap();
    assert!(app.trust.is_ready());
    assert_eq!(committed(&app), [41, 100, 40]);

    // X is the last permitted block. A peer presents the same checkpoint
    // under a newer anchor. The local builds from here use the ordinary policy.
    advance(app.l1(), &fx, 66, &old, None);
    let third = hand_envelope(&app, Some(fx.anchor_witness(app.l1(), 66)));
    let req3 = pressure::check(&mut app, &third, "back_pressure").await.unwrap();
    pressure::apply(&mut app, &third, &req3).await;
    assert_eq!(committed(&app), [42, 101, 40]);
    app.opts.anchor_interval = AppOptions::default().anchor_interval;
    app.opts.anchor_hold = AppOptions::default().anchor_hold;

    // Compute future pins in an isolated L1. The app cannot read them
    // until a poll reports the corresponding Inbox snapshot.
    let future = fx.l1();
    let new = landed(&app, &fx, 3);
    let state = app.state().unwrap();
    let prefix = Prefix {
        l1: fx.params.l1_chain_id,
        l2: fx.params.l2_chain_id,
        inbox: state.inbox,
        config: state.genesis.config_hash,
        generation: state.generation,
        chain_id: state.chain_id.clone(),
        headers: [
            state.anchor.hash,
            insert(&future, &fx, 67, &old, 0, None).hash(),
            insert(&future, &fx, 68, &old, 0, None).hash(),
            success(&future, &fx, &old, &new).hash(),
        ],
        blocks: [(first, req1), (second, req2), (third, req3)].map(|(env, request)| {
            let saved = app.store.load_at(env.block.header.number).unwrap().unwrap();
            assert_eq!(env.block.header.hash_slow(), saved.parent.hash);
            let comet = B256::from_slice(request.hash.as_bytes());
            assert_eq!(saved.last_comet_hash, comet, "stored Comet ID at {}", request.height);
            (env.encode(), comet)
        }),
    };
    (app, fx, prefix)
}

#[tokio::test(start_paused = true)]
#[ignore = "exports the prefix for the lander"]
async fn export() {
    let dir = tempfile::tempdir().unwrap();
    let (_, _, prefix) = start(dir.path()).await;
    println!("ETNA {}", serde_json::to_string(&prefix).unwrap());
}

fn import(app: &Node, fx: &Fixture, poll: &Poll, tip: &EtnaEnvelope, previous: u64) {
    let state = app.state().unwrap();
    assert_eq!((poll.parent, poll.height), (1, state.last_height));
    assert_eq!(poll.el, state.parent.hash);
    assert_eq!(poll.comet, state.last_comet_hash);
    assert_eq!(poll.state_root, tip.block.header.state_root);
    assert!((previous..=69).contains(&poll.latest));
    let (input, parent) = if poll.checkpoint == poll.height {
        assert_eq!((poll.receipt, poll.latest, poll.result), (69, 69, 3));
        (
            InboxStorage {
                last_checkpoint_comet_hash: poll.comet,
                ..fx.inbox_at_checkpoint(poll.height, poll.el)
            },
            poll.parent,
        )
    } else {
        assert_eq!(poll.checkpoint, poll.parent);
        assert_ne!(poll.result, 3);
        (landed(app, fx, poll.checkpoint), 0)
    };
    if poll.latest != previous {
        assert!(!app.l1().state().headers.contains_key(&poll.latest));
        if parent == 1 {
            success(app.l1(), fx, &landed(app, fx, parent), &input);
        } else {
            insert(app.l1(), fx, poll.latest, &input, parent, None);
        }
    }
    assert_eq!(app.l1().state().headers[&poll.latest].hash(), poll.pin);
    assert_eq!(
        fx.anchor_state(app.l1(), poll.latest).inbox.last_checkpoint_height,
        poll.checkpoint
    );
}

async fn observe(
    app: &mut Node,
    fx: &Fixture,
    latest: u64,
    mode: u64,
    action: u64,
    poll: Option<&Poll>,
) -> (Vec<u64>, Option<EtnaEnvelope>) {
    let finalized = app.l1().state().finalized;
    let peer = if action == 13 || poll.is_some_and(|p| p.checkpoint > p.parent) {
        pressure::peer_proposal(app, fx, latest).await
    } else {
        0
    };
    let (status, proposed, next) = if app.state().unwrap().last_height == 5 {
        (4, 0, None)
    } else {
        pressure::probe(app, fx, finalized).await
    };
    assert!(app.store.fatal_evidence().unwrap().is_none());
    let [head, number, cut] = committed(app);
    // The two padding blocks while the proof is pending map to no new
    // model checkpoint. Only the finalized success provides a fresh pin.
    let anchor = match number - 35 {
        66 => 101,
        69 => 103,
        n => panic!("unexpected anchor {n}"),
    };
    let checkpoint = |n| fx.anchor_state(app.l1(), n).inbox.last_checkpoint_height + 39;
    let mut row = vec![mode, action];
    row.extend(poll.map_or([0; 9], |p| {
        [p.reply, p.reads, p.proofs, p.sends, p.held, p.result, p.receipt, p.latest, p.checkpoint]
    }));
    row.extend([
        status,
        head,
        anchor,
        cut,
        checkpoint(latest),
        checkpoint(finalized),
        proposed,
        peer,
    ]);
    (row, next)
}

#[tokio::test(start_paused = true)]
#[ignore = "requires observations from the staged lander"]
async fn consume() {
    let path = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("supply.json");
    let (prefix, cases): (Prefix, Vec<(u64, Vec<Poll>)>) =
        serde_json::from_slice(&std::fs::read(path).unwrap()).unwrap();
    let tip = EtnaEnvelope::decode(&prefix.blocks[2].0).unwrap();
    for (mode, polls) in cases {
        let dir = tempfile::tempdir().unwrap();
        let (mut app, fx, actual) = start(dir.path()).await;
        assert_eq!(prefix, actual);
        let mut latest = 66;
        let mut rows = vec![observe(&mut app, &fx, latest, mode, 11, None).await.0];
        for poll in polls {
            import(&app, &fx, &poll, &tip, latest);
            latest = poll.latest;
            rows.push(observe(&mut app, &fx, latest, mode, 12, Some(&poll)).await.0);
        }
        if latest == 69 {
            app.l1().set_finalized(latest);
            let (row, mut prepared) = observe(&mut app, &fx, latest, mode, 13, None).await;
            rows.push(row);
            for _ in 0..2 {
                let env = prepared.take().unwrap();
                let req = pressure::check(&mut app, &env, "back_pressure").await.unwrap();
                pressure::apply(&mut app, &env, &req).await;
                let (row, next) = observe(&mut app, &fx, latest, mode, 14, None).await;
                rows.push(row);
                prepared = next;
            }
        }
        println!("ETNA {}", serde_json::to_string(&rows).unwrap());
    }
}
