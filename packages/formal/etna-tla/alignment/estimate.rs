//! Pause the first successful estimate. Only the opt-in margin cases change
//! the local account's held quote. All requests still reach the transport.

use std::sync::{
    Arc, Mutex,
    atomic::{AtomicUsize, Ordering},
};

use alloy::{
    rpc::{
        client::RpcClient,
        json_rpc::{RequestPacket, ResponsePacket, ResponsePayload},
    },
    sol_types::SolError,
    transports::{TransportErrorKind, TransportFut},
};
use alloy_primitives::{Bytes, U64};
use alloy_provider::{Provider, ProviderBuilder, RootProvider};
use tokio::sync::oneshot;
use tower::{ServiceExt, service_fn};

use super::{AlreadySettled, WAIT};

#[derive(Debug, serde::Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct CallFrame {
    pub(super) to: Option<alloy_primitives::Address>,
    pub(super) input: Option<Bytes>,
    pub(super) error: Option<String>,
    pub(super) output: Option<Bytes>,
    gas: Option<alloy_primitives::U64>,
    gas_used: Option<alloy_primitives::U64>,
    #[serde(default)]
    pub(super) calls: Vec<CallFrame>,
}

impl CallFrame {
    // Follow only the last child of an empty revert. An earlier failed
    // subcall could have been handled before execution continued.
    pub(super) fn propagates_exhaustion(&self) -> bool {
        if self.output.as_ref().is_some_and(|bytes| !bytes.is_empty()) {
            return false;
        }
        match self.error.as_deref() {
            Some("execution reverted") => {
                self.calls.last().is_some_and(Self::propagates_exhaustion)
            }
            Some("out of gas") => {
                self.gas.is_some_and(|gas| !gas.is_zero()) && self.gas == self.gas_used
            }
            _ => false,
        }
    }
}

#[test]
fn decodes_nested_call_context() {
    let target = alloy_primitives::Address::repeat_byte(1);
    let frame: CallFrame = serde_json::from_value(serde_json::json!({
        "input": "0x11", "calls": [{"to": target, "input": "0x002a"}]
    }))
    .unwrap();
    assert_eq!(frame.calls[0].to, Some(target));
    assert_eq!(frame.calls[0].input.as_ref().map(Bytes::as_ref), Some(&[0, 42][..]));
}

#[derive(Default)]
struct Evidence {
    estimates: AtomicUsize,
    covered: AtomicUsize,
    missing: AtomicUsize,
    sends: AtomicUsize,
}

pub(super) struct Ready {
    pub(super) first: oneshot::Receiver<(u64, oneshot::Sender<()>)>,
    pub(super) retry: oneshot::Receiver<u64>,
    evidence: Arc<Evidence>,
}

impl Ready {
    pub(super) fn estimates(&self) -> u64 {
        self.evidence.estimates.load(Ordering::SeqCst) as u64
    }

    pub(super) fn missing(&self) -> u64 {
        self.evidence.missing.load(Ordering::SeqCst) as u64
    }

    pub(super) fn counts(&self) -> (u64, u64) {
        let covered = self.evidence.covered.load(Ordering::SeqCst);
        let sends = self.evidence.sends.load(Ordering::SeqCst);
        (covered as u64, sends as u64)
    }

    pub(super) fn check_covered(&self) -> anyhow::Result<()> {
        let (covered, sends) = self.counts();
        anyhow::ensure!(
            covered == 1 && sends == 0,
            "expected one AlreadySettled estimate and no submissions, saw {covered} and {sends}"
        );
        Ok(())
    }
}

pub(super) fn hold(p: &RootProvider, margin: bool) -> (RootProvider, Ready) {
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
                observer.estimates.fetch_add(1, Ordering::SeqCst);
                estimates.push(req.id().clone());
            } else if req.method().starts_with("eth_send") {
                observer.sends.fetch_add(1, Ordering::SeqCst);
            }
        }
        Box::pin(async move {
            let single = packet.as_single().is_some();
            let mut reply = inner.oneshot(packet).await?;
            for r in reply.responses() {
                if estimates.contains(&r.id) &&
                    let Some(Ok(data)) = r.try_error_as::<Bytes>()
                {
                    if data.as_ref() == AlreadySettled::SELECTOR {
                        observer.covered.fetch_add(1, Ordering::SeqCst);
                    } else if data.as_ref() == lander::contracts::MissingParentLanding::SELECTOR {
                        observer.missing.fetch_add(1, Ordering::SeqCst);
                    }
                }
            }
            if single &&
                let ResponsePacket::Single(r) = &mut reply &&
                estimates.contains(&r.id) &&
                let Some(Ok(gas)) = r.try_success_as::<U64>() &&
                !gas.is_zero()
            {
                let original = gas.to::<u64>();
                let pending = once.lock().unwrap().0.take();
                if let Some(ready) = pending {
                    let mut offered = original;
                    if margin {
                        offered = original.checked_add(original / 8).ok_or_else(|| {
                            TransportErrorKind::custom_str("estimate margin overflow")
                        })?;
                        // Keep the matched response ID and replace only the quantity.
                        r.payload = ResponsePayload::Success(
                            serde_json::value::to_raw_value(&U64::from(offered))
                                .map_err(TransportErrorKind::custom)?,
                        );
                        println!("ETNA-QUOTE {original} {offered}");
                    }
                    let (release, paused) = oneshot::channel();
                    ready
                        .send((offered, release))
                        .map_err(|_| TransportErrorKind::custom_str("estimate observer dropped"))?;
                    tokio::time::timeout(WAIT, paused)
                        .await
                        .map_err(|_| TransportErrorKind::custom_str("estimate gate timed out"))?
                        .map_err(|_| TransportErrorKind::custom_str("estimate gate dropped"))?;
                } else if let Some(next) = once.lock().unwrap().1.take() {
                    // Observe a fresh estimate without delaying the retry.
                    let _ = next.send(original);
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
    check_quote(false, 21_000, 21_000).await
}

#[tokio::test]
async fn only_first_quote_gets_margin() -> anyhow::Result<()> {
    // A remainder distinguishes floor division from rounding up.
    check_quote(false, 21_007, 21_007).await?;
    check_quote(true, 21_007, 23_632).await
}

async fn check_quote(margin: bool, original: u64, expected: u64) -> anyhow::Result<()> {
    use serde_json::json;
    use std::time::Duration;

    // The offline transport returns a chain ID, an RPC error, zero and two distinct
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
                    0 => U64::from(31337),
                    2 => U64::ZERO,
                    3 => U64::from(original),
                    4 => U64::from(21_001),
                    _ => unreachable!(),
                });
            }
            Ok(serde_json::from_str(&reply.to_string()).unwrap())
        })
    });
    let p = ProviderBuilder::default().connect_client(RpcClient::new(transport, true));
    let (p, ready) = hold(&p, margin);
    tokio::time::timeout(Duration::from_secs(5), async {
        assert_eq!(p.get_chain_id().await?, 31337);
        let rejected = p.estimate_gas(Default::default()).await.unwrap_err();
        assert_eq!(rejected.as_error_resp().unwrap().message, "no estimate");
        assert_eq!(p.estimate_gas(Default::default()).await?, 0);
        let mut call = Box::pin(async { p.estimate_gas(Default::default()).await });
        let (gas, release) = tokio::select! {
            value = ready.first => value?,
            result = &mut call => anyhow::bail!("estimate returned before release: {result:?}"),
        };
        assert_eq!(gas, expected);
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
    let missing =
        Bytes::copy_from_slice(&lander::contracts::MissingParentLanding::SELECTOR).to_string();
    let longer = format!("{missing}00");
    for (method, id, data, submit, valid) in [
        ("eth_estimateGas", 1, missing.as_str(), false, false),
        ("eth_estimateGas", 2, missing.as_str(), false, false),
        ("eth_call", 1, missing.as_str(), false, false),
        ("eth_estimateGas", 1, longer.as_str(), false, false),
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
        let (p, ready) = hold(&p, false);
        p.client().transport().clone().oneshot(packet).await?;
        assert_eq!(ready.estimates(), u64::from(method == "eth_estimateGas"));
        assert_eq!(
            ready.missing(),
            u64::from(method == "eth_estimateGas" && id == 1 && data == missing)
        );
        assert_eq!(ready.check_covered().is_ok(), valid, "{method} {id} {data} {submit}");
        if submit {
            assert_eq!(ready.evidence.covered.load(Ordering::SeqCst), 1);
            assert_eq!(ready.evidence.sends.load(Ordering::SeqCst), 1);
        }
    }
    Ok(())
}
