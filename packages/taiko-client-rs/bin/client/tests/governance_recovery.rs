//! Actual governance recovery and full-node joins from a settled checkpoint with stock consensus
//! and pinned EL.
#[path = "../../../crates/lander/tests/support/mod.rs"]
mod contracts_support;
mod support {
    pub mod process;
    pub mod recovery;
}
use abci::{app::trust::TrustPhase, fallback::FallbackKeys};
use alloy_eips::BlockId;
use alloy_primitives::U256;
use alloy_provider::Provider;
use anyhow::{Context, Result, ensure};
use contracts_support::ContractFixture;
use std::fs;
use support::{
    process::wait_checkpoint,
    recovery::{
        Commands,
        full_node::{join_at_landed_checkpoint, join_with_an_empty_el, rejoin_a_halted_chain},
        recover_and_finalize, wait_committed,
    },
};
use test_harness::{
    ContractConsensus, Staking, mine_l1_blocks, set_interval_mining, signing_state_path, staker,
};

/// Prints the logs of a failed scenario and stops its consensus.
async fn finish(result: Result<()>, commands: &Commands, c: ContractConsensus) -> Result<()> {
    if result.is_err() {
        commands.diagnostics();
    }
    c.stop().await?;
    result
}

#[tokio::test(flavor = "multi_thread")]
#[ignore = "docker"]
async fn governance_recovery_command_produces_and_lands() -> Result<()> {
    test_harness::init_tracing();
    let f = ContractFixture::deploy_config(1, 120).await?;
    set_interval_mining(&f.anvil.provider, 1).await?;
    let mut c = f.start_consensus().await?;
    let commands = Commands::new(&f, &c)?;
    let result: Result<()> = async {
        c.wait_for_height(6).await?;
        let mut original_lander = commands.start_lander(&c.cmt, &f.l2.http)?;
        wait_checkpoint(&f, &mut original_lander, 6).await?;
        original_lander.stop().await?;
        assert_eq!(f.checkpoint().await?.0, 6, "real original landing at c6");
        mine_l1_blocks(&f.anvil.provider, 3).await?;
        c.wait_for_height(9).await?;
        c.stop_node(0).await;
        let old_seven =
            f.l2.provider.get_block_by_number(7.into()).await?.context("old block7")?.header.hash;
        let old_chain = c.chain_id()?;
        let old_signing_path = c.signing_state_path(0);
        let old_signing_state = fs::read(&old_signing_path)?;
        let r = recover_and_finalize(&f, 6).await?;
        let installed = commands.fresh_stores("first")?;
        // The EL keeps the old canonical suffix above c: the start decision takes it as c.
        let mut node = commands.start_recovered(&installed, "first").await?;
        assert_ne!(installed.genesis()?.chain_id, old_chain);
        wait_committed(&c.cmt, 7, &mut node).await?;
        let status = c.cmt.abci_status().await?;
        assert_eq!((status.generation, status.trust_phase), (1, TrustPhase::Ready));
        let first = c.cmt.call("block", &[("height", "7".into())]).await?;
        let first_comet: tendermint::Block = serde_json::from_value(first["block"].clone())?;
        assert_eq!(first_comet.header.height.value(), 7);
        assert!(first_comet.header.last_block_id.is_none());
        assert!(first_comet.last_commit.is_none());
        let envelope = c.cmt.envelope(7).await?;
        let recovered_committed_hash = envelope.block.header.hash_slow();
        assert_ne!(recovered_committed_hash, old_seven);
        assert_eq!(
            f.l2.provider.get_block_by_number(7.into()).await?.unwrap().header.hash,
            recovered_committed_hash
        );
        wait_checkpoint(&f, &mut node, 12).await?;
        mine_l1_blocks(&f.anvil.provider, 3).await?;
        assert_eq!(c.cmt.signing_set(7).await?, f.fallback_keys.validator_set());
        assert!(envelope.anchor.is_some(), "the first recovered block has no anchor");
        for height in 7..=f.checkpoint().await?.0 {
            if let Some(anchor) = c.cmt.envelope(height).await?.anchor {
                assert!(
                    anchor.l1_header.number() >= r,
                    "every newly consumed root stays at or above R"
                );
            }
        }
        join_with_an_empty_el(&f, &c, 6).await?;
        node.stop().await?;
        assert_eq!(fs::read(old_signing_path)?, old_signing_state);
        f.l2.restart().await?;
        let mut restarted = commands.start_recovered(&installed, "restart").await?;
        wait_committed(&c.cmt, 14, &mut restarted).await?;
        let canonical_restarted_hash =
            f.l2.provider.get_block_by_number(7.into()).await?.unwrap().header.hash;
        assert_eq!(canonical_restarted_hash, recovered_committed_hash);
        restarted.stop().await?;
        ensure!(
            abci::Store::new(installed.app.clone()).load()?.is_some(),
            "real recovered app store"
        );
        Ok(())
    }
    .await;
    finish(result, &commands, c).await
}

#[tokio::test(flavor = "multi_thread")]
#[ignore = "docker"]
async fn nodes_join_at_a_landed_checkpoint() -> Result<()> {
    test_harness::init_tracing();
    let f = ContractFixture::deploy_config(4, 600).await?;
    set_interval_mining(&f.anvil.provider, 1).await?;
    let c = f.start_consensus().await?;
    let commands = Commands::new(&f, &c)?;
    let result: Result<()> = async {
        let mut lander = commands.start_lander(&c.cmt, &f.l2.http)?;
        wait_checkpoint(&f, &mut lander, 12).await?;
        // The app looks at its own finalized L1, where an earlier landing may still be the latest.
        mine_l1_blocks(&f.anvil.provider, 3).await?;
        join_with_an_empty_el(&f, &c, 0).await?;
        join_at_landed_checkpoint(&f, &c, "landed-full-node", None).await?;
        // No later landing, so the app trusts the chain before the validator holds a block.
        lander.stop().await?;
        mine_l1_blocks(&f.anvil.provider, 3).await?;
        let key_dir = f.key_storage.path().join("joiner");
        join_at_landed_checkpoint(&f, &c, "landed-validator", Some(key_dir)).await
    }
    .await;
    finish(result, &commands, c).await
}

/// The latest checkpoint of a halted chain is its last block, and a lost validator can still join
/// there and bring the chain back.
#[tokio::test(flavor = "multi_thread")]
#[ignore = "docker"]
async fn a_validator_without_stores_rejoins_a_halted_chain() -> Result<()> {
    test_harness::init_tracing();
    let f = ContractFixture::deploy_config(4, 600).await?;
    set_interval_mining(&f.anvil.provider, 1).await?;
    let mut c = f.start_consensus().await?;
    let commands = Commands::new(&f, &c)?;
    let result: Result<()> = async {
        c.wait_for_height(8).await?;
        let mut lander = commands.start_lander(&c.cmt, &f.l2.http)?;
        rejoin_a_halted_chain(&f, &mut c, &mut lander).await?;
        lander.stop().await
    }
    .await;
    finish(result, &commands, c).await
}

/// A bond registered before recovery first enters the snapshot at the new generation's c + 1.
#[tokio::test(flavor = "multi_thread")]
#[ignore = "docker"]
async fn recovery_generation_starts_on_generation_keys() -> Result<()> {
    test_harness::init_tracing();
    let f = ContractFixture::deploy_config(1, 120).await?;
    set_interval_mining(&f.anvil.provider, 1).await?;
    let staking = Staking::new(vec![f.l2.provider.clone()], f.params.staking).await?;
    let params = staking.params().await?;
    let stake = params.min_stake * U256::from(2);
    // Before consensus starts, so every anchor proves the minimum.
    f.set_min_total_stake(stake).await?;
    mine_l1_blocks(&f.anvil.provider, 3).await?;
    let mut c = f.start_consensus().await?;
    let mut commands = Commands::new(&f, &c)?;
    let result: Result<()> = async {
        let bond = staking.register(&staker(1), &f.keys[0], stake).await?;
        let x = bond.block;
        let fallback = f.fallback_keys.validator_set();
        let candidate = vec![(f.keys[0].pubkey(), params.power(stake)?)];
        c.wait_for_height(x + 4).await?;
        assert_eq!(
            c.cmt.signing_set(x + 3).await?,
            fallback,
            "registration waits for a full store"
        );

        let mut lander = commands.start_lander(&c.cmt, &f.l2.http)?;
        wait_checkpoint(&f, &mut lander, x + 3).await?;
        lander.stop().await?;
        // A landing broadcast before the stop is mined before c is read.
        mine_l1_blocks(&f.anvil.provider, 3).await?;
        let (start, _) = f.checkpoint().await?;
        assert!(start < test_harness::next_full_store(x));
        assert_eq!(staking.snapshot(BlockId::number(start)).await?.1, U256::ZERO);
        c.stop_node(0).await;
        recover_and_finalize(&f, start).await?;
        commands.start_height = start;
        commands.lander = false;
        let installed = commands.fresh_stores("candidate-start")?;
        let mut node = commands.start_recovered(&installed, "candidate-start").await?;
        wait_committed(&c.cmt, start + 4, &mut node).await?;
        assert_eq!(c.cmt.abci_status().await?.generation, 1);
        for height in [start + 1, start + 2] {
            assert_eq!(
                c.cmt.signing_set(height).await?,
                fallback,
                "the generation record's fallback key signs {height}"
            );
        }
        assert_eq!(c.cmt.signing_set(start + 3).await?, candidate, "the candidate signs c + 3");
        let (height, total, _) = staking.snapshot(BlockId::number(start + 1)).await?;
        assert_eq!(height, U256::from(start + 1), "the snapshot of c + 1");
        assert_eq!(total, stake, "the total stake in the snapshot of c + 1");
        node.stop().await?;
        Ok(())
    }
    .await;
    finish(result, &commands, c).await
}

/// `setFallbackKeys` with validator 1's key alone, then `recover`: validator 1 signs every height
/// of generation one alone while validator 0 stays stopped.
#[tokio::test(flavor = "multi_thread")]
#[ignore = "docker"]
async fn recovery_after_replacing_fallback_keys_starts_on_the_new_keys() -> Result<()> {
    test_harness::init_tracing();
    let f = ContractFixture::deploy_config(2, 120).await?;
    let p = &f.anvil.provider;
    set_interval_mining(p, 1).await?;
    let mut c = f.start_consensus().await?;
    let mut commands = Commands::for_node(&f, &c, 1)?;
    let result: Result<()> = async {
        c.wait_for_height(6).await?;
        let original = f.fallback_keys.validator_set();
        assert_eq!(c.cmt.signing_set(6).await?, original, "both fallback keys sign 6");
        let mut lander = commands.start_lander(&c.cmt, &commands.l2_http)?;
        wait_checkpoint(&f, &mut lander, 6).await?;
        lander.stop().await?;
        // A landing broadcast before the stop is mined before c is read.
        mine_l1_blocks(p, 3).await?;
        let (start, _) = f.checkpoint().await?;
        c.stop_node(0).await;
        c.stop_node(1).await;
        let replacement = FallbackKeys::new(vec![f.keys[1].pubkey()])?;
        f.set_fallback_keys(&replacement).await?;
        recover_and_finalize(&f, start).await?;
        commands.start_height = start;
        commands.lander = false;
        let installed = commands.fresh_stores("replaced")?;
        let mut node = commands.start_recovered(&installed, "replaced").await?;
        let rpc = &c.peers[1];
        wait_committed(rpc, start + 5, &mut node).await?;
        assert_eq!(rpc.abci_status().await?.generation, 1);
        let replaced = replacement.validator_set();
        for height in start + 1..=start + 4 {
            assert_eq!(rpc.signing_set(height).await?, replaced, "the new list signs {height}");
        }
        node.stop().await?;
        Ok(())
    }
    .await;
    finish(result, &commands, c).await
}

#[tokio::test(flavor = "multi_thread")]
#[ignore = "docker"]
async fn recovery_at_zero_and_a_second_generation_keep_the_old_signing_state() -> Result<()> {
    test_harness::init_tracing();
    let f = ContractFixture::deploy_config(1, 120).await?;
    set_interval_mining(&f.anvil.provider, 1).await?;
    let mut c = f.start_consensus().await?;
    let mut commands = Commands::new(&f, &c)?;
    commands.start_height = 0;
    c.stop_node(0).await;
    let result: Result<()> = async {
        recover_and_finalize(&f, 0).await?;
        commands.lander = false;
        let first_installed = commands.fresh_stores("g1")?;
        let mut first = commands.start_recovered(&first_installed, "generation-one-zero").await?;
        wait_committed(&c.cmt, 1, &mut first).await?;
        first.stop().await?;
        let first_state = signing_state_path(
            &f.key_storage.path().join("0"),
            &first_installed.genesis()?.chain_id,
        );
        let first_signed = fs::read(&first_state)?;
        recover_and_finalize(&f, 0).await?;
        commands.lander = true;
        // Generation two gets new stores; generation one's are never reused.
        let second_installed = commands.fresh_stores("g2")?;
        let mut second = commands.start_recovered(&second_installed, "generation-two-zero").await?;
        assert_ne!(first_installed.genesis()?, second_installed.genesis()?);
        wait_committed(&c.cmt, 1, &mut second).await?;
        let block: tendermint::Block = serde_json::from_value(
            c.cmt.call("block", &[("height", "1".into())]).await?["block"].clone(),
        )?;
        assert!(block.header.last_block_id.is_none());
        assert!(block.last_commit.is_none());
        assert_eq!(c.cmt.abci_status().await?.generation, 2);
        wait_checkpoint(&f, &mut second, 6).await?;
        second.stop().await?;
        assert_eq!(fs::read(first_state)?, first_signed, "generation two signed as generation one");
        Ok(())
    }
    .await;
    finish(result, &commands, c).await
}
