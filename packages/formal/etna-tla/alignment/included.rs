//! Bind a captured publication to its mined transaction.
use super::support::{ContractFixture, contracts::receipt};
use alloy::rpc::types::{Transaction as RpcTransaction, TransactionReceipt};
use alloy_consensus::Transaction;
use alloy_primitives::{B256, Bytes};
use alloy_provider::Provider;
use anyhow::{Context, Result, ensure};
use lander::{PreparedBatch, tx::land_calldata};

pub(super) async fn included(f: &ContractFixture, hash: B256, batch: &PreparedBatch) -> Result<()> {
    with_proof(f, hash, batch, &Bytes::from_static(&[0])).await
}

pub(super) async fn with_proof(
    f: &ContractFixture,
    hash: B256,
    batch: &PreparedBatch,
    proof: &Bytes,
) -> Result<()> {
    ensure!(evidence(f, hash, batch, proof).await?.0.status(), "landing reverted");
    Ok(())
}

/// Bind an actual mined attempt even when execution failed.
pub(super) async fn evidence(
    f: &ContractFixture,
    hash: B256,
    batch: &PreparedBatch,
    proof: &Bytes,
) -> Result<(TransactionReceipt, RpcTransaction)> {
    let p = &f.anvil.provider;
    let mined = receipt(p, hash).await?;
    let tx = p.get_transaction_by_hash(hash).await?.context("missing transaction")?;
    ensure!(mined.transaction_hash == hash && *tx.inner.tx_hash() == hash, "landing hash");
    ensure!(
        mined.block_number.is_some() &&
            mined.block_number == tx.block_number &&
            mined.block_hash.is_some() &&
            mined.block_hash == tx.block_hash &&
            mined.transaction_index.is_some() &&
            mined.transaction_index == tx.transaction_index,
        "transaction and receipt disagree"
    );
    ensure!(mined.from == tx.inner.signer(), "receipt sender");
    ensure!(tx.inner.to() == Some(f.inbox) && mined.to == Some(f.inbox), "wrong Inbox");
    ensure!(tx.inner.input().as_ref() == land_calldata(batch, proof), "calldata");
    ensure!(
        tx.inner.blob_versioned_hashes() == Some(batch.blobs.versioned_hashes.as_slice()),
        "blob order"
    );
    Ok((mined, tx))
}
