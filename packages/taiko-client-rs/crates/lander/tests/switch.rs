//! The switch's start write and first landing on the contract fixtures, against a mock live Unzen
//! Inbox. S is a real block of the fixture's EL, so the proxy proofs verify under its state root.
mod support;

use abci::{
    Engine, ParentInfo, PayloadVerdict,
    envelope::AnchorWitness,
    l1::{
        layout::inbox,
        source::{L1Source, RpcL1Source},
        witness::verify_anchor_witness,
    },
    rules::{self, HeaderInputs},
};
use alloy::{
    rpc::types::TransactionReceipt,
    sol_types::{SolCall, SolError},
};
use alloy_consensus::Header;
use alloy_eips::BlockId;
use alloy_primitives::{Address, B256, Bytes, U256, aliases::U48, b256};
use alloy_provider::{Provider, RootProvider};
use anyhow::{Context, Result, ensure};
use lander::{
    SidecarMode,
    l1::{LandingSource, RpcLandingSource},
};
use support::{
    ContractFixture,
    contracts::{
        EtnaInbox, EtnaSignalService, ICheckpointStore, L2_CHAIN_ID, MockUnzenInbox, Switching,
        USER_KEY, transact, view,
    },
    fixtures::FixtureChain,
};
use test_harness::{anvil_request, mine_l1_blocks};

/// The Etna start S, the last Unzen block.
const S: u64 = 1;

const IMPLEMENTATION_SLOT: B256 =
    b256!("360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc");

async fn assert_reverts(
    p: &RootProvider,
    sender: Address,
    to: Address,
    input: Vec<u8>,
    selector: [u8; 4],
) -> Result<()> {
    let error = transact(p, sender, to, input).await.expect_err("the call must revert");
    let text = format!("{error:#}");
    ensure!(
        text.contains(&alloy_primitives::hex::encode(selector)),
        "expected revert {}, got {text}",
        alloy_primitives::hex::encode(selector)
    );
    Ok(())
}

/// Sends `saveCheckpoint` as the impersonated Unzen Inbox.
///
/// Only the first call funds it: anvil would fold a later balance into the state of `L1_0`, the
/// start write's block, and the genesis proofs read there would stop matching its root.
async fn forward(
    f: &ContractFixture,
    unzen: Address,
    (number, hash, root): (u64, B256, B256),
) -> Result<TransactionReceipt> {
    let p = &f.anvil.provider;
    anvil_request::<serde_json::Value>(p, "anvil_impersonateAccount", serde_json::json!([unzen]))
        .await?;
    if p.get_balance(unzen).await?.is_zero() {
        anvil_request::<serde_json::Value>(
            p,
            "anvil_setBalance",
            serde_json::json!([unzen, "0xde0b6b3a7640000"]),
        )
        .await?;
    }
    transact(
        p,
        unzen,
        f.inbox,
        EtnaInbox::saveCheckpointCall {
            _checkpoint: ICheckpointStore::Checkpoint {
                blockNumber: U48::from(number),
                blockHash: hash,
                stateRoot: root,
            },
        }
        .abi_encode(),
    )
    .await
}

async fn now(p: &RootProvider) -> Result<u64> {
    Ok(p.get_block_by_number(alloy_eips::BlockNumberOrTag::Latest)
        .await?
        .context("L1 head")?
        .header
        .timestamp)
}

/// Builds an empty S on the EL's genesis and makes it canonical: an Etna-built stand-in for the
/// last Unzen block, of which only the hash, state root and timestamp matter.
async fn build_start(f: &ContractFixture) -> Result<Header> {
    let source = RpcL1Source::new(f.anvil.provider.clone());
    let number = source.finalized_number().await?;
    let l1_header = source.header(number).await?;
    let witness = source.account_witness(f.inbox, &inbox::anchor_slots(), number).await?;
    let anchor = verify_anchor_witness(&AnchorWitness { l1_header, inbox: witness }, f.inbox)?;
    let genesis = &f.parent_header;
    let parent = ParentInfo {
        number: genesis.number,
        hash: genesis.hash_slow(),
        timestamp: genesis.timestamp,
        gas_limit: genesis.gas_limit,
        gas_used: genesis.gas_used,
        base_fee: genesis.base_fee_per_gas.context("genesis base fee")?,
        difficulty: genesis.difficulty,
        grandparent_timestamp: 0,
    };
    let expected = rules::expected_header(&HeaderInputs {
        height: S,
        beneficiary: f.params.fee_recipient,
        parent: &parent,
        anchor: &anchor,
        bft_time_secs: anchor.timestamp,
        generation: 0,
        miss_bitmap: 0,
        params: &f.params,
        min_base_fee: protocol::shasta::constants::min_base_fee_for_chain(L2_CHAIN_ID),
    })?;
    let engine = f.l2.engine()?;
    let attributes =
        rules::payload_attributes(&expected, anchor.hash, Some(Bytes::from_static(&[0xc0])));
    let block = engine.build_block(parent.hash, attributes).await?;
    rules::check_header(&block.header, &expected)?;
    ensure!(engine.new_payload(&block).await? == PayloadVerdict::Valid, "S is not valid");
    let hash = block.header.hash_slow();
    ensure!(
        engine.forkchoice(hash, hash, B256::ZERO).await? == PayloadVerdict::Valid,
        "S did not become canonical"
    );
    Ok(block.header)
}

async fn implementation(f: &ContractFixture, proxy: Address, at: B256) -> Result<Address> {
    let slot = U256::from_be_bytes(IMPLEMENTATION_SLOT.0);
    let word = f.l2.provider.get_storage_at(proxy, slot).block_id(BlockId::hash(at)).await?;
    let implementation = Address::from_word(B256::from(word));
    ensure!(!implementation.is_zero(), "the proxy {proxy} has no implementation at S");
    Ok(implementation)
}

#[tokio::test]
#[ignore = "requires Docker: actual Etna contracts on Osaka anvil"]
async fn switch_start_write_comes_from_the_multisig_and_the_first_landing_reads_no_unzen_state()
-> Result<()> {
    let (mut f, Switching { unzen, fork_time, genesis_setter: multisig }) =
        ContractFixture::deploy_switching(3_600).await?;
    let p = f.anvil.provider.clone();
    let user: Address = USER_KEY.parse::<alloy::signers::local::PrivateKeySigner>()?.address();
    assert_eq!(view(&p, f.inbox, EtnaInbox::genesisSetterCall {}, None).await?, multisig);
    // The contracts take S's hash from the Unzen tip and its root from the forwarded checkpoint.
    let start = build_start(&f).await?;
    let (hash, root) = (start.hash_slow(), start.state_root);
    assert!(start.timestamp < fork_time, "S is not before the fork time");
    let signal_service = abci::l2_signal_service_address(L2_CHAIN_ID);
    let signal_service_implementation = implementation(&f, signal_service, hash).await?;
    let staking_implementation = implementation(&f, f.params.staking, hash).await?;
    let switch = f.params.switch.as_mut().context("switching parameters")?;
    switch.signal_service_implementation = signal_service_implementation;
    switch.staking_implementation = staking_implementation;
    let set_etna_genesis = EtnaInbox::setEtnaGenesisCall { _s: U48::from(S) }.abi_encode();

    // The root-only SignalService keeps the state root alone and answers a zero hash.
    forward(&f, unzen, (S, hash, root)).await?;
    let saved = view(
        &p,
        f.signal,
        EtnaSignalService::getCheckpointCall { _blockNumber: U48::from(S) },
        None,
    )
    .await?;
    assert_eq!((saved.blockHash, saved.stateRoot), (B256::ZERO, root));

    assert!(now(&p).await? < fork_time);
    assert_reverts(
        &p,
        multisig,
        f.inbox,
        set_etna_genesis.clone(),
        EtnaInbox::BeforeEtnaForkTime::SELECTOR,
    )
    .await?;
    anvil_request::<serde_json::Value>(
        &p,
        "evm_setNextBlockTimestamp",
        serde_json::json!([fork_time]),
    )
    .await?;
    mine_l1_blocks(&p, 1).await?;
    assert_reverts(
        &p,
        multisig,
        f.inbox,
        set_etna_genesis.clone(),
        EtnaInbox::ProposalsNotClosed::SELECTOR,
    )
    .await?;
    let cutoff = U48::from(fork_time - 12);
    transact(
        &p,
        f.admin,
        unzen,
        MockUnzenInbox::setProposeCutoffCall { _cutoff: cutoff }.abi_encode(),
    )
    .await?;
    let unproven = MockUnzenInbox::setCoreStateCall {
        _nextProposalId: U48::from(5),
        _lastFinalizedProposalId: U48::from(3),
        _lastFinalizedBlockHash: hash,
    };
    transact(&p, f.admin, unzen, unproven.abi_encode()).await?;
    assert_reverts(
        &p,
        multisig,
        f.inbox,
        set_etna_genesis.clone(),
        EtnaInbox::UnzenNotFinalized::SELECTOR,
    )
    .await?;
    // A finalized Unzen tip without a hash is no start.
    let hashless = MockUnzenInbox::setCoreStateCall {
        _nextProposalId: U48::from(5),
        _lastFinalizedProposalId: U48::from(4),
        _lastFinalizedBlockHash: B256::ZERO,
    };
    transact(&p, f.admin, unzen, hashless.abi_encode()).await?;
    assert_reverts(
        &p,
        multisig,
        f.inbox,
        set_etna_genesis.clone(),
        EtnaInbox::UnzenTipHashZero::SELECTOR,
    )
    .await?;

    // Every gate passes, yet only the multisig may write the start.
    let final_state = MockUnzenInbox::setCoreStateCall {
        _nextProposalId: U48::from(5),
        _lastFinalizedProposalId: U48::from(4),
        _lastFinalizedBlockHash: hash,
    };
    transact(&p, f.admin, unzen, final_state.abi_encode()).await?;
    assert_reverts(
        &p,
        user,
        f.inbox,
        set_etna_genesis.clone(),
        EtnaInbox::NotGenesisSetter::SELECTOR,
    )
    .await?;
    let start_landing = EtnaInbox::landingsCall { _height: U256::from(S) };
    let unwritten = view(&p, f.inbox, start_landing.clone(), None).await?;
    assert_eq!(unwritten.elHash, B256::ZERO);
    let written = transact(&p, multisig, f.inbox, set_etna_genesis.clone()).await?;
    let l1_0 = written.block_number.context("start write block")?;
    let event = written.decoded_log::<EtnaInbox::StartWritten>().context("StartWritten")?;
    assert_eq!(
        (event.data.height, event.data.blockHash, event.data.stateRoot),
        (U256::from(S), hash, root)
    );
    let recorded = view(&p, f.inbox, start_landing, None).await?;
    assert_eq!(
        (
            recorded.parentHeight.to::<u64>(),
            recorded.generation.to::<u64>(),
            recorded.elHash,
            recorded.cometHash
        ),
        (S, 0, hash, B256::ZERO)
    );
    assert_eq!(f.checkpoint().await?, (S, hash));
    assert_reverts(
        &p,
        multisig,
        f.inbox,
        set_etna_genesis,
        EtnaInbox::StartAlreadyWritten::SELECTOR,
    )
    .await?;
    for number in [S, S + 1] {
        let error = forward(&f, unzen, (number, hash, root)).await.expect_err("forwarder closed");
        let text = format!("{error:#}");
        let closed = alloy_primitives::hex::encode(EtnaInbox::ForwardingClosed::SELECTOR);
        ensure!(text.contains(&closed), "forwarder after the start write: {text}");
    }

    mine_l1_blocks(&p, 4).await?;
    let source = RpcLandingSource::new(p.clone(), f.l2.provider.clone(), f.params.clone());
    let snapshot = source.snapshot().await?;
    assert_eq!(snapshot.checkpoint_height, S);
    assert_eq!(snapshot.checkpoint_hash, hash);
    assert_eq!(
        (snapshot.genesis.genesis_height, snapshot.genesis.genesis_hash, snapshot.genesis.l1_0),
        (S, hash, l1_0)
    );
    f.genesis = snapshot.genesis.clone();
    let doc = abci::build_genesis(&abci::RpcL1Source::new(p.clone()), &f.params).await?;
    assert_eq!(doc.initial_height, (S + 1).to_string());

    // The first landing reads no Unzen state: the start write already checked the cutoff.
    transact(
        &p,
        f.admin,
        unzen,
        MockUnzenInbox::setProposeCutoffRevertsCall { _reverts: true }.abi_encode(),
    )
    .await?;
    transact(&p, f.admin, unzen, unproven.abi_encode()).await?;
    f.parent_header = start;
    let mut chain = FixtureChain::new(&f).await?;
    chain.extend(&f, S + 2).await?;
    let request = chain.prepare(&f, S + 2, SidecarMode::Eip7594).await?;
    let batch = &request.batch;
    let witnessed = |witness: &Option<abci::AccountWitness>| witness.as_ref().map(|w| w.address);
    assert_eq!(witnessed(&batch.start_signal_service_witness), Some(signal_service));
    assert_eq!(witnessed(&batch.start_staking_witness), Some(f.params.staking));
    assert_eq!(batch.input.parentHeight, U256::from(S));
    f.expect_statement(batch.statement_hash).await?;
    let landed = land(&f, &request).await?;
    let event = landed.decoded_log::<EtnaInbox::Landed>().context("Landed")?;
    assert_eq!(event.data.parentHeight, U256::from(S));
    assert_eq!(event.data.lastHeight, U256::from(S + 2));
    assert_eq!(f.checkpoint().await?, (S + 2, chain.headers[2].hash_slow()));
    f.l2.stop().await?;
    f.anvil.stop().await
}

async fn land(f: &ContractFixture, request: &lander::ProofRequest) -> Result<TransactionReceipt> {
    let landed = support::contracts::land(&f.anvil.provider, request).await?;
    ensure!(landed.status(), "the first landing from S reverted: {}", landed.transaction_hash);
    Ok(landed)
}
