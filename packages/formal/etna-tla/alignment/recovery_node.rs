//! Follow one ABCI worker and an offline store across the same geth branch selection.
use crate::{
    App, AppOptions, ChainParams, ChainParamsExt, ExecutionBlock, GenesisDoc, RpcL1Source,
    StartError, Status, Store,
    app::{
        AbciError,
        start::{GENESIS_FILE, TRUST_ROOT_FILE},
        trust::TrustPhase,
    },
    genesis::GenesisValidator,
    server::{AbciHandler, AppService},
    test_utils::MockEngine,
    wire::{Request, Response, request},
};
use alloy_consensus::Header;
use alloy_primitives::{Address, B256, Bytes, U256, hex};
use anyhow::{Context, Result, bail, ensure};
use serde::Deserialize;
use serde_json::{Value, json};
use std::{
    fs,
    sync::{Arc, Mutex},
    time::Duration,
};
use tokio::{
    sync::mpsc,
    time::{Instant, timeout},
};

#[allow(dead_code)]
#[path = "fork_rpc.rs"]
mod fork_rpc;
use fork_rpc::{Geth, Pin, provider};

type Input = [u64; 4];
type Node = App<RpcL1Source, MockEngine>;

#[derive(Deserialize)]
struct Block {
    #[serde(flatten)]
    pin: Pin,
    generation: u64,
    fallback: B256,
}

#[derive(Deserialize)]
struct Branches {
    inbox: Address,
    parent: Block,
    a: [Block; 3],
    b: [Block; 3],
}

struct Chain {
    rpc: RpcL1Source,
    params: ChainParams,
    headers: Vec<Header>,
    fork: Branches,
}

impl Chain {
    fn load(bridge: &Arc<Mutex<Geth>>, [p, a, b, delay]: Input) -> Result<Self> {
        ensure!(matches!(p, 0 | 2) && matches!(a, 0 | 2 | 9) && b < 14 && delay <= 1);
        let dir = format!("pool-fixtures/{p}-2");
        let plan: Value =
            serde_json::from_slice(&fs::read(format!("{dir}/recovery-{a}-{b}.json"))?)?;
        let fork: Branches = serde_json::from_value(bridge.lock().unwrap().exchange(&plan)?)?;
        ensure!(fork.parent.generation == 0 && fork.parent.pin.tip == p);
        // Branch A must actually carry the chosen provisional generation.
        ensure!(fork.a[2].generation == u64::from(a != 0));
        for (old, new) in fork.a.iter().zip(&fork.b) {
            ensure!(
                old.pin.height == new.pin.height &&
                    old.pin.hash != new.pin.hash &&
                    old.pin.tip == p &&
                    old.pin.el == fork.parent.pin.el &&
                    old.pin.comet == fork.parent.pin.comet
            );
        }
        let params = ChainParams {
            inbox: fork.inbox,
            l1_chain_id: U256::from(31337),
            unsettled_limit: 120,
            fee_recipient: Address::repeat_byte(0x77),
            switch: None,
            ..ChainParams::builtin(167001)?
        };
        let (id, start, blocks): (String, Bytes, Vec<(B256, Bytes)>) =
            serde_json::from_slice(&fs::read(format!("{dir}/decided.json"))?)?;
        ensure!(id == crate::rules::chain_id_for(&params, 0)? && blocks.len() == 4);
        let mut headers: Vec<Header> = vec![alloy_rlp::decode_exact(start)?];
        let mut comet = vec![B256::ZERO];
        for (hash, data) in blocks {
            let block: ExecutionBlock = alloy_rlp::decode_exact(data)?;
            ensure!(
                block.header.number == headers.len() as u64 &&
                    block.header.parent_hash == headers.last().unwrap().hash_slow()
            );
            headers.push(block.header);
            comet.push(hash);
        }
        for (i, f) in std::iter::once(&fork.parent).chain(&fork.b).enumerate() {
            let index = f.pin.tip as usize;
            ensure!(
                f.pin.height == fork.parent.pin.height + i as u64 &&
                    f.pin.el == headers[index].hash_slow() &&
                    f.pin.comet == comet[index]
            );
        }
        Ok(Self { rpc: RpcL1Source::new(provider(bridge)), params, headers, fork })
    }

    async fn open(&self, store: &Store, tip: u64) -> Result<Node, StartError> {
        let engine = MockEngine::with_chain(self.headers[..=tip as usize].iter().cloned());
        // The captured EL prefix has state at every header. No start may wait for sync.
        let now = Instant::now();
        let opened = timeout(Duration::from_secs(5), async {
            let mut node = App::open(
                self.rpc.clone(),
                engine,
                self.params.clone(),
                store.clone(),
                AppOptions::default(),
            )
            .await?;
            node.align_startup().await.map_err(Box::new)?;
            let status = node.status().unwrap();
            assert_eq!(status.trust_phase, TrustPhase::Acquiring);
            assert!(status.trust_target.is_none());
            Ok(node)
        })
        .await
        .expect("startup blocked");
        assert_eq!(Instant::now(), now, "startup waited on a complete prefix");
        opened
    }

    // An empty home on this short prefix starts at genesis, even when it holds EL block 2.
    async fn install(&self, store: &Store, at: &Block) -> Result<Node> {
        let node = self.open(store, at.pin.tip).await?;
        let state = node.state().context("missing installed state")?;
        let cut = if at.generation == 0 { 0 } else { at.pin.tip };
        ensure!(
            state.generation == at.generation &&
                state.start_height() == cut &&
                state.genesis.genesis_hash == self.headers[0].hash_slow() &&
                state.last_height == cut &&
                state.parent.hash == self.headers[cut as usize].hash_slow() &&
                state.last_comet_hash == B256::ZERO &&
                state.trust_root.is_none() &&
                store.load()?.as_ref() == Some(state)
        );
        // Each recovery in this grid uses the preceding block's keys. Some replace
        // them in a second transaction in the recovery block itself.
        let depth = at.pin.height - self.fork.parent.pin.height;
        let hash = match depth {
            0 | 1 => self.fork.parent.fallback,
            n => self.fork.b[n as usize - 2].fallback,
        };
        let keys = state.fallback_keys.get(&hash).context("missing generation keys")?;
        ensure!(keys.hash() == hash && keys.validator_set() == state.next_validators);
        if at.generation > 0 {
            let rec = state.recovery.as_ref().context("missing retained landing")?;
            ensure!(
                rec.generation == at.generation &&
                    rec.fallback_keys_hash == hash &&
                    rec.l1_number == at.pin.height &&
                    state.anchor.hash == at.pin.hash &&
                    rec.height == cut &&
                    rec.el_hash == at.pin.el &&
                    rec.comet_hash == at.pin.comet
            );
        }
        let doc = published(store)?;
        let validators = keys.keys().iter().copied().map(GenesisValidator::new);
        ensure!(
            doc.chain_id == crate::rules::chain_id_for(&self.params, at.generation)? &&
                doc.chain_id == state.chain_id &&
                doc.validators.into_iter().eq(validators) &&
                doc.initial_height == (cut + 1).to_string() &&
                doc.app_hash == hex::encode_upper(state.parent.hash)
        );
        Ok(node)
    }

    async fn offline(&self, store: &Store, at: &Block) -> Result<u64> {
        let saved = store.load()?.context("missing old state")?;
        let outcome = match self.open(store, self.fork.parent.pin.tip).await {
            Ok(mut app) => {
                ensure!(at.generation == 0 && app.state() == Some(&saved));
                published(store)?;
                app.refresh_trust().await?;
                let status = app.status().context("no status after resume")?;
                check_target(&status, at, self.params.inbox)?;
                phase(&status)?
            }
            Err(StartError::Refused(reason)) => {
                ensure!(
                    at.generation > 0 &&
                        reason.contains(&format!(
                            "generation 0, which generation {} superseded on own finalized L1",
                            at.generation
                        )),
                    "wrong start refusal: {reason}"
                );
                ensure!(!store.start_dir().try_exists()?, "stale start on refusal");
                3
            }
            Err(error) => bail!("unexpected offline start: {error}"),
        };
        ensure!(store.fatal_evidence()?.is_none());
        Ok(outcome)
    }
}

fn published(store: &Store) -> Result<GenesisDoc> {
    let doc = serde_json::from_slice(&fs::read(store.start_dir().join(GENESIS_FILE))?)?;
    ensure!(
        store.load_original_genesis()?.as_ref() == Some(&doc) &&
            !store.start_dir().join(TRUST_ROOT_FILE).try_exists()?
    );
    Ok(doc)
}

fn phase(status: &Status) -> Result<u64> {
    match status.trust_phase {
        TrustPhase::Ready => Ok(1),
        TrustPhase::CatchingUp => Ok(2),
        TrustPhase::Acquiring => bail!("no target after successful poll"),
    }
}

fn check_target(status: &Status, at: &Block, inbox: Address) -> Result<()> {
    let target = status.trust_target.as_ref().context("missing target")?;
    ensure!(
        status.generation == at.generation &&
            match status.trust_phase {
                TrustPhase::CatchingUp => status
                    .trust_reason
                    .as_deref()
                    .is_some_and(|s| s.contains("committed head is below the checkpoint")),
                TrustPhase::Ready => status.trust_reason.is_none(),
                TrustPhase::Acquiring => false,
            } &&
            target.generation == at.generation &&
            target.inbox == inbox &&
            target.height == at.pin.tip &&
            target.hash == at.pin.el &&
            target.comet_hash == Some(at.pin.comet) &&
            target.l1_number == at.pin.height &&
            target.l1_hash == at.pin.hash
    );
    Ok(())
}

// Record each worker tick even when App::refresh_trust suppresses the RPC.
struct Timed(Node, mpsc::UnboundedSender<(Instant, bool, Status)>);

impl AbciHandler for Timed {
    async fn refresh_trust(&mut self) -> Result<(), AbciError> {
        let result = self.0.refresh_trust().await;
        // Capture the target before an error exits the worker. A halted worker
        // cannot serve a final /status request.
        let observed = self.0.status().expect("worker lost its installed state");
        self.1.send((Instant::now(), result.is_ok(), observed)).unwrap();
        result
    }

    async fn handle_request(&mut self, req: Request) -> Result<Response, AbciError> {
        self.0.handle(req).await
    }
}

fn read(link: &Geth, at: &Block) -> Result<u64> {
    let Some((req, reply)) = link.calls.first() else { return Ok(0) };
    ensure!(req["method"] == "eth_getBlockByNumber" && req["params"][0] == "finalized");
    if reply["result"].is_null() {
        ensure!(link.calls.len() == 1 && link.fail_finalized);
        return Ok(2)
    }
    // own_anchor may recheck finality after the worker reads the height.
    for (call, view) in &link.calls {
        if call["method"] == "eth_getBlockByNumber" && call["params"][0] == "finalized" {
            ensure!(view["result"]["hash"] == json!(at.pin.hash));
        }
    }
    Ok(1)
}

async fn run(bridge: &Arc<Mutex<Geth>>, input @ [p, a, b, delay]: Input) -> Result<()> {
    let chain = Chain::load(bridge, input)?;
    let fork = &chain.fork;
    let dir = tempfile::tempdir()?;
    let live = Store::new(dir.path().join("live"));
    let cold = Store::new(dir.path().join("cold"));
    drop(chain.install(&cold, &fork.parent).await?);
    let node = chain.install(&live, &fork.parent).await?;
    let initial = live.load()?;
    let genesis = live.load_original_genesis()?;
    let (ticks, mut polls) = mpsc::unbounded_channel();
    let (errors, mut stopped) = mpsc::unbounded_channel();
    let start = Instant::now();
    let (service, mut worker) =
        AppService::spawn(Timed(node, ticks), move |s| errors.send(s.to_owned()).unwrap());
    let mut rows = Vec::new();
    let mut evidence = 0;
    let mut fatal = None;
    let mut last_read = 0;
    let mut previous = None;
    let mut generation = 0;
    for sec in 0u64..=31 {
        let depth = sec.saturating_sub(1).min(3) as usize;
        let at = if depth == 0 { &fork.parent } else { &fork.b[depth - 1] };
        {
            let mut link = bridge.lock().unwrap();
            if (1..=4).contains(&sec) {
                let action =
                    ["select", "finalizeFirst", "finalizeSecond", "finalize"][sec as usize - 1];
                ensure!(link.exchange(&json!(action))? == true, "failed to {action}");
            }
            link.calls.clear();
            link.fail_finalized = sec == 1 && delay == 1;
        }
        let mut access = 0;
        if evidence == 0 {
            let (when, ok, observed) =
                timeout(Duration::from_millis(1100), polls.recv()).await?.context("lost worker")?;
            ensure!(when - start == Duration::from_secs(sec), "wrong tick at {sec}");
            {
                let mut link = bridge.lock().unwrap();
                access = read(&link, at)?;
                link.fail_finalized = false;
            }
            if ok {
                let req = Request::Query(request::Query { path: "/status".into() });
                let Response::Query(reply) = service.call(req).await.unwrap() else {
                    bail!("missing status")
                };
                let status: Status = serde_json::from_slice(&reply.value)?;
                ensure!(
                    status == observed &&
                        reply.code == tendermint::abci::Code::Ok &&
                        reply.height.value() == status.head &&
                        status.head == 0 &&
                        status.generation == 0 &&
                        status.halt_reason.is_none()
                );
                if access == 1 {
                    check_target(&status, at, fork.inbox)?;
                } else if access == 2 {
                    ensure!(
                        status.trust_reason.as_deref().is_some_and(|s| s.contains("not found"))
                    );
                    let mut before: Status = previous.clone().context("no prior status")?;
                    before.trust_reason.clone_from(&status.trust_reason);
                    ensure!(before == status);
                } else {
                    ensure!(previous.as_ref() == Some(&status), "changed while paused");
                }
                // B3 is unchanged between the last finalization and the final
                // pre-retry sample. Check every intervening timer and RPC log.
                if (5..=30).contains(&sec) {
                    ensure!(access == last_read && previous.as_ref() == Some(&status));
                }
                last_read = access;
                previous = Some(status);
            } else {
                let last = previous.as_ref().context("halt before first status")?;
                ensure!(
                    observed.trust_target.is_some() && observed.trust_target == last.trust_target,
                    "target changed on fatal refresh"
                );
                previous = Some(observed);
                let message = (&mut worker).await?;
                let record = live.fatal_evidence()?.context("no durable halt")?;
                evidence = record
                    .strip_prefix("safety halt: generation 0 superseded by ")
                    .and_then(|s| s.split_once(" on own finalized L1: "))
                    .context("wrong halt reason")?
                    .0
                    .parse::<u64>()?;
                ensure!(
                    access == 1 &&
                        evidence > 0 &&
                        evidence == at.generation &&
                        message == format!("checkpoint trust failed: {record}") &&
                        stopped.try_recv()? == message
                );
                ensure!(!(5..=30).contains(&sec), "unexpected halt during stable interval");
                let Err(StartError::App(error)) = chain.open(&live, p).await else {
                    bail!("persisted halt ignored")
                };
                ensure!(matches!(*error, AbciError::SafetyHalt(s) if s.contains(&record)));
                ensure!(!live.start_dir().try_exists()?);
                fatal = Some(record);
            }
        } else {
            // The failed process is gone. Only the independent homes still start.
            tokio::time::advance(Duration::from_secs(1)).await;
            ensure!(polls.is_closed() && stopped.is_closed());
        }
        let Some(index) = [0, 1, 2, 3, 4, 30, 31].iter().position(|&t| sec == t) else { continue };
        let status = previous.as_ref().context("worker did not start")?;
        let target = status.trust_target.as_ref().unwrap();
        let state = if evidence > 0 { 3 } else { phase(status)? };
        let offline = chain.offline(&cold, at).await?;
        ensure!(
            live.load()? == initial &&
                cold.load()? == initial &&
                live.load_original_genesis()? == genesis &&
                cold.load_original_genesis()? == genesis &&
                live.fatal_evidence()? == fatal
        );
        let mut fresh = [0, 0];
        if at.generation > generation {
            let store = Store::new(dir.path().join(format!("generation-{}", at.generation)));
            let mut new = chain.install(&store, at).await?;
            new.refresh_trust().await?;
            let installed = new.status().context("missing new status")?;
            check_target(&installed, at, fork.inbox)?;
            ensure!(installed.trust_phase == TrustPhase::Ready && installed.head == at.pin.tip);
            fresh = [installed.generation, installed.head];
            generation = installed.generation;
        }
        ensure!(Instant::now() - start == Duration::from_secs(sec), "clock drift at {sec}");
        rows.push([
            p,
            a,
            b,
            delay,
            index as u64 + 1,
            at.pin.tip,
            at.generation,
            state,
            target.l1_number - fork.parent.pin.height,
            target.height,
            access,
            evidence,
            offline,
            fresh[0],
            fresh[1],
        ]);
    }
    drop(service);
    if evidence == 0 {
        ensure!(worker.await? == "the request queue closed" && live.fatal_evidence()?.is_none());
    }
    ensure!(stopped.is_empty() && polls.is_empty());
    println!("ETNA {}", json!(rows));
    Ok(())
}

async fn replay(inputs: Vec<Input>) -> Result<()> {
    println!("\nETNA-WORKSPACE {}", env!("CARGO_MANIFEST_DIR"));
    let bridge = Arc::new(Mutex::new(Geth::start_test("TestRecoveryRPC")?));
    for input in inputs {
        run(&bridge, input).await.with_context(|| format!("recovery node {input:?}"))?;
    }
    bridge.lock().unwrap().finish()?;
    Ok(())
}

#[tokio::test(start_paused = true)]
#[ignore = "requires a captured prefix and the private geth fixture"]
async fn native() -> Result<()> {
    let mut inputs = Vec::new();
    for p in [0, 2] {
        for a in [0, 2, 9] {
            for b in 0..14 {
                inputs.push([p, a, b, 1 - (p / 2 + a + b) % 2]);
            }
        }
    }
    replay(inputs).await
}

#[tokio::test(start_paused = true)]
#[ignore = "requires ETNA_RECOVERY_NODE and the private geth fixture"]
async fn driven() -> Result<()> {
    replay(serde_json::from_str(&std::env::var("ETNA_RECOVERY_NODE")?)?).await
}

#[path = "recovery_lag.rs"]
mod recovery_lag;
