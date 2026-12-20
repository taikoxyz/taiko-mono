//! Actual governance recovery from a settled checkpoint with stock consensus and pinned EL.
#[path = "../../../crates/lander/tests/support/mod.rs"]
mod contracts_support;
mod support {
    pub mod checkpoint_import;
    pub mod recovery;
}
use abci::fallback::FallbackKeys;
use alloy::sol_types::SolCall;
use alloy_eips::{BlockId, BlockNumberOrTag};
use alloy_primitives::U256;
use alloy_provider::Provider;
use anyhow::{Context, Result, ensure};
use contracts_support::{
    ContractFixture,
    contracts::{EtnaInbox, transact_in_one_block, view},
};
use std::fs;
use support::recovery::{
    Commands, Liveness, recover_and_finalize, recover_call, snapshot, wait_checkpoint,
    wait_committed,
};
use test_harness::{ContractConsensus, Staking, mine_l1_blocks, set_interval_mining, staker};

#[tokio::test(flavor = "multi_thread")]
#[ignore = "docker"]
async fn governance_recovery_command_produces_and_lands() -> Result<()> {
    checkpoint_roundtrip(false).await
}

/// Imports at the fixed start (s = 6, InitChain builds app state) and at a later landing.
#[tokio::test(flavor = "multi_thread")]
#[ignore = "docker"]
async fn checkpoint_import_recovered_fixed_and_landed_points_continue_stock() -> Result<()> {
    checkpoint_roundtrip(true).await
}

/// Land c = 6, recover, land again and optionally import the recovered checkpoints.
async fn checkpoint_roundtrip(with_import: bool) -> Result<()> {
    test_harness::init_tracing();
    let f = ContractFixture::deploy_config(1, 120).await?;
    set_interval_mining(&f.anvil.provider, 1).await?;
    let mut c = ContractConsensus::start_native(
        f.anvil.http.clone(),
        &f.l2,
        f.params.clone(),
        vec![f.signer_storage.path().join("0")],
    )
    .await?;
    let mut commands = Commands::new(&f, &c)?;
    if with_import {
        support::checkpoint_import::enable_recovery_archive(&mut commands)?;
        // The import lands exactly via `--land-to`; no lander may land past it first.
        commands.lander = false;
    }
    let result: Result<()> =
        async {
            c.wait_for_height(6).await?;
            let mut original_lander = commands.start_lander(&c.cmt, &f.l2.http)?;
            wait_checkpoint(&f, &mut original_lander, 6).await?;
            original_lander.stop().await?;
            assert_eq!(f.checkpoint().await?.0, 6, "real original landing at c6");
            mine_l1_blocks(&f.anvil.provider, 3).await?;
            c.wait_for_height(9).await?;
            let mut old_blocks = vec![];
            for height in 1..=6 {
                old_blocks.push(c.cmt.envelope(height).await?.block);
            }
            c.stop_node(0).await?;
            let old_head =
                f.l2.provider
                    .get_block_by_number(BlockNumberOrTag::Latest)
                    .await?
                    .context("old EL head")?
                    .header;
            assert!(old_head.number > 6);
            let old_seven =
                f.l2.provider
                    .get_block_by_number(7.into())
                    .await?
                    .context("old block7")?
                    .header
                    .hash;
            let old_chain = c.chain_id()?;
            let old_hrs_path = c.signing_state_path(0);
            let old_key_path = f.signer_storage.path().join("0/key.json");
            let old_wal_path = c.comet_home(0).join("data/cs.wal/wal");
            let old_hrs = fs::read(&old_hrs_path)?;
            let old_key = fs::read(&old_key_path)?;
            let old_wal = fs::read(&old_wal_path)?;
            recover_and_finalize(&f, 6).await?;
            let plan = commands.prepare_command(1).await?;
            assert_eq!(
                f.l2.provider
                    .get_block_by_number(BlockNumberOrTag::Latest)
                    .await?
                    .unwrap()
                    .header
                    .hash,
                old_head.hash,
                "prepare leaves old canonical suffix intact"
            );
            build_unpromoted_generation_candidate(&f, old_head.hash).await?;
            let installed = commands.install_command(&plan, "first").await?;
            // A new HRS domain; the old chain's HRS keeps its bytes.
            let new_chain = installed.chain_id()?;
            assert_ne!(new_chain, old_chain);
            assert_eq!(
                fs::read_to_string(test_harness::signer_domains_log(
                    &f.signer_storage.path().join("0")
                ))?,
                format!("etna-signer-domains-v1\n{old_chain}\n{new_chain}\n")
            );
            assert_eq!(fs::read(&old_hrs_path)?, old_hrs);
            let mut node = commands.start_recovered(&installed, "first").await?;
            wait_committed(&c.cmt, 7, &mut node).await?;
            node.running()?;
            let private_trust = commands.private_trust(&installed).await?;
            assert_eq!(private_trust["schema_version"], 2);
            assert_eq!(private_trust["generation"], 1);
            assert_eq!(private_trust["phase"], "ready");
            assert_eq!(private_trust["recovery_start"]["height"], 6);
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
            let stock = commands.dir.path().join("stock-state");
            let import_at = if with_import {
                // docs/checkpoint-import.md: snapshot, then land the height after it.
                wait_committed(&c.cmt, 11, &mut node).await?;
                node.stop().await?;
                support::checkpoint_import::copy_stock_state(&installed.home, &stock)?;
                let s = support::checkpoint_import::snapshot_height(&stock).await? + 1;
                node = commands.start_recovered(&installed, "after-stock-snapshot").await?;
                wait_committed(&c.cmt, s, &mut node).await?;
                commands.land_to(&c.cmt, s).await?;
                Some(s)
            } else {
                wait_checkpoint(&f, &mut node, 12).await?;
                None
            };
            mine_l1_blocks(&f.anvil.provider, 3).await?;
            let source = lander::l1::RpcLandingSource::new(
                f.anvil.provider.clone(),
                f.l2.provider.clone(),
                f.params.clone(),
            );
            use lander::l1::LandingSource;
            let landed = source.snapshot().await?;
            assert_eq!(landed.generation, 1);
            assert!(landed.checkpoint_height > 6);
            let recovery = landed.recovery.as_ref().context("authenticated recovery start")?;
            assert_eq!(recovery.fallback_keys_hash, f.fallback_keys.hash());
            let mut signers: Vec<_> = c
                .cmt
                .validators(Some(7))
                .await?
                .into_iter()
                .map(|validator| (validator.pubkey, validator.power))
                .collect();
            signers.sort();
            assert_eq!(signers, f.fallback_keys.validator_set());
            eprintln!(
                "first recovered witness: height=7 R={} consumed={}",
                recovery.l1_number,
                envelope.anchor.as_ref().unwrap().l1_header.number()
            );
            assert!(
                envelope
                    .anchor
                    .as_ref()
                    .context("first recovered anchor witness")?
                    .l1_header
                    .number() >=
                    recovery.l1_number
            );
            for height in 7..=landed.checkpoint_height {
                if let Some(anchor) = c.cmt.envelope(height).await?.anchor {
                    assert!(
                        anchor.l1_header.number() >= recovery.l1_number,
                        "every newly consumed root stays at or above R"
                    );
                }
            }
            if let Some(s) = import_at {
                support::checkpoint_import::recovered(
                    &f,
                    &c,
                    &commands,
                    &installed,
                    &old_blocks,
                    &stock,
                    s,
                )
                .await?;
                node.stop().await?;
                assert_eq!(fs::read(old_hrs_path)?, old_hrs);
                assert_eq!(fs::read(old_key_path)?, old_key);
                assert_eq!(fs::read(old_wal_path)?, old_wal);
                return Ok(());
            }
            support::recovery::full_node::join_after_landing(&f, &c, &old_blocks).await?;
            node.stop().await?;
            assert_eq!(fs::read(old_hrs_path)?, old_hrs);
            assert_eq!(fs::read(old_key_path)?, old_key);
            assert_eq!(fs::read(old_wal_path)?, old_wal);
            let dummy: serde_json::Value = serde_json::from_slice(&fs::read(
                installed.home.join("data/priv_validator_state.json"),
            )?)?;
            assert_eq!(dummy["height"], "0", "stock local dummy never signs");
            f.l2.restart().await?;
            let mut restarted = commands.start_recovered(&installed, "restart").await?;
            wait_committed(&c.cmt, 14, &mut restarted).await?;
            let canonical_restarted_hash =
                f.l2.provider.get_block_by_number(7.into()).await?.unwrap().header.hash;
            assert_eq!(canonical_restarted_hash, recovered_committed_hash);
            restarted.stop().await?;
            ensure!(
                installed.app.join(abci::store::STATE_FILE).is_file(),
                "real recovered app store"
            );
            Ok(())
        }
        .await;
    if result.is_err() {
        commands.diagnostics();
        f.anvil.dump_logs();
    }
    c.stop().await?;
    result
}

async fn build_unpromoted_generation_candidate(
    f: &ContractFixture,
    old_head: alloy_primitives::B256,
) -> Result<()> {
    use abci::{
        Engine, L1Source,
        rules::{self, HeaderInputs},
    };
    use alloy_rlp::Decodable;
    use lander::l1::LandingSource;
    let snapshot = lander::l1::RpcLandingSource::new(
        f.anvil.provider.clone(),
        f.l2.provider.clone(),
        f.params.clone(),
    )
    .snapshot()
    .await?;
    let recovery = snapshot.recovery.context("authenticated recovery start for actual EL probe")?;
    let bytes = snapshot.recovery_witness.context("authenticated recovery evidence")?;
    let witness = abci::RecoveryWitness::decode(&mut bytes.as_ref())?;
    let parent = abci::recovery::recovery_parent(&witness);
    let anchor_proof = abci::RpcL1Source::new(f.anvil.provider.clone())
        .account_witness(
            f.inbox,
            &abci::l1::layout::inbox::anchor_slots(),
            snapshot.l1_header.number(),
        )
        .await?;
    let anchor = abci::l1::verify_anchor_witness(
        &abci::AnchorWitness { l1_header: snapshot.l1_header, inbox: anchor_proof },
        f.inbox,
    )?;
    assert!(anchor.number >= recovery.l1_number);
    let expected = rules::expected_header(&HeaderInputs {
        height: recovery.height + 1,
        parent: &parent,
        anchor: &anchor,
        bft_time_secs: anchor.timestamp,
        generation: recovery.generation,
        miss_bitmap: 0,
        beneficiary: f.params.fee_recipient,
        params: &f.params,
        min_base_fee: protocol::shasta::constants::min_base_fee_for_chain(f.params.l2_chain_id),
    })?;
    let candidate =
        f.l2.engine()?
            .build_block(
                recovery.el_hash,
                rules::payload_attributes(
                    &expected,
                    anchor.hash,
                    Some(alloy_primitives::Bytes::from_static(&[0xc0])),
                ),
            )
            .await?;
    rules::check_header(&candidate.header, &expected)?;
    assert!(candidate.transactions.is_empty());
    assert_eq!(
        f.l2.provider.get_block_by_number(BlockNumberOrTag::Latest).await?.unwrap().header.hash,
        old_head,
        "building on c must leave the old canonical suffix above c intact until Commit"
    );
    eprintln!(
        "actual unpromoted candidate: parent={} old canonical head retained={old_head}",
        recovery.height
    );
    Ok(())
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
    let mut c = ContractConsensus::start_native(
        f.anvil.http.clone(),
        &f.l2,
        f.params.clone(),
        vec![f.signer_storage.path().join("0")],
    )
    .await?;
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
        c.stop_node(0).await?;
        recover_and_finalize(&f, start).await?;
        commands.start_height = start;
        commands.lander = false;
        let plan = commands.prepare_command(1).await?;
        let installed = commands.install_command(&plan, "candidate-start").await?;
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
    if result.is_err() {
        commands.diagnostics();
    }
    c.stop().await?;
    result
}

/// `setMinTotalStake(2^256 − 1)` and `recover` in one L1 block: the snapshot still holds the bond,
/// but no candidate is usable, so the generation key signs every height.
#[tokio::test(flavor = "multi_thread")]
#[ignore = "docker"]
async fn recovery_with_maximum_min_total_stake_stays_on_generation_keys() -> Result<()> {
    test_harness::init_tracing();
    let f = ContractFixture::deploy_config(1, 160).await?;
    let p = &f.anvil.provider;
    set_interval_mining(p, 1).await?;
    let staking = Staking::new(vec![f.l2.provider.clone()], f.params.staking).await?;
    let params = staking.params().await?;
    let stake = params.min_stake * U256::from(2);
    // Before consensus starts, so every anchor proves the minimum.
    f.set_min_total_stake(stake).await?;
    mine_l1_blocks(p, 3).await?;
    let mut c = ContractConsensus::start_native(
        f.anvil.http.clone(),
        &f.l2,
        f.params.clone(),
        vec![f.signer_storage.path().join("0")],
    )
    .await?;
    let mut commands = Commands::new(&f, &c)?;
    let result: Result<()> = async {
        let fallback = f.fallback_keys.validator_set();
        let bond = staking.register(&staker(1), &f.keys[0], params.min_stake).await?;
        c.wait_for_height(bond.block + 4).await?;
        assert_eq!(
            c.cmt.signing_set(bond.block + 3).await?,
            fallback,
            "a bond below the minimum leaves the fallback key signing"
        );
        let t = staking.top_up(&staker(1), bond.id, params.min_stake).await?;
        let joined = test_harness::next_full_store(t) + 2;
        c.wait_for_height(joined + 1).await?;
        let candidate = vec![(f.keys[0].pubkey(), params.power(stake)?)];
        assert_eq!(c.cmt.signing_set(joined - 1).await?, fallback);
        assert_eq!(c.cmt.signing_set(joined).await?, candidate);
        let start = joined;
        commands.land_to(&c.cmt, start).await?;
        mine_l1_blocks(p, 3).await?;
        c.stop_node(0).await?;
        let (owner, recover) = recover_call(&f, start).await?;
        let maximum = EtnaInbox::setMinTotalStakeCall { _value: U256::MAX }.abi_encode();
        transact_in_one_block(p, &[(owner, f.inbox, maximum), (owner, f.inbox, recover)]).await?;

        mine_l1_blocks(p, 3).await?;
        commands.start_height = start;
        commands.lander = false;
        let plan = commands.prepare_command(1).await?;
        let installed = commands.install_command(&plan, "maximum").await?;
        let mut node = commands.start_recovered(&installed, "maximum").await?;
        wait_committed(&c.cmt, start + 5, &mut node).await?;
        assert_eq!(c.cmt.abci_status().await?.generation, 1);
        for height in start + 1..=start + 4 {
            assert_eq!(
                c.cmt.signing_set(height).await?,
                fallback,
                "the fallback key signs {height}"
            );
        }
        let (height, total, _) = staking.snapshot(BlockId::number(start + 1)).await?;
        assert_eq!(height, U256::from(start + 1), "the snapshot of c + 1");
        assert_eq!(total, stake, "the snapshot of c + 1 still holds the bond");
        let signers = c.cmt.abci_signers().await?;
        assert_eq!(signers.after.fallback_reason, Some(abci::FallbackReason::MinTotalStakeMax));
        node.stop().await?;
        Ok(())
    }
    .await;
    if result.is_err() {
        commands.diagnostics();
    }
    c.stop().await?;
    result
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
    let dirs = (0..2).map(|i| f.signer_storage.path().join(i.to_string())).collect();
    let mut c =
        ContractConsensus::start_native(f.anvil.http.clone(), &f.l2, f.params.clone(), dirs)
            .await?;
    let mut commands = Commands::for_node(&f, &c, 1)?;
    let result: Result<()> = async {
        c.wait_for_height(6).await?;
        let original = f.fallback_keys.validator_set();
        assert_eq!(c.cmt.signing_set(6).await?, original, "both fallback keys sign 6");
        let mut lander = commands.start_lander(&c.cmt, &f.l2.http)?;
        wait_checkpoint(&f, &mut lander, 6).await?;
        lander.stop().await?;
        // A landing broadcast before the stop is mined before c is read.
        mine_l1_blocks(p, 3).await?;
        let (start, _) = f.checkpoint().await?;
        c.stop_node(0).await?;
        c.stop_node(1).await?;
        let replacement = FallbackKeys::new(vec![f.keys[1].pubkey()])?;
        f.set_fallback_keys(&replacement).await?;
        recover_and_finalize(&f, start).await?;
        commands.start_height = start;
        commands.lander = false;
        let plan = commands.prepare_command(1).await?;
        let installed = commands.install_command(&plan, "replaced").await?;
        let mut node = commands.start_recovered(&installed, "replaced").await?;
        let rpc = &c.peers[1];
        wait_committed(rpc, start + 5, &mut node).await?;
        assert_eq!(rpc.abci_status().await?.generation, 1);
        let replaced = replacement.validator_set();
        for height in start + 1..=start + 4 {
            assert_eq!(rpc.signing_set(height).await?, replaced, "the new list signs {height}");
        }
        assert_eq!(
            view(p, f.inbox, EtnaInbox::fallbackKeysHashCall {}, None).await?,
            replacement.hash(),
            "the Inbox's list after the proposal"
        );
        eprintln!("replaced the fallback keys and recovered at c = {start}");
        node.stop().await?;
        Ok(())
    }
    .await;
    if result.is_err() {
        commands.diagnostics();
    }
    c.stop().await?;
    result
}

#[tokio::test(flavor = "multi_thread")]
#[ignore = "docker"]
async fn governance_recovery_zero_start_and_second_generation_preserve_archives() -> Result<()> {
    test_harness::init_tracing();
    let f = ContractFixture::deploy_config(1, 120).await?;
    set_interval_mining(&f.anvil.provider, 1).await?;
    let mut c = ContractConsensus::start_native(
        f.anvil.http.clone(),
        &f.l2,
        f.params.clone(),
        vec![f.signer_storage.path().join("0")],
    )
    .await?;
    let mut commands = Commands::new(&f, &c)?;
    commands.start_height = 0;
    c.stop_node(0).await?;
    let old_chain = c.chain_id()?;
    let old_state = c.signing_state_path(0);
    let old_hrs = fs::read(&old_state)?;
    let old_wal = fs::read(c.comet_home(0).join("data/cs.wal/wal"))?;
    let result: Result<()> = async {
        recover_and_finalize(&f, 0).await?;
        commands.lander = false;
        let first_plan = commands.prepare_command(1).await?;
        let first_installed = commands.install_command(&first_plan, "g1").await?;
        let mut first = commands.start_recovered(&first_installed, "generation-one-zero").await?;
        wait_committed(&c.cmt, 1, &mut first).await?;
        first.stop().await?;
        assert_eq!(f.checkpoint().await?.0, 0, "no landing before second recovery");
        let first_domain = archived_domain_states(&f)?;
        assert!(!first_domain.is_empty());
        let first_stores = snapshot(&[&first_installed.home, &first_installed.app])?;
        assert!(first_stores.iter().any(|(path, _)| path.ends_with("data/cs.wal/wal")));
        recover_and_finalize(&f, 0).await?;
        commands.lander = true;
        let second_plan = commands.prepare_command(2).await?;
        assert_ne!(fs::read(&first_plan)?, fs::read(&second_plan)?);
        // Generation two gets new stores; generation one's are never reused.
        let second_installed = commands.install_command(&second_plan, "g2").await?;
        let mut second = commands.start_recovered(&second_installed, "generation-two-zero").await?;
        wait_committed(&c.cmt, 1, &mut second).await?;
        let block: tendermint::Block = serde_json::from_value(
            c.cmt.call("block", &[("height", "1".into())]).await?["block"].clone(),
        )?;
        assert!(block.header.last_block_id.is_none());
        assert!(block.last_commit.is_none());
        assert_eq!(c.cmt.abci_status().await?.generation, 2);
        wait_checkpoint(&f, &mut second, 6).await?;
        mine_l1_blocks(&f.anvil.provider, 3).await?;
        use lander::l1::LandingSource;
        let snapshot = lander::l1::RpcLandingSource::new(
            f.anvil.provider.clone(),
            f.l2.provider.clone(),
            f.params.clone(),
        )
        .snapshot()
        .await?;
        assert_eq!(snapshot.generation, 2);
        assert!(snapshot.checkpoint_height > 0);
        assert_eq!(snapshot.recovery.as_ref().unwrap().height, 0);
        second.stop().await?;
        assert_eq!(fs::read(&old_state)?, old_hrs);
        assert_eq!(fs::read(c.comet_home(0).join("data/cs.wal/wal"))?, old_wal);
        for (path, bytes) in first_domain {
            assert_eq!(fs::read(path)?, bytes);
        }
        assert_eq!(
            fs::read_to_string(test_harness::signer_domains_log(
                &f.signer_storage.path().join("0")
            ))?,
            format!(
                "etna-signer-domains-v1\n{old_chain}\n{}\n{}\n",
                first_installed.chain_id()?,
                second_installed.chain_id()?
            )
        );
        assert_eq!(
            support::recovery::snapshot(&[&first_installed.home, &first_installed.app])?,
            first_stores,
            "the generation-one home and app directory are never reused"
        );
        Ok(())
    }
    .await;
    if result.is_err() {
        commands.diagnostics();
    }
    c.stop().await?;
    result
}

/// Validator 0's `<chain_id>.json` HRS files.
fn archived_domain_states(f: &ContractFixture) -> Result<Vec<(std::path::PathBuf, Vec<u8>)>> {
    let mut states = snapshot(&[&f.signer_storage.path().join("0/hrs")])?;
    states.retain(|(path, _)| path.extension().is_some_and(|ext| ext == "json"));
    Ok(states)
}

#[tokio::test(flavor = "multi_thread")]
#[ignore = "docker"]
async fn governance_recovery_linux_comet_uid_reads_p2p_and_cannot_read_registered_key() -> Result<()>
{
    test_harness::init_tracing();
    let f = ContractFixture::deploy_config(1, 120).await?;
    set_interval_mining(&f.anvil.provider, 1).await?;
    let mut c = ContractConsensus::start_native(
        f.anvil.http.clone(),
        &f.l2,
        f.params.clone(),
        vec![f.signer_storage.path().join("0")],
    )
    .await?;
    let mut commands = Commands::new(&f, &c)?;
    commands.start_height = 0;
    c.stop_node(0).await?;
    let fixture_hrs = format!("/fixture/signer/hrs/{}.json", c.chain_id()?);
    let archives = [
        f.signer_storage.path().join("0/key.json"),
        c.signing_state_path(0),
        c.comet_home(0).join("data/cs.wal/wal"),
        c.app_dir(0).join("abci-state.json"),
    ]
    .into_iter()
    .map(|path| Ok((path.clone(), fs::read(path)?)))
    .collect::<Result<Vec<_>>>()?;
    let runtime = support::recovery::linux::LinuxRuntime::start(&f, &c, &commands)?;
    for ((_, bytes), remote) in archives.iter().zip([
        "/fixture/signer/key.json",
        &fixture_hrs,
        "/fixture/original-comet/data/cs.wal/wal",
        "/fixture/original-app/abci-state.json",
    ]) {
        assert_eq!(runtime.read(remote)?, *bytes, "retained legacy input copied without rewriting");
    }
    let result: Result<()> = async {
        recover_and_finalize(&f, 0).await?;
        runtime.prepare_and_install(&commands).await?;
        let mut node = runtime.start_recovered(&f, &commands).await?;
        wait_committed(&c.cmt, 1, &mut node).await?;
        runtime.assert_uid_boundary()?;
        wait_checkpoint(&f, &mut node, 6).await?;
        mine_l1_blocks(&f.anvil.provider, 3).await?;
        use lander::l1::LandingSource;
        let snapshot = lander::l1::RpcLandingSource::new(
            f.anvil.provider.clone(),
            f.l2.provider.clone(),
            f.params.clone(),
        )
        .snapshot()
        .await?;
        assert_eq!(snapshot.generation, 1);
        assert!(snapshot.checkpoint_height > 0);
        node.stop().await?;
        assert_eq!(runtime.read(&fixture_hrs)?, archives[1].1);
        assert_eq!(runtime.read("/fixture/original-comet/data/cs.wal/wal")?, archives[2].1);
        for (path, bytes) in &archives {
            assert_eq!(fs::read(path)?, *bytes);
        }
        Ok(())
    }
    .await;
    if result.is_err() {
        commands.diagnostics();
    }
    drop(runtime);
    c.stop().await?;
    result
}
