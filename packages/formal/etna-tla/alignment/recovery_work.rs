//! A generation-zero worker with a decided suffix, separate from the quiet status probes.
use super::*;

// Switch exactly while the proof is out, or after a terminal mismatch
// prevented any request on A. Stop at the sender boundary with no broadcast.
struct Gate {
    switch: Mutex<Option<Arc<Mutex<Geth>>>>,
    job: Mutex<Option<PreparedBatch>>,
    sends: AtomicU64,
}

impl Gate {
    fn select(&self) -> Result<()> {
        let bridge = self.switch.lock().unwrap().take().context("second selection")?;
        ensure!(bridge.lock().unwrap().exchange(&json!("select"))? == true, "selection failed");
        Ok(())
    }
}

#[async_trait]
impl ProofProvider for Gate {
    async fn prove(&self, batch: &PreparedBatch) -> Result<Bytes, ProofError> {
        assert!(self.job.lock().unwrap().replace(batch.clone()).is_none());
        if self.switch.lock().unwrap().is_some() {
            self.select().expect("switch before releasing the proof");
        }
        Ok(Bytes::copy_from_slice(batch.statement_hash.as_slice()))
    }
}

const STOP: &str = "observed sender boundary";
#[async_trait]
impl LandingSender for Gate {
    fn sender(&self) -> Address {
        Address::repeat_byte(2)
    }

    async fn land(&self, batch: &PreparedBatch, proof: &Bytes) -> lander::Result<LandingReceipt> {
        assert_eq!(self.sends.fetch_add(1, SeqCst), 0);
        assert!(
            self.job.lock().unwrap().as_ref() == Some(batch),
            "sender input differs from the prepared proof request"
        );
        assert_eq!(proof.as_ref(), batch.statement_hash.as_slice());
        Err(LanderError::Temporary(STOP.into()))
    }
}

pub(super) async fn cross(
    history: &History,
    bridge: Arc<Mutex<Geth>>,
    source: Arc<RpcLandingSource>,
) -> Result<[u64; 2]> {
    let gate = Arc::new(Gate {
        switch: Mutex::new(Some(bridge)),
        job: Mutex::new(None),
        sends: AtomicU64::new(0),
    });
    let chain = Arc::new(history.decided.clone());
    let start = || {
        Runner::new(
            BatchBuilder::new(chain.clone(), source.clone(), 4),
            source.clone(),
            gate.clone(),
            gate.clone(),
            config(),
        )
    };
    let mut runner = start();
    let first = runner.step().await;
    let restarted = matches!(&first, Err(error) if wrong_domain(error, &chain.chain_id));
    let rebuilt = matches!(&first, Ok(StepOutcome::Rebuild));
    let next = if restarted {
        ensure!(gate.job.lock().unwrap().is_none(), "job before wrong-domain exit");
        gate.select()?;
        drop(runner);
        start().step().await
    } else if rebuilt {
        runner.step().await
    } else {
        first
    };
    ensure!(gate.switch.lock().unwrap().is_none(), "worker missed branch selection");
    let result = match next {
        Err(LanderError::Temporary(reason)) if reason == STOP && !rebuilt => {
            if restarted {
                7
            } else {
                3
            }
        }
        Err(error) if wrong_domain(&error, &chain.chain_id) && (restarted || rebuilt) => {
            if restarted {
                2
            } else {
                4
            }
        }
        Ok(StepOutcome::Waiting) if restarted || rebuilt => {
            if restarted {
                6
            } else {
                5
            }
        }
        other => bail!("unexpected work after branch switch: {other:?}"),
    };
    let sent = matches!(result, 3 | 7);
    ensure!(gate.sends.load(SeqCst) == u64::from(sent), "sender count mismatch");
    let job = gate.job.lock().unwrap();
    ensure!(job.is_some() == (!restarted || sent), "wrong proof count");
    if let Some(batch) = job.as_ref() {
        let parent = &history.fork.parent.pin;
        let branch = if restarted { &history.fork.b } else { &history.fork.a };
        ensure!(
            batch.snapshot.l1_block_hash == branch[2].pin.hash &&
                batch.snapshot.generation == 0 &&
                batch.snapshot.checkpoint_height == parent.tip &&
                batch.input.parentHeight == U256::from(parent.tip) &&
                batch.last_height() == 4 &&
                batch.input.l1ReferenceBlockNumber == U256::from(parent.height) &&
                batch.reference_hash == parent.hash,
            "proof request on wrong branch or checkpoint"
        );
    }
    Ok([if restarted { 2 } else { 1 }, result])
}
