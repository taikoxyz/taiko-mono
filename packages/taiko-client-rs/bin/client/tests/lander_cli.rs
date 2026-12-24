#[path = "../../../crates/lander/tests/support/mod.rs"]
mod contracts_support;
mod support {
    pub mod lander;
}

use std::{path::Path, time::Duration};

use alloy_provider::Provider;
use anyhow::{Context, Result, ensure};
use contracts_support::{ContractFixture, fixtures::FixtureChain};
use serde_json::json;
use support::lander::{CliInputs, CliProcess, FixtureRpc, RpcData};
use tempfile::TempDir;
use test_harness::{
    DEV_KEY, FakeSigner, SignerBehavior, SignerTlsFiles, TestCa, anvil_request, dev_signer,
    mine_l1_blocks,
};

const CLIENT: &str = env!("CARGO_BIN_EXE_taiko-client");

fn rpc_data(chain: &FixtureChain) -> RpcData {
    RpcData { chain_id: chain.chain_id.clone(), blocks: chain.blocks.clone() }
}

fn inputs(fixture: &ContractFixture, rpc: &FixtureRpc, root: &TempDir) -> Result<CliInputs> {
    let key = root.path().join("key.hex");
    let chain_config = root.path().join("chain.toml");
    std::fs::write(&key, DEV_KEY.to_string())?;
    std::fs::write(
        &chain_config,
        format!(
            "inbox = \"{}\"\nunsettled_limit = {}\nl1_chain_id = \"{}\"\n",
            fixture.inbox, fixture.params.unsettled_limit, fixture.params.l1_chain_id,
        ),
    )?;
    Ok(CliInputs {
        l1: fixture.anvil.http.clone(),
        rpc: rpc.url.clone(),
        signer: vec!["--signing-key".into(), key.display().to_string()],
        chain_config,
        max_blocks: 24,
    })
}

async fn wait_checkpoint(
    fixture: &ContractFixture,
    process: &mut CliProcess,
    height: u64,
) -> Result<()> {
    tokio::time::timeout(Duration::from_secs(90), async {
        loop {
            process.assert_running()?;
            let checkpoint = fixture.checkpoint().await?;
            if checkpoint.0 >= height {
                return Ok(());
            }
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
    })
    .await
    .map_err(|error| {
        anyhow::anyhow!("checkpoint did not reach {height}: {error}\n{}", process.output())
    })?
}

/// Wait until the sender's pending nonce reaches `pending`: a landing is in the mempool.
async fn wait_pending(
    fixture: &ContractFixture,
    process: &mut CliProcess,
    pending: u64,
) -> Result<()> {
    let sender = dev_signer().address();
    tokio::time::timeout(Duration::from_secs(45), async {
        while fixture.anvil.provider.get_transaction_count(sender).pending().await? < pending {
            process.assert_running()?;
            tokio::time::sleep(Duration::from_millis(25)).await;
        }
        anyhow::Ok(())
    })
    .await
    .with_context(|| format!("no landing became pending\n{}", process.output()))?
}

fn assert_key_absent(process: &CliProcess) {
    let output = process.output();
    let key = DEV_KEY.to_string();
    assert!(!output.contains(&key), "CLI output exposed signing-key bytes");
    assert!(!output.contains(key.trim_start_matches("0x")), "CLI output exposed raw key bytes");
}

/// After SIGKILL with a landing pending, the restart reuses the confirmed nonce; after SIGTERM,
/// the next process resumes the suffix in one further landing.
#[tokio::test]
#[ignore = "docker"]
async fn lander_cli_recovers_from_sigkill_and_resumes_after_sigterm() -> Result<()> {
    let fixture = ContractFixture::deploy().await?;
    let result = async {
        let mut chain = FixtureChain::new(&fixture)?;
        chain.extend(&fixture, 6).await?;
        let rpc = FixtureRpc::start(rpc_data(&chain)).await?;
        let directory = TempDir::new()?;
        let args = inputs(&fixture, &rpc, &directory)?;
        let sender = dev_signer().address();
        let nonce = fixture.anvil.provider.get_transaction_count(sender).await?;
        anvil_request::<serde_json::Value>(
            &fixture.anvil.provider,
            "evm_setAutomine",
            json!([false]),
        )
        .await?;
        let mut first = CliProcess::spawn(
            Path::new(CLIENT),
            &args,
            directory.path().join("pending-first.log"),
        )?;
        wait_pending(&fixture, &mut first, nonce + 1).await?;
        ensure!(!first.signal(libc::SIGKILL).await?.success(), "SIGKILL should be an abrupt exit");
        assert_key_absent(&first);
        let mut second = CliProcess::spawn(
            Path::new(CLIENT),
            &args,
            directory.path().join("pending-second.log"),
        )?;
        // Mining stays off: the pending landing covers the batch, so the new process waits for it.
        tokio::time::timeout(Duration::from_secs(45), async {
            while !second.output().contains("lander batch collection threshold reached") {
                second.assert_running()?;
                tokio::time::sleep(Duration::from_millis(25)).await;
            }
            anyhow::Ok(())
        })
        .await
        .context("restarted process prepared no batch")??;
        tokio::time::sleep(Duration::from_millis(750)).await;
        anvil_request::<serde_json::Value>(
            &fixture.anvil.provider,
            "evm_setAutomine",
            json!([true]),
        )
        .await?;
        mine_l1_blocks(&fixture.anvil.provider, 1).await?;
        wait_checkpoint(&fixture, &mut second, 6).await?;
        ensure!(
            fixture.checkpoint().await? == (6, chain.headers[6].hash_slow()),
            "recovered CLI checkpoint differs from the decided chain"
        );
        ensure!(
            fixture.anvil.provider.get_transaction_count(sender).await? == nonce + 1,
            "restart consumed an extra nonce"
        );
        ensure!(second.signal(libc::SIGTERM).await?.success(), "SIGTERM should exit cleanly");
        assert_key_absent(&second);
        mine_l1_blocks(&fixture.anvil.provider, 3).await?;
        let resumed_height = 18;
        chain.extend(&fixture, resumed_height).await?;
        rpc.replace(rpc_data(&chain)).await;
        let mut third =
            CliProcess::spawn(Path::new(CLIENT), &args, directory.path().join("third.log"))?;
        wait_checkpoint(&fixture, &mut third, resumed_height).await?;
        ensure!(
            fixture.checkpoint().await? ==
                (resumed_height, chain.headers[usize::try_from(resumed_height)?].hash_slow()),
            "resumed CLI checkpoint differs"
        );
        ensure!(
            fixture.anvil.provider.get_transaction_count(sender).await? == nonce + 2,
            "the suffix must use exactly one further landing nonce"
        );
        ensure!(
            third.signal(libc::SIGTERM).await?.success(),
            "restarted command should stop gracefully"
        );
        assert_key_absent(&third);
        Ok(())
    }
    .await;
    if result.is_err() {
        fixture.anvil.dump_logs();
    }
    result
}

/// A signer outage between two batches is retried by the same process, and the second batch lands
/// once the signer is back.
#[tokio::test]
#[ignore = "docker"]
async fn lander_cli_lands_through_a_remote_signer_and_outlives_its_outage() -> Result<()> {
    let fixture = ContractFixture::deploy().await?;
    let result = async {
        let mut chain = FixtureChain::new(&fixture)?;
        chain.extend(&fixture, 6).await?;
        let rpc = FixtureRpc::start(rpc_data(&chain)).await?;
        let directory = TempDir::new()?;
        let ca = TestCa::generate();
        let files = SignerTlsFiles::new(&ca, &ca);
        let mut signer = FakeSigner::start(&ca, SignerBehavior::Sign(dev_signer())).await;
        let port = signer.url.port().context("signer port")?;
        let mut args = inputs(&fixture, &rpc, &directory)?;
        args.signer = vec![
            format!("--signer.url={}", signer.url),
            format!("--signer.address={}", dev_signer().address()),
            format!("--signer.tls.ca={}", files.ca.display()),
            format!("--signer.tls.cert={}", files.cert.display()),
            format!("--signer.tls.key={}", files.key.display()),
        ];
        let mut lander =
            CliProcess::spawn(Path::new(CLIENT), &args, directory.path().join("lander.log"))?;
        wait_checkpoint(&fixture, &mut lander, 6).await?;

        signer.stop().await;
        mine_l1_blocks(&fixture.anvil.provider, 3).await?;
        chain.extend(&fixture, 12).await?;
        rpc.replace(rpc_data(&chain)).await;
        tokio::time::timeout(Duration::from_secs(45), async {
            while lander.output().matches("Connection refused").count() < 2 {
                lander.assert_running()?;
                tokio::time::sleep(Duration::from_millis(25)).await;
            }
            anyhow::Ok(())
        })
        .await
        .with_context(|| format!("no retried signer outage\n{}", lander.output()))??;
        ensure!(fixture.checkpoint().await?.0 == 6, "a batch landed without its signer");

        let _signer = FakeSigner::start_on(port, &ca, SignerBehavior::Sign(dev_signer())).await;
        wait_checkpoint(&fixture, &mut lander, 12).await?;
        ensure!(!lander.output().contains(signer.url.as_str()), "the log shows the signer URL");
        ensure!(lander.signal(libc::SIGTERM).await?.success(), "SIGTERM should exit cleanly");
        Ok(())
    }
    .await;
    if result.is_err() {
        fixture.anvil.dump_logs();
    }
    result
}
