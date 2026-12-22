//! A short L1 finality pause permits progress. An expired anchor stops L2 until L1 resumes.

use std::{
    collections::BTreeSet,
    time::{Duration, Instant},
};

use abci::l1::layout::inbox;
use alloy_eips::{BlockId, BlockNumberOrTag};
use alloy_primitives::U256;
use alloy_provider::Provider;
use anyhow::{Context, anyhow, ensure};
use test_harness::{
    Devnet, DevnetSpec, Fatal, anchor_of, anvil_request, finalized_number, mine_l1_blocks,
    wait_until,
};

#[tokio::test(flavor = "multi_thread")]
#[ignore = "docker"]
async fn a_paused_l1_does_not_stop_the_chain() -> anyhow::Result<()> {
    let started = Instant::now();
    let spec = DevnetSpec { unsettled_limit: 18, ..Default::default() };
    let devnet = Devnet::start(spec.clone()).await?;
    let target = 21;
    let l1 = devnet.l1();
    let l2 = devnet.l2_provider(0);

    let pause_at = target - 7;
    wait_until("the pause point", Duration::from_secs(90), Duration::from_millis(250), || async {
        Ok((devnet.cmt(0).latest_height().await? >= pause_at).then_some(()))
    })
    .await?;
    devnet.l1_pause().await?;
    tokio::time::sleep(Duration::from_millis(1500)).await;
    let frozen = finalized_number(l1).await?;
    let slot = U256::from_be_bytes(inbox::slot(inbox::LAST_CHECKPOINT_HEIGHT).0);
    let landed =
        l1.get_storage_at(devnet.params().inbox, slot).block_id(BlockId::number(frozen)).await?;
    let landed = u64::try_from(landed)?;
    let status = devnet.abci_status(0).await?;
    eprintln!(
        "L1 paused at finalized {frozen} (lastCheckpoint {landed}), CometBFT height {} \
         (anchored lastCheckpoint {}), after {:?}",
        status.head,
        status.last_checkpoint_height,
        started.elapsed()
    );
    ensure!(status.head < target, "the chain reached the target before L1 paused");
    let limit = devnet.params().unsettled_limit;
    ensure!(
        landed + limit > target,
        "back-pressure would stop the chain at {} before the target {target}",
        landed + limit
    );

    // CometBFT reports a height before the app commits it, so wait for the one after the target.
    devnet.wait_for_height(0, target + 1, Duration::from_secs(40)).await?;
    assert_eq!(finalized_number(l1).await?, frozen, "L1 finalized moved while paused");
    for h in 1..=target {
        let anchor = anchor_of(&l2, h).await?;
        assert!(anchor <= frozen, "block {h}: anchor {anchor} above L1 finalized {frozen}");
    }
    let status = devnet.abci_status(0).await?;
    assert!(status.head >= target, "the chain reached the target: {status:?}");
    assert_eq!(devnet.app_halt(0), None);

    devnet.l1_resume().await?;
    devnet.stop().await?;
    eprintln!("anchor-finality scenario done after {:?}", started.elapsed());
    Ok(())
}

async fn l1_timestamp(devnet: &Devnet, n: u64) -> anyhow::Result<u64> {
    let block = devnet
        .l1()
        .get_block_by_number(BlockNumberOrTag::Number(n))
        .await?
        .with_context(|| format!("L1 block {n} missing"))?;
    Ok(block.header.timestamp)
}

/// With L1 paused, parent-plus-one timestamps reach the 1152 s anchor age minimum quickly; the
/// unsettled limit is set high enough that only freshness can stop the chain.
#[tokio::test(flavor = "multi_thread")]
#[ignore = "docker"]
async fn stale_l1_finality_pauses_and_resumes_l2() -> anyhow::Result<()> {
    const ANCHOR_TOO_OLD: &str = "anchor_too_old";
    const FRESHNESS_TIMEOUT: Duration = Duration::from_secs(300);
    let started = Instant::now();
    let spec = DevnetSpec {
        unsettled_limit: 1_800,
        timeout_commit_ms: 1,
        max_anchor_age: 1_152,
        ..Default::default()
    };
    let devnet = Devnet::start(spec.clone()).await?;
    devnet.wait_for_height(0, 5, Duration::from_secs(60)).await?;
    let l1 = devnet.l1();
    let l2 = devnet.l2_provider(0);

    devnet.lander_pause().await;
    devnet.l1_pause().await?;
    let paused = Instant::now();
    tokio::time::sleep(Duration::from_millis(1500)).await;
    let frozen = finalized_number(l1).await?;
    let paused_at = devnet.cmt(0).latest_height().await?;
    eprintln!("L1 paused at finalized {frozen}, CometBFT height {paused_at}");

    let d = &devnet;
    wait_until(
        "the anchor freshness halt",
        FRESHNESS_TIMEOUT,
        Duration::from_millis(250),
        || async move {
            if let Some(reason) = d.app_halt(0) {
                return Err(Fatal(anyhow!("app 0 halted: {reason}")).into());
            }
            let reason = d.abci_status(0).await?.halt_reason;
            Ok((reason.as_deref() == Some(ANCHOR_TOO_OLD)).then_some(()))
        },
    )
    .await?;
    let stalled_at = devnet.cmt(0).latest_height().await?;
    eprintln!("stalled at height {stalled_at} {:?} after the pause", paused.elapsed());
    assert!(stalled_at > paused_at + 5, "the chain stopped early, at {stalled_at}");
    let mut reasons = BTreeSet::new();
    let hold = Instant::now();
    while hold.elapsed() < spec.stall_hold() {
        assert_eq!(devnet.cmt(0).latest_height().await?, stalled_at, "the chain moved");
        reasons.extend(devnet.abci_status(0).await?.halt_reason);
        tokio::time::sleep(Duration::from_millis(250)).await;
    }
    assert_eq!(reasons, BTreeSet::from([ANCHOR_TOO_OLD.to_string()]), "/status halt reasons");
    assert_eq!(finalized_number(l1).await?, frozen, "L1 finalized moved while paused");
    assert_eq!(l2.get_block_number().await?, stalled_at, "the EL moved");
    let head = l2
        .get_block_by_number(BlockNumberOrTag::Number(stalled_at))
        .await?
        .context("stalled head missing")?;
    let anchor = anchor_of(&l2, stalled_at).await?;
    let age = head.header.timestamp.saturating_sub(l1_timestamp(&devnet, anchor).await?);
    assert!(age <= spec.max_anchor_age, "head {stalled_at} is {age} s younger than its anchor");

    // L2 time is ahead of wall time: move the L1 clock there and mine past its 2-block finality.
    anvil_request::<serde_json::Value>(
        l1,
        "evm_setNextBlockTimestamp",
        serde_json::json!([head.header.timestamp]),
    )
    .await?;
    mine_l1_blocks(l1, 3).await?;
    devnet.l1_resume().await?;
    devnet.lander_resume();
    let resumed = Instant::now();
    let resumed_height = stalled_at + 3;
    // Comet publishes its block-store height before ABCI applies the block to the EL.
    let block = wait_until(
        &format!("resumed L2 block {resumed_height}"),
        Duration::from_secs(30),
        Duration::from_millis(250),
        || async {
            if let Some(reason) = devnet.app_halt(0) {
                return Err(Fatal(anyhow!("app 0 halted: {reason}")).into());
            }
            if devnet.cmt(0).latest_height().await? < resumed_height {
                return Ok(None);
            }
            Ok(l2.get_block_by_number(BlockNumberOrTag::Number(resumed_height)).await?)
        },
    )
    .await
    .inspect_err(|_| devnet.dump_logs())?;
    eprintln!("resumed {:?} after L1", resumed.elapsed());
    let anchor = abci::rules::decode_extra_data(&block.header.extra_data)?.anchor;
    assert!(anchor > frozen, "block {} anchors at {anchor}, not above {frozen}", stalled_at + 3);
    assert_eq!(devnet.app_halt(0), None);

    devnet.stop().await?;
    eprintln!("stale L1 finality scenario done after {:?}", started.elapsed());
    Ok(())
}
