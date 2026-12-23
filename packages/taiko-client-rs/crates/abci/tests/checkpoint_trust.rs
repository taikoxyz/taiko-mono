use std::{fs, process::Command, time::Duration};

use abci::app::trust::TrustPhase;
use alloy_primitives::B256;
use anyhow::{Context, Result, ensure};
use test_harness::{Devnet, DevnetSpec, InboxValues, wait_until};

const WAIT: Duration = Duration::from_secs(90);
const POLL: Duration = Duration::from_millis(100);

fn signed_height(devnet: &Devnet, node: usize) -> Result<u64> {
    Ok(devnet.signing_state(node)?["height"].as_str().context("signed height")?.parse()?)
}

async fn signs_above(devnet: &Devnet, node: usize, height: u64) -> Result<()> {
    wait_until("validator signature", WAIT, POLL, || async {
        Ok((signed_height(devnet, node)? > height).then_some(()))
    })
    .await
}

#[tokio::test(flavor = "multi_thread")]
#[ignore = "docker"]
async fn the_key_signs_only_while_the_app_runs() -> Result<()> {
    let mut devnet = Devnet::start(DevnetSpec::default()).await?;
    devnet.wait_for_height(0, 4, WAIT).await?;

    // A signature requested just before the crash may still finish.
    devnet.app_stop(0).await;
    tokio::time::sleep(Duration::from_millis(500)).await;
    let stopped = devnet.signing_state(0)?;
    tokio::time::sleep(Duration::from_secs(3)).await;
    assert_eq!(stopped, devnet.signing_state(0)?, "no signature without the app");
    devnet.app_start(0).await?;
    signs_above(&devnet, 0, signed_height(&devnet, 0)?).await?;
    devnet.stop().await
}

#[tokio::test(flavor = "multi_thread")]
#[ignore = "docker"]
async fn a_node_below_the_landed_checkpoint_never_signs() -> Result<()> {
    let mut devnet = Devnet::start(DevnetSpec::default()).await?;
    devnet.wait_for_height(0, 4, WAIT).await?;
    devnet.lander_pause().await;
    devnet.node_stop(0).await;
    let head = devnet.app_state(0)?.last_height;
    let before = devnet.signing_state(0)?;
    devnet
        .planter()
        .plant_inbox(&InboxValues {
            last_checkpoint: Some((head + 50, B256::repeat_byte(0x91))),
            checkpoint_comet_hash: Some(B256::repeat_byte(0x93)),
            ..Default::default()
        })
        .await?;
    // anvil finalizes latest-2; let the authenticated checkpoint become final.
    tokio::time::sleep(Duration::from_secs(4)).await;
    devnet.app_start(0).await?;
    devnet.cmt_restart(0).await?;
    tokio::time::sleep(Duration::from_secs(4)).await;
    let status = devnet.abci_status(0).await?;
    assert_eq!(status.trust_phase, TrustPhase::CatchingUp);
    assert_eq!(status.trust_target.context("checkpoint")?.height, head + 50);
    assert_eq!(before, devnet.signing_state(0)?);
    devnet.stop().await
}

#[tokio::test(flavor = "multi_thread")]
#[ignore = "docker"]
async fn a_replay_that_contradicts_the_landed_checkpoint_halts_unsigned() -> Result<()> {
    let mut devnet = Devnet::start(DevnetSpec::default()).await?;
    devnet.wait_for_height(0, 2, WAIT).await?;
    let saved = devnet.app_state(0)?.last_height;
    let target = saved + 2;
    devnet.wait_for_height(0, target + 4, WAIT).await?;
    devnet.lander_pause().await;
    devnet.node_stop(0).await;
    let before = devnet.signing_state(0)?;
    devnet
        .planter()
        .plant_inbox(&InboxValues {
            last_checkpoint: Some((target, B256::repeat_byte(0x92))),
            checkpoint_comet_hash: Some(B256::repeat_byte(0x94)),
            ..Default::default()
        })
        .await?;
    tokio::time::sleep(Duration::from_secs(4)).await;
    // Only the app's state is rolled back below the target; Comet's data and the signing state
    // stay intact.
    devnet.app_rollback(0, saved)?;
    devnet.app_start(0).await?;
    devnet.cmt_restart_begin(0)?;
    wait_until("checkpoint mismatch halt", WAIT, POLL, || async { Ok(devnet.app_halt(0)) }).await?;
    assert_eq!(before, devnet.signing_state(0)?);
    assert!(devnet.app_state(0)?.last_height < target, "mismatching target must never be durable");
    devnet.stop().await
}

#[tokio::test(flavor = "multi_thread")]
#[ignore = "docker"]
async fn a_validator_that_fell_behind_catches_up_before_it_signs() -> Result<()> {
    let spec = DevnetSpec { validators: 4, fallback_keys: 4, ..Default::default() };
    let mut devnet = Devnet::start(spec).await?;
    devnet.wait_for_height(3, 2, WAIT).await?;
    devnet.node_stop(3).await;
    let before = devnet.signing_state(3)?;
    let missed = devnet.wait_for_height(0, signed_height(&devnet, 3)? + 8, WAIT).await?;
    devnet.app_start(3).await?;
    devnet.cmt_restart_begin(3)?;
    wait_until("the key's next signature", WAIT, POLL, || async {
        // Read before the trust: the key may start as soon as the app trusts the chain.
        let state = devnet.signing_state(3)?;
        let Ok(status) = devnet.abci_status(3).await else { return Ok(None) };
        let ready = status.trust_phase == TrustPhase::Ready;
        ensure!(ready || state == before, "signed before the app trusted the chain");
        Ok((signed_height(&devnet, 3)? > missed).then_some(()))
    })
    .await?;
    devnet.stop().await
}

async fn kill_at_an_undecided_height(devnet: &mut Devnet) -> Result<u64> {
    devnet.wait_for_height(0, 3, WAIT).await?;
    devnet.node_stop(1).await;
    let devnet = &*devnet;
    let signed = wait_until("a signature at an undecided height", WAIT, POLL, || async {
        let signed = signed_height(devnet, 0)?;
        tokio::time::sleep(Duration::from_secs(2)).await;
        let head = devnet.cmt(0).latest_height().await?;
        Ok((signed == head + 1 && signed == signed_height(devnet, 0)?).then_some(signed))
    })
    .await?;
    devnet.cmt_kill(0);
    Ok(signed)
}

/// Starts CometBFT `node`, whose key signed the undecided height `signed` with other stores.
async fn never_signs_at_its_undecided_height(
    devnet: &Devnet,
    node: usize,
    signed: u64,
) -> Result<()> {
    let before = devnet.signing_state(node)?;
    devnet.cmt_restart(node).await?;
    devnet.wait_for_height(node, signed - 1, WAIT).await?;
    wait_until("the app's trust", WAIT, POLL, || async {
        Ok((devnet.abci_status(node).await?.trust_phase == TrustPhase::Ready).then_some(()))
    })
    .await?;
    tokio::time::sleep(Duration::from_secs(5)).await;
    assert_eq!(before, devnet.signing_state(node)?);
    assert_eq!(devnet.cmt(node).latest_height().await?, signed - 1);
    Ok(())
}

#[tokio::test(flavor = "multi_thread")]
#[ignore = "docker"]
async fn a_killed_validator_signs_again_at_its_undecided_height() -> Result<()> {
    let spec = DevnetSpec { validators: 2, fallback_keys: 2, ..Default::default() };
    let mut devnet = Devnet::start(spec).await?;
    let signed = kill_at_an_undecided_height(&mut devnet).await?;
    devnet.cmt_restart(0).await?;
    devnet.app_start(1).await?;
    devnet.cmt_restart(1).await?;
    devnet.wait_for_height(0, signed + 2, WAIT).await?;
    devnet.stop().await
}

#[tokio::test(flavor = "multi_thread")]
#[ignore = "docker"]
async fn a_moved_key_never_signs_at_its_undecided_height() -> Result<()> {
    let spec = DevnetSpec { validators: 3, fallback_keys: 2, ..Default::default() };
    let mut devnet = Devnet::start(spec).await?;
    let signed = kill_at_an_undecided_height(&mut devnet).await?;
    devnet.swap_keys(0, 2);
    devnet.app_start(1).await?;
    devnet.cmt_restart(1).await?;
    never_signs_at_its_undecided_height(&devnet, 2, signed).await?;

    devnet.swap_keys(0, 2);
    devnet.cmt_restart(0).await?;
    devnet.wait_for_height(0, signed + 2, WAIT).await?;
    devnet.stop().await
}

/// Restored stores lack the lock of the key's last signature, also after block sync has brought
/// them to the height below it.
#[tokio::test(flavor = "multi_thread")]
#[ignore = "docker"]
async fn a_key_with_restored_stores_never_signs_at_its_undecided_height() -> Result<()> {
    let spec = DevnetSpec { validators: 3, fallback_keys: 2, ..Default::default() };
    let mut devnet = Devnet::start(spec).await?;
    devnet.wait_for_height(0, 2, WAIT).await?;
    devnet.node_stop(0).await;
    let saved = devnet.app_state(0)?.last_height;
    let (data, copy) = (devnet.comet_home(0).join("data"), devnet.comet_home(0).join("copy"));
    ensure!(Command::new("cp").arg("-R").args([&data, &copy]).status()?.success(), "copy {data:?}");
    devnet.app_start(0).await?;
    devnet.cmt_restart(0).await?;
    devnet.wait_for_height(0, saved + 3, WAIT).await?;
    let signed = kill_at_an_undecided_height(&mut devnet).await?;

    // Land the head, so that the app trusts the chain only once block sync has reached it.
    devnet.lander_pause().await;
    let head = devnet.app_state(0)?;
    devnet
        .planter()
        .plant_inbox(&InboxValues {
            last_checkpoint: Some((head.last_height, head.parent.hash)),
            checkpoint_comet_hash: Some(head.last_comet_hash),
            ..Default::default()
        })
        .await?;
    // anvil finalizes latest-2; let the checkpoint become final.
    tokio::time::sleep(Duration::from_secs(4)).await;

    devnet.app_stop(0).await;
    devnet.app_rollback(0, saved)?;
    fs::remove_dir_all(&data)?;
    fs::rename(&copy, &data)?;
    devnet.app_start(0).await?;
    devnet.app_start(1).await?;
    devnet.cmt_restart(1).await?;
    never_signs_at_its_undecided_height(&devnet, 0, signed).await?;
    devnet.stop().await
}
