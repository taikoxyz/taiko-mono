mod support;

use alloy::{rpc::types::TransactionReceipt, sol_types::SolCall};
use alloy_consensus::Header;
use alloy_primitives::{Address, B256, aliases::U48};
use anyhow::{Context, Result, ensure};
use support::{
    ContractFixture,
    contracts::{
        Checkpoint, EtnaInbox, GENESIS_SETTER, IEtnaInbox, MockUnzenInbox, land, transact,
    },
    fixtures::FixtureChain,
};
use test_harness::{anvil_request, mine_l1_blocks};

/// The Etna start S, the last Unzen block.
const S: u64 = 1;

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
            _checkpoint: Checkpoint {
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
async fn the_first_landing_extends_the_start_the_multisig_wrote() -> Result<()> {
    let mut f = ContractFixture::deploy_switching(3_600).await?;
    let p = f.anvil.provider.clone();
    let switch = f.params.switch.clone().context("a switching deployment")?;
    let (unzen, fork_time) = (switch.unzen_inbox, switch.fork_timestamp);
    // The contracts take S's hash from the Unzen tip and its root from the forwarded checkpoint.
    let start = Header {
        number: S,
        parent_hash: f.parent_header.hash_slow(),
        state_root: B256::repeat_byte(0x51),
        ..Header::default()
    };
    let (hash, root) = (start.hash_slow(), start.state_root);

    forward(&f, unzen, (S, hash, root)).await?;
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
    let set_etna_genesis = IEtnaInbox::setEtnaGenesisCall { _s: U48::from(S) };
    transact(&p, GENESIS_SETTER, f.inbox, set_etna_genesis.abi_encode()).await?;
    assert_eq!(f.checkpoint().await?, (S, hash));

    mine_l1_blocks(&p, 4).await?;
    let doc = abci::build_genesis(&abci::RpcL1Source::new(p.clone()), &f.params).await?;
    assert_eq!(doc.initial_height, (S + 1).to_string());

    f.parent_header = start;
    let mut chain = FixtureChain::new(&f)?;
    chain.extend(&f, S + 2).await?;
    let batch = chain.prepare(&f, S + 2).await?;
    f.expect_statement(batch.statement_hash).await?;
    let landed = land(&p, &batch).await?;
    ensure!(landed.status(), "the first landing from S reverted: {}", landed.transaction_hash);
    assert_eq!(f.checkpoint().await?, (S + 2, chain.headers[2].hash_slow()));
    f.l2.stop().await?;
    f.anvil.stop().await
}
