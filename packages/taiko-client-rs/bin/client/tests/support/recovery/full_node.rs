//! Nodes that join a running generation, each with its own EL imported through the normal Engine
//! API.
use super::{Commands, Installed, Liveness, RecoveredNode, write_private};
use crate::contracts_support::ContractFixture;
use abci::{
    Engine, PayloadVerdict,
    app::{start::TRUST_ROOT_FILE, trust::TrustPhase},
    envelope::ExecutionBlock,
};
use anyhow::{Context, Result, ensure};
use std::{fs, net::TcpListener, path::PathBuf, time::Duration};
use test_harness::{CmtClient, ContractConsensus, StandaloneReth, mine_l1_blocks};

fn port() -> Result<u16> {
    Ok(TcpListener::bind("127.0.0.1:0")?.local_addr()?.port())
}

struct FullNode {
    el: StandaloneReth,
    commands: Commands,
    comet: CmtClient,
}

impl FullNode {
    async fn prepare(
        f: &ContractFixture,
        c: &ContractConsensus,
        blocks: &[ExecutionBlock],
    ) -> Result<Self> {
        let el = StandaloneReth::start().await?;
        let engine = el.engine()?;
        for block in blocks {
            assert_eq!(engine.new_payload(block).await?, PayloadVerdict::Valid);
            let hash = block.header.hash_slow();
            assert_eq!(engine.forkchoice(hash, hash, hash).await?, PayloadVerdict::Valid);
        }
        let mut commands = Commands::new(f, c)?;
        let template = commands.dir.path().join("full-node-template");
        fs::create_dir_all(template.join("config"))?;
        write_private(
            &template.join("config/node_key.json"),
            serde_json::to_vec(&test_harness::full_node_key().node_key_json())?,
        )?;
        let mut config: toml::Table =
            toml::from_str(&fs::read_to_string(c.comet_home(0).join("config/config.toml"))?)?;
        config.insert("proxy_app".into(), format!("tcp://127.0.0.1:{}", port()?).into());
        let rpc = format!("127.0.0.1:{}", port()?);
        let (mut peers, mut rpc_servers) = (vec![], vec![]);
        for peer in &c.peers {
            let status = peer.call("status", &[]).await?;
            peers.push(format!(
                "{}@{}",
                status["node_info"]["id"].as_str().context("validator node ID")?,
                status["node_info"]["listen_addr"]
                    .as_str()
                    .context("validator P2P address")?
                    .trim_start_matches("tcp://")
            ));
            rpc_servers.push(peer.url().to_string());
        }
        // The light client wants a primary and a witness, also on a chain with one validator.
        rpc_servers.push(rpc_servers[0].clone());
        for (section, key, value) in [
            ("rpc", "laddr", format!("tcp://{rpc}")),
            ("p2p", "laddr", format!("tcp://127.0.0.1:{}", port()?)),
            ("p2p", "persistent_peers", peers.join(",")),
            ("statesync", "rpc_servers", rpc_servers.join(",")),
            ("statesync", "trust_period", "168h0m0s".into()),
        ] {
            config
                .entry(section)
                .or_insert_with(|| toml::Table::new().into())
                .as_table_mut()
                .context("config section")?
                .insert(key.into(), value.into());
        }
        fs::write(template.join("config/config.toml"), toml::to_string(&config)?)?;
        commands.old_home = template.canonicalize()?;
        commands.key_dir = None;
        commands.lander = false;
        commands.l2_http = el.http.clone();
        commands.l2_auth = el.auth.clone();
        Ok(Self { el, commands, comet: CmtClient::new(format!("http://{rpc}").parse()?) })
    }

    /// Waits until the node has authenticated its own finalized target.
    async fn wait_ready(&self, node: &mut RecoveredNode) -> Result<abci::app::Status> {
        tokio::time::timeout(Duration::from_secs(90), async {
            loop {
                node.running()?;
                if let Ok(status) = self.comet.abci_status().await &&
                    status.trust_phase == TrustPhase::Ready
                {
                    return Ok(status);
                }
                tokio::time::sleep(Duration::from_millis(100)).await;
            }
        })
        .await
        .with_context(|| format!("full node never became ready\n{}", node.output()))?
    }

    /// Waits until CometBFT runs with the validator key of `address`.
    async fn wait_identity(&self, address: &str, node: &mut RecoveredNode) -> Result<()> {
        tokio::time::timeout(Duration::from_secs(90), async {
            loop {
                node.running()?;
                if let Ok(status) = self.comet.call("status", &[]).await &&
                    status["validator_info"]["address"] == address
                {
                    return Ok(());
                }
                tokio::time::sleep(Duration::from_millis(100)).await;
            }
        })
        .await
        .with_context(|| format!("CometBFT never ran with the key\n{}", node.output()))?
    }

    async fn finish(self, result: Result<()>) -> Result<()> {
        if result.is_err() {
            self.commands.diagnostics();
        }
        self.el.stop().await?;
        result
    }
}

/// A node with an empty EL joins the generation that starts at `start` at a landed checkpoint.
pub async fn join_with_an_empty_el(
    f: &ContractFixture,
    c: &ContractConsensus,
    start: u64,
) -> Result<()> {
    let mut full = FullNode::prepare(f, c, &[]).await?;
    full.commands.start_height = start;
    let result = async {
        full.el.connect_to(&f.l2).await?;
        let s = f.checkpoint().await?.0;
        let installed = full.commands.fresh_stores("empty-el")?;
        let mut node = full.commands.start_recovered(&installed, "empty-el").await?;
        super::wait_committed(&full.comet, s + 3, &mut node).await?;
        let status = full.wait_ready(&mut node).await?;
        assert!(status.trust_target.as_ref().unwrap().height >= s);
        assert_eq!(status.generation, c.cmt.abci_status().await?.generation);
        let status = full.comet.call("status", &[]).await?;
        let earliest = status["sync_info"]["earliest_block_height"].as_str().context("earliest")?;
        assert_eq!(earliest.parse::<u64>()? - 1, trust_root(&installed)?.0);
        node.stop().await
    }
    .await;
    full.finish(result).await
}

/// Validator 1 of four loses all its stores while the others go on, and the chain halts when a
/// second one stops. Once the chain's last block has landed, validator 1 rejoins with an empty EL,
/// its key and its signing state, and the chain goes on with its votes.
pub async fn rejoin_a_halted_chain(
    f: &ContractFixture,
    c: &mut ContractConsensus,
    lander: &mut impl Liveness,
) -> Result<()> {
    let mut full = FullNode::prepare(f, c, &[]).await?;
    full.commands.start_height = 0;
    full.commands.key_dir = Some(f.key_storage.path().join("1"));
    let result = async {
        full.el.connect_to(&f.l2).await?;
        c.stop_node(1).await;
        // The key may sign again only once the chain has committed its last signed height.
        c.wait_for_height(c.cmt.latest_height().await? + 2).await?;
        c.stop_node(2).await;
        // The block that was being decided may still commit.
        tokio::time::sleep(Duration::from_secs(3)).await;
        let tip = c.cmt.latest_height().await?;
        super::wait_checkpoint(f, lander, tip).await?;
        mine_l1_blocks(&f.anvil.provider, 3).await?;
        assert_eq!(c.cmt.latest_height().await?, tip, "the chain is halted");
        let installed = full.commands.fresh_stores("rejoined")?;
        let mut node = full.commands.start_recovered(&installed, "rejoined").await?;
        super::wait_committed(&c.cmt, tip + 3, &mut node).await?;
        assert_eq!(trust_root(&installed)?, (tip - 2, tip));
        node.stop().await
    }
    .await;
    full.finish(result).await
}

/// The start height and the checkpoint height of the trust root that the app of `installed`
/// published.
fn trust_root(installed: &Installed) -> Result<(u64, u64)> {
    let published = installed.app.join(abci::store::START_DIR).join(TRUST_ROOT_FILE);
    let root: abci::TrustRoot = serde_json::from_slice(&fs::read(published)?)?;
    Ok((root.height, root.trust_height))
}

/// A node whose EL holds the running generation up to the landed checkpoint s starts CometBFT two
/// blocks below s, without the blocks at or below that height, and follows with the validators' own
/// proposer priorities. A restart keeps its stores. With `key_dir`, the node is a validator with a
/// new key.
pub async fn join_at_landed_checkpoint(
    f: &ContractFixture,
    c: &ContractConsensus,
    name: &str,
    key_dir: Option<PathBuf>,
) -> Result<()> {
    let s = f.checkpoint().await?.0;
    let mut blocks = vec![];
    for height in 1..=s {
        blocks.push(c.cmt.envelope(height).await?.block);
    }
    let mut full = FullNode::prepare(f, c, &blocks).await?;
    full.commands.start_height = 0;
    let key = key_dir.as_deref().map(test_harness::create_validator_key).transpose()?;
    full.commands.key_dir = key_dir;
    let result = async {
        let installed = full.commands.fresh_stores(name)?;
        for name in [name.to_owned(), format!("{name}-restart")] {
            let tip = c.cmt.latest_height().await?;
            ensure!(tip > s + 1, "the chain runs past the landed checkpoint {s}: {tip}");
            let mut node = full.commands.start_recovered(&installed, &name).await?;
            if let Some(key) = &key {
                full.wait_identity(&key.address(), &mut node).await?;
            }
            super::wait_committed(&full.comet, tip + 3, &mut node).await?;
            full.wait_ready(&mut node).await?;
            let status = full.comet.call("status", &[]).await?;
            assert_eq!(
                status["sync_info"]["earliest_block_height"],
                (s - 1).to_string(),
                "{name}: Comet starts two blocks below the landed checkpoint"
            );
            same_round(&c.cmt, &full.comet).await?;
            node.stop().await?;
        }
        Ok(())
    }
    .await;
    full.finish(result).await
}

/// Waits until both nodes are in one height and round, where their validators, proposer
/// priorities and proposer must be the same.
async fn same_round(a: &CmtClient, b: &CmtClient) -> Result<()> {
    tokio::time::timeout(Duration::from_secs(60), async {
        loop {
            let (a, b) = tokio::try_join!(
                a.call("dump_consensus_state", &[]),
                b.call("dump_consensus_state", &[])
            )?;
            let (a, b) = (&a["round_state"], &b["round_state"]);
            if a["height"] == b["height"] && a["round"] == b["round"] {
                assert_eq!(a["validators"], b["validators"], "at height {}", a["height"]);
                return Ok(());
            }
            tokio::time::sleep(Duration::from_millis(130)).await;
        }
    })
    .await
    .context("the full node never reached the validators' round")?
}
