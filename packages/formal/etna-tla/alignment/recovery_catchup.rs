//! Three peers advance L1 while a fourth waits for its execution client.
//! After it rejoins, stop a different validator and inspect the commit
//! carried by the successor of the first block with the new quorum.
use super::*;
use abci::app::Status;

type CatchupRow = [u64; 16];

// The Comet RPC is down at this point. Read the app's own /status query
// over the same ABCI port as Info. Validate the entire response, including
// the protobuf envelope, success code and height, before using its JSON.
fn read_status(port: u16) -> Result<Status> {
    let request = b"\x0b\x32\x09\x12\x07/status";
    ensure!(
        matches!(Request::decode(&request[1..])?, Request::Query(q) if q.path==b"/status"),
        "status request"
    );
    let bytes = exchange(port, request)?;
    let begin = bytes.windows(2).position(|w| w == b"{\"").context("missing status value")?;
    let end = bytes.iter().rposition(|b| *b == b'}').context("malformed status value")?;
    let value = bytes.get(begin..=end).context("empty status")?;
    let status = serde_json::from_slice::<Status>(value)?;
    let expected = Response::Query(response::Query {
        value: value.to_vec().into(),
        height: status.head.try_into()?,
        ..Default::default()
    })
    .encode();
    ensure!(bytes == expected, "query framing or height");
    Ok(status)
}

enum Stage {
    Live,
    Rebooted,
    Waiting(u64),
    Open(u16),
}

struct Catchup {
    release: u64,
    returning: usize,
    rows: Vec<CatchupRow>,
}

impl Catchup {
    fn other(&self) -> usize {
        3 - self.returning
    }

    // Normalize verified physical signer bits into A (returning), B
    // (second to stop), and the two continuously running peers.
    fn roles(&self, mask: u8) -> u64 {
        let order = [self.returning, self.other(), 0, 3];
        order
            .into_iter()
            .enumerate()
            .fold(0, |out, (bit, i)| out | (u64::from((mask >> i) & 1) << bit))
    }

    async fn record(
        &mut self,
        f: &ContractFixture,
        nodes: &ContractConsensus,
        window: &Window,
        stage: Stage,
    ) -> Result<()> {
        let i = self.returning;
        let tip = nodes.cmt.latest_height().await?;
        let (landing, hash) = f.checkpoint().await?;
        let at = window
            .saved
            .iter()
            .find(|s| s.last_height == landing)
            .context("checkpoint outside saved history")?;
        ensure!(hash == at.parent.hash, "different landed hash");
        let (disk, files) = window.files(app_dir(nodes, i))?;
        ensure!(files == 31, "returning app lost a retained file");
        let (waited, reply, trusted, comet) = match stage {
            Stage::Live => {
                let ([h, c, _], _) = window.online(f, nodes, i).await?;
                (0, 0, c, h)
            }
            Stage::Rebooted => (0, 0, 0, 0),
            Stage::Waiting(target) => (target, 0, 0, 0),
            Stage::Open(port) => {
                let reply = info(port, &window.saved)?;
                let status = wait_until(
                    "app trust before Comet",
                    Duration::from_secs(30),
                    Duration::from_millis(150),
                    || async {
                        let s = read_status(port)?;
                        Ok((s.trust_phase == TrustPhase::Ready).then_some(s))
                    },
                )
                .await?;
                let target = status.trust_target.context("no pre-Comet trust target")?;
                ensure!(
                    status.head == reply &&
                        status.generation == 1 &&
                        status.anchor == disk.anchor.number &&
                        status.signers == disk.signers &&
                        status.last_checkpoint_height ==
                            disk.anchor.inbox.last_checkpoint_height &&
                        target.generation == 1 &&
                        target.inbox == f.inbox &&
                        target.hash == hash &&
                        target.comet_hash == Some(at.last_comet_hash),
                    "pre-Comet status disagrees with the saved head or landed hashes"
                );
                (0, reply, target.height, 0)
            }
        };
        // In particular, sample the tags after the Ready reply and before
        // launching Comet. A read during startup could see an older view.
        let [latest, safe, finalized, held] =
            window.execution(nodes.formal_el(&f.l2, i), &f.l2).await?;
        // H9 is the first block committed while A is stopped. Read its
        // canonical commit only once H10 exists. Peer zero never stops.
        let (confirmed, voters) = if tip >= 10 {
            let (block, mask) = bootstrap::confirmed(f, nodes, 0, tip - 1).await?;
            if comet != 0 {
                ensure!(
                    bootstrap::confirmed(f, nodes, i, tip - 1).await? == (block, mask),
                    "different commits"
                );
            }
            (tip - 1, self.roles(mask))
        } else {
            (0, 0)
        };
        self.rows.push([
            self.release,
            self.rows.len() as u64,
            tip,
            landing,
            disk.last_height,
            disk.anchor.inbox.last_checkpoint_height,
            latest,
            safe,
            finalized,
            held,
            waited,
            reply,
            trusted,
            comet,
            confirmed,
            voters,
        ]);
        Ok(())
    }

    async fn observe(&mut self, f: &ContractFixture, g: &mut Generations) -> Result<()> {
        for c in 2..=4 {
            bootstrap::advance(f, &g.current, c).await?;
        }
        ready(f, &g.current, 8).await?;
        let old = Window::capture(g, 8)?;
        let nodes = &mut g.current;
        self.record(f, nodes, &old, Stage::Live).await?;
        let i = self.returning;
        let other = self.other();
        let prefix = [
            g.prefix.clone(),
            nodes.cmt.envelope(2).await?.block,
            nodes.cmt.envelope(3).await?.block,
        ];
        nodes.stop_node(i).await;
        let frozen = fs::read(nodes.signing_state_path(i))?;
        nodes.formal_set_el(i, replica(f, &prefix).await?).await?;
        el::restart(nodes.formal_el(&f.l2, i)).await?;
        self.record(f, nodes, &old, Stage::Rebooted).await?;

        // The waiting app and donor have no network connection until
        // these landings and their corresponding successors are visible.
        let release = self.release;
        let (port, _) = nodes
            .formal_open_app(
                i,
                Some((f.anvil.http.clone(), f.params.clone())),
                Some(&f.l2),
                async |active, observed| {
                    for c in 5..=release {
                        bootstrap::advance_except(f, active, c, Some(i)).await?;
                        trust_at(active, c + 4, Some(i)).await?;
                        self.record(f, active, &old, Stage::Waiting(observed)).await?;
                    }
                    Ok(())
                },
            )
            .await?;
        self.record(f, nodes, &old, Stage::Open(port)).await?;
        ensure!(
            fs::read(nodes.signing_state_path(i))? == frozen,
            "signing state changed before rejoin"
        );
        nodes.formal_start_comet(i)?;
        ready(f, nodes, release + 4).await?;
        let restored = Window::capture(g, release + 4)?;
        self.record(f, &g.current, &restored, Stage::Live).await?;

        g.current.stop_node(other).await;
        let stopped = fs::read(g.current.signing_state_path(other))?;
        for c in release + 1..=release + 2 {
            bootstrap::advance_except(f, &g.current, c, Some(other)).await?;
            trust_at(&g.current, c + 4, Some(other)).await?;
            let window = Window::capture(g, c + 4)?;
            self.record(f, &g.current, &window, Stage::Live).await?;
        }
        ensure!(fs::read(g.current.signing_state_path(other))? == stopped, "stopped peer signed");
        Ok(())
    }
}

async fn run(release: u64, returning: usize) -> Result<()> {
    ensure!(matches!(release, 5 | 6) && matches!(returning, 1 | 2), "invalid catch-up inputs");
    let mut trace = Catchup { release, returning, rows: Vec::new() };
    with_recovery(async |f, g| trace.observe(f, g).await).await?;
    println!("ETNA-ROLES {returning} {}", trace.other());
    println!("ETNA {}", serde_json::to_string(&trace.rows)?);
    Ok(())
}

#[tokio::test(flavor = "multi_thread")]
#[ignore = "requires a disposable four-validator network"]
async fn native_one() -> Result<()> {
    run(5, 2).await
}

#[tokio::test(flavor = "multi_thread")]
#[ignore = "requires a disposable four-validator network"]
async fn native_two() -> Result<()> {
    run(6, 1).await
}

#[tokio::test(flavor = "multi_thread")]
#[ignore = "requires ETNA_JOINT_INPUTS and a disposable four-validator network"]
async fn driven() -> Result<()> {
    let [release]: [u64; 1] = serde_json::from_str(&std::env::var("ETNA_JOINT_INPUTS")?)?;
    match release {
        5 => run(5, 1).await,
        6 => run(6, 2).await,
        _ => anyhow::bail!("unknown release checkpoint {release}"),
    }
}
