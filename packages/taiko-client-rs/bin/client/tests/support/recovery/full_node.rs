//! Full nodes that join a running generation, each with its own EL imported through the normal
//! Engine API.
use super::{Commands, Liveness, RecoveredNode, write_private};
use crate::contracts_support::ContractFixture;
use abci::{Engine, PayloadVerdict, app::trust::TrustPhase, envelope::ExecutionBlock};
use anyhow::{Context, Result, ensure};
use serde_json::Value;
use std::{fs, net::TcpListener, time::Duration};
use test_harness::{CmtClient, ContractConsensus, StandaloneReth};

fn port() -> Result<u16> {
    Ok(TcpListener::bind("127.0.0.1:0")?.local_addr()?.port())
}

/// A full node before its first start: its EL holds only `blocks`, and its Comet has no signer
/// and the node key every validator lists as an inbound peer.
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
        config.insert("priv_validator_laddr".into(), "".into());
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
        commands.signer = None;
        commands.lander = false;
        commands.l2_http = el.http.clone();
        commands.l2_auth = el.auth.clone();
        // A separate EL, so its own writer domain.
        commands.engine_control_dir = commands.dir.path().canonicalize()?.join("engine-control");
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

    async fn finish(self, result: Result<()>) -> Result<()> {
        if result.is_err() {
            self.commands.diagnostics();
        }
        self.el.stop().await?;
        result
    }
}

/// A full node whose EL holds only the c prefix replays the recovered blocks itself.
pub async fn join_after_landing(
    f: &ContractFixture,
    c: &ContractConsensus,
    old_blocks: &[ExecutionBlock],
) -> Result<()> {
    let full = FullNode::prepare(f, c, old_blocks).await?;
    let result = async {
        // The start decision reads the EL state at c from this node's own EL.
        let installed = full.commands.fresh_stores("delayed-full-node")?;
        let mut node = full.commands.start_recovered(&installed, "delayed-full-node").await?;
        super::wait_committed(&full.comet, 13, &mut node).await?;
        let status = full.wait_ready(&mut node).await?;
        assert!(status.trust_target.as_ref().unwrap().height >= 12);
        assert_eq!(status.generation, 1);
        let dummy = installed.home.join("data/priv_validator_state.json");
        let hrs: Value = serde_json::from_slice(&fs::read(dummy)?)?;
        assert_eq!(hrs["height"], "0", "unregistered local dummy never signs");
        node.stop().await
    }
    .await;
    full.finish(result).await
}

/// A full node whose EL holds the running generation up to the landed checkpoint s starts
/// CometBFT there, without the blocks at or below s, and follows with the validators' own
/// proposer priorities. A restart keeps its stores.
pub async fn join_at_landed_checkpoint(f: &ContractFixture, c: &ContractConsensus) -> Result<()> {
    let s = f.checkpoint().await?.0;
    let mut blocks = vec![];
    for height in 1..=s {
        blocks.push(c.cmt.envelope(height).await?.block);
    }
    let mut full = FullNode::prepare(f, c, &blocks).await?;
    full.commands.start_height = 0;
    let result = async {
        let installed = full.commands.fresh_stores("landed-full-node")?;
        for name in ["landed-full-node", "landed-full-node-restart"] {
            let tip = c.cmt.latest_height().await?;
            ensure!(tip > s + 1, "the chain runs past the landed checkpoint {s}: {tip}");
            let mut node = full.commands.start_recovered(&installed, name).await?;
            super::wait_committed(&full.comet, tip + 3, &mut node).await?;
            full.wait_ready(&mut node).await?;
            let status = full.comet.call("status", &[]).await?;
            assert_eq!(
                status["sync_info"]["earliest_block_height"],
                (s + 1).to_string(),
                "{name}: Comet starts right after the landed checkpoint"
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
