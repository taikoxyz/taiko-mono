//! Let the same pending Comet poll return on A or wait until B replaces it.
//! Each test runs in its own process with one RPC and one disposable chain.
#[path = "../../../crates/lander/tests/support/mod.rs"]
mod contracts_support;
mod support {
    pub mod lander;
    pub mod process;
}

use std::{
    sync::atomic::{AtomicUsize, Ordering},
    time::Duration,
};

use alloy::sol_types::SolCall;
use alloy_eips::{BlockId, BlockNumberOrTag};
use alloy_primitives::{B256, U256};
use alloy_provider::Provider;
use anyhow::{Context, Result, ensure};
use contracts_support::{
    ContractFixture,
    contracts::{IEtnaInbox, land, transact},
    fixtures::FixtureChain,
};
use serde_json::{Value, json};
use support::{
    lander::{FixtureRpc, lander_args},
    process::{Liveness, Process, wait, wait_checkpoint},
};
use test_harness::{DEV_KEY, anvil_request, dev_signer, mine_l1_blocks};
use tokio::sync::Notify;

static READS: AtomicUsize = AtomicUsize::new(0);
static RELEASE: Notify = Notify::const_new();

fn reads() -> usize {
    READS.load(Ordering::SeqCst)
}

// A retryable failure, two successful idle polls, then a held reply.
// Runner::step has read its L1 snapshot before it asks for status.
async fn gate(request: &Value) -> Option<Value> {
    if request["method"] == "status" {
        match READS.fetch_add(1, Ordering::SeqCst) {
            0 => {
                return Some(json!({"jsonrpc":"2.0","id":request["id"],
                "error":{"code":-32000,"message":"temporary test error"}}))
            }
            3 => RELEASE.notified().await,
            _ => {}
        }
    }
    None
}

fn check_retries(worker: &Process, expected: usize) -> Result<()> {
    let count = worker.output().matches("lander retrying classified temporary failure").count();
    ensure!(count == expected, "expected {expected} transient failures, saw {count}");
    Ok(())
}

async fn mismatch(node: &mut Process, retries: usize) -> Result<()> {
    let status = node.exit().await?;
    check_retries(node, retries)?;
    let log = node.output();
    ensure!(
        status.code() == Some(1) &&
            log.contains("Comet serves chain ") &&
            log.contains("but the Inbox is at generation 1 of "),
        "wrong exit on A: {status}"
    );
    Ok(())
}

async fn head(f: &ContractFixture, t: BlockNumberOrTag) -> Result<(u64, B256, B256)> {
    let h = f.anvil.provider.get_block_by_number(t).await?.context("missing L1 block")?.header;
    Ok((h.number, h.hash, h.parent_hash))
}

// Read both views by block hash. No worker may advance the shared cut here.
async fn views(f: &ContractFixture, parent: B256) -> Result<[u64; 6]> {
    let p = &f.anvil.provider;
    let inbox = IEtnaInbox::new(f.inbox, p);
    let mut fields = [0; 6];
    for (i, tag) in [BlockNumberOrTag::Latest, BlockNumberOrTag::Finalized].into_iter().enumerate()
    {
        let (_, hash, _) = head(f, tag).await?;
        ensure!(i == 0 || hash == parent, "fork parent is no longer final");
        let pin = BlockId::hash_canonical(hash);
        fields[i * 3] = inbox.lastCheckpoint().block(pin).call().await?.height.to();
        fields[i * 3 + 1] = inbox.recoveryGeneration().block(pin).call().await?.to();
        fields[i * 3 + 2] = inbox.recoveryNonce().block(pin).call().await?.try_into()?;
    }
    Ok(fields)
}

async fn replay(f: &ContractFixture, cut: u64, hold: bool) -> Result<()> {
    let p = &f.anvil.provider;
    let sender = dev_signer().address();
    let mut chain = FixtureChain::new(f)?;
    if cut > 0 {
        chain.extend(f, cut).await?;
        let initial = chain.prepare(f, cut).await?;
        f.expect_statement(initial.statement_hash).await?;
        ensure!(land(p, &initial).await?.status());
    }
    ensure!(f.checkpoint().await? == (cut, chain.headers[cut as usize].hash_slow()));
    mine_l1_blocks(p, 3).await?;
    let rpc = FixtureRpc::start(&chain).await?;
    chain.extend(f, 4).await?;
    let dir = tempfile::TempDir::new()?;
    let key = dir.path().join("key.hex");
    std::fs::write(&key, DEV_KEY.to_string())?;
    let mut args =
        lander_args(f, &rpc, dir.path(), vec![format!("--signing-key={}", key.display())])?;
    let deadline =
        args.iter_mut().find(|s| s.as_str() == "--rpc.timeout=5").context("test RPC timeout")?;
    *deadline = "--rpc.timeout=30".into();
    // The real CLI accepts signer, prover and network configuration from
    // its environment. Pass only fixture arguments and test logging settings.
    let start = |name: &str| {
        let mut command = std::process::Command::new(env!("CARGO_BIN_EXE_taiko-client"));
        command.env_clear().args(&args);
        Process::spawn_command(command, dir.path().join(name))
    };
    let (base, parent, _) = head(f, BlockNumberOrTag::Latest).await?;
    let before = p.get_transaction_count(sender).await?;
    let saved: U256 = anvil_request(p, "evm_snapshot", json!([])).await?;
    let mut worker = start("first.log")?;
    wait(&mut worker, "held status", 20, || async { Ok((reads() >= 4).then_some(())) }).await?;
    ensure!(reads() == 4, "missed the held status request");
    check_retries(&worker, 1)?;
    ensure!(p.get_transaction_count(sender).pending().await? == before);

    let call = IEtnaInbox::recoverCall {
        _expectedC: U256::from(cut),
        _expectedRecoveryNonce: U256::ZERO,
        _validUntil: U256::MAX,
        _rules: Default::default(),
    }
    .abi_encode();
    let rec = transact(p, sender, f.inbox, call).await?;
    mine_l1_blocks(p, 1).await?;
    let (_, a1, previous) = head(f, (base + 1).into()).await?;
    ensure!(rec.block_hash == Some(a1) && previous == parent);
    let a = views(f, parent).await?;
    worker.running()?;
    ensure!(reads() == 4, "status escaped before the planned release");
    let on_a = if hold {
        0
    } else {
        RELEASE.notify_one();
        mismatch(&mut worker, 1).await?;
        ensure!(reads() == 5, "expected one new poll on A");
        mismatch(&mut start("still-a.log")?, 0).await?;
        ensure!(reads() == 6, "restart did not check A");
        2
    };
    // The owner and the CLI use the same test account. Only recover consumed a nonce.
    ensure!(p.get_transaction_count(sender).pending().await? == before + 1);
    ensure!(anvil_request::<bool>(p, "evm_revert", json!([saved])).await?);
    ensure!(head(f, BlockNumberOrTag::Latest).await?.1 == parent);
    mine_l1_blocks(p, 1).await?;
    let (_, b1, previous) = head(f, (base + 1).into()).await?;
    ensure!(previous == parent && b1 != a1, "missing sibling");
    // Compute the expected statement with P final. Replace the empty B2
    // with the mock verifier's setup transaction so P stays final.
    let slot: U256 = anvil_request(p, "evm_snapshot", json!([])).await?;
    mine_l1_blocks(p, 1).await?;
    let desired = chain.prepare(f, 4).await?;
    ensure!(desired.reference_hash == parent);
    ensure!(anvil_request::<bool>(p, "evm_revert", json!([slot])).await?);
    f.expect_statement(desired.statement_hash).await?;
    ensure!(chain.prepare(f, 4).await?.statement_hash == desired.statement_hash);
    let b = views(f, parent).await?;
    ensure!(p.get_transaction_receipt(rec.transaction_hash).await?.is_none());
    ensure!(p.get_transaction_count(sender).pending().await? == before);
    let count = reads();
    if hold {
        worker.running()?;
        ensure!(count == 4, "held request timed out before B");
        RELEASE.notify_one();
    } else {
        worker = start("on-b.log")?;
    }
    wait(&mut worker, "two fresh polls on B", 20, || async {
        Ok((reads() >= count + 2).then_some(()))
    })
    .await?;
    ensure!(f.checkpoint().await?.0 == cut);
    rpc.replace(&chain).await;
    wait_checkpoint(f, &mut worker, 4).await?;
    ensure!(f.checkpoint().await? == (4, chain.headers[4].hash_slow()));
    ensure!(
        p.get_transaction_count(sender).await? == before + 1 &&
            p.get_transaction_count(sender).pending().await? == before + 1
    );
    worker.stop().await?;
    ensure!(
        worker.output().contains("received shutdown signal, stopping"),
        "worker did not acknowledge shutdown"
    );
    // A timeout while the reply was held would also have caused a retry.
    check_retries(&worker, usize::from(hold))?;
    let row = |branch, view: [u64; 6], runner| {
        let [tip, era, nonce, checkpoint, generation, auth] = view;
        [cut, u64::from(hold), branch, tip, era, nonce, checkpoint, generation, auth, runner]
    };
    println!("ETNA {}", json!([row(1, a, on_a), row(2, b, 1)]));
    println!("ETNA-CLI cut={cut} held={hold} restarted={} landed=4", !hold);
    Ok(())
}

#[tokio::test]
#[ignore = "real CLI with disposable Anvil and a controlled Comet endpoint"]
async fn poll_recovery() -> Result<()> {
    println!("\nETNA-WORKSPACE {}", env!("CARGO_MANIFEST_DIR"));
    let [cut, hold]: [u64; 2] = serde_json::from_str(&std::env::var("ETNA_RECOVERY_CLI")?)?;
    ensure!(matches!(cut, 0 | 2) && hold <= 1);
    let f = ContractFixture::deploy().await?;
    let result = tokio::time::timeout(Duration::from_secs(120), replay(&f, cut, hold == 1)).await;
    let l2 = f.l2.stop().await;
    let l1 = f.anvil.stop().await;
    l2?;
    l1?;
    result?
}
