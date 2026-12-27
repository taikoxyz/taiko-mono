//! Prepare the common EL boundary on four isolated execution engines.
//! The fourth validator stays offline for both moving-cut prefixes.

use std::time::Duration;

use abci::{
    Engine, PayloadVerdict, RpcEngine, generation::RecoveryStart, rules::decode_extra_data_prefix,
};
use alloy_primitives::B256;
use alloy_provider::Provider;
use anyhow::{Result, ensure};
use test_harness::{CmtClient, ContractConsensus};

use super::recovery::Commands;
use crate::{contracts_support::ContractFixture, el_hash, signers};

pub async fn check_all(
    f: &ContractFixture,
    c: &ContractConsensus,
    height: u64,
    expected: B256,
) -> Result<()> {
    let providers = c.execution_providers(&f.l2);
    ensure!(providers.len() == 4, "expected four ELs");
    for (i, provider) in providers.iter().enumerate() {
        let block = provider.get_block_by_number(height.into()).await?;
        ensure!(
            block.as_ref().is_some_and(|b| b.header.hash == expected),
            "EL {i} lacks the retained hash at {height}"
        );
    }
    Ok(())
}

/// Apply a settled prefix to the stopped ELs. They have discovery disabled,
/// so waiting for a peer to deliver blocks would never fill a gap. Only a
/// missing block or a superseded suffix may be replaced.
pub async fn prepare(
    f: &ContractFixture,
    c: &ContractConsensus,
    commands: &[Commands],
    peer: &CmtClient,
    start: &RecoveryStart,
    tip: u64,
    hash: B256,
) -> Result<()> {
    check_all(f, c, start.height, start.el_hash).await?;
    let mut expected = start.el_hash;
    let mut prefix = Vec::new();
    for h in start.height + 1..=tip {
        let block = peer.envelope(h).await?.block;
        let header = &block.header;
        ensure!(
            header.number == h &&
                header.parent_hash == expected &&
                decode_extra_data_prefix(&header.extra_data)?.generation == start.generation,
            "wrong generation or parent at {h}"
        );
        expected = header.hash_slow();
        ensure!(expected == el_hash(f, h).await?, "EL and peer differ at {h}");
        if h < tip {
            let votes = signers(f, peer, h).await?;
            ensure!(
                votes.len() == 3 && !votes.contains(&f.keys[3].pubkey().address()),
                "unexpected signer in prefix at {h}"
            );
        }
        prefix.push((expected, block));
    }
    ensure!(expected == hash && f.checkpoint().await? == (tip, hash), "unsettled prefix");

    // Validators 0 and 1 supply the checked history. Never write to their ELs.
    let mut imported = [0usize; 4];
    for (i, provider) in c.execution_providers(&f.l2).iter().enumerate().skip(2) {
        let cmd = &commands[i];
        let engine = RpcEngine::new(
            cmd.l2_http.clone(),
            cmd.l2_auth.clone(),
            &cmd.jwt,
            Duration::from_secs(30),
        )?;
        for (id, block) in &prefix {
            let h = block.header.number;
            if let Some(current) = provider.get_block_by_number(h.into()).await? {
                if current.header.hash == *id {
                    continue;
                }
                ensure!(
                    decode_extra_data_prefix(&current.header.extra_data)?.generation <
                        start.generation,
                    "conflicting EL {i} block at {h}"
                );
            }
            ensure!(
                engine.new_payload(block).await? == PayloadVerdict::Valid,
                "EL {i} payload at {h}"
            );
            ensure!(
                engine.forkchoice(*id, *id, *id).await? == PayloadVerdict::Valid,
                "EL {i} fork choice at {h}"
            );
            imported[i] += 1;
        }
    }
    ensure!(imported[3] == prefix.len() && !prefix.is_empty(), "missing offline peer replay");
    eprintln!("retained prefix {}..={tip} imports={imported:?}", start.height + 1);
    Ok(())
}
