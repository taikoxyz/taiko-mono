//! Record a peer's justification before the next height and reconcile it
//! with the next block's LastCommit and all four stopped validators' WALs.
use super::*;

pub(super) struct Ballots {
    pub wait: Option<[[u64; 4]; 2]>,
    pub fallback_from: Option<u64>,
    decisions: BTreeMap<u64, Decision>,
    candidate: Option<Vec<(abci::key::ConsensusKey, u64)>>,
}

struct Decision {
    round: u64,
    block: Value,
    seen: u64,
    carried: Option<u64>,
    indices: Vec<usize>,
}

impl Ballots {
    pub fn new(candidate: Option<Vec<(abci::key::ConsensusKey, u64)>>) -> Self {
        Self { wait: None, fallback_from: None, decisions: BTreeMap::new(), candidate }
    }

    fn signing(&self, f: &ContractFixture, h: u64) -> Vec<(abci::key::ConsensusKey, u64)> {
        if let Some(keys) = &self.candidate &&
            self.fallback_from.is_none_or(|first| h < first)
        {
            return keys.clone();
        }
        f.fallback_keys.validator_set()
    }

    pub async fn record(
        &mut self,
        f: &ContractFixture,
        n: &ContractConsensus,
        a: usize,
        h: u64,
    ) -> Result<()> {
        if !(9..=11).contains(&h) || self.decisions.contains_key(&h) {
            return Ok(());
        }
        let query = [("height", h.to_string())];
        let signed = n.cmt.call("commit", &query).await?;
        let c = &signed["signed_header"]["commit"];
        let block = n.cmt.call("block", &query).await?;
        ensure!(
            signed["canonical"] == false &&
                c["block_id"] == block["block_id"] &&
                signed["signed_header"]["header"] == block["block"]["header"] &&
                block["block"]["header"]["chain_id"] == n.chain_id &&
                c["height"] == h.to_string(),
            "missing local seen commit at {h}"
        );
        let round = c["round"].as_u64().context("commit round")?;
        let keys = n.cmt.signing_set(h).await?;
        ensure!(
            keys.len() == 4 &&
                keys == self.signing(f, h) &&
                (self.candidate.is_some() || keys.iter().all(|k| k.1 == 1)),
            "G1 signing power"
        );
        let signers = commit::check_commit(h, &keys, n.cmt.commit_signers(h).await?)?;
        let roster = n.cmt.call("validators", &query).await?;
        let list = roster["validators"].as_array().context("validator indices")?;
        let mut indices = Vec::new();
        let mut mask = 0u8;
        for (i, key) in f.keys.iter().enumerate() {
            let at =
                list.iter().position(|v| v["address"] == key.address()).context("validator")?;
            indices.push(at);
            if signers.contains(&key.pubkey().address()) {
                mask |= 1 << i;
            }
        }
        ensure!(mask.count_ones() as usize == signers.len(), "unknown local signer");
        self.decisions.insert(
            h,
            Decision {
                round,
                block: c["block_id"].clone(),
                seen: roles(a, mask),
                carried: None,
                indices,
            },
        );
        Ok(())
    }

    pub async fn confirm(
        &mut self,
        f: &ContractFixture,
        n: &ContractConsensus,
        a: usize,
        h: u64,
    ) -> Result<u64> {
        let expected = self.signing(f, h);
        let decision = self.decisions.get_mut(&h).context("no earlier decision")?;
        if decision.carried.is_none() {
            let (id, votes) = bootstrap::confirmed_as(f, n, 0, h, &expected).await?;
            let signed = n.cmt.call("commit", &[("height", h.to_string())]).await?;
            let c = &signed["signed_header"]["commit"];
            ensure!(
                c["round"] == decision.round && c["block_id"] == decision.block,
                "changed decision at {h}"
            );
            if h >= 10 {
                ensure!(
                    bootstrap::confirmed_as(f, n, a, h, &expected).await? == (id, votes),
                    "A's canonical commit"
                );
            }
            decision.carried = Some(roles(a, votes));
        }
        // A late precommit can change the set in the successor. Project
        // the original decision only after confirming its block and round.
        Ok(decision.seen)
    }

    // Comet RPC is unavailable during startup. Decode the stopped WAL
    // both before reopening A and at the end of the run.
    pub fn wal(
        &self,
        f: &ContractFixture,
        n: &ContractConsensus,
        i: usize,
    ) -> Result<(u64, Vec<Value>)> {
        let key = &f.keys[i];
        let decoder =
            std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../../target/formal-view-votes");
        let dir = n.comet_home(i).join("data/cs.wal");
        ensure!(
            fs::read_dir(&dir)?
                .all(|e| e.is_ok_and(|f| !f.file_name().to_string_lossy().starts_with("wal."))),
            "rotated fixture WAL"
        );
        let public = serde_json::to_value(key.pubkey())?;
        let output = std::process::Command::new(&decoder)
            .arg(dir.join("wal"))
            .arg(&n.chain_id)
            .arg(public.as_str().context("public key")?)
            .output()?;
        ensure!(output.status.success(), "WAL {i}: {}", String::from_utf8_lossy(&output.stderr));
        let mut votes = Vec::new();
        let report: Value = serde_json::from_slice(&output.stdout)?;
        let end = report["end"].as_u64().context("WAL end")?;
        for v in report["votes"].as_array().context("WAL votes")? {
            let h = v["height"].as_u64().context("vote height")?;
            let d = self.decisions.get(&h).context("unexpected vote height")?;
            ensure!(v["index"] == d.indices[i], "wrong validator index at {h}");
            votes.push(json!([h, v["round"], v["kind"], v["block"], v["after"]]));
        }
        Ok((end, votes))
    }

    pub async fn report(
        &self,
        f: &ContractFixture,
        n: &mut ContractConsensus,
        stopped: usize,
    ) -> Result<Value> {
        let mut wal = Vec::new();
        for i in 0..f.keys.len() {
            if i != stopped {
                n.stop_node(i).await;
            }
            let (end, votes) = self.wal(f, n, i)?;
            ensure!(end == if i == stopped { 10 } else { 12 }, "last WAL height for {i}: {end}");
            wal.push(votes);
        }
        let mut decisions = Vec::new();
        for (h, d) in &self.decisions {
            let carried = d.carried.context("missing canonical commit")?;
            decisions.push(json!([h, d.round, d.block, d.seen, carried]));
        }
        Ok(json!({"decisions":decisions,"wal":wal,"wait":self.wait}))
    }
}
