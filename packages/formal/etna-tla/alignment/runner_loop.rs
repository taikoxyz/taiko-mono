//! Observe a single Runner::run across retries, competing landings and recovery.
use super::*;
use crate::comet::{CometSource, CometStatus, DecidedBlock};
use tokio::{sync::Notify, time::sleep};

type Row = [u64; 13];

#[derive(Default)]
struct Seen {
    rows: Vec<Row>,
    reads: usize,
    job: Option<Job>,
    failures: u64,
}

impl Seen {
    fn finish_reads(&mut self, total: usize) {
        if let Some(row) = self.rows.last_mut() {
            row[7] = (total - self.reads) as u64;
        }
        self.reads = total;
    }
}

struct Tap {
    backend: Arc<Backend>,
    mode: u64,
    rival: u64,
    start: Instant,
    seen: Mutex<Seen>,
    idle: Notify,
}

// BatchBuilder::tip calls Comet status once per step. Later L1 rechecks
// in the same step do not call status. Count polls even at the same time.
#[async_trait]
impl CometSource for Tap {
    async fn status(&self) -> Result<CometStatus> {
        let status = self.backend.chain.status().await?;
        let mut seen = self.seen.lock().unwrap();
        let state = self.backend.chain.state();
        seen.finish_reads(state.block_reads.len());
        let event = seen.rows.len() as u64 + 1;
        let now = self.start.elapsed().as_secs();
        let c = state.snapshot.checkpoint_height;
        seen.rows.push([self.mode, self.rival, event, now, c, 0, 0, 0, 0, 0, c, 0, 0]);
        if c == status.height {
            self.idle.notify_one();
        }
        Ok(status)
    }

    async fn block(&self, height: u64) -> Result<DecidedBlock> {
        self.backend.chain.block(height).await
    }
}

// The provider never finishes this request. Record when the real timeout
// drops it independently of the delay before the next poll.
struct Pending<'a>(&'a Tap, Instant);

impl Drop for Pending<'_> {
    fn drop(&mut self) {
        self.0.seen.lock().unwrap().rows.last_mut().unwrap()[11] = self.1.elapsed().as_secs();
    }
}

impl Tap {
    // Fail the first three calls at the selected boundary of the second batch.
    fn observe(&self, batch: &PreparedBatch, sending: Option<&Bytes>) -> bool {
        let p = batch.input.parentHeight.to::<u64>();
        let h = batch.last_height();
        let mut seen = self.seen.lock().unwrap();
        let row = seen.rows.last_mut().unwrap();
        row[5] = p;
        row[6] = h;
        row[if sending.is_some() { 9 } else { 8 }] += 1;

        if seen.job.as_ref().is_some_and(|job| p >= job.batch.last_height()) {
            seen.job = None;
        }
        let job = seen.job.get_or_insert_with(|| Job { batch: batch.clone(), proof: None });
        assert!(&job.batch == batch, "prepared batch changed across calls");
        assert_eq!(job.proof.as_ref(), sending);

        let selected = sending.is_some() == matches!(self.mode, 2 | 3);
        if selected && (p, h) == (6, 12) && seen.failures < 3 {
            seen.failures += 1;
            return true;
        }
        false
    }
}

#[async_trait]
impl ProofProvider for Tap {
    async fn prove(&self, batch: &PreparedBatch) -> std::result::Result<Bytes, ProofError> {
        if self.observe(batch, None) {
            if self.mode == 1 {
                let _pending = Pending(self, Instant::now());
                return std::future::pending().await;
            }
            return Err(ProofError::Temporary("provider unavailable".into()));
        }
        let mut seen = self.seen.lock().unwrap();
        let proof = Bytes::from(vec![seen.rows.len() as u8, batch.last_height() as u8]);
        seen.job.as_mut().unwrap().proof = Some(proof.clone());
        Ok(proof)
    }
}

#[async_trait]
impl LandingSender for Tap {
    fn sender(&self) -> Address {
        self.backend.sender()
    }

    async fn land(&self, batch: &PreparedBatch, proof: &Bytes) -> Result<LandingReceipt> {
        let failed = self.observe(batch, Some(proof));
        if failed && self.mode == 3 {
            // The stock helper maps the pending estimate error before any receipt exists.
            return Err(estimate_revert(AlreadySettled::SELECTOR));
        }
        self.backend.control.lock().unwrap().landing =
            if failed { Landing::Revert } else { Landing::Success };
        // The stock mock uses a fixed L1 block number for every receipt.
        let next = self.backend.chain.inbox().l1_block_number + 1;
        let mut receipt = self.backend.land(batch, proof).await?;
        receipt.block_number = next;
        self.backend.chain.state().at_l1(next);
        let mut seen = self.seen.lock().unwrap();
        let row = seen.rows.last_mut().unwrap();
        row[10] = self.backend.chain.inbox().checkpoint_height;
        row[12] += 1; // A mined revert also returned a receipt.
        Ok(receipt)
    }
}

async fn run([mode, rival]: [u64; 2]) -> Vec<Row> {
    assert!(matches!((mode, rival), (0..=2, 0 | 9 | 12) | (3, 0 | 12)));
    let mut f = Fixture::new(18);
    f.max_blocks = 6;
    f.config.min_blocks = 1;
    f.config.poll_interval = Duration::from_secs(10);
    f.config.proof_timeout = Duration::from_secs(5);
    let tap = Arc::new(Tap {
        backend: f.backend.clone(),
        mode,
        rival,
        start: Instant::now(),
        seen: Mutex::default(),
        idle: Notify::new(),
    });
    let batches = BatchBuilder::new(tap.clone(), f.chain.clone(), f.max_blocks);
    let mut runner = Runner::new(batches, f.chain.clone(), tap.clone(), tap.clone(), f.config);
    tokio::select! {
        result = runner.run() => panic!("runner stopped: {result:?}"),
        _ = async {
            if rival != 0 {
                sleep(Duration::from_secs(60)).await;
                let mut state = f.chain.state();
                let next = state.snapshot.l1_block_number + 1;
                state.land(rival);
                state.at_l1(next);
            }
            tap.idle.notified().await;
        } => (),
        _ = sleep(Duration::from_secs(180)) => panic!("runner did not reach idle"),
    }
    let mut seen = tap.seen.lock().unwrap();
    seen.finish_reads(f.chain.state().block_reads.len());
    std::mem::take(&mut seen.rows)
}

#[tokio::test(start_paused = true)]
#[ignore = "paired with RunnerLoopTrace"]
async fn replay() {
    println!("ETNA-WORKSPACE {}", env!("CARGO_MANIFEST_DIR"));
    let cases: Vec<[u64; 2]> = match std::env::var("ETNA_LANDER_CASES") {
        Ok(json) => serde_json::from_str(&json).unwrap(),
        Err(std::env::VarError::NotPresent) => {
            vec![[0, 9], [0, 12], [1, 0], [1, 12], [2, 0], [2, 9], [3, 12]]
        }
        Err(error) => panic!("{error}"),
    };
    for case in cases {
        println!("ETNA {}", serde_json::to_string(&run(case).await).unwrap());
    }
}
