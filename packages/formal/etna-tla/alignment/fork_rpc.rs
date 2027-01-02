//! In-process Alloy transport for the private geth fork fixture.
use std::{
    io::{BufRead, BufReader, Read, Write},
    process::{Child, ChildStdin, ChildStdout, Command, Stdio},
    sync::{Arc, Mutex},
};

use alloy::{
    rpc::{
        client::RpcClient,
        json_rpc::{RequestPacket, ResponsePacket},
    },
    transports::TransportFut,
};
use alloy_primitives::{Address, B256};
use alloy_provider::ProviderBuilder;
use anyhow::{Context, Result, bail, ensure};
use serde::Deserialize;
use serde_json::{Value, json};
use tower::service_fn;

#[derive(Debug, Deserialize, PartialEq)]
pub(super) struct Pin {
    pub(super) hash: B256,
    pub(super) height: u64,
    pub(super) tip: u64,
    pub(super) el: B256,
    pub(super) comet: B256,
}
#[derive(Debug, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub(super) struct Fork {
    pub(super) inbox: Address,
    pub(super) parent: Pin,
    pub(super) a: Pin,
    pub(super) b: Pin,
    pub(super) b_first: Pin,
    pub(super) b_at_a: Option<Pin>,
}

pub(super) struct Geth {
    child: Child,
    input: Option<ChildStdin>,
    output: BufReader<ChildStdout>,
    pub(super) calls: Vec<(Value, Value)>,
    pub(super) switch: Option<usize>,
    pub(super) fail_finalized: bool,
}

impl Drop for Geth {
    fn drop(&mut self) {
        self.input.take();
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

impl Geth {
    pub(super) fn start() -> Result<Self> {
        Self::start_test("TestForkRPC")
    }

    pub(super) fn start_test(name: &'static str) -> Result<Self> {
        ensure!(
            std::env::current_dir()? == std::path::Path::new(env!("CARGO_MANIFEST_DIR")),
            "wrong capture directory"
        );
        let mut child = Command::new(concat!(env!("CARGO_MANIFEST_DIR"), "/fork.test"))
            .arg(format!("-test.run=^{name}$"))
            .arg("-test.timeout=180s")
            .env("ETNA_POOL_FIXTURES", concat!(env!("CARGO_MANIFEST_DIR"), "/pool-fixtures"))
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .spawn()?;
        Ok(Self {
            input: child.stdin.take(),
            output: BufReader::new(child.stdout.take().context("no geth output")?),
            child,
            calls: Vec::new(),
            switch: None,
            fail_finalized: false,
        })
    }

    pub(super) fn exchange(&mut self, request: &Value) -> Result<Value> {
        let input = self.input.as_mut().context("closed")?;
        writeln!(input, "{request}")?;
        input.flush()?;
        for line in self.output.by_ref().lines() {
            if let Some(body) = line?.strip_prefix("RPC ") {
                return Ok(serde_json::from_str(body)?)
            }
        }
        bail!("geth stopped before replying")
    }

    pub(super) fn select(&mut self) -> Result<()> {
        if Some(self.calls.len()) == self.switch {
            ensure!(self.exchange(&json!("select"))? == true, "branch selection failed");
            self.switch = None;
        }
        Ok(())
    }

    pub(super) fn open(&mut self, [p, route, a, land, b, late]: [u64; 6]) -> Result<Fork> {
        ensure!(
            route == 2 && land <= 1 && late <= land && (late == 0 || b == 3),
            "invalid RPC inputs"
        );
        let info: Fork = serde_json::from_value(self.exchange(&json!([p, a, b, land + late]))?)?;
        ensure!(
            info.parent.tip == p &&
                info.a.height == info.parent.height + a &&
                info.b.height == info.parent.height + b &&
                info.b_first.height == info.parent.height + 1 &&
                info.b_first.tip == if late == 1 { p } else { info.b.tip } &&
                (info.b_first == info.b) == (b == 1) &&
                info.a.hash != info.b.hash &&
                info.a.tip == 4 &&
                info.b.tip == if land == 1 { 4 } else { p } &&
                info.b_at_a.is_some() == (a <= b),
            "inconsistent fork inputs"
        );
        if let Some(pin) = &info.b_at_a {
            ensure!(
                pin.height == info.a.height &&
                    pin.hash != info.a.hash &&
                    pin.tip == if late == 1 && a < b { p } else { info.b.tip } &&
                    (pin.hash == info.b.hash) == (a == b),
                "wrong B ancestor"
            );
        }
        self.calls.clear();
        self.switch = None;
        Ok(info)
    }

    pub(super) fn finish(&mut self) -> Result<()> {
        self.input.take();
        ensure!(self.child.wait()?.success(), "failed geth child");
        Ok(())
    }

    fn read(&mut self, packet: RequestPacket, omit_logs: bool) -> Result<ResponsePacket> {
        let mut req = serde_json::to_value(packet)?;
        ensure!(req.is_object(), "expected a single RPC");
        let mut reply = self.exchange(&req)?;
        ensure!(req["id"] == reply["id"], "unexpected reply");
        if self.fail_finalized &&
            req["method"] == "eth_getBlockByNumber" &&
            req["params"][0] == "finalized"
        {
            ensure!(reply["result"]["hash"].is_string(), "no finalized header to withhold");
            reply["result"] = Value::Null;
        }
        if omit_logs && req["method"] == "eth_getLogs" {
            // Only the control transport omits history. The Go side already
            // checked the real response against canonical receipts.
            ensure!(
                reply["result"].as_array().is_some_and(|logs| logs.len() == 1),
                "no log to omit"
            );
            reply["result"] = json!([]);
        }
        let value = serde_json::from_value(reply.clone())?;
        // Compare complete exchanges across fresh chains, ignoring only
        // the transport IDs already checked against the actual replies.
        req.as_object_mut().context("bad RPC request")?.remove("id");
        reply.as_object_mut().context("bad RPC reply")?.remove("id");
        self.calls.push((req, reply));
        self.select()?;
        Ok(value)
    }
}

pub(super) fn provider(bridge: &Arc<Mutex<Geth>>) -> alloy_provider::RootProvider {
    bridge_provider(bridge, false)
}

pub(super) fn bridge_provider(
    bridge: &Arc<Mutex<Geth>>,
    omit_logs: bool,
) -> alloy_provider::RootProvider {
    let service = service_fn({
        let link = bridge.clone();
        move |packet: RequestPacket| -> TransportFut<'static> {
            // A broken fixture must fail the test, never look like a temporary RPC error.
            let resp = link.lock().unwrap().read(packet, omit_logs).expect("geth exchange");
            Box::pin(async move { Ok(resp) })
        }
    });
    ProviderBuilder::default().connect_client(RpcClient::new(service, true))
}
