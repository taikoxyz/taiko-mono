//! Observe the last precommit before an outage and follow its charge across two full stores.

use alloy_primitives::B256;

use super::*;
use delivery::Delivery;

const STOP: u64 = 226;

struct Observation {
    counted: bool,
    receipts: [u64; 2],
    successor: AppState,
}

// The relay receipt proves handoff to a reactor. Only the successor can
// tell us whether the signed vote was part of the canonical commit.
async fn decision(
    net: &Devnet,
    run: &Run,
    delivery: &Delivery,
    members: &Set,
) -> Result<(bool, serde_json::Value, AppState)> {
    let h = STOP + 1;
    let counted = handover_delay::confirmed_by(net, run.target, STOP, members, 1).await?;
    let state = net.app_state(0)?;
    assert_eq!(state.last_height, h);
    assert_eq!(net.app_state(run.target)?.last_height, STOP);
    let mut ballot = None;
    for peer in [0, 1] {
        let cmt = net.cmt(peer);
        assert_eq!(net.app_state(peer)?, state);
        assert_eq!(comet_hash(net, peer, h).await?, state.last_comet_hash);
        let validators = cmt
            .call("validators", &[("height", STOP.to_string()), ("per_page", "100".into())])
            .await?;
        let index = vote_index(&validators, STOP, members, net.keys()[run.target].pubkey())?;
        let block = cmt.call("block", &[("height", h.to_string())]).await?;
        let last = &block["block"]["last_commit"];
        let hash = last["block_id"]["hash"].as_str().context("ballot block")?.parse::<B256>()?;
        assert_eq!(hash, delivery.hash);
        assert_eq!(last["round"], delivery.round);
        let votes = last["signatures"].as_array().context("successor signatures")?;
        assert_eq!(votes.len(), members.len());
        let flag = votes[index]["block_id_flag"].as_u64().context("precommit flag")?;
        assert!(matches!(flag, 1..=3));
        assert_eq!(counted, flag == 2);
        if let Some(other) = &ballot {
            assert_eq!(other, last);
        }
        ballot = Some(last.clone());
    }
    let seat = run.target_bond().seat;
    let bitmap = extra_data_of(&net.l2_provider(0), h).await?.miss_bitmap;
    assert_eq!(bitmap & (1u128 << seat) != 0, !counted);
    let at = BlockId::hash_canonical(state.parent.hash);
    assert_eq!(u64::from(run.sets.staking.miss_count(seat, at).await?), u64::from(!counted));
    Ok((counted, ballot.context("missing ballot")?, state))
}

async fn drive(net: &mut Devnet, run: &Run, hold: Duration, direct: bool) -> Result<Observation> {
    peers(net, run.window().0, STOP).await?;
    let members = net.cmt(0).signing_set(STOP).await?;
    let next = net.cmt(0).signing_set(STOP + 1).await?;
    assert_eq!(members, run.sets.candidate);
    assert_eq!(next, members);
    let delivery = Delivery::observe(net, STOP, run.target, direct).await?;
    assert_eq!(delivery.relay(net, &next, false).await?, (1, u64::from(direct)));

    net.node_stop(run.target).await;
    let pin = land(net, STOP - 11).await?;
    assert_eq!(stop_with_nodes(net, STOP - 11, pin, hold, Some(run.target)).await?, STOP + 1);
    let (_, before) = delivery.relay(net, &next, false).await?;
    let first = decision(net, run, &delivery, &members).await?;
    ensure!(direct || !first.0, "held precommit counted");
    if !direct {
        Delivery::release(net, STOP)?;
    }
    let (_, after) = delivery.relay(net, &next, true).await?;
    assert_eq!([before, after], [u64::from(direct), 1]);
    assert_eq!(decision(net, run, &delivery, &members).await?, first);
    let (counted, _, successor) = first;
    run.drive_offline(net, hold).await?;
    Ok(Observation { counted, receipts: [before, after], successor })
}

async fn check_charge(target: usize, direct: u64) -> Result<()> {
    assert!(matches!(target, 4 | 5) && direct <= 1);
    let (run, mut net, hold) = setup(STOP, target).await?;
    assert_eq!(net.params().unsettled_limit, 12);
    Delivery::arm(&net, STOP, target, direct == 1)?;
    bridge_checkpoints(&mut net, STOP - 16).await?;
    let pin = land(&net, STOP - 12).await?;
    assert_eq!(stop_at_limit(&net, STOP - 12, pin, hold).await?, STOP);

    let store = Store::new(net.app_data_dir(0));
    let (observed, history) =
        tokio::try_join!(drive(&mut net, &run, hold, direct == 1), capture(store, run.window()),)?;
    let successor = history.iter().find(|s| s.last_height == STOP + 1).context("successor")?;
    assert_eq!(successor, &observed.successor);
    let effective_stop = STOP - u64::from(!observed.counted);
    let penalties = run.verify(&net, &history, effective_stop).await?;
    confirm_precommit(&net, target, (386..=388).collect()).await?;
    net.stop().await?;

    // Both observations name the same immutable successor, whose state
    // and ballot were read on both sides of the relay release.
    let mut rows = Vec::new();
    for row in penalties {
        let mut fields = [0; 17];
        fields[..2].copy_from_slice(&[target as u64, direct]);
        fields[4..].copy_from_slice(&row);
        if row[0] == STOP + 1 {
            assert_eq!(row[1], u64::from(!observed.counted));
            for (i, receipt) in observed.receipts.into_iter().enumerate() {
                fields[2] = i as u64 + 1;
                fields[3] = receipt;
                rows.push(fields);
            }
        } else {
            rows.push(fields);
        }
    }
    assert_eq!(rows.len(), 46);
    println!("ETNA {}", serde_json::to_string(&rows)?);
    Ok(())
}

#[tokio::test(flavor = "multi_thread")]
#[ignore = "docker"]
async fn driven() -> Result<()> {
    let (node, direct) = serde_json::from_str(&env::var("ETNA_CHARGE_INPUTS")?)?;
    check_charge(node, direct).await
}

#[tokio::test(flavor = "multi_thread")]
#[ignore = "docker"]
async fn held() -> Result<()> {
    check_charge(5, 0).await
}

#[tokio::test(flavor = "multi_thread")]
#[ignore = "docker"]
async fn prompt() -> Result<()> {
    check_charge(5, 1).await
}
