//! Route the transaction manager between two disposable pools on the same L1 parent.
use std::path::Path;

use alloy::{
    rpc::{client::RpcClient, json_rpc::RequestPacket},
    transports::TransportFut,
};
use alloy_eips::BlockNumberOrTag;
use alloy_provider::{ProviderBuilder, RootProvider};
use serde_json::{Value, json};
use test_harness::{anvil_request, wait_until};
use tower::{ServiceExt, service_fn};

use super::*;

#[test]
fn checks_receipt_window() {
    let hashes = [B256::repeat_byte(1), B256::repeat_byte(2)];
    let poll = |tap: &mut Tap, hash| {
        tap.request("eth_getTransactionReceipt", &json!([hash]).to_string());
    };
    let mut tap = Tap::default();
    poll(&mut tap, hashes[0]);
    tap.watch = Some(hashes);
    tap.peer = true;
    poll(&mut tap, hashes[1]);
    tap.peer = false;
    tap.request("eth_getTransactionByHash", &json!([hashes[1]]).to_string());
    tap.request("eth_getTransactionReceipt", &json!(hashes).to_string());
    poll(&mut tap, B256::ZERO);
    assert_eq!(tap.polled, 0);
    poll(&mut tap, hashes[1]);
    poll(&mut tap, hashes[1]);
    assert_eq!(tap.polled, 2);
    poll(&mut tap, hashes[0]);
    assert_eq!(tap.polled, 3);
}

#[test]
fn captures_second_send() {
    let mut tap = Tap::default();
    tap.request("eth_sendRawTransaction", r#"["0x01"]"#);
    tap.request("eth_estimateGas", r#"["0x02"]"#);
    assert_eq!(tap.broadcasts, [Some(Bytes::from_static(&[1])), None]);
    tap.request("eth_sendRawTransaction", r#"["0x0304"]"#);
    tap.request("eth_sendRawTransaction", r#"["0x05"]"#);
    assert_eq!(tap.broadcasts, [Some(Bytes::from_static(&[1])), Some(Bytes::from_static(&[3, 4]))]);
    let mut malformed = Tap::default();
    malformed.request("eth_sendRawTransaction", r#"["0x01","0x02"]"#);
    malformed.request("eth_sendRawTransaction", "[]");
    assert_eq!(malformed.broadcasts, [None, None]);
}

#[derive(Default)]
struct Tap {
    peer: bool,
    sends: u64,
    broadcasts: [Option<Bytes>; 2],
    watch: Option<[B256; 2]>,
    polled: u64,
}

impl Tap {
    fn request(&mut self, method: &str, params: &str) {
        if method == "eth_sendRawTransaction" {
            if let Some(slot) = self.broadcasts.get_mut(self.sends as usize) {
                *slot = serde_json::from_str::<[Bytes; 1]>(params).ok().map(|[raw]| raw);
            }
            self.sends += 1;
        } else if method == "eth_getTransactionReceipt" &&
            !self.peer &&
            let Some(hashes) = self.watch &&
            let Ok([hash]) = serde_json::from_str::<[B256; 1]>(params) &&
            let Some(i) = hashes.iter().position(|&h| h == hash)
        {
            self.polled |= 1 << i;
        }
    }
}

pub(super) struct Pools {
    main: RootProvider,
    peer: Option<RootProvider>,
    parent: Option<(u64, B256)>,
    tap: Arc<Mutex<Tap>>,
}

async fn latest(p: &RootProvider) -> Result<(u64, B256)> {
    let block =
        p.get_block_by_number(BlockNumberOrTag::Latest).await?.context("missing L1 head")?;
    Ok((block.header.number, block.header.hash))
}

impl Pools {
    pub(super) fn new(main: &RootProvider, peer: Option<&RootProvider>) -> Self {
        Self { main: main.clone(), peer: peer.cloned(), parent: None, tap: Default::default() }
    }

    // Only the TxSender uses this transport. The Runner's L1 source and
    // independent observations stay on direct providers.
    pub(super) fn transport(&self) -> RootProvider {
        let Some(peer) = &self.peer else { return self.main.clone() };
        let primary = self.main.client().transport().clone();
        let secondary = peer.client().transport().clone();
        let state = self.tap.clone();
        let service = service_fn(move |packet: RequestPacket| -> TransportFut<'static> {
            let mut tap = state.lock().unwrap();
            for req in packet.requests() {
                tap.request(req.method(), req.params().map_or("", |params| params.get()));
            }
            let selected = if tap.peer { &secondary } else { &primary };
            Box::pin(selected.clone().oneshot(packet))
        });
        let rpc = RpcClient::new(service, self.main.client().is_local());
        ProviderBuilder::default().connect_client(rpc)
    }

    pub(super) async fn freeze(
        &mut self,
        route: u64,
        sender: Address,
        capture: Option<&Path>,
    ) -> Result<()> {
        let p = &self.main;
        anvil_request::<Value>(p, "evm_setAutomine", json!([false])).await?;
        let Some(other) = &self.peer else { return Ok(()) };
        anvil_request::<Value>(other, "evm_setAutomine", json!([false])).await?;
        let dump: Bytes = anvil_request(p, "anvil_dumpState", json!([true])).await?;
        let loaded: bool = anvil_request(other, "anvil_loadState", json!([dump])).await?;
        let parent = latest(p).await?;
        ensure!(
            loaded &&
                latest(other).await? == parent &&
                p.get_chain_id().await? == other.get_chain_id().await? &&
                p.get_transaction_count(sender).await? ==
                    other.get_transaction_count(sender).await? &&
                p.get_balance(sender).await? == other.get_balance(sender).await?,
            "the two pools did not start on the same L1 parent"
        );
        if let Some(dir) = capture {
            std::fs::write(dir.join("before.gz"), &dump)?;
        }
        self.parent = Some(parent);
        self.tap.lock().unwrap().peer = route == 3;
        Ok(())
    }

    pub(super) fn write_sends(&self, dir: &Path) -> Result<()> {
        let broadcasts = self.tap.lock().unwrap().broadcasts.clone();
        for (i, raw) in broadcasts.into_iter().enumerate() {
            std::fs::write(
                dir.join(format!("send-{}.bin", i + 1)),
                raw.context("missing broadcast")?,
            )?;
        }
        Ok(())
    }

    pub(super) fn on_peer(&self) -> bool {
        self.tap.lock().unwrap().peer
    }

    pub(super) fn switch(&self) {
        let mut tap = self.tap.lock().unwrap();
        tap.peer = !tap.peer;
    }

    pub(super) fn selected(&self) -> &RootProvider {
        if self.on_peer() { self.peer.as_ref().unwrap() } else { &self.main }
    }

    pub(super) fn peer(&self) -> Option<&RootProvider> {
        self.parent.and(self.peer.as_ref())
    }

    // The other pool stays at the common parent, even after the selected
    // chain includes and finalizes the winning publication.
    pub(super) async fn peer_pending(
        &self,
        p: &RootProvider,
        inbox: Address,
        chain: &FixtureChain,
        sender: Address,
        nonce: u64,
        balance: U256,
    ) -> Result<u64> {
        ensure!(
            Some(latest(p).await?) == self.parent &&
                p.get_transaction_count(sender).await? == nonce &&
                p.get_balance(sender).await? == balance,
            "peer advanced or consumed the landing nonce"
        );
        let pending = IEtnaInbox::new(inbox, p)
            .lastCheckpoint()
            .block(BlockNumberOrTag::Pending.into())
            .call()
            .await?;
        let height = pending.height.to::<u64>();
        ensure!(
            chain.headers.get(height as usize).is_some_and(|h| h.hash_slow() == pending.blockHash),
            "peer simulated an unknown checkpoint"
        );
        Ok(height)
    }

    pub(super) async fn select_main(&self, relay: bool, hashes: [B256; 2]) -> Result<()> {
        if relay {
            // Re-broadcast the exact signed bytes directly. This is pool
            // propagation, outside both the manager and its counters.
            let raw =
                self.tap.lock().unwrap().broadcasts[1].clone().context("missing second send")?;
            let hash: B256 =
                anvil_request(&self.main, "eth_sendRawTransaction", json!([raw])).await?;
            ensure!(hash == hashes[1], "peer propagation changed transaction hash");
        }
        let mut tap = self.tap.lock().unwrap();
        ensure!(tap.sends == 2 && hashes[0] != hashes[1], "expected two distinct publications");
        tap.peer = false;
        tap.watch = Some(hashes);
        Ok(())
    }

    pub(super) async fn wait_for_polls(&self) -> Result<()> {
        wait_until(
            "both receipt pollers on the mining node",
            Duration::from_secs(10),
            Duration::from_millis(10),
            || async { Ok((self.tap.lock().unwrap().polled == 3).then_some(())) },
        )
        .await
    }

    pub(super) fn take_polls(&self) -> u64 {
        let mut tap = self.tap.lock().unwrap();
        tap.watch = None;
        std::mem::take(&mut tap.polled)
    }
}
