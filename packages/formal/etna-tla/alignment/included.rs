//! Bind a captured publication to its mined transaction.
use super::support::{ContractFixture, contracts::receipt};
use alloy_consensus::Transaction;
use alloy_primitives::{B256, Bytes};
use alloy_provider::Provider;
use anyhow::{Context, Result, ensure};
use lander::{PreparedBatch, tx::land_calldata};

pub(super) async fn included(f: &ContractFixture, hash: B256, batch: &PreparedBatch) -> Result<()> {
    let p = &f.anvil.provider;
    ensure!(receipt(p, hash).await?.status(), "landing reverted");
    let tx = p.get_transaction_by_hash(hash).await?.context("missing transaction")?;
    ensure!(tx.inner.to() == Some(f.inbox), "wrong Inbox");
    ensure!(
        tx.inner.input().as_ref() == land_calldata(batch, &Bytes::from_static(&[0])),
        "calldata"
    );
    ensure!(
        tx.inner.blob_versioned_hashes() == Some(batch.blobs.versioned_hashes.as_slice()),
        "blob order"
    );
    Ok(())
}
