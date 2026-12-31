//! Observe an in-place Reth restart without sending a new engine request.
use alloy_eips::BlockNumberOrTag::{Finalized, Latest, Safe};
use alloy_primitives::B256;
use alloy_provider::Provider;
use anyhow::{Context, Result, ensure};
use std::time::Duration;
use test_harness::StandaloneReth;

async fn incarnation(node: &StandaloneReth) -> Result<(String, String)> {
    let output = tokio::time::timeout(
        Duration::from_secs(10),
        tokio::process::Command::new("docker")
            .args([
                "inspect",
                "--type",
                "container",
                "--format",
                "{{.Id}} {{.State.StartedAt}}",
                node.docker_container(),
            ])
            .kill_on_drop(true)
            .output(),
    )
    .await
    .context("target container inspection timed out")??;
    ensure!(output.status.success(), "target container inspection failed");
    let info = String::from_utf8(output.stdout)?;
    let (id, started) = info.trim().split_once(' ').context("missing target start time")?;
    ensure!(!id.is_empty() && !started.is_empty(), "incomplete target identity");
    Ok((id.to_owned(), started.to_owned()))
}

pub(super) async fn restart(node: &StandaloneReth) -> Result<()> {
    let (id, started) = incarnation(node).await?;
    node.restart().await?;
    let (same, now) = incarnation(node).await?;
    ensure!(id == same && started != now, "target did not restart in place");
    Ok(())
}

pub(super) async fn tags(node: &StandaloneReth) -> Result<[(u64, B256); 3]> {
    let mut tags = [(0, B256::ZERO); 3];
    for (pair, tag) in tags.iter_mut().zip([Latest, Safe, Finalized]) {
        let lookup = || format!("missing or unreadable EL tag {tag:?}");
        let header = node
            .provider
            .get_block_by_number(tag)
            .await
            .with_context(lookup)?
            .with_context(lookup)?
            .header;
        let canonical = node
            .provider
            .get_block_by_number(header.number.into())
            .await?
            .context("canonical EL block")?;
        ensure!(
            canonical.header.hash == header.hash && header.inner.hash_slow() == header.hash,
            "noncanonical tag {tag:?} at {}",
            header.number
        );
        *pair = (header.number, header.hash);
    }
    Ok(tags)
}
