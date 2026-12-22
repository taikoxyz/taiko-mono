//! The switch's start write and first landing on the contract fixtures, against a mock live Unzen
//! Inbox.
mod support;

use alloy::{rpc::types::TransactionReceipt, sol_types::SolCall};
use alloy_consensus::Header;
use alloy_primitives::{Address, B256, U256, aliases::U48};
use anyhow::{Context, Result, ensure};
use support::{
    ContractFixture,
    contracts::{
        EtnaInbox, EtnaSignalService, ICheckpointStore, MockUnzenInbox, Switching, land, transact,
        view,
    },
    fixtures::FixtureChain,
};
use test_harness::{anvil_request, mine_l1_blocks};

/// The Etna start S, the last Unzen block.
const S: u64 = 1;

/// Sends `saveCheckpoint` as the impersonated and funded Unzen Inbox.
async fn forward(
    f: &ContractFixture,
    unzen: Address,
    (number, hash, root): (u64, B256, B256),
) -> Result<TransactionReceipt> {
    let p = &f.anvil.provider;
    anvil_request::<serde_json::Value>(p, "anvil_impersonateAccount", serde_json::json!([unzen]))
        .await?;
    anvil_request::<serde_json::Value>(
        p,
        "anvil_setBalance",
        serde_json::json!([unzen, "0xde0b6b3a7640000"]),
    )
    .await?;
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

#[tokio::test]
#[ignore = "requires Docker: actual Etna contracts on Osaka anvil"]
async fn switch_start_write_comes_from_the_multisig_and_the_first_landing_reads_no_unzen_state()
-> Result<()> {
    let (mut f, Switching { unzen, fork_time, genesis_setter: multisig }) =
        ContractFixture::deploy_switching(3_600).await?;
    let p = f.anvil.provider.clone();
    assert_eq!(view(&p, f.inbox, EtnaInbox::genesisSetterCall {}, None).await?, multisig);
    // The contracts take S's hash from the Unzen tip and its root from the forwarded checkpoint.
    let start = Header {
        number: S,
        parent_hash: f.parent_header.hash_slow(),
        state_root: B256::repeat_byte(0x51),
        ..Header::default()
    };
    let (hash, root) = (start.hash_slow(), start.state_root);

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

    anvil_request::<serde_json::Value>(
        &p,
        "evm_setNextBlockTimestamp",
        serde_json::json!([fork_time]),
    )
    .await?;
    mine_l1_blocks(&p, 1).await?;
    let cutoff = U48::from(fork_time - 12);
    transact(
        &p,
        f.admin,
        unzen,
        MockUnzenInbox::setProposeCutoffCall { _cutoff: cutoff }.abi_encode(),
    )
    .await?;
    let final_state = MockUnzenInbox::setCoreStateCall {
        _nextProposalId: U48::from(5),
        _lastFinalizedProposalId: U48::from(4),
        _lastFinalizedBlockHash: hash,
    };
    transact(&p, f.admin, unzen, final_state.abi_encode()).await?;
    let start_landing = EtnaInbox::landingsCall { _height: U256::from(S) };
    let unwritten = view(&p, f.inbox, start_landing.clone(), None).await?;
    assert_eq!(unwritten.elHash, B256::ZERO);
    let set_etna_genesis = EtnaInbox::setEtnaGenesisCall { _s: U48::from(S) };
    let written = transact(&p, multisig, f.inbox, set_etna_genesis.abi_encode()).await?;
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

    mine_l1_blocks(&p, 4).await?;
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
    let unproven = MockUnzenInbox::setCoreStateCall {
        _nextProposalId: U48::from(5),
        _lastFinalizedProposalId: U48::from(3),
        _lastFinalizedBlockHash: hash,
    };
    transact(&p, f.admin, unzen, unproven.abi_encode()).await?;
    f.parent_header = start;
    let mut chain = FixtureChain::new(&f)?;
    chain.extend(&f, S + 2).await?;
    let batch = chain.prepare(&f, S + 2).await?;
    assert_eq!(batch.input.parentHeight, U256::from(S));
    assert_eq!(
        (batch.snapshot.checkpoint_hash, batch.snapshot.checkpoint_comet_hash),
        (hash, B256::ZERO)
    );
    f.expect_statement(batch.statement_hash).await?;
    let landed = land(&p, &batch).await?;
    ensure!(landed.status(), "the first landing from S reverted: {}", landed.transaction_hash);
    let event = landed.decoded_log::<EtnaInbox::Landed>().context("Landed")?;
    assert_eq!(event.data.parentHeight, U256::from(S));
    assert_eq!(event.data.lastHeight, U256::from(S + 2));
    assert_eq!(f.checkpoint().await?, (S + 2, chain.headers[2].hash_slow()));
    f.l2.stop().await?;
    f.anvil.stop().await
}
