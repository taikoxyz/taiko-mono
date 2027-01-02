//! Three joint application and execution restarts on one live G1 network.
#[path = "support/formal_bootstrap.rs"]
mod bootstrap;
#[path = "support/formal_catchup.rs"]
mod catchup;
#[path = "support/formal_commit.rs"]
mod commit;
#[path = "support/formal_el.rs"]
mod el;
#[path = "support/formal_return.rs"]
mod returned;
mod support;

use abci::{
    AppState, Engine, ExecutionBlock, PayloadVerdict, Store,
    app::{APP_NAME, APP_VERSION, trust::TrustPhase},
    l1::verify_anchor_witness,
    store::STATES_DIR,
    wire::{Request, Response, response},
};
use anyhow::{Context, Result, ensure};
use bootstrap::Generations;
use std::{
    collections::{BTreeMap, BTreeSet},
    fs,
    io::{Read, Write},
    net::{SocketAddr, TcpStream},
    path::PathBuf,
    time::Duration,
};
use support::ContractFixture;
use test_harness::{ContractConsensus, StandaloneReth, set_interval_mining, wait_until};

// Newest app files withheld at H6 and H7, then EL lag at H8.
// The first validator always retains its EL as the canonical reference.
type Loss = [u64; 3];
type Row = [u64; 20];

fn plans(max_lag: u64) -> [Loss; 4] {
    [[4, 3, 0], [2, 1, max_lag], [1, 0, 1], [0, 4, 0]]
}

fn app_dir(nodes: &ContractConsensus, i: usize) -> PathBuf {
    nodes.comet_home(i).with_file_name(format!("app-{i}"))
}

// Ask the reopened app directly, before starting CometBFT. A later status
// call cannot tell whether the handshake had to replay any blocks.
fn info(port: u16, states: &[AppState]) -> Result<u64> {
    // One-byte length followed by field 3 (empty RequestInfo).
    let request = [2, 0x1a, 0];
    ensure!(matches!(Request::decode(&request[1..])?, Request::Info(_)), "Info request");
    let bytes = exchange(port, &request)?;
    for state in states {
        let expected = Response::Info(response::Info {
            data: APP_NAME.into(),
            version: env!("CARGO_PKG_VERSION").into(),
            app_version: APP_VERSION,
            last_block_height: state.last_height.try_into()?,
            last_block_app_hash: state.parent.hash.to_vec().try_into()?,
        })
        .encode();
        if bytes == expected {
            return Ok(state.last_height);
        }
    }
    anyhow::bail!("Info does not identify any saved height and hash")
}

// One request per connection. A two-byte unsigned varint covers the
// bounded Info and status responses from this four-validator fixture.
fn exchange(port: u16, request: &[u8]) -> Result<Vec<u8>> {
    ensure!(
        !request.is_empty() && request.len() == usize::from(request[0]) + 1,
        "ABCI request length"
    );
    let addr = SocketAddr::from(([127, 0, 0, 1], port));
    let timeout = Duration::from_secs(10);
    let mut socket = TcpStream::connect_timeout(&addr, timeout)?;
    socket.set_write_timeout(Some(timeout))?;
    socket.set_read_timeout(Some(timeout))?;
    socket.write_all(request)?;
    let mut byte = [0];
    socket.read_exact(&mut byte)?;
    let mut n = usize::from(byte[0] & 127);
    if byte[0] >= 128 {
        socket.read_exact(&mut byte)?;
        ensure!(byte[0] < 128, "ABCI response too large");
        n += usize::from(byte[0]) * 128;
    }
    let mut bytes = vec![0; n];
    socket.read_exact(&mut bytes)?;
    Ok(bytes)
}

// Freeze the five retained files from peer zero before withholding anything.
// Compare every peer and every rewritten file to this original history.
struct Window {
    saved: Vec<AppState>,
}

impl Window {
    fn capture(g: &Generations, height: u64) -> Result<Self> {
        let store = Store::new(app_dir(&g.current, 0));
        let mut saved = Vec::new();
        for h in height - 4..=height {
            let state = store.load_at(h)?.context("expected G1 state")?;
            let start = state.recovery.as_ref().context("G1 record")?;
            ensure!(
                state.last_height == h &&
                    state.parent.number == h &&
                    state.chain_id == g.current.chain_id &&
                    state.generation == 1 &&
                    start.generation == 1 &&
                    start.height == 1 &&
                    start.el_hash == g.common &&
                    start.l1_number == g.start_l1 &&
                    state.anchor.number >= g.start_l1 &&
                    state.anchor.inbox.recovery_generation == 1 &&
                    g.old_suffix.get((h - 2) as usize) != Some(&state.parent.hash),
                "unexpected G1 state at {h}"
            );
            saved.push(state);
        }
        Ok(Self { saved })
    }

    fn checkpoint(&self) -> &AppState {
        &self.saved[0]
    }

    fn tip(&self) -> &AppState {
        self.saved.last().expect("nonempty window")
    }

    fn files(&self, dir: PathBuf) -> Result<(AppState, u64)> {
        let store = Store::new(dir.clone());
        let mut files = 0u64;
        for (offset, expected) in self.saved.iter().enumerate() {
            if let Some(actual) = store.load_at(expected.last_height)? {
                ensure!(actual == *expected, "different app file at {}", expected.last_height);
                files |= 1 << offset;
            }
        }
        let names = fs::read_dir(dir.join(STATES_DIR))?.collect::<std::io::Result<Vec<_>>>()?;
        ensure!(names.len() == files.count_ones() as usize, "extra file outside retention window");
        Ok((store.load()?.context("empty app store")?, files))
    }

    async fn execution(&self, node: &StandaloneReth, first: &StandaloneReth) -> Result<[u64; 4]> {
        let mut held = 0;
        let engine = node.engine()?;
        for (offset, state) in self.saved.iter().enumerate() {
            let Some(header) = engine.header_by_number(state.last_height).await? else {
                ensure!(
                    !engine.historical_state_available(state.parent.hash).await?,
                    "unexpected state above EL head"
                );
                continue;
            };
            ensure!(
                header.hash_slow() == state.parent.hash,
                "EL mismatch at {}",
                state.last_height
            );
            if engine.historical_state_available(state.parent.hash).await? {
                held |= 1 << offset;
            }
        }
        let tags = el::tags(node).await?;
        let reference = first.engine()?;
        for (number, hash) in tags {
            ensure!(
                reference.header_by_number(number).await?.context("source tag")?.hash_slow() ==
                    hash,
                "tag outside the canonical history at {number}"
            );
        }
        Ok([tags[0].0, tags[1].0, tags[2].0, held])
    }

    async fn online(
        &self,
        f: &ContractFixture,
        nodes: &ContractConsensus,
        i: usize,
    ) -> Result<([u64; 3], u8)> {
        let peer = &nodes.peers[i];
        let state = self.tip();
        let landed = self.checkpoint();
        let head = peer.latest_height().await?;
        let status = peer.abci_status().await?;
        let target = status.trust_target.context("no trusted G1 checkpoint")?;
        ensure!(
            status.trust_phase == TrustPhase::Ready &&
                status.head == head &&
                status.generation == state.generation &&
                head == state.last_height &&
                status.last_checkpoint_height == state.retained_floor() &&
                status.anchor == state.anchor.number &&
                status.signers == state.signers &&
                target.generation == 1 &&
                target.height == landed.last_height &&
                target.inbox == f.inbox &&
                target.hash == landed.parent.hash &&
                target.comet_hash == Some(landed.last_comet_hash),
            "ABCI trust or head at peer {i}, height {head}"
        );
        let envelope = peer.envelope(head).await?;
        let anchor =
            verify_anchor_witness(&envelope.anchor.context("new landing anchor")?, f.inbox)?;
        ensure!(
            envelope.block.header.hash_slow() == state.parent.hash &&
                anchor == state.anchor &&
                anchor.inbox.last_checkpoint_hash == landed.parent.hash,
            "G1 envelope at {head}"
        );
        let confirmed = head - 1;
        let (id, votes) = bootstrap::confirmed(f, nodes, i, confirmed).await?;
        ensure!(id == self.saved[3].last_comet_hash, "different block confirmed at {confirmed}");
        Ok(([head, target.height, confirmed], votes))
    }
}

#[derive(Clone, Copy)]
enum Phase {
    Live,
    Rebooted,
    Open([(u16, u64); 4]),
}

// Build a new, isolated EL up to the selected G1 prefix. Its first block
// is the G0 checkpoint. Submit nothing above the requested cutoff.
async fn replica(f: &ContractFixture, blocks: &[ExecutionBlock]) -> Result<StandaloneReth> {
    let el = StandaloneReth::start().await?;
    let engine = el.engine()?;
    let source = f.l2.engine()?;
    let mut hashes = vec![f.parent_header.hash_slow()];
    for block in blocks {
        let h = hashes.len();
        let hash = block.header.hash_slow();
        ensure!(
            block.header.number == h as u64 &&
                block.header.parent_hash == hashes[h - 1] &&
                source.header_by_number(h as u64).await?.context("missing source")?.hash_slow() ==
                    hash,
            "G1 prefix at {h}"
        );
        ensure!(engine.new_payload(block).await? == PayloadVerdict::Valid, "prefix payload {h}");
        let checkpoint = if h == 1 { 0 } else { h.saturating_sub(4).max(1) };
        ensure!(
            engine.forkchoice(hash, hash, hashes[checkpoint]).await? == PayloadVerdict::Valid,
            "prefix forkchoice at {h}"
        );
        hashes.push(hash);
    }
    Ok(el)
}

struct Trace {
    cases: [Loss; 4],
    logs: [Vec<Row>; 4],
    votes: BTreeMap<u64, u8>,
}

impl Trace {
    async fn record(
        &mut self,
        f: &ContractFixture,
        nodes: &ContractConsensus,
        window: &Window,
        phase: Phase,
    ) -> Result<()> {
        let (landing, hash) = f.checkpoint().await?;
        ensure!(
            (landing, hash) == (window.checkpoint().last_height, window.checkpoint().parent.hash),
            "unexpected L1 checkpoint"
        );
        let max_lag = self.cases.iter().map(|plan| plan[2]).max().context("missing input")?;
        for (i, rows) in self.logs.iter_mut().enumerate() {
            let (disk, files) = window.files(app_dir(nodes, i))?;
            let [latest, safe, finalized, held] =
                window.execution(nodes.formal_el(&f.l2, i), &f.l2).await?;
            let (restarted, waited, reply, [comet, trusted, confirmed]) = match phase {
                Phase::Live => {
                    let (online, votes) = window.online(f, nodes, i).await?;
                    let h = online[2];
                    ensure!(
                        *self.votes.entry(h).or_insert(votes) == votes,
                        "inconsistent canonical voters at {h}"
                    );
                    (0, 0, 0, online)
                }
                Phase::Rebooted => (1, 0, 0, [0; 3]),
                Phase::Open(opened) => {
                    let (port, target) = opened[i];
                    (0, target, info(port, &window.saved)?, [0; 3])
                }
            };
            let [first, second, lag] = self.cases[i];
            rows.push([
                max_lag,
                first,
                second,
                lag,
                rows.len() as u64,
                disk.generation,
                landing,
                disk.last_height,
                disk.retained_floor(),
                files,
                restarted,
                latest,
                safe,
                finalized,
                held,
                waited,
                reply,
                comet,
                trusted,
                confirmed,
            ]);
        }
        Ok(())
    }

    async fn interrupt(
        &mut self,
        f: &ContractFixture,
        nodes: &mut ContractConsensus,
        window: &Window,
        common: &ExecutionBlock,
    ) -> Result<()> {
        let head = window.tip().last_height;
        let stop = (head - 6) as usize;
        let mut prefix = Vec::new();
        if head == 8 {
            prefix.push(common.clone());
            for h in 2..head {
                prefix.push(nodes.cmt.envelope(h).await?.block);
            }
        }
        for i in 0..4 {
            nodes.stop_node(i).await;
        }
        let saved = (0..4)
            .map(|i| fs::read(nodes.signing_state_path(i)))
            .collect::<std::io::Result<Vec<_>>>()?;
        // H6 and H7 move committed app files aside. H8 keeps all files
        // but gives two followers an isolated prefix of the original EL.
        // Leave CometBFT's stores, WAL and both generations' signing state intact.
        for (i, losses) in self.cases.iter().enumerate() {
            if head == 8 && losses[stop] != 0 {
                let keep = (head - losses[stop]) as usize;
                let el = replica(f, &prefix[..keep]).await?;
                nodes.formal_set_el(i, el).await?;
            }
            if head < 8 {
                let dir = app_dir(nodes, i);
                let held = dir.join(format!("withheld-{head}"));
                fs::create_dir(&held)?;
                for h in head - losses[stop] + 1..=head {
                    fs::rename(dir.join(STATES_DIR).join(h.to_string()), held.join(h.to_string()))?;
                }
            }
            el::restart(nodes.formal_el(&f.l2, i)).await?;
        }
        self.record(f, nodes, window, Phase::Rebooted).await?;
        let mut opened = [(0, 0); 4];
        for (i, result) in opened.iter_mut().enumerate() {
            let lag = self.cases[i][2];
            let replacement =
                (head == 8 && lag != 0).then(|| (f.anvil.http.clone(), f.params.clone()));
            // Keep the short replica isolated until the app actually waits for its EL.
            let donor = (head == 8 && lag == 5).then_some(&f.l2);
            *result = nodes.formal_open_app(i, replacement, donor, async |_, _| Ok(())).await?;
        }
        self.record(f, nodes, window, Phase::Open(opened)).await?;
        for (i, bytes) in saved.iter().enumerate() {
            ensure!(
                fs::read(nodes.signing_state_path(i))? == *bytes,
                "signing state changed at {i}"
            );
            nodes.formal_start_comet(i)?;
        }
        ready(f, nodes, head).await?;
        self.record(f, nodes, window, Phase::Live).await
    }
}

async fn ready(f: &ContractFixture, nodes: &ContractConsensus, h: u64) -> Result<()> {
    bootstrap::depth(f, nodes, h).await?;
    trust_at(nodes, h, None).await
}

async fn trust_at(nodes: &ContractConsensus, h: u64, away: Option<usize>) -> Result<()> {
    wait_until(
        "G1 checkpoint trust",
        Duration::from_secs(30),
        Duration::from_millis(150),
        || async {
            nodes.check_apps()?;
            for (i, peer) in nodes.peers.iter().enumerate() {
                if Some(i) == away {
                    continue;
                }
                let s = peer.abci_status().await?;
                if s.trust_phase != TrustPhase::Ready ||
                    s.trust_target.map(|t| t.height) != Some(h - 4)
                {
                    return Ok(None);
                }
            }
            Ok(Some(()))
        },
    )
    .await
}

async fn observe(
    f: &ContractFixture,
    g: &mut Generations,
    cases: [Loss; 4],
) -> Result<[Vec<Row>; 4]> {
    let mut trace = Trace { cases, logs: Default::default(), votes: BTreeMap::new() };
    for h in 6..=10 {
        bootstrap::advance(f, &g.current, h - 4).await?;
        ready(f, &g.current, h).await?;
        let window = Window::capture(g, h)?;
        trace.record(f, &g.current, &window, Phase::Live).await?;
        if h <= 8 {
            trace.interrupt(f, &mut g.current, &window, &g.prefix).await?;
        }
    }
    // At H+2, the commit for the first fresh block after each restart
    // is canonical. A quorate commit need not include every validator.
    for h in 7..=9u64 {
        println!(
            "ETNA-VOTERS {h} {}",
            trace.votes.get(&h).context("missing post-restart vote set")?
        );
    }
    Ok(trace.logs)
}

async fn with_recovery<T>(
    test: impl AsyncFnOnce(&ContractFixture, &mut Generations) -> Result<T>,
) -> Result<T> {
    println!("\nETNA-WORKSPACE {}", env!("CARGO_MANIFEST_DIR"));
    let f = ContractFixture::deploy_config(4, 4).await?;
    let result: Result<_> = async {
        set_interval_mining(&f.anvil.provider, 1).await?;
        let mut g = bootstrap::recover(&f).await?;
        let result = test(&f, &mut g).await;
        let current = g.current.stop().await;
        let old = g.old.stop().await;
        let rows = result?;
        current?;
        old?;
        Ok(rows)
    }
    .await;
    let el = f.l2.stop().await;
    let l1 = f.anvil.stop().await;
    let rows = result?;
    el?;
    l1?;
    Ok(rows)
}

async fn run(cases: [Loss; 4]) -> Result<()> {
    ensure!(
        [4, 5].into_iter().any(|lag| BTreeSet::from(cases) == BTreeSet::from(plans(lag))) &&
            cases[0][2] == 0,
        "invalid restart inputs"
    );
    let rows = with_recovery(async |f, g| observe(f, g, cases).await).await?;
    for log in rows {
        println!("ETNA {}", serde_json::to_string(&log)?);
    }
    Ok(())
}

#[tokio::test(flavor = "multi_thread")]
#[ignore = "requires a disposable four-validator network"]
async fn native() -> Result<()> {
    run(plans(4)).await
}

#[tokio::test(flavor = "multi_thread")]
#[ignore = "requires a disposable four-validator network with an EL peer"]
async fn native_sync() -> Result<()> {
    run(plans(5)).await
}

#[tokio::test(flavor = "multi_thread")]
#[ignore = "requires ETNA_JOINT_INPUTS and a disposable four-validator network"]
async fn driven() -> Result<()> {
    run(serde_json::from_str(&std::env::var("ETNA_JOINT_INPUTS")?)?).await
}
