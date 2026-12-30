//! Observe one uninterrupted confirmation of the selected head across finality advances.
use super::AnchorRead;
use crate::{
    app::{AbciError, App, AppOptions},
    l1::{L1Source, RpcL1Source, header_at},
    store::Store,
    test_utils::{Fixture, MockEngine},
};
use anyhow::{Result, bail, ensure};
use serde_json::json;
use std::{
    sync::{Arc, Mutex},
    time::Duration,
};

#[path = "fork_rpc.rs"]
mod fork_rpc;
use fork_rpc::{Geth, provider};

fn verdict(read: AnchorRead) -> Result<u64> {
    match read {
        AnchorRead::Pending(_) => Ok(1),
        AnchorRead::Confirmed => Ok(2),
        AnchorRead::OffChain(_) => Ok(3),
        AnchorRead::Integrity(reason) => bail!("{reason}"),
    }
}

#[tokio::test(start_paused = true)]
#[ignore = "requires ETNA_FINAL_ANCHOR and a private geth fixture"]
async fn follow() -> Result<()> {
    println!("\nETNA-WORKSPACE {}", env!("CARGO_MANIFEST_DIR"));
    let cases: Vec<[u64; 6]> = serde_json::from_str(&std::env::var("ETNA_FINAL_ANCHOR")?)?;
    let bridge = Arc::new(Mutex::new(Geth::start()?));
    for case in cases {
        let fork = bridge.lock().unwrap().open(case)?;
        let dir = tempfile::tempdir()?;
        let mut params = Fixture::genesis(1).params;
        params.inbox = fork.inbox;
        let rpc = RpcL1Source::new(provider(&bridge));
        let app = App::new(
            rpc.clone(),
            MockEngine::new(),
            params,
            Store::new(dir.path().to_owned()),
            AppOptions::default(),
        )?;
        let first = header_at(&rpc, fork.parent.height + 1).await?;
        let old = header_at(&rpc, fork.a.height).await?;
        ensure!(first.hash() != fork.b_first.hash && old.hash() == fork.a.hash, "wrong A inputs");
        let mut rows = Vec::new();
        for selected in [false, true] {
            let mut stages = vec![(None, &fork.parent)];
            let pin = if selected {
                ensure!(
                    bridge.lock().unwrap().exchange(&json!("select"))? == true,
                    "selection failed"
                );
                if case[4] == 3 {
                    stages.push((Some("finalizeFirst"), &fork.b_first));
                }
                stages.push((Some("finalize"), &fork.b));
                &fork.b
            } else {
                &fork.a
            };
            let header = header_at(&rpc, pin.height).await?;
            ensure!(header.hash() == pin.hash, "wrong selected tip");
            // The height is used for diagnostics only. This test runs the anchor
            // checks directly, without proposing or executing an L2 block.
            let mut confirm = std::pin::pin!(app.confirm_anchor(7, &header));
            for (action, fin) in stages {
                if let Some(cmd) = action {
                    ensure!(
                        bridge.lock().unwrap().exchange(&json!(cmd))? == true,
                        "failed to {cmd}"
                    );
                }
                let n = rpc.finalized_number().await?;
                let here = app.own_anchor(n).await?;
                ensure!(
                    n == fin.height &&
                        here.number == n &&
                        here.hash == fin.hash &&
                        here.inbox.recovery_generation == 0 &&
                        here.inbox.last_checkpoint_hash == fin.el &&
                        here.inbox.last_checkpoint_height == fin.tip,
                    "wrong finalized anchor"
                );
                let own = match app.own_anchor(pin.height).await {
                    Err(AbciError::L1Pending(_)) => 1,
                    Ok(v) => {
                        ensure!(v.hash == pin.hash && v == here, "wrong confirmed tip");
                        2
                    }
                    Err(e) => bail!("{e}"),
                };
                let old_first = verdict(app.read_anchor(&first).await)?;
                let old_tip = verdict(app.read_anchor(&old).await)?;
                bridge.lock().unwrap().calls.clear();
                // Pass a pinned borrow. Expiring a window must leave the
                // same future alive, including its original backoff.
                let result = tokio::time::timeout(Duration::from_secs(6), confirm.as_mut()).await;
                let state = match result {
                    Err(_) => 1,
                    Ok(done) => {
                        done?;
                        2
                    }
                };
                let link = bridge.lock().unwrap();
                let mut reads = 0;
                for (req, response) in &link.calls {
                    if req["method"] == "eth_getBlockByNumber" && req["params"][0] == "finalized" {
                        ensure!(
                            response["result"]["hash"] == json!(fin.hash),
                            "wrong finalized reply"
                        );
                        reads += 1;
                    }
                }
                ensure!(
                    reads > 0 && (state == 2) == (fin.hash == pin.hash),
                    "incorrect confirmation window"
                );
                let mut row = [0; 14];
                row[..6].copy_from_slice(&case);
                row[6..].copy_from_slice(&[
                    rows.len() as u64 + 1,
                    n - fork.parent.height,
                    here.inbox.last_checkpoint_height,
                    old_first,
                    old_tip,
                    own,
                    state,
                    reads,
                ]);
                rows.push(row);
            }
        }
        println!("ETNA {}", serde_json::to_string(&rows)?);
    }
    bridge.lock().unwrap().finish()?;
    Ok(())
}
