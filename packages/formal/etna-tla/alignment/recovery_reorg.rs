//! Read generation records on two branches. Only finalized headers can supply genesis.
use super::*;
use crate::support::contracts::MAX_ANCHOR_AGE;
use abci::{
    AnchorWitness, GenerationRecord, L1Source, RpcL1Source,
    fallback::{FALLBACK_KEYS_UPDATED, FallbackKeys, fetch_fallback_keys, getFallbackKeysCall},
    genesis::{GenesisConsensusParams, GenesisError, GenesisValidator},
    key::ConsensusKey,
    l1::{header_at, layout::inbox, verify_account_witness, verify_anchor_witness},
};
use alloy::signers::SignerSync;
use alloy_consensus::{SignableTransaction, TxEip1559, TxEnvelope};
use alloy_eips::eip2718::Encodable2718;
use alloy_primitives::hex;
use lander::comet::{CometSource, CometStatus};
use serde::Deserialize;

#[path = "recovery_work.rs"]
mod recovery_work;

type Schedule = [u64; 3];

#[derive(Deserialize)]
struct Block {
    #[serde(flatten)]
    pin: Pin,
    time: u64,
    generation: u64,
    nonce: u64,
    fallback: B256,
    receipt: u64,
}

#[derive(Deserialize)]
struct Branches {
    inbox: Address,
    parent: Block,
    a: [Block; 3],
    b: [Block; 3],
}

#[derive(Deserialize)]
struct Capture {
    inbox: Address,
    address: Address,
    nonce: u64,
}

// The owner also sent the captured landing. Only the sender's transaction
// nonce advances on a revert. The authorization nonce is a separate input.
fn calls(meta: &Capture, p: u64, path: u64, keys: [ConsensusKey; 2]) -> Result<Vec<String>> {
    let signer = dev_signer();
    ensure!(meta.address == signer.address(), "wrong test account");
    let mut nonce = meta.nonce;
    let mut txs = Vec::new();
    let recover = |height: u64, seq: u64| {
        IEtnaInbox::recoverCall {
            _expectedC: U256::from(height),
            _expectedRecoveryNonce: U256::from(seq),
            _validUntil: U256::MAX,
            _rules: Default::default(),
        }
        .abi_encode()
    };
    let set = |key: ConsensusKey| {
        IEtnaInbox::setFallbackKeysCall {
            _keys: vec![IEtnaInbox::FallbackKey { ckPrefix: key.prefix(), ckX: key.x() }],
        }
        .abi_encode()
    };
    let signed = |data: Vec<u8>, n| -> Result<String> {
        let tx = TxEip1559 {
            chain_id: 31337,
            nonce: n,
            gas_limit: 1_000_000,
            max_fee_per_gas: 10_000_000_000,
            max_priority_fee_per_gas: 1_000_000_000,
            to: meta.inbox.into(),
            input: data.into(),
            ..Default::default()
        };
        let sig = signer.sign_hash_sync(&tx.signature_hash())?;
        Ok(hex::encode_prefixed(TxEnvelope::Eip1559(tx.into_signed(sig)).encoded_2718()))
    };
    let plan = match path {
        0 => "---",
        1 => "--R",
        2 => "R--",
        3 => "LR-",
        4 => "LRC",
        5 => "IRN",
        6 => "RRN",
        7 => "IR-",
        8 => "RK-",
        9 => "K-R",
        10 => "KX-",
        11 => "KXK",
        12 => "KXN",
        13 => "KRJ",
        _ => bail!("unknown branch"),
    };
    for action in plan.chars() {
        let payload = match action {
            '-' => {
                txs.push(String::new());
                continue
            }
            'L' => "land".to_string(),
            'I' => signed(
                IEtnaInbox::invalidateRecoveryNonceCall { _expectedRecoveryNonce: U256::ZERO }
                    .abi_encode(),
                nonce,
            )?,
            'K' => signed(set(keys[0]), nonce)?,
            'J' => signed(set(keys[1]), nonce)?,
            'R' => signed(recover(p, 0), nonce)?,
            'C' => signed(recover(4, 0), nonce)?,
            'N' => signed(recover(p, 1), nonce)?,
            // In the same L1 block, change the list after writing the record.
            'X' => {
                let first = signed(recover(p, 0), nonce)?;
                nonce += 1;
                let second = signed(set(keys[1]), nonce)?;
                format!("{first}+{second}")
            }
            _ => bail!("unknown action"),
        };
        txs.push(payload);
        nonce += 1;
    }
    Ok(txs)
}

struct History {
    bridge: Arc<Mutex<Geth>>,
    fork: Branches,
    lists: [FallbackKeys; 3],
    origin: GenerationRecord,
    decided: FixtureChain,
}

impl History {
    async fn open(
        bridge: &Arc<Mutex<Geth>>,
        l1: &RpcL1Source,
        [p, a, b]: Schedule,
    ) -> Result<Self> {
        let meta: Capture =
            serde_json::from_slice(&std::fs::read(format!("pool-fixtures/{p}-2/meta.json"))?)?;
        let key = |i| {
            ConsensusKey::from_slice(
                staker(i).credential().verifying_key().to_encoded_point(true).as_bytes(),
            )
        };
        let keys = [key(1)?, key(2)?];
        let request = json!([p, calls(&meta, p, a, keys)?, calls(&meta, p, b, keys)?]);
        // Rebuild these branches in a separate ABCI process from the same
        // signed inputs. The new process must read its own finalized state.
        let path = format!("pool-fixtures/{p}-2/recovery-{a}-{b}.json");
        serde_json::to_writer(std::fs::File::create_new(path)?, &request)?;
        let fork: Branches = serde_json::from_value(bridge.lock().unwrap().exchange(&request)?)?;
        let parent = &fork.parent;
        ensure!(
            fork.inbox == meta.inbox &&
                parent.pin.tip == p &&
                parent.generation == 0 &&
                parent.nonce == 0 &&
                parent.receipt == 0,
            "bad shared prefix"
        );
        let first = fetch_fallback_keys(
            l1,
            fork.inbox,
            parent.fallback,
            parent.pin.hash,
            parent.pin.height,
        )
        .await?;
        let other = FallbackKeys::new(vec![keys[0]])?;
        let last = FallbackKeys::new(vec![keys[1]])?;
        ensure!(
            first.hash() != other.hash() &&
                first.hash() != last.hash() &&
                other.hash() != last.hash() &&
                first.keys().len() == 1,
            "expected distinct singleton lists"
        );
        let slots = inbox::generation_slots(0);
        let proof = l1.account_witness(fork.inbox, &slots, parent.pin.height).await?;
        let header = header_at(l1, parent.pin.height).await?;
        let words = verify_account_witness(header.state_root(), &proof, &slots)?;
        let origin = inbox::decode_generation_record(slots.map(|s| words.get(s).unwrap()))
            .context("bad start")?;
        ensure!(
            header.hash() == parent.pin.hash &&
                origin.start_height == 0 &&
                (1..=parent.pin.height).contains(&origin.l1_number) &&
                origin.fallback_keys_hash == first.hash() &&
                origin.max_anchor_age == MAX_ANCHOR_AGE,
            "wrong initial generation"
        );
        let decided = read_decided(p)?;
        for block in std::iter::once(parent).chain(&fork.a).chain(&fork.b) {
            let height = block.pin.tip as usize;
            ensure!(
                decided.headers[height].hash_slow() == block.pin.el &&
                    (height == 0 || decided.blocks[height - 1].comet_hash == block.pin.comet),
                "decided input differs from landing at {height}"
            );
        }
        Ok(Self { bridge: bridge.clone(), fork, lists: [first, other, last], origin, decided })
    }

    fn tag(&self, hash: B256) -> Result<u64> {
        let i = self.lists.iter().position(|list| list.hash() == hash).context("unknown list")?;
        Ok(i as u64 + 1)
    }

    fn offset(&self, record: &GenerationRecord) -> u64 {
        record.l1_number.saturating_sub(self.fork.parent.pin.height)
    }

    // Check slot 259 and the entire bounded record history, including
    // unwritten entries after a branch change or a rejected transaction.
    async fn records(
        &self,
        l1: &RpcL1Source,
        branch: &[Block],
        head: &Block,
    ) -> Result<GenerationRecord> {
        let at = head.pin.height;
        let witness = AnchorWitness {
            l1_header: header_at(l1, at).await?,
            inbox: l1.account_witness(self.fork.inbox, &inbox::anchor_slots(), at).await?,
        };
        let anchor = verify_anchor_witness(&witness, self.fork.inbox)?;
        ensure!(
            anchor.hash == head.pin.hash &&
                anchor.timestamp == head.time &&
                anchor.inbox.recovery_generation == head.generation &&
                head.generation <= 2 &&
                anchor.inbox.last_checkpoint_height == head.pin.tip &&
                anchor.inbox.last_checkpoint_hash == head.pin.el &&
                anchor.inbox.fallback_keys_hash == head.fallback,
            "wrong branch or anchor"
        );
        let mut slots = vec![inbox::slot(259)];
        for g in 0..=2 {
            slots.extend(inbox::generation_slots(g));
        }
        let proof = l1.account_witness(self.fork.inbox, &slots, at).await?;
        let storage = verify_account_witness(anchor.state_root, &proof, &slots)?;
        ensure!(storage.get(slots[0]) == Some(U256::from(head.nonce)), "wrong authorization nonce");
        let mut current = self.origin;
        for g in 0..=2 {
            let words = inbox::generation_slots(g).map(|s| storage.get(s).expect("verified"));
            if g > head.generation {
                ensure!(words == [U256::ZERO; 5], "unexpected future record");
                continue
            }
            if g > 0 {
                let index = branch
                    .iter()
                    .position(|x| x.generation == g && x.pin.height <= at)
                    .context("no writer")?;
                let wrote = &branch[index];
                // Recovery is always the first call of its block in these schedules.
                let before = if index == 0 { &self.fork.parent } else { &branch[index - 1] };
                ensure!(wrote.receipt == 1, "record without successful recovery");
                current = GenerationRecord {
                    start_height: wrote.pin.tip,
                    l1_number: wrote.pin.height,
                    l1_timestamp: wrote.time,
                    fallback_keys_hash: before.fallback,
                    max_anchor_age: MAX_ANCHOR_AGE,
                };
            }
            ensure!(
                inbox::decode_generation_record(words) == Some(current),
                "incorrect record {g}"
            );
        }
        Ok(current)
    }

    // Compare the real RPC transcript with the selected headers. When two
    // calls share R, the list visible at its end may already be different.
    fn lookup(
        &self,
        calls: &[Call],
        fixed: &GenerationRecord,
        fin: &Block,
        at: B256,
    ) -> Result<u64> {
        let keys = fixed.fallback_keys_hash;
        let mut views = calls.iter().filter(|(request, _)| request["method"] == "eth_call");
        let (call, returned) = views.next().context("missing fallback call")?;
        ensure!(views.next().is_none(), "duplicate fallback call");
        let current = fin.fallback == keys;
        let holder = if current { fin.pin.hash } else { at };
        check_view(call, self.fork.inbox, holder, getFallbackKeysCall {}.abi_encode())?;
        let bytes: Bytes = serde_json::from_value(returned["result"].clone())?;
        let actual = FallbackKeys::from_abi(&bytes)?.hash();
        let mut scans = calls.iter().filter(|(request, _)| request["method"] == "eth_getLogs");
        if actual == keys {
            ensure!(scans.next().is_none(), "unnecessary historical scan");
            return Ok(if current { 1 } else { 2 })
        }
        let (request, response) = scans.next().context("required historical scan")?;
        let topics = json!([FALLBACK_KEYS_UPDATED, keys]);
        let address = json!(self.fork.inbox);
        ensure!(
            !current &&
                scans.next().is_none() &&
                request["params"] ==
                    json!([{
                        "address": address, "topics":topics,"fromBlock":"0x0","toBlock":format!("{:#x}",fixed.l1_number)
                    }]),
            "wrong log range"
        );
        let logs = response["result"].as_array().context("missing logs")?;
        let [log] = logs.as_slice() else { bail!("expected one earlier change") };
        let first = &self.fork.b[0];
        let data: Bytes = serde_json::from_value(log["data"].clone())?;
        ensure!(
            log["address"] == address &&
                log["topics"] == topics &&
                log["blockHash"] == json!(first.pin.hash) &&
                log["blockNumber"] == format!("{:#x}", first.pin.height) &&
                log["removed"] == false &&
                FallbackKeys::from_abi(&data)?.hash() == keys &&
                first.fallback == keys &&
                actual == self.fork.b[1].fallback,
            "wrong key history"
        );
        Ok(3)
    }

    async fn observe(
        &self,
        l1: &RpcL1Source,
        lander: Arc<RpcLandingSource>,
        params: &ChainParams,
        input: Schedule,
        event: u64,
    ) -> Result<Vec<u64>> {
        let branch = if event == 1 { &self.fork.a } else { &self.fork.b };
        let latest = &branch[2];
        let snapshot = lander.snapshot().await?;
        ensure!(
            snapshot.l1_block_hash == latest.pin.hash &&
                snapshot.l1_block_number == latest.pin.height &&
                snapshot.checkpoint_height == latest.pin.tip &&
                snapshot.checkpoint_hash == latest.pin.el &&
                snapshot.checkpoint_comet_hash == latest.pin.comet &&
                snapshot.generation == latest.generation,
            "wrong latest L1 snapshot"
        );
        let head = self.records(l1, branch, latest).await?;
        let height = l1.finalized_number().await?;
        let depth =
            height.checked_sub(self.fork.parent.pin.height).context("finality went backward")?;
        let fin = match depth {
            0 => &self.fork.parent,
            1..=3 => &self.fork.b[depth as usize - 1],
            _ => bail!("unexpected final height"),
        };
        let fixed = self.records(l1, branch, fin).await?;
        let writer = l1.canonical_hash(fixed.l1_number).await?;
        let before = self.bridge.lock().unwrap().calls.len();
        let doc = abci::build_genesis(l1, params).await?;
        let lookup =
            self.lookup(&self.bridge.lock().unwrap().calls[before..], &fixed, fin, writer)?;
        if lookup == 3 {
            // Repeat on the same finalized header with the one historical
            // event omitted, then restore it and require the identical doc.
            let missing = RpcL1Source::new(bridge_provider(&self.bridge, true));
            let result = abci::build_genesis(&missing, params).await;
            ensure!(
                matches!(result, Err(GenesisError::FallbackKeysUnavailable { hash, .. })
                    if hash == fixed.fallback_keys_hash),
                "missing event did not report the recorded list as unavailable"
            );
            ensure!(abci::build_genesis(l1, params).await? == doc, "genesis changed on retry");
        }
        let keys = self.tag(fixed.fallback_keys_hash)?;
        let list = &self.lists[keys as usize - 1];
        let hash = self.decided.headers[fixed.start_height as usize].hash_slow();
        ensure!(
            doc.chain_id == abci::rules::chain_id_for(params, fin.generation)? &&
                doc.validators ==
                    list.keys()
                        .iter()
                        .copied()
                        .map(GenesisValidator::new)
                        .collect::<Vec<_>>() &&
                doc.initial_height == (fixed.start_height + 1).to_string() &&
                doc.app_hash == hex::encode_upper(hash) &&
                doc.consensus_params == GenesisConsensusParams::etna(),
            "genesis disagrees with the finalized generation"
        );
        let [p, a, b] = input;
        println!("ETNA-TIME {}", json!([p, a, b, event, fixed.l1_timestamp, doc.genesis_time]));
        let runner =
            run_status(lander, CometStatus { chain_id: doc.chain_id, height: fixed.start_height })
                .await?;
        Ok(vec![
            p,
            a,
            b,
            event,
            snapshot.checkpoint_height,
            snapshot.generation,
            latest.nonce,
            self.offset(&head),
            self.tag(head.fallback_keys_hash)?,
            depth,
            fin.pin.tip,
            fin.generation,
            fin.nonce,
            self.tag(fin.fallback)?,
            fixed.start_height,
            self.offset(&fixed),
            keys,
            fin.receipt,
            runner,
            lookup,
        ])
    }
}

// A fresh runner on a quiet Comet source using the finalized genesis.
// Bound a successful run at the next status request. On a mismatch wait
// for the actual run loop to return, not just a step or error label.
struct Quiet {
    status: CometStatus,
    polls: AtomicU64,
    again: tokio::sync::Notify,
}

#[async_trait]
impl CometSource for Quiet {
    async fn status(&self) -> lander::Result<CometStatus> {
        if self.polls.fetch_add(1, SeqCst) == 0 {
            return Ok(self.status.clone())
        }
        self.again.notify_one();
        std::future::pending().await
    }

    async fn block(&self, _: u64) -> lander::Result<DecidedBlock> {
        panic!("no decisions beyond the start")
    }
}

fn config() -> RunnerConfig {
    RunnerConfig {
        min_blocks: 1,
        max_wait: Duration::ZERO,
        poll_interval: Duration::from_millis(1),
        proof_timeout: WAIT,
    }
}

fn wrong_domain(error: &LanderError, chain_id: &str) -> bool {
    matches!(error, LanderError::Safety(reason) if reason.contains(chain_id)) &&
        !error.is_retryable()
}

async fn run_status(source: Arc<RpcLandingSource>, status: CometStatus) -> Result<u64> {
    let observer = Arc::new(Proofs::default());
    let start = || {
        let quiet = Arc::new(Quiet {
            status: status.clone(),
            polls: AtomicU64::new(0),
            again: Default::default(),
        });
        let runner = Runner::new(
            BatchBuilder::new(quiet.clone(), source.clone(), 4),
            source.clone(),
            observer.clone(),
            observer.clone(),
            config(),
        );
        (runner, quiet)
    };
    // A second poll alone could also mean that the first one retried
    // a temporary error. Inspect a completed step on a fresh runner.
    let limit = Duration::from_secs(5);
    let (mut once, _) = start();
    let step = match tokio::time::timeout(limit, once.step()).await? {
        Ok(StepOutcome::Waiting) => 1,
        Err(error) if wrong_domain(&error, &status.chain_id) => 2,
        other => bail!("unexpected quiet step: {other:?}"),
    };
    let (mut runner, quiet) = start();
    let result = tokio::select! {
        stopped = runner.run() => {
            let error = stopped.expect_err("runner returned without error");
            ensure!(wrong_domain(&error, &status.chain_id) && quiet.polls.load(SeqCst) == 1,
                    "unexpected exit: {error}");
            2
        }
        _ = quiet.again.notified() => 1,
        _ = tokio::time::sleep(limit) => bail!("runner stalled"),
    };
    ensure!(result == step, "poll loop disagrees with single step");
    ensure!(observer.0.lock().unwrap().is_empty(), "unexpected proof");
    Ok(result)
}

async fn replay(cases: Vec<Schedule>) -> Result<()> {
    println!("\nETNA-WORKSPACE {}", env!("CARGO_MANIFEST_DIR"));
    let bridge = Arc::new(Mutex::new(Geth::start_test("TestRecoveryRPC")?));
    for case in cases {
        let rpc = provider(&bridge);
        let l1 = RpcL1Source::new(rpc.clone());
        let history = History::open(&bridge, &l1, case).await?;
        let params = chain_params(history.fork.inbox)?;
        let source = Arc::new(RpcLandingSource::new(rpc, params.clone()));
        let mut rows = Vec::new();
        let mut work = [0; 5];
        for (i, action) in
            ["", "", "finalizeFirst", "finalizeSecond", "finalize"].iter().enumerate()
        {
            if i == 1 {
                let checks = recovery_work::cross(&history, bridge.clone(), source.clone())
                    .await
                    .with_context(|| format!("active worker {case:?}"))?;
                work[..2].copy_from_slice(&checks);
            }
            {
                let mut link = bridge.lock().unwrap();
                if !action.is_empty() {
                    ensure!(link.exchange(&json!(action))? == true, "failed to {action}");
                }
                link.calls.clear();
            }
            rows.push(
                history
                    .observe(&l1, source.clone(), &params, case, i as u64 + 1)
                    .await
                    .with_context(|| format!("recovery {case:?} at event {}", i + 1))?,
            );
        }
        for (row, status) in rows.iter_mut().zip(work) {
            row.push(status);
        }
        println!("ETNA {}", serde_json::to_string(&rows)?);
    }
    bridge.lock().unwrap().finish()?;
    Ok(())
}

#[tokio::test]
#[ignore = "requires the private geth fixture and captured prefix"]
async fn native() -> Result<()> {
    let mut cases = Vec::new();
    for p in [0, 2] {
        for old in [0, 2, 9] {
            for new in 0..14 {
                if (p / 2 + old + new) % 2 == 1 {
                    cases.push([p, old, new]);
                }
            }
        }
    }
    replay(cases).await
}

#[tokio::test]
#[ignore = "requires ETNA_RECOVERY_REORG and a private geth fixture"]
async fn driven() -> Result<()> {
    replay(serde_json::from_str(&std::env::var("ETNA_RECOVERY_REORG")?)?).await
}
