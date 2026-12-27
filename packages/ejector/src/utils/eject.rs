use std::{collections::HashSet, time::Duration};

use alloy::{
    primitives::{Address, U256},
    providers::{Provider, ProviderBuilder},
    transports::{RpcError, http::reqwest::Url},
};
use tokio::time::sleep;
use tracing::{info, warn};

use super::{lookahead::Lookahead, receipt::poll_receipt_until};
use crate::{bindings, metrics};

/// How often an ejection for a reorg is tried while its transaction cannot be signed.
const SIGN_ATTEMPTS: u32 = 5;
const SIGN_RETRY_DELAY: Duration = Duration::from_secs(10);

async fn eject_operator_internal(
    l1_http_url: Url,
    signer: alloy::network::EthereumWallet,
    whitelist_addr: Address,
    operator: Address,
    min_operators: u64,
    reason: &str,
) -> eyre::Result<()> {
    if operator.is_zero() {
        warn!(reason = reason, "Operator address is zero; skipping eject");
        return Ok(());
    }

    let l1 = ProviderBuilder::new().wallet(signer.clone()).connect_http(l1_http_url);
    let preconf_whitelist = bindings::IPreconfWhitelist::new(whitelist_addr, l1.clone());

    let info = preconf_whitelist.operators(operator).call().await?;
    if info.activeSince == 0 || info.inactiveSince != 0 {
        info!(
            reason = reason,
            operator = ?operator,
            active_since = info.activeSince,
            inactive_since = info.inactiveSince,
            "Operator already inactive; skipping eject"
        );
        return Ok(());
    }

    let active_operators = active_operator_count(&preconf_whitelist, None).await?;
    if min_operators > 0 && active_operators <= min_operators {
        warn!(
            reason = reason,
            operator = ?operator,
            active_operators = active_operators,
            min_operators = min_operators,
            "Not ejecting operator due to min_operators guard"
        );
        return Ok(());
    }

    //since this pulls from active_operator_count which pulls from operatorMapping, operator_hex == proposer_hex
    let operator_hex = format!("{operator:#x}");
    metrics::ensure_eject_metric_labels(&operator_hex);

    info!(reason = reason, operator = %operator_hex, "Sending removeOperator transaction");

    let pending = preconf_whitelist.removeOperator(U256::from(info.index)).send().await?;
    let tx_hash = pending.tx_hash();
    info!(
        reason = reason,
        operator = %operator_hex,
        tx = ?tx_hash,
        "removeOperator transaction sent"
    );

    let poll_every = Duration::from_secs(12);
    let timeout = Duration::from_secs(120);

    match poll_receipt_until(l1.clone(), *tx_hash, poll_every, timeout).await? {
        Some(rcpt) => {
            info!(
                reason = reason,
                operator = %operator_hex,
                block = ?rcpt.block_number,
                tx = ?rcpt.transaction_hash,
                "removeOperator mined"
            );
            metrics::inc_eject_success(&operator_hex);
        }
        None => {
            warn!(
                reason = reason,
                operator = %operator_hex,
                tx = ?tx_hash,
                "Timed out waiting for removeOperator receipt"
            );
            metrics::inc_eject_error(&operator_hex);
        }
    }

    Ok(())
}

pub async fn eject_operator(
    l1_http_url: Url,
    signer: alloy::network::EthereumWallet,
    whitelist_addr: Address,
    lookahead: Lookahead,
    min_operators: u64,
) -> eyre::Result<()> {
    let l1 = ProviderBuilder::new().wallet(signer.clone()).connect_http(l1_http_url.clone());
    let preconf_whitelist = bindings::IPreconfWhitelist::new(whitelist_addr, l1);

    let operator = match lookahead {
        Lookahead::Current => preconf_whitelist.getOperatorForCurrentEpoch().call().await?,
        Lookahead::Next => preconf_whitelist.getOperatorForNextEpoch().call().await?,
    };

    let reason = match lookahead {
        Lookahead::Current => "lookahead_current",
        Lookahead::Next => "lookahead_next",
    };

    eject_operator_internal(l1_http_url, signer, whitelist_addr, operator, min_operators, reason)
        .await
}

/// Ejects the operator that caused a reorg. The monitor sees each reorg only once, so an ejection that
/// cannot be signed is tried again here, with a new check of the whitelist each time.
///
/// Any other failure is final, because the transaction may be on its way. `removeOperator` takes an
/// index, and once the first removal is mined, that index names another operator.
pub async fn eject_operator_by_address(
    l1_http_url: Url,
    signer: alloy::network::EthereumWallet,
    whitelist_addr: Address,
    operator: Address,
    min_operators: u64,
) -> eyre::Result<()> {
    let mut attempt = 1;
    loop {
        let result = eject_operator_internal(
            l1_http_url.clone(),
            signer.clone(),
            whitelist_addr,
            operator,
            min_operators,
            "reorg",
        )
        .await;
        match result {
            Err(err) if attempt < SIGN_ATTEMPTS && is_signing_failure(&err) => {
                warn!(attempt, operator = ?operator, "Cannot sign removeOperator, will retry: {err:?}");
                attempt += 1;
                sleep(SIGN_RETRY_DELAY).await;
            }
            result => return result,
        }
    }
}

/// alloy reports a wallet that cannot sign as a local usage error, before it sends anything.
fn is_signing_failure(err: &eyre::Report) -> bool {
    matches!(
        err.downcast_ref(),
        Some(alloy::contract::Error::TransportError(RpcError::LocalUsageError(_)))
    )
}

// active operators have activeSince != 0 and inactiveSince == 0
async fn active_operator_count<P>(
    preconf_whitelist: &bindings::IPreconfWhitelist::IPreconfWhitelistInstance<P>,
    seen: Option<&mut HashSet<(Address, Address)>>,
) -> eyre::Result<u64>
where
    P: Provider + Clone + Send + Sync + 'static,
{
    let mut seen = seen;
    let operator_count = preconf_whitelist.operatorCount().call().await?;

    let mut count = 0u64;
    for i in 0..operator_count {
        let addr = preconf_whitelist.operatorMapping(U256::from(i)).call().await?;
        let info = preconf_whitelist.operators(addr).call().await?;

        let is_active = info.inactiveSince == 0 && info.activeSince != 0;

        if is_active {
            if let Some(set) = seen.as_deref_mut() {
                let inserted = set.insert((addr, info.sequencerAddress));
                if inserted {
                    let proposer_addr = addr.to_string();
                    metrics::ensure_eject_metric_labels(&proposer_addr);
                }
            }
            count += 1;
        }

        // log out each operator's info
        info!(
            "Operator {}: addr: {:#x}, activeSince: {}, inactiveSince: {}, index: {}, sequencerAddress: {:#x}",
            i, addr, info.activeSince, info.inactiveSince, info.index, info.sequencerAddress
        );
    }

    info!("Active operatorcount: {}", count);

    Ok(count)
}

pub async fn initialize_eject_metrics<P>(
    preconf_whitelist: &bindings::IPreconfWhitelist::IPreconfWhitelistInstance<P>,
) -> eyre::Result<HashSet<(Address, Address)>>
where
    P: Provider + Clone + Send + Sync + 'static,
{
    let mut initialized = HashSet::new();
    let _ = active_operator_count(preconf_whitelist, Some(&mut initialized)).await?;
    Ok(initialized)
}
