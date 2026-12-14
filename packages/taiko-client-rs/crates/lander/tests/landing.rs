//! Actual pinned-contract landing scenarios. Docker scenarios use real Osaka blob transactions.
mod support;

use alloy::{consensus::Transaction, rpc::types::TransactionReceipt, sol_types::SolCall};
use alloy_primitives::{B256, U256};
use alloy_provider::Provider;
use anyhow::{Context, Result};
use lander::{ProofRequest, SidecarMode, contracts::IEtnaInbox::landCall};
use support::{
    ContractFixture,
    contracts::{EtnaInbox, EtnaSignalService, land, land_as, land_unestimated, transact, view},
    fixtures::FixtureChain,
};
use test_harness::{dev_signer, mine_l1_blocks};

async fn assert_landed(
    fixture: &ContractFixture,
    request: &ProofRequest,
) -> Result<TransactionReceipt> {
    let p = &fixture.anvil.provider;
    let receipt = land(p, request).await?;
    let hash = receipt.transaction_hash;
    assert!(receipt.status());
    assert_eq!(receipt.to, Some(fixture.inbox));
    assert_eq!(
        receipt.blob_gas_used,
        Some(131_072 * u64::try_from(request.batch.blobs.versioned_hashes.len())?)
    );
    let event = receipt.decoded_log::<EtnaInbox::Landed>().context("Landed event")?;
    assert_eq!(event.data.version, 1);
    assert_eq!(event.data.parentHeight, request.batch.input.parentHeight);
    assert_eq!(event.data.checkpointHeight, U256::from(request.batch.snapshot.checkpoint_height));
    assert_eq!(event.data.lastHeight, request.batch.input.lastHeight);
    let tx = p.get_transaction_by_hash(hash).await?.context("landing transaction")?;
    assert_eq!(
        tx.inner.blob_versioned_hashes(),
        Some(request.batch.blobs.versioned_hashes.as_slice())
    );
    let decoded = landCall::abi_decode(tx.inner.input())?;
    assert_eq!(decoded._proof.as_ref(), &[0]);
    assert_eq!(decoded._input, request.batch.input);
    assert_eq!(decoded._leaves, request.batch.leaves);
    assert_eq!(
        fixture.checkpoint().await?,
        (request.batch.input.lastHeight.to(), request.batch.input.lastBlockHash)
    );
    // The landed record holds the terminal EL and Comet hashes (STOR-B-9).
    let record = view(
        p,
        fixture.inbox,
        EtnaInbox::landingsCall { _height: request.batch.input.lastHeight },
        None,
    )
    .await?;
    assert_eq!(
        (record.parentHeight, record.elHash, record.cometHash),
        (
            request.batch.input.parentHeight.to(),
            request.batch.input.lastBlockHash,
            request.batch.input.lastCometHash
        )
    );
    let saved = view(
        p,
        fixture.signal,
        EtnaSignalService::getCheckpointCall {
            _blockNumber: request.batch.input.lastHeight.to::<u64>().try_into()?,
        },
        None,
    )
    .await?;
    // The root-only SignalService keeps the state root alone and answers a zero hash.
    assert_eq!(saved.blockHash, B256::ZERO);
    assert_eq!(saved.stateRoot, request.batch.input.lastStateRoot);
    Ok(receipt)
}

/// With `minTotalStake` at 2^256 − 1 and no bond, every batch's sets stay the fallback keys'.
#[tokio::test]
#[ignore = "requires Docker: actual Etna contracts on Osaka anvil"]
async fn lander_actual_contract_blob_landing_in_consecutive_batches() -> Result<()> {
    let fixture = ContractFixture::deploy().await?;
    let p = &fixture.anvil.provider;
    let mut chain = FixtureChain::new(&fixture).await?;
    chain.extend(&fixture, 6).await?;
    let first = chain.prepare(&fixture, 6, SidecarMode::Eip7594).await?;
    fixture.expect_statement(first.batch.statement_hash).await?;
    assert_landed(&fixture, &first).await?;
    for last in [12, 18, 24] {
        mine_l1_blocks(p, 3).await?;
        chain.extend(&fixture, last).await?;
        let next = chain.prepare(&fixture, last, SidecarMode::Eip7594).await?;
        assert_eq!(next.batch.input.lastHeight, last);
        fixture.expect_statement(next.batch.statement_hash).await?;
        assert_landed(&fixture, &next).await?;
    }
    fixture.anvil.stop().await
}

#[tokio::test]
#[ignore = "requires Docker: actual Etna contracts on Osaka anvil"]
async fn lander_rejecting_verifier_rolls_back_checkpoint_signal_and_committees() -> Result<()> {
    let fixture = ContractFixture::deploy().await?;
    let mut chain = FixtureChain::new(&fixture).await?;
    chain.extend(&fixture, 6).await?;
    let request = chain.prepare(&fixture, 6, SidecarMode::Eip7594).await?;
    fixture.expect_statement(request.batch.statement_hash).await?;
    fixture.set_rejects(true).await?;
    let receipt = land_unestimated(&fixture.anvil.provider, &request, 3_000_000).await?;
    assert!(!receipt.status());
    assert!(receipt.gas_used < 3_000_000, "the verifier rejected it, not out-of-gas");
    assert!(receipt.logs().is_empty(), "reverted call must remove all emitted protocol events");
    assert_eq!(fixture.checkpoint().await?, (0, fixture.genesis.genesis_hash));
    assert_eq!(
        view(&fixture.anvil.provider, fixture.inbox, EtnaInbox::fallbackKeysHashCall {}, None)
            .await?,
        fixture.fallback_keys.hash()
    );
    assert!(
        view(
            &fixture.anvil.provider,
            fixture.signal,
            EtnaSignalService::getCheckpointCall { _blockNumber: 6u64.try_into()? },
            None
        )
        .await
        .is_err()
    );
    let saved = view(
        &fixture.anvil.provider,
        fixture.signal,
        EtnaSignalService::getCheckpointCall { _blockNumber: 0u64.try_into()? },
        None,
    )
    .await?;
    assert_eq!(
        (saved.blockHash, saved.stateRoot),
        (B256::ZERO, fixture.genesis.genesis_state_root)
    );
    fixture.anvil.stop().await
}

#[tokio::test]
#[ignore = "requires Docker: actual Etna contracts on Osaka anvil"]
async fn lander_competing_sender_partial_progress_keeps_original_batch() -> Result<()> {
    let c = 5u64;
    let fixture = ContractFixture::deploy().await?;
    let p = &fixture.anvil.provider;
    let mut chain = FixtureChain::new(&fixture).await?;
    chain.extend(&fixture, 12).await?;
    let original = chain.prepare(&fixture, 12, SidecarMode::Eip7594).await?;
    let prefix = chain.prepare(&fixture, c, SidecarMode::Eip7594).await?;
    let other = "59c6995e998f97a5a0044966f0945389dc9e86dae88c7a8412f4603b6b78690d".parse()?;
    fixture.expect_statement(prefix.batch.statement_hash).await?;
    assert!(land_as(p, other, &prefix).await?.status());
    assert_eq!(fixture.checkpoint().await?.0, c);
    let at_c =
        view(p, fixture.inbox, EtnaInbox::landingsCall { _height: U256::from(c) }, None).await?;
    assert_eq!(original.batch.leaves.len(), 11);
    assert_eq!(
        (at_c.elHash, at_c.cometHash),
        (prefix.batch.input.lastBlockHash, prefix.batch.input.lastCometHash)
    );
    assert_eq!(
        original.batch.leaves[usize::try_from(c - 1)?],
        lander::statement::cut_leaf(c, at_c.elHash, at_c.cometHash)
    );
    fixture.expect_statement(original.batch.statement_hash).await?;
    let landed = land(p, &original).await?;
    assert!(landed.status());
    let event = landed.decoded_log::<EtnaInbox::Landed>().context("overlap landed")?;
    assert_eq!(
        (event.data.parentHeight, event.data.checkpointHeight, event.data.lastHeight),
        (U256::ZERO, U256::from(c), U256::from(12))
    );
    assert_eq!(fixture.checkpoint().await?.0, 12);
    fixture.anvil.stop().await
}

#[tokio::test]
#[ignore = "requires Docker: actual statement-bound verifier"]
async fn lander_statement_mismatch_is_refused_at_estimation() -> Result<()> {
    let fixture = ContractFixture::deploy().await?;
    let mut chain = FixtureChain::new(&fixture).await?;
    chain.extend(&fixture, 6).await?;
    let request = chain.prepare(&fixture, 6, SidecarMode::Eip7594).await?;
    fixture.expect_statement(B256::repeat_byte(0xee)).await?;
    let p = &fixture.anvil.provider;
    let before = p.get_transaction_count(dev_signer().address()).pending().await?;
    let error = land(p, &request).await.unwrap_err();
    assert!(matches!(error.downcast_ref(), Some(lander::LanderError::Reverted(_))), "{error:#}");
    assert_eq!(p.get_transaction_count(dev_signer().address()).pending().await?, before);
    assert_eq!(fixture.checkpoint().await?, (0, fixture.genesis.genesis_hash));
    assert_eq!(
        view(&fixture.anvil.provider, fixture.inbox, EtnaInbox::fallbackKeysHashCall {}, None)
            .await?,
        fixture.fallback_keys.hash()
    );
    fixture.anvil.stop().await
}

#[tokio::test]
#[ignore = "docker"]
async fn authenticated_planned_stop_ends_real_consensus_after_the_first_late_block() -> Result<()> {
    use abci::{RpcL1Source, l1::source::L1Source};
    use test_harness::{ContractConsensus, anvil_request};
    let f = ContractFixture::deploy_config(1, 120).await?;
    let p = &f.anvil.provider;
    let owner = dev_signer().address();
    let now = p
        .get_block_by_number(alloy_eips::BlockNumberOrTag::Latest)
        .await?
        .context("L1 head")?
        .header
        .timestamp;
    let stop_time = now + support::contracts::MAX_ANCHOR_AGE + 10;
    transact(
        p,
        owner,
        f.inbox,
        EtnaInbox::scheduleStopCall {
            _expectedGeneration: Default::default(),
            _time: stop_time.try_into()?,
        }
        .abi_encode(),
    )
    .await?;
    anvil_request::<serde_json::Value>(
        p,
        "evm_setNextBlockTimestamp",
        serde_json::json!([stop_time]),
    )
    .await?;
    mine_l1_blocks(p, 4).await?;
    let source = RpcL1Source::new(p.clone());
    let number = source.finalized_number().await?;
    let anchor = abci::l1::verify_anchor_witness(
        &abci::AnchorWitness {
            l1_header: source.header(number).await?,
            inbox: source
                .account_witness(f.inbox, &abci::l1::layout::inbox::anchor_slots(), number)
                .await?,
        },
        f.inbox,
    )?;
    assert_eq!(abci::l1::layout::word_u48(anchor.inbox.rules_schedule, 144), stop_time);
    let dirs = vec![f.signer_storage.path().join("0")];
    let consensus =
        ContractConsensus::start(f.anvil.http.clone(), &f.l2, f.params.clone(), dirs).await?;
    // Block 1's anchor is mined at or after `stopTime`, so its timestamp is too.
    consensus.wait_for_height(1).await?;
    let first = f.l2.provider.get_block_by_number(1.into()).await?.context("L2 block 1")?;
    assert!(first.header.timestamp >= stop_time);
    tokio::time::sleep(std::time::Duration::from_secs(3)).await;
    assert_eq!(consensus.cmt.latest_height().await?, 1);
    consensus.stop().await?;
    Ok(())
}
