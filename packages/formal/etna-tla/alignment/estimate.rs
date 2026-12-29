//! Pause one successful estimate on the local landing account. The underlying
//! transport still handles each request and returns its original response.

use std::sync::{
    Arc, Mutex,
    atomic::{AtomicUsize, Ordering},
};

use alloy::{
    rpc::{
        client::RpcClient,
        json_rpc::{RequestPacket, ResponsePacket},
    },
    sol_types::SolError,
    transports::{TransportErrorKind, TransportFut},
};
use alloy_primitives::{Bytes, U64};
use alloy_provider::{Provider, ProviderBuilder, RootProvider};
use tokio::sync::oneshot;
use tower::{ServiceExt, service_fn};

use super::{AlreadySettled, WAIT};

#[derive(Default)]
struct Evidence {
    covered: AtomicUsize,
    sends: AtomicUsize,
}

pub(super) struct Ready {
    pub(super) first: oneshot::Receiver<(u64, oneshot::Sender<()>)>,
    pub(super) retry: oneshot::Receiver<u64>,
    evidence: Arc<Evidence>,
}

impl Ready {
    pub(super) fn check_covered(&self) -> anyhow::Result<()> {
        let covered = self.evidence.covered.load(Ordering::SeqCst);
        let sends = self.evidence.sends.load(Ordering::SeqCst);
        anyhow::ensure!(
            covered == 1 && sends == 0,
            "expected one AlreadySettled estimate and no submissions, saw {covered} and {sends}"
        );
        Ok(())
    }
}

pub(super) fn hold(p: &RootProvider) -> (RootProvider, Ready) {
    let transport = p.client().transport().clone();
    let (tx, first) = oneshot::channel();
    let (next, retry) = oneshot::channel();
    let once = Arc::new(Mutex::new((Some(tx), Some(next))));
    let evidence = Arc::new(Evidence::default());
    let observer = evidence.clone();
    let service = service_fn(move |packet: RequestPacket| -> TransportFut<'static> {
        let inner = transport.clone();
        let once = once.clone();
        let observer = observer.clone();
        // Count submissions even if the transport fails or its future is cancelled.
        let mut estimates = Vec::new();
        for req in packet.requests() {
            if req.method() == "eth_estimateGas" {
                estimates.push(req.id().clone());
            } else if req.method().starts_with("eth_send") {
                observer.sends.fetch_add(1, Ordering::SeqCst);
            }
        }
        Box::pin(async move {
            let single = packet.as_single().is_some();
            let reply = inner.oneshot(packet).await?;
            for r in reply.responses() {
                if estimates.contains(&r.id) &&
                    let Some(Ok(data)) = r.try_error_as::<Bytes>() &&
                    data.as_ref() == AlreadySettled::SELECTOR
                {
                    observer.covered.fetch_add(1, Ordering::SeqCst);
                }
            }
            if single &&
                let ResponsePacket::Single(r) = &reply &&
                estimates.contains(&r.id) &&
                let Some(Ok(gas)) = r.try_success_as::<U64>() &&
                !gas.is_zero()
            {
                let pending = once.lock().unwrap().0.take();
                if let Some(ready) = pending {
                    let (release, paused) = oneshot::channel();
                    ready
                        .send((gas.to::<u64>(), release))
                        .map_err(|_| TransportErrorKind::custom_str("estimate observer dropped"))?;
                    tokio::time::timeout(WAIT, paused)
                        .await
                        .map_err(|_| TransportErrorKind::custom_str("estimate gate timed out"))?
                        .map_err(|_| TransportErrorKind::custom_str("estimate gate dropped"))?;
                } else if let Some(next) = once.lock().unwrap().1.take() {
                    // Observe a fresh estimate without delaying the retry.
                    let _ = next.send(gas.to::<u64>());
                }
            }
            Ok(reply)
        })
    });
    let client = RpcClient::new(service, p.client().is_local());
    (ProviderBuilder::default().connect_client(client), Ready { first, retry, evidence })
}

#[tokio::test]
async fn holds_one_successful_estimate() -> anyhow::Result<()> {
    use serde_json::json;
    use std::time::Duration;

    // The offline transport returns a chain ID, an RPC error and two distinct
    // estimates. Only the first successful estimate should wait for release.
    let calls = Arc::new(AtomicUsize::new(0));
    let transport = service_fn(move |packet: RequestPacket| -> TransportFut<'static> {
        let i = calls.fetch_add(1, Ordering::SeqCst);
        Box::pin(async move {
            let req = &packet.requests()[0];
            assert_eq!(req.method(), if i == 0 { "eth_chainId" } else { "eth_estimateGas" });
            let mut reply = json!({"jsonrpc":"2.0", "id":req.id()});
            if i == 1 {
                reply["error"] = json!({"code": -32000, "message": "no estimate"});
            } else {
                reply["result"] = json!(match i {
                    0 => "0x7a69",
                    2 => "0x5208",
                    3 => "0x5209",
                    _ => unreachable!(),
                });
            }
            Ok(serde_json::from_str(&reply.to_string()).unwrap())
        })
    });
    let p = ProviderBuilder::default().connect_client(RpcClient::new(transport, true));
    let (p, ready) = hold(&p);
    tokio::time::timeout(Duration::from_secs(5), async {
        assert_eq!(p.get_chain_id().await?, 31337);
        let rejected = p.estimate_gas(Default::default()).await.unwrap_err();
        assert_eq!(rejected.as_error_resp().unwrap().message, "no estimate");
        let mut call = Box::pin(async { p.estimate_gas(Default::default()).await });
        let (gas, release) = tokio::select! {
            value = ready.first => value?,
            result = &mut call => anyhow::bail!("estimate returned before release: {result:?}"),
        };
        assert_eq!(gas, 21_000);
        assert_eq!(p.estimate_gas(Default::default()).await?, 21_001);
        assert_eq!(ready.retry.await?, 21_001);
        release.send(()).unwrap();
        assert_eq!(call.await?, gas);
        Ok(())
    })
    .await?
}

#[tokio::test]
async fn requires_matching_covered_estimate_without_submission() -> anyhow::Result<()> {
    use alloy::rpc::json_rpc::{Id, Request};
    use serde_json::json;

    let request = |method: &'static str, id| Request::new(method, Id::Number(id), ()).serialize();
    for (method, id, data, submit, valid) in [
        ("eth_estimateGas", 1, "0x560ff900", false, true),
        ("eth_estimateGas", 2, "0x560ff900", false, false),
        ("eth_call", 1, "0x560ff900", false, false),
        ("eth_estimateGas", 1, "0x560ff90000", false, false),
        ("eth_estimateGas", 1, "0x560ff900", true, false),
    ] {
        let mut packet = RequestPacket::Single(request(method, 1)?);
        let mut reply = json!({"jsonrpc":"2.0", "id":id,
            "error":{"code":3, "message":"execution reverted", "data":data}});
        if submit {
            packet = RequestPacket::Batch(vec![
                request(method, 1)?,
                request("eth_sendRawTransaction", 2)?,
            ]);
            reply = json!([{"jsonrpc":"2.0", "id":2, "result":"0x0"}, reply]);
        }
        let transport = service_fn(move |_: RequestPacket| -> TransportFut<'static> {
            let raw = reply.to_string();
            Box::pin(async move { Ok(serde_json::from_str(&raw).unwrap()) })
        });
        let p = ProviderBuilder::default().connect_client(RpcClient::new(transport, true));
        let (p, ready) = hold(&p);
        p.client().transport().clone().oneshot(packet).await?;
        assert_eq!(ready.check_covered().is_ok(), valid, "{method} {id} {data} {submit}");
        if submit {
            assert_eq!(ready.evidence.covered.load(Ordering::SeqCst), 1);
            assert_eq!(ready.evidence.sends.load(Ordering::SeqCst), 1);
        }
    }
    Ok(())
}
