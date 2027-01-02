//! Move the latest head between actual RpcLandingSource reads on a local geth.
use super::*;
use abci::{ChainParams, ChainParamsExt};
use alloy::sol_types::SolCall;
use lander::{LandingSnapshot, comet::DecidedBlock, l1::LandingSource};
use serde_json::{Value, json};

#[path = "fork_rpc.rs"]
mod fork_rpc;
use fork_rpc::*;

#[path = "final_reorg.rs"]
mod final_reorg;

#[path = "recovery_reorg.rs"]
mod recovery_reorg;

impl Geth {
    fn load(&mut self, [p, route, a, land, b, late, split]: Case) -> Result<Fork> {
        ensure!(split <= 7 && (late == 0 || a < b), "invalid snapshot inputs");
        let info = self.open([p, route, a, land, b, late])?;
        self.switch = Some(split as usize);
        self.select()?;
        Ok(info)
    }
}

fn parameters(fork: &Fork) -> Result<ChainParams> {
    chain_params(fork.inbox)
}

fn chain_params(inbox: Address) -> Result<ChainParams> {
    Ok(ChainParams {
        inbox,
        l1_chain_id: U256::from(31337),
        unsettled_limit: 120,
        fee_recipient: Address::repeat_byte(0x77),
        switch: None,
        ..ChainParams::builtin(167001)?
    })
}

type Case = [u64; 7];
type Sample = [u64; 14];
type Call = (Value, Value);
const ABSENT: u64 = 5;

// Bind even a failed read to the requested ABI input and EIP-1898 selector.
fn check_view(request: &Value, inbox: Address, hash: B256, data: Vec<u8>) -> Result<()> {
    let (tx, at): (alloy_rpc_types::TransactionRequest, alloy_eips::BlockId) =
        serde_json::from_value(request["params"].clone())?;
    ensure!(
        request["method"] == "eth_call" &&
            tx.to == Some(inbox.into()) &&
            at == alloy_eips::BlockId::hash_canonical(hash) &&
            tx.input.unique_input()?.is_some_and(|input| input.as_ref() == data.as_slice()),
        "unbound Inbox view"
    );
    Ok(())
}

#[test]
fn checks_view() -> Result<()> {
    let inbox = Address::repeat_byte(1);
    let hash = B256::repeat_byte(2);
    let data = IEtnaInbox::lastCheckpointCall {}.abi_encode();
    let mut req = json!({"method":"eth_call","params":[{"to":inbox,"data":Bytes::from(data.clone())},
                                                   {"blockHash":hash,"requireCanonical":true}]});
    check_view(&req, inbox, hash, data.clone())?;
    assert!(check_view(&req, inbox, B256::ZERO, data.clone()).is_err());
    assert!(check_view(&req, inbox, hash, IEtnaInbox::configHashCall {}.abi_encode()).is_err());
    req["params"][1]["requireCanonical"] = json!(false);
    assert!(check_view(&req, inbox, hash, data).is_err());
    Ok(())
}

fn inspect(
    fork: &Fork,
    params: &ChainParams,
    calls: &[Call],
    result: lander::Result<LandingSnapshot>,
) -> Result<[u64; 6]> {
    ensure!((2..=7).contains(&calls.len()), "unexpected snapshot length");
    let height: U256 = serde_json::from_value(calls[0].1["result"].clone())?;
    ensure!(
        calls[0].0["method"] == "eth_blockNumber" &&
            calls[1].0["method"] == "eth_getBlockByNumber" &&
            calls[1].0["params"] == json!([height, false]),
        "wrong numbered read"
    );
    let number = height.to::<u64>().checked_sub(fork.parent.height).context("below parent")?;
    let count = calls.len() as u64;
    let retry = matches!(&result, Err(e @ LanderError::Temporary(_)) if e.is_retryable());
    let header = calls[1].1.get("result").context("header lookup failed")?;
    if header.is_null() {
        ensure!(count == 2 && retry, "missing number was not retried");
        return Ok([count, number, 0, ABSENT, 2, ABSENT])
    }
    let hash: B256 = serde_json::from_value(header["hash"].clone())?;
    let (id, pin) = if hash == fork.a.hash {
        (1, &fork.a)
    } else if hash == fork.b.hash {
        (2, &fork.b)
    } else {
        (3, fork.b_at_a.as_ref().context("unexpected lower pin")?)
    };
    ensure!(hash == pin.hash && height == U256::from(pin.height), "wrong header identity");
    let data = [
        IEtnaInbox::configHashCall {}.abi_encode(),
        IEtnaInbox::lastCheckpointCall {}.abi_encode(),
        IEtnaInbox::landingsCall { _height: U256::from(pin.tip) }.abi_encode(),
        IEtnaInbox::recoveryGenerationCall {}.abi_encode(),
        IEtnaInbox::maxBatchBlocksCall {}.abi_encode(),
    ];
    let mut seen = ABSENT;
    for (i, ((req, reply), input)) in calls[2..].iter().zip(data).enumerate() {
        check_view(req, fork.inbox, hash, input)?;
        if let Some(err) = reply.get("error") {
            ensure!(
                i + 3 == calls.len() &&
                    retry &&
                    err["code"] == -32000 &&
                    err["message"] == "hash is not currently canonical",
                "unexpected view error"
            );
            return Ok([count, number, id, seen, 3, ABSENT])
        }
        let bytes: Bytes = serde_json::from_value(reply["result"].clone())?;
        if i == 1 {
            let c = IEtnaInbox::lastCheckpointCall::abi_decode_returns(&bytes)?;
            ensure!(c.height.to::<u64>() == pin.tip && c.blockHash == pin.el, "wrong checkpoint");
            seen = pin.tip;
        }
        if i == 2 {
            let r = IEtnaInbox::landingsCall::abi_decode_returns(&bytes)?;
            ensure!(r.elHash == pin.el && r.cometHash == pin.comet, "wrong landing");
        }
    }
    let s = result?;
    ensure!(
        count == 7 &&
            seen == pin.tip &&
            s.l1_block_hash == hash &&
            s.l1_block_number == pin.height &&
            s.checkpoint_height == pin.tip &&
            s.checkpoint_hash == pin.el &&
            s.checkpoint_comet_hash == pin.comet &&
            s.generation == 0 &&
            s.max_batch_blocks == 1000 &&
            s.config_hash == params.config_hash() &&
            s.inbox == fork.inbox &&
            s.l1_chain_id == params.l1_chain_id &&
            s.l2_chain_id == params.l2_chain_id,
        "returned snapshot disagrees with direct branch state"
    );
    Ok([count, number, id, seen, 1, s.checkpoint_height])
}

// Repeat the delayed landing with a live Runner. No transaction is due
// because B has reached 4 before the proof can be returned.
#[derive(Default)]
struct Proofs(Mutex<Vec<PreparedBatch>>);
#[async_trait]
impl ProofProvider for Proofs {
    async fn prove(&self, batch: &PreparedBatch) -> Result<Bytes, ProofError> {
        self.0.lock().unwrap().push(batch.clone());
        Ok(Bytes::from_static(b"fixture"))
    }
}

#[async_trait]
impl LandingSender for Proofs {
    fn sender(&self) -> Address {
        Address::repeat_byte(2)
    }

    async fn land(&self, _: &PreparedBatch, _: &Bytes) -> lander::Result<LandingReceipt> {
        panic!("unexpected send after B reached the tip")
    }
}

fn read_decided(prefix: u64) -> Result<FixtureChain> {
    let path = format!("pool-fixtures/{prefix}-2/decided.json");
    let (chain_id, start, blocks): (String, Bytes, Vec<(B256, Bytes)>) =
        serde_json::from_slice(&std::fs::read(path)?)?;
    let mut chain =
        FixtureChain { chain_id, headers: vec![alloy_rlp::decode_exact(start)?], blocks: vec![] };
    for (comet_hash, data) in blocks {
        let execution: abci::ExecutionBlock = alloy_rlp::decode_exact(data)?;
        chain.headers.push(execution.header.clone());
        chain.blocks.push(DecidedBlock { comet_hash, execution });
    }
    ensure!(chain.blocks.len() == 4 && chain.head() == 4, "incomplete decided input");
    Ok(chain)
}

fn decided(fork: &Fork) -> Result<FixtureChain> {
    let chain = read_decided(fork.parent.tip)?;
    ensure!(
        chain.headers[4].hash_slow() == fork.b.el &&
            chain.blocks[3].comet_hash == fork.b.comet &&
            chain.headers[fork.parent.tip as usize].hash_slow() == fork.parent.el,
        "decided input differs from the captured landings"
    );
    Ok(chain)
}

async fn exercise_runner(
    bridge: &Arc<Mutex<Geth>>,
    case: Case,
    fork: &Fork,
    source: Arc<RpcLandingSource>,
    [initial, latest]: &[Vec<Call>; 2],
) -> Result<()> {
    ensure!(bridge.lock().unwrap().load(case)? == *fork, "different Runner input");
    let proofs = Arc::new(Proofs::default());
    let mut runner = Runner::new(
        BatchBuilder::new(Arc::new(decided(fork)?), source.clone(), 4),
        source,
        proofs.clone(),
        proofs.clone(),
        RunnerConfig {
            min_blocks: 1,
            max_wait: Duration::ZERO,
            poll_interval: Duration::from_secs(1),
            proof_timeout: WAIT,
        },
    );
    let split = case[6];
    let first = runner.step().await?;
    {
        let mut link = bridge.lock().unwrap();
        ensure!(link.switch.is_none(), "Runner did not cross the fork");
        let calls = std::mem::take(&mut link.calls);
        ensure!(
            if split == 0 {
                &calls == latest
            } else {
                calls.starts_with(initial) &&
                    calls.ends_with(latest) &&
                    calls.len() > initial.len() + latest.len()
            },
            "Runner missed the initial read or the recheck on B"
        );
    }
    ensure!(runner.step().await? == StepOutcome::Waiting, "no idle poll on B");
    ensure!(&bridge.lock().unwrap().calls == latest, "idle poll skipped the canonical read");
    let jobs = proofs.0.lock().unwrap();
    if split == 0 {
        ensure!(first == StepOutcome::Waiting && jobs.is_empty(), "reproved a covered range");
    } else {
        let [job] = jobs.as_slice() else { bail!("expected one proof request") };
        ensure!(
            first == StepOutcome::Rebuild &&
                job.snapshot.l1_block_hash ==
                    fork.b_at_a.as_ref().context("no lower B block")?.hash &&
                job.snapshot.checkpoint_height == fork.parent.tip &&
                job.last_height() == 4 &&
                job.input.parentHeight == U256::from(fork.parent.tip) &&
                job.input.l1ReferenceBlockNumber == U256::from(fork.parent.height) &&
                job.reference_hash == fork.parent.hash,
            "wrong historical publication"
        );
    }
    println!("ETNA-SCAN {} {split} {} {first:?}", fork.parent.tip, jobs.len());
    Ok(())
}

#[tokio::test]
#[ignore = "captured inputs and the pinned geth test binary"]
async fn native() -> Result<()> {
    let mut cases = Vec::new();
    for prefix in [0, 2] {
        for (a, b) in [(1, 1), (3, 1), (1, 3), (3, 3)] {
            for (land, late) in [(0, 0), (1, 0), (1, 1)] {
                if late == 1 && a >= b {
                    continue
                }
                for split in 0..=7 {
                    if (prefix / 2 + a / 2 + b / 2 + land + late + split) % 2 == 1 {
                        cases.push([prefix, 2, a, land, b, late, split]);
                    }
                }
            }
        }
    }
    replay(cases).await
}

#[tokio::test]
#[ignore = "requires ETNA_SNAPSHOT_REORG_INPUTS and the pinned geth test binary"]
async fn driven() -> Result<()> {
    replay(serde_json::from_str(&std::env::var("ETNA_SNAPSHOT_REORG_INPUTS")?)?).await
}

async fn replay(cases: Vec<Case>) -> Result<()> {
    println!("\nETNA-WORKSPACE {}", env!("CARGO_MANIFEST_DIR"));
    let bridge = Arc::new(Mutex::new(Geth::start()?));
    for case in cases {
        let fork = bridge.lock().unwrap().load(case)?;
        let params = parameters(&fork)?;
        let source = Arc::new(RpcLandingSource::new(provider(&bridge), params.clone()));
        let mut rows: Vec<Sample> = Vec::new();
        let mut reads = [Vec::new(), Vec::new()];
        for (i, calls) in reads.iter_mut().enumerate() {
            let attempt = 1 + i as u64;
            let result = source.snapshot().await;
            let mut link = bridge.lock().unwrap();
            ensure!(link.switch.is_none(), "missed branch selection");
            let sample = inspect(&fork, &params, &link.calls, result)
                .with_context(|| format!("snapshot {case:?} attempt {attempt}"))?;
            let mut row = [0; 14];
            row[..7].copy_from_slice(&case);
            row[7] = attempt;
            row[8..].copy_from_slice(&sample);
            rows.push(row);
            *calls = std::mem::take(&mut link.calls);
        }
        if case[5] == 1 && case[6] <= 1 {
            exercise_runner(&bridge, case, &fork, source, &reads).await?;
        }
        println!("ETNA {}", serde_json::to_string(&rows)?);
    }
    bridge.lock().unwrap().finish()?;
    Ok(())
}
