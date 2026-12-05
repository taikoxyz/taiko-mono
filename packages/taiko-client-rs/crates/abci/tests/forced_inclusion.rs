//! Docker scenarios: forced inclusion and anchor freshness on the ABCI devnet.
//!
//! Included at position zero, a transaction may consume its entry before the delay; the delay
//! only decides when an absent one requires a skip.

use std::{
    collections::BTreeSet,
    time::{Duration, Instant},
};

use alloy_eips::{BlockId, BlockNumberOrTag, eip2718::Encodable2718};
use alloy_primitives::{Address, B256, U256, address};
use alloy_provider::Provider;
use anyhow::{Context, anyhow, ensure};
use test_harness::{
    Devnet, DevnetSpec, Fatal, anchor_of, anvil_request, dev_signer, finalized_number,
    mine_l1_blocks, sign_transfer, wait_until,
};

/// Generation 0's forced inclusion delay, in seconds.
const DELAY: u64 = 10;

/// A fresh account.
const RECIPIENT: Address = address!("00000000000000000000000000000000000f0ced");

/// Wei.
const VALUE: u64 = 4_242;

/// The `/status` halt reason of `RuleViolation::AnchorTooOld`.
const ANCHOR_TOO_OLD: &str = "anchor_too_old";

/// Returns the block of `tx`'s successful receipt on node 0; fails at once when an app halts.
async fn wait_for_inclusion(devnet: &Devnet, tx: B256, timeout: Duration) -> anyhow::Result<u64> {
    let l2 = devnet.l2_provider(0);
    let (l2, validators) = (&l2, devnet.keys().len());
    let receipt = wait_until(
        &format!("L2 receipt of the forced transaction {tx}"),
        timeout,
        Duration::from_millis(250),
        || async move {
            for i in 0..validators {
                if let Some(reason) = devnet.app_halt(i) {
                    return Err(Fatal(anyhow!("app {i} halted: {reason}")).into());
                }
            }
            Ok(l2.get_transaction_receipt(tx).await?)
        },
    )
    .await
    .inspect_err(|_| devnet.dump_logs())?;
    ensure!(receipt.status(), "the forced transaction {tx} reverted");
    receipt.block_number.context("receipt without a block number")
}

async fn l1_timestamp(devnet: &Devnet, n: u64) -> anyhow::Result<u64> {
    let block = devnet
        .l1()
        .get_block_by_number(BlockNumberOrTag::Number(n))
        .await?
        .with_context(|| format!("L1 block {n} missing"))?;
    Ok(block.header.timestamp)
}

/// Plants `count` forced transfers and checks their inclusion in queue order; returns the
/// receipt heights, which need not be consecutive.
async fn force_transfers(
    devnet: &Devnet,
    count: u64,
    timeout: Duration,
) -> anyhow::Result<Vec<u64>> {
    let l2 = devnet.l2_provider(0);
    let signer = dev_signer();
    let nonce = l2.get_transaction_count(signer.address()).await?;
    let mut sources = Vec::new();
    for i in 0..count {
        sources.push(vec![
            sign_transfer(&l2, &signer, RECIPIENT, U256::from(VALUE), nonce + i).await?,
        ]);
    }
    let hashes: Vec<B256> = sources.iter().map(|txs| *txs[0].tx_hash()).collect();
    let mut entries = Vec::new();
    for transactions in sources {
        entries.push(
            devnet
                .planter()
                .plant_forced_transaction(transactions[0].encoded_2718().into())
                .await?,
        );
    }
    let planted = Instant::now();
    eprintln!("planted forced inclusion entries {entries:?} for {hashes:?}");
    let indices: Vec<u64> = entries.iter().map(|e| e.index).collect();
    assert_eq!(indices, (0..count).collect::<Vec<_>>(), "the queue was empty");
    let timestamp = entries[0].timestamp;

    let last = hashes.last().context("no transfer")?;
    let last_height = wait_for_inclusion(devnet, *last, timeout).await?;
    eprintln!(
        "last forced transaction in L2 block {last_height} {:?} after planting",
        planted.elapsed()
    );
    let first = l2
        .get_transaction_receipt(hashes[0])
        .await?
        .context("first receipt")?
        .block_number
        .context("first block")?;
    let mut heights = Vec::new();
    for (entry, hash) in entries.iter().zip(&hashes) {
        let receipt = l2.get_transaction_receipt(*hash).await?.context("missing receipt")?;
        assert!(receipt.status(), "forced transaction {hash} reverted");
        let forced = receipt.block_number.context("receipt without a block number")?;
        assert!(
            heights.last().is_none_or(|previous| *previous < forced),
            "entries consume in queue order"
        );
        heights.push(forced);
        let block = l2
            .get_block_by_number(BlockNumberOrTag::Number(forced))
            .await?
            .with_context(|| format!("L2 block {forced} missing"))?;
        assert_eq!(block.transactions.hashes().collect::<Vec<_>>(), vec![*hash], "block {forced}");

        let gas = U256::from(receipt.gas_used) * U256::from(receipt.effective_gas_price);
        let at = |n: u64| BlockId::number(n);
        let sender = signer.address();
        let spent = l2.get_balance(sender).block_id(at(forced - 1)).await? -
            l2.get_balance(sender).block_id(at(forced)).await?;
        assert_eq!(spent, U256::from(VALUE) + gas, "block {forced}: the sender paid value + gas");
        let received = l2.get_balance(RECIPIENT).block_id(at(forced)).await? -
            l2.get_balance(RECIPIENT).block_id(at(forced - 1)).await?;
        assert_eq!(received, U256::from(VALUE), "block {forced}: the recipient got the value");

        let anchor = anchor_of(&l2, forced).await?;
        let anchor_time = l1_timestamp(devnet, anchor).await?;
        assert!(
            anchor_time >= entry.timestamp,
            "block {forced} anchors at L1 block {anchor} (time {anchor_time}), before the \
             entries (time {timestamp}) were due"
        );
        let envelope = devnet.cmt(0).envelope(forced).await?;
        let witness = envelope.forced.context("a forced block carries no forced witness")?;
        assert_eq!(witness.index, entry.index, "block {forced}");
        assert!(witness.tx.is_empty(), "block {forced} duplicates its included transaction");
    }
    for h in 1..first {
        if let Some(peek) = devnet.cmt(0).envelope(h).await?.forced {
            assert_eq!(peek.index, 0, "block {h} names another entry");
            assert!(
                peek.tx.is_empty(),
                "block {h} must omit admission bytes before the consuming block"
            );
        }
    }
    Ok(heights)
}

#[tokio::test(flavor = "multi_thread")]
#[ignore = "docker"]
async fn calldata_forced_inclusion_executes_and_replays() -> anyhow::Result<()> {
    let started = Instant::now();
    let spec = DevnetSpec { forced_inclusion_delay: DELAY, ..Default::default() };
    let mut devnet = Devnet::start(spec).await?;
    devnet.wait_for_height(0, 3, Duration::from_secs(60)).await?;

    let forced = force_transfers(&devnet, 1, Duration::from_secs(DELAY + 30)).await?[0];

    devnet.wait_for_height(0, forced + 3, Duration::from_secs(30)).await?;
    for h in forced + 1..=forced + 3 {
        let envelope = devnet.cmt(0).envelope(h).await?;
        assert_eq!(envelope.forced, None, "block {h} carries a forced witness");
    }

    // Cold replay rebuilds the forced block on its parent while the EL's head is far above it.
    let (before, restored) = devnet.replay_after_state_loss(0).await?;
    assert!(before.last_height > forced, "the crash is past the forced block");
    assert_eq!(before.forced_cursor, 1, "the persisted forced inclusion cursor");
    assert_eq!(restored.forced_cursor, 1, "the replayed forced inclusion cursor");
    assert_eq!(devnet.app_halt(0), None);
    eprintln!("replayed past the forced block {forced} after {:?}", started.elapsed());

    devnet.stop().await?;
    eprintln!("forced inclusion scenario done after {:?}", started.elapsed());
    Ok(())
}

/// With L1 paused, parent-plus-one timestamps reach the 1152 s anchor age minimum quickly; the
/// unsettled limit is set high enough that only freshness can stop the chain.
#[tokio::test(flavor = "multi_thread")]
#[ignore = "docker"]
async fn stale_l1_finality_pauses_and_resumes_l2() -> anyhow::Result<()> {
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
