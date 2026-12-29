//! Observe batch collection across checkpoint changes and Comet outages.
use super::*;
use crate::comet::{CometSource, CometStatus, DecidedBlock};
use tokio::{sync::Notify, time::sleep_until};

type Row = [u64; 15];

#[derive(Default)]
struct Seen {
    rows: Vec<Row>,
    landed: bool,
}

struct Tap {
    backend: Arc<Backend>,
    mode: u64,
    period: u64,
    original: B256,
    start: Instant,
    seen: Mutex<Seen>,
    done: Notify,
}

#[async_trait]
impl CometSource for Tap {
    async fn status(&self) -> Result<CometStatus> {
        // Runner has already read the checkpoint. Capture it before any
        // later rival or recovery event can affect this poll's observations.
        let snapshot = self.backend.chain.inbox();
        let now = self.start.elapsed().as_secs();
        let status = self.backend.chain.status().await;
        let mut seen = self.seen.lock().unwrap();
        let event = seen.rows.len() as u64 + 1;
        seen.rows.push([
            self.mode,
            self.period,
            event,
            now,
            snapshot.l1_block_number,
            snapshot.generation,
            snapshot.checkpoint_height,
            u64::from(snapshot.checkpoint_hash != self.original),
            u64::from(status.is_ok()),
            status.as_ref().map_or(0, |s| s.height),
            0,
            0,
            0,
            0,
            snapshot.checkpoint_height,
        ]);
        if seen.landed && status.is_ok() {
            self.done.notify_one();
        }
        status
    }

    async fn block(&self, height: u64) -> Result<DecidedBlock> {
        self.seen.lock().unwrap().rows.last_mut().unwrap()[10] += 1;
        self.backend.chain.block(height).await
    }
}

#[async_trait]
impl ProofProvider for Tap {
    async fn prove(&self, batch: &PreparedBatch) -> std::result::Result<Bytes, ProofError> {
        self.seen.lock().unwrap().rows.last_mut().unwrap()[11] += 1;
        let proof = self.backend.prove(batch).await?;
        self.seen.lock().unwrap().rows.last_mut().unwrap()[12] += batch.block_count() as u64;
        Ok(proof)
    }
}

#[async_trait]
impl LandingSender for Tap {
    fn sender(&self) -> Address {
        self.backend.sender()
    }

    async fn land(&self, batch: &PreparedBatch, proof: &Bytes) -> Result<LandingReceipt> {
        self.seen.lock().unwrap().rows.last_mut().unwrap()[13] += 1;
        let receipt = self.backend.land(batch, proof).await?;
        if receipt.success {
            let checkpoint = self.backend.chain.inbox().checkpoint_height;
            let mut seen = self.seen.lock().unwrap();
            seen.rows.last_mut().unwrap()[14] = checkpoint;
            seen.landed = true;
        }
        Ok(receipt)
    }
}

impl Tap {
    // These external events run between polls, independently of Runner's timers.
    async fn schedule(&self) {
        let chain = &self.backend.chain;
        sleep_until(self.start + Duration::from_secs(5)).await;
        {
            let mut state = chain.state();
            state.at_l1(21);
            state.comet_down = matches!(self.mode, 2 | 3 | 5..=8);
            match self.mode {
                0 => state.tip = 4,
                1 => state.tip = 5,
                3 => state.land(2),
                4 => state.tip = 1,
                5 => {
                    let recovered = Chain::recovered(1, 3, 1);
                    let next = recovered.state();
                    state.snapshot.generation = next.snapshot.generation;
                    state.chain_id = next.chain_id.clone();
                }
                6 => state.snapshot.checkpoint_hash = B256::repeat_byte(99),
                _ => {}
            }
        }
        if self.mode >= 2 {
            sleep_until(self.start + Duration::from_secs(self.period + 1)).await;
            let mut state = chain.state();
            state.at_l1(22);
            state.comet_down = self.mode == 7;
            match self.mode {
                4 => state.tip = 3,
                6 => state.snapshot.checkpoint_hash = self.original,
                _ => {}
            }
        }
        if self.mode >= 7 {
            sleep_until(self.start + Duration::from_secs(2 * self.period + 1)).await;
            if self.mode == 8 {
                // A successful wait or settlement separates the two errors.
                chain.state().comet_down = true;
                sleep_until(self.start + Duration::from_secs(3 * self.period + 1)).await;
            }
            chain.state().comet_down = false;
        }
        self.done.notified().await;
    }
}

async fn run([mode, period]: [u64; 2]) -> Vec<Row> {
    assert!(mode <= 8 && matches!(period, 10 | 20));
    let mut f = Fixture::waiting_for(4, 3);
    f.chain.state().land(1);
    f.config.max_wait = Duration::from_secs(25);
    f.config.poll_interval = Duration::from_secs(period);
    let tap = Arc::new(Tap {
        backend: f.backend.clone(),
        mode,
        period,
        original: f.chain.inbox().checkpoint_hash,
        start: Instant::now(),
        seen: Mutex::default(),
        done: Notify::new(),
    });
    let batches = BatchBuilder::new(tap.clone(), f.chain.clone(), f.max_blocks);
    let mut runner = Runner::new(batches, f.chain.clone(), tap.clone(), tap.clone(), f.config);
    tokio::select! {
        result = runner.run() => panic!("runner stopped: {result:?}"),
        _ = tap.schedule() => (),
        _ = sleep_until(tap.start + Duration::from_secs(180)) => panic!("collection timed out"),
    }
    std::mem::take(&mut tap.seen.lock().unwrap().rows)
}

#[tokio::test(start_paused = true)]
#[ignore = "paired with CollectionTrace"]
async fn replay() {
    println!("ETNA-WORKSPACE {}", env!("CARGO_MANIFEST_DIR"));
    let cases: Vec<[u64; 2]> = match std::env::var("ETNA_LANDER_CASES") {
        Ok(json) => serde_json::from_str(&json).unwrap(),
        Err(std::env::VarError::NotPresent) => {
            vec![[0, 20], [1, 10], [2, 20], [3, 10], [4, 20], [5, 10], [6, 20], [7, 10], [8, 20]]
        }
        Err(error) => panic!("{error}"),
    };
    for case in cases {
        println!("ETNA {}", serde_json::to_string(&run(case).await).unwrap());
    }
}
