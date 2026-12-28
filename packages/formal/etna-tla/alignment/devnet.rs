//! Release one block per landed checkpoint on disposable local test networks.

use std::{env, fs, time::Duration};

use abci::{
    AppState, FallbackReason, Store, app::trust::TrustPhase, committee::SignerSource,
    l1::layout::inbox, store::STATES_DIR,
};
use alloy_eips::{BlockId, BlockNumberOrTag};
use alloy_primitives::{B256, Bytes, U256};
use alloy_provider::Provider;
use anyhow::{Context, Result, anyhow};
use serde_json::json;
use test_harness::{
    Devnet, DevnetSpec, Fatal, anvil_request, extra_data_of, finalized_number, wait_until,
};

#[path = "formal_devnet/takeover.rs"]
mod takeover;

const POLL: Duration = Duration::from_millis(250);
const WAIT: Duration = Duration::from_secs(90);
const PRESSURE: &str = "back_pressure";
type Row = [u64; 10];

// wait_until retries ordinary RPC errors. A halted or exited app cannot recover by polling.
fn check_apps(net: &Devnet) -> Result<()> {
    for i in 0..net.keys().len() {
        if let Some(reason) = net.app_halt(i) {
            return Err(Fatal(anyhow!("app {i} halted: {reason}")).into());
        }
        if net.app_exited(i) {
            return Err(Fatal(anyhow!("app {i} exited")).into());
        }
    }
    Ok(())
}

async fn comet_hash(net: &Devnet, node: usize, height: u64) -> Result<B256> {
    let block = net.cmt(node).call("block", &[("height", height.to_string())]).await?;
    Ok(block["block_id"]["hash"].as_str().context("Comet block ID")?.parse()?)
}

async fn landing(net: &Devnet, height: u64, pin: u64) -> Result<inbox::LandingRecord> {
    let mut words = [U256::ZERO; 3];
    for (word, slot) in words.iter_mut().zip(inbox::landing_record_slots(height)) {
        *word = net
            .l1()
            .get_storage_at(net.params().inbox, U256::from_be_bytes(slot.0))
            .block_id(BlockId::number(pin))
            .await?;
    }
    inbox::LandingRecord::decode(words).context("invalid landing record")
}

async fn land(net: &Devnet, height: u64) -> Result<u64> {
    land_with_minimum(net, height, None).await
}

async fn land_with_minimum(net: &Devnet, height: u64, minimum: Option<U256>) -> Result<u64> {
    // Comet can publish a block before the app commits it.
    let store = Store::new(net.app_data_dir(0));
    let state = wait_until("committed checkpoint", WAIT, POLL, || async {
        check_apps(net)?;
        Ok(store.load_at(height)?)
    })
    .await?;
    let block = net
        .l2_provider(0)
        .get_block_by_number(BlockNumberOrTag::Number(height))
        .await?
        .context("canonical checkpoint")?;
    let id = comet_hash(net, 0, height).await?;
    assert_eq!(state.parent.hash, block.header.hash);
    assert_eq!(state.last_comet_hash, id);
    let slot = inbox::slot(inbox::LAST_CHECKPOINT_HEIGHT);
    let parent = u64::try_from(net.planter().inbox_word(slot).await?)?;
    assert!(parent < height);
    // Plant the entire landing atomically via the local InboxSetter. Its fallback
    // accepts (slot, value) pairs. Generation zero puts only the parent in word zero.
    let [first, el, comet] = inbox::landing_record_slots(height);
    let mut writes: Vec<(B256, U256)> = vec![
        (slot, U256::from(height)),
        (inbox::slot(inbox::LAST_CHECKPOINT_HASH), block.header.hash.into()),
        (first, U256::from(parent)),
        (el, block.header.hash.into()),
        (comet, id.into()),
    ];
    if let Some(minimum) = minimum {
        writes.push((inbox::slot(inbox::MIN_TOTAL_STAKE), minimum));
    }
    let mut data = Vec::new();
    for (slot, value) in &writes {
        // As in Planter, avoid planting zero leaves in Anvil.
        if value.is_zero() {
            assert!(net.planter().inbox_word(*slot).await?.is_zero());
            continue;
        }
        data.extend_from_slice(slot.as_slice());
        data.extend_from_slice(&value.to_be_bytes::<32>());
    }
    let sender = net.l1().get_accounts().await?.get(1).copied().context("local Anvil account")?;
    let tx: B256 = anvil_request(
        net.l1(),
        "eth_sendTransaction",
        json!([{
            "from": sender, "to": net.params().inbox, "data": Bytes::from(data), "gas": "0x50000"
        }]),
    )
    .await?;
    let receipt = wait_until("checkpoint transaction", WAIT, POLL, || async {
        check_apps(net)?;
        Ok(net.l1().get_transaction_receipt(tx).await?)
    })
    .await?;
    assert!(receipt.status());
    let mined = receipt.block_number.context("checkpoint receipt block")?;
    for (slot, expected) in writes {
        let observed = net
            .l1()
            .get_storage_at(net.params().inbox, slot.into())
            .block_id(BlockId::number(mined))
            .await?;
        assert_eq!(observed, expected);
    }
    assert_eq!(
        landing(net, height, mined).await?,
        inbox::LandingRecord {
            parent_height: parent,
            generation: 0,
            el_hash: block.header.hash,
            comet_hash: id,
        }
    );
    Ok(mined)
}

async fn retained(
    net: &Devnet,
    node: usize,
    floor: u64,
    head: u64,
) -> Result<(Vec<AppState>, Vec<B256>)> {
    let store = Store::new(net.app_data_dir(node));
    assert!(store.load_at(floor - 1)?.is_none());
    assert!(store.load_at(head + 1)?.is_none());
    let hashes = net.l2_block_hashes(node, head).await?;
    let mut states = Vec::new();
    for h in floor..=head {
        let state = store.load_at(h)?.with_context(|| format!("retained state {h}"))?;
        assert_eq!([state.last_height, state.parent.number], [h; 2]);
        assert_eq!(state.parent.hash, hashes[h as usize - 1]);
        assert_eq!(state.last_comet_hash, comet_hash(net, node, h).await?);
        assert_eq!(net.cmt(node).header_app_hash(h).await?, hashes[h as usize - 2]);
        states.push(state);
    }
    Ok((states, hashes))
}

// The node is stopped and the lander stays paused throughout replay.
fn rollback_to_floor(net: &Devnet, node: usize, floor: &AppState) -> Result<()> {
    net.app_rollback(node, floor.last_height)?;
    let files = fs::read_dir(net.app_data_dir(node).join(STATES_DIR))?;
    assert_eq!(files.count(), 1);
    assert_eq!(&net.app_state(node)?, floor);
    Ok(())
}

async fn plateau(
    net: &Devnet,
    checkpoint: u64,
    mined: u64,
    hold: Duration,
) -> Result<(Row, AppState)> {
    let limit = net.params().unsettled_limit;
    let stop = checkpoint + limit;
    let cmt = net.cmt(0);
    let l2 = net.l2_provider(0);
    assert_eq!(net.wait_for_height(0, stop, WAIT).await?, stop);
    wait_until("matched checkpoint and back pressure", WAIT, POLL, || async {
        check_apps(net)?;
        let s = net.abci_status(0).await?;
        Ok((s.head == stop &&
            s.halt_reason.as_deref() == Some(PRESSURE) &&
            s.trust_phase == TrustPhase::Ready &&
            s.trust_target.is_some_and(|t| t.height == checkpoint))
        .then_some(()))
    })
    .await?;
    let state = net.app_state(0)?;
    let until = tokio::time::Instant::now() + hold;
    while tokio::time::Instant::now() < until {
        check_apps(net)?;
        assert_eq!(cmt.latest_height().await?, stop);
        assert_eq!(l2.get_block_number().await?, stop);
        tokio::time::sleep(POLL).await;
    }
    let status = net.abci_status(0).await?;
    let blocked = status.halt_reason.as_deref() == Some(PRESSURE);
    assert!(blocked, "unexpected status {status:?}");
    assert_eq!(status.trust_phase, TrustPhase::Ready);
    let target = status.trust_target.context("matched checkpoint")?;
    let comet = cmt.latest_height().await?;
    let head = l2.get_block_by_number(BlockNumberOrTag::Latest).await?.context("EL head")?;
    let settled =
        l2.get_block_by_number(BlockNumberOrTag::Finalized).await?.context("EL finalized")?;
    assert_eq!(net.app_state(0)?, state);
    assert_eq!([state.last_height, status.head, comet, head.header.number], [stop; 4]);
    assert_eq!(state.last_comet_hash, comet_hash(net, 0, comet).await?);
    assert_eq!(head.header.hash, state.parent.hash);
    assert_eq!(head.header.parent_hash, cmt.header_app_hash(comet).await?);
    assert_eq!(settled.header.number, checkpoint);
    assert_eq!(settled.header.hash, state.anchor.inbox.last_checkpoint_hash);
    assert_eq!(target.hash, settled.header.hash);
    assert_eq!(target.comet_hash, Some(comet_hash(net, 0, checkpoint).await?));
    let record = landing(net, checkpoint, target.l1_number).await?;
    assert_eq!(record.parent_height, checkpoint - 1);
    assert_eq!([status.generation, target.generation, record.generation], [0; 3]);
    assert_eq!(record.el_hash, target.hash);
    assert_eq!(Some(record.comet_hash), target.comet_hash);

    let slot = inbox::slot(inbox::LAST_CHECKPOINT_HEIGHT);
    let included = u64::try_from(net.planter().inbox_word(slot).await?)?;
    let final_pin = finalized_number(net.l1()).await?;
    let finalized = net
        .l1()
        .get_storage_at(net.params().inbox, U256::from_be_bytes(slot.0))
        .block_id(BlockId::number(final_pin))
        .await?;
    let finalized = u64::try_from(finalized)?;
    assert_eq!(
        [
            included,
            finalized,
            target.height,
            status.last_checkpoint_height,
            state.anchor.inbox.last_checkpoint_height
        ],
        [checkpoint; 5]
    );
    assert_eq!(extra_data_of(&l2, stop).await?.anchor, status.anchor);
    assert_eq!(state.anchor.number, status.anchor);
    for (pin, hash) in [(status.anchor, state.anchor.hash), (target.l1_number, target.l1_hash)] {
        assert!((mined..=final_pin).contains(&pin));
        let block =
            net.l1().get_block_by_number(BlockNumberOrTag::Number(pin)).await?.context("L1 pin")?;
        assert_eq!(block.header.hash, hash);
    }

    let key = &net.keys()[0];
    assert_eq!(cmt.commit_signers(comet).await?, [key.address()]);
    assert_eq!(cmt.signing_set(comet).await?, [(key.pubkey(), 1)]);
    assert_eq!(state.next_validators, [(key.pubkey(), 1)]);
    assert_eq!(status.signers, state.signers);
    for signer in [state.signers.next.context("next signers")?, state.signers.after] {
        assert_eq!(signer.source, SignerSource::Fallback);
        assert_eq!(signer.fallback_reason, Some(FallbackReason::MinTotalStakeMax));
    }
    let row = [
        status.head,
        comet,
        head.header.number,
        status.last_checkpoint_height,
        included,
        finalized,
        target.height,
        limit,
        u64::from(blocked),
        record.parent_height,
    ];
    Ok((row, state))
}

#[tokio::test(flavor = "multi_thread")]
#[ignore = "docker"]
async fn checkpoint_release() -> Result<()> {
    let checkpoints: [u64; 3] = match env::var("ETNA_CHECKPOINTS") {
        Ok(json) => serde_json::from_str(&json)?,
        Err(env::VarError::NotPresent) => [124, 125, 126],
        Err(err) => return Err(err.into()),
    };
    assert_eq!(checkpoints, [124, 125, 126]);
    let spec = DevnetSpec::default();
    let hold = spec.stall_hold();
    let mut net = Devnet::start(spec).await?;
    net.wait_for_height(0, 120, Duration::from_secs(300)).await?;
    net.lander_pause().await;
    let slot = inbox::slot(inbox::LAST_CHECKPOINT_HEIGHT);
    let paused = u64::try_from(net.planter().inbox_word(slot).await?)?;
    assert!(paused < checkpoints[0] && checkpoints[0] <= paused + net.params().unsettled_limit);
    // Establish the immediate parent of the first driven landing.
    if paused < 123 {
        land(&net, 123).await?;
    }
    let mut rows = Vec::new();
    for checkpoint in checkpoints {
        let mined = land(&net, checkpoint).await?;
        let (row, state) = plateau(&net, checkpoint, mined, hold).await?;
        eprintln!("Checkpoint {checkpoint} held at {}", state.last_height);
        rows.push(row);
        if checkpoint == 125 {
            let head = state.last_height;
            let prefix = retained(&net, 0, checkpoint, head).await?;
            // Hold the same L1 checkpoint across two independent restart paths.
            for rollback in [false, true] {
                net.node_stop(0).await;
                if rollback {
                    rollback_to_floor(&net, 0, &prefix.0[0])?;
                    eprintln!("App rolled back to {checkpoint}, replaying through {head}");
                } else {
                    let recovered = net.el_crash(0).await?;
                    eprintln!("EL recovered at {recovered}, committed height {head}");
                    assert!((checkpoint..=head).contains(&recovered));
                }
                net.app_start(0).await?;
                net.cmt_restart(0).await?;
                let (observed, restored) = plateau(&net, checkpoint, mined, hold).await?;
                assert_eq!(observed, row);
                assert_eq!(restored, state);
                assert_eq!(retained(&net, 0, checkpoint, head).await?, prefix);
                rows.push(observed);
                eprintln!("Verified retained states {checkpoint}..={head} after restart");
            }
        }
    }
    net.stop().await?;
    println!("ETNA {}", serde_json::to_string(&rows)?);
    Ok(())
}
