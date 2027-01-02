//! Stop one validator after the fallback decision, then rejoin around the return to candidates.

use super::*;

// Keep the validator's ABCI store at 137 while its peers commit. Rejoin
// before the next landing and check the queued set on the restored node.
async fn rejoin(net: &mut Devnet, node: usize, h: u64, pin: u64, hold: Duration) -> Result<()> {
    net.app_start(node).await?;
    net.cmt_restart(node).await?;
    let next = wait_until("restored validator at H+1", WAIT, POLL, || async {
        check_apps(net)?;
        Ok(Some(net.cmt(node).signing_set(h + 1).await?))
    })
    .await?;
    assert_eq!(next, net.cmt(0).signing_set(h + 1).await?);
    assert_eq!(stop_at_limit(net, h - 12, pin, hold).await?, h);
    assert_eq!(net.app_state(node)?, net.app_state(0)?);
    Ok(())
}

// Read the vote in the successor, including at the last observed height.
// Check the canonical RPC view and last commit on the returning node too.
pub(super) async fn confirmed(net: &Devnet, node: usize, h: u64, members: &Set) -> Result<bool> {
    confirmed_by(net, node, h, members, node).await
}

// An offline signer cannot serve its own successor. Use another live
// node and still compare two distinct copies of the canonical commit.
pub(super) async fn confirmed_by(
    net: &Devnet,
    node: usize,
    h: u64,
    members: &Set,
    peer: usize,
) -> Result<bool> {
    let mut votes = None;
    for i in [usize::from(peer == 0), peer] {
        let cmt = net.cmt(i);
        ensure!(cmt.latest_height().await? > h, "no successor at {h} on node {i}");
        let block = cmt.call("block", &[("height", (h + 1).to_string())]).await?;
        let commit = cmt.call("commit", &[("height", h.to_string())]).await?;
        assert_eq!(commit["canonical"], true);
        let last = &block["block"]["last_commit"];
        assert_eq!(last["height"], h.to_string());
        assert_eq!(last, &commit["signed_header"]["commit"]);
        let signed = weighted_commit(net, i, h, members).await?;
        if let Some(previous) = &votes {
            assert_eq!(previous, &signed);
        }
        votes = Some(signed);
    }
    Ok(votes.unwrap().contains(&net.keys()[node].pubkey().address()))
}

async fn check(node: usize, restart: u64) -> Result<()> {
    assert!(matches!((node, restart), (3, 138..=140) | (5, 140)));
    let spec = DevnetSpec {
        validators: 6,
        fallback_keys: 4,
        timeout_commit_ms: 400,
        ..Default::default()
    };
    let hold = spec.stall_hold();
    let mut net = Devnet::start(spec).await?;
    assert_eq!(net.params().unsettled_limit, 12);
    let sets = Committees::register(&net).await?;
    bridge_checkpoints(&mut net, 120).await?;
    let minimum = |h| if h == 137 { U256::MAX } else { sets.unit * U256::from(8) };
    let mut tips = Vec::new();
    for h in 136..=144 {
        let threshold = matches!(h, 137 | 138).then(|| minimum(h));
        let pin = land_with_minimum(&net, h - 12, threshold).await?;
        let offline = h > 137 && h <= restart;
        let head = stop_with_nodes(&net, h - 12, pin, hold, offline.then_some(node)).await?;
        assert_eq!(head, h);
        if h == 137 {
            net.node_stop(node).await;
        }
        let tip = net.app_state(node)?.last_height;
        assert_eq!(tip, if offline { 137 } else { h });
        tips.push(tip);
        if h == restart {
            rejoin(&mut net, node, h, pin, hold).await?;
        }
    }

    // All six histories are still retained. sample checks the exact key
    // powers, per-key updates, raw snapshot, thresholds and block hashes.
    let key = net.keys()[node].pubkey();
    let seat = sets.bonds[node - 2].seat;
    let mut rows = Vec::new();
    let mut first = 0;
    let mut candidate_return = false;
    for h in 137..=143 {
        let [_, _, _, threshold, signing, following, queued, updates, checkpoint, _, _] =
            sets.sample(&net, 0, h, minimum(h), false).await?;
        let members = net.cmt(0).signing_set(h).await?;
        let weight = members.iter().find(|(id, _)| *id == key).map_or(0, |(_, w)| *w);
        let total: u128 = members.iter().map(|(_, w)| u128::from(*w)).sum();
        assert!(3 * u128::from(weight) < total, "offline voting power at {h}");
        // sample has matched the full roster, so a candidate's normalized
        // power is its two minimum-stake units.
        let power = if weight == 0 { 0 } else { signing };
        let signed = confirmed(&net, node, h, &members).await?;
        if h == 137 {
            ensure!(signed, "missing pre-stop precommit at {h} from node {node}");
        } else if h <= restart {
            ensure!(!signed, "offline precommit at {h} from node {node}");
        } else if first == 0 && signed {
            first = h;
        }
        candidate_return |= h > restart && signed && signing == 2;
        let successor = Store::new(net.app_data_dir(0)).load_at(h + 1)?.context("successor")?;
        let at = BlockId::hash_canonical(successor.parent.hash);
        let count = sets.staking.miss_count(seat, at).await?;
        let bitmap = extra_data_of(&net.l2_provider(0), h + 1).await?.miss_bitmap;
        let bit = bitmap & (1u128 << seat) != 0;
        assert_eq!(bit, weight != 0 && !signed);
        rows.push([
            node as u64,
            restart,
            h,
            checkpoint,
            threshold,
            signing,
            following,
            queued,
            updates,
            power,
            tips[h as usize - 136],
            u64::from(signed),
            u64::from(bit),
            u64::from(count),
            first,
        ]);
    }
    sets.sample(&net, 0, 144, minimum(144), true).await?;
    ensure!(candidate_return, "no confirmed candidate vote for node {node} after {restart}");
    net.stop().await?;
    println!("ETNA {}", serde_json::to_string(&rows)?);
    Ok(())
}

#[tokio::test(flavor = "multi_thread")]
#[ignore = "docker"]
async fn driven() -> Result<()> {
    let (node, restart) = serde_json::from_str(&env::var("ETNA_HANDOVER")?)?;
    check(node, restart).await
}

#[tokio::test(flavor = "multi_thread")]
#[ignore = "docker"]
async fn before_fallback() -> Result<()> {
    check(3, 138).await
}

#[tokio::test(flavor = "multi_thread")]
#[ignore = "docker"]
async fn shared_early() -> Result<()> {
    check(3, 139).await
}

#[tokio::test(flavor = "multi_thread")]
#[ignore = "docker"]
async fn shared_late() -> Result<()> {
    check(3, 140).await
}

#[tokio::test(flavor = "multi_thread")]
#[ignore = "docker"]
async fn candidate_late() -> Result<()> {
    check(5, 140).await
}
