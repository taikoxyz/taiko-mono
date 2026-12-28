//! Observe the same publication at the proof and landing boundaries of Runner::step.
use super::*;
use crate::test_utils::payload::{payload_in, published};

// Read back every transaction from the actual sidecar in publication order.
fn inspect(batch: &PreparedBatch, chain: &State) -> [u64; 7] {
    let input = &batch.input;
    let p = input.parentHeight.to::<u64>();
    let h = batch.last_height();
    assert_eq!(p, batch.snapshot.checkpoint_height);
    assert!(p < h && h <= chain.tip);
    let start = &chain.blocks[&p];
    let mut parent = start.execution.header.hash_slow();
    assert_eq!(batch.snapshot.checkpoint_hash, parent);
    assert_eq!(batch.snapshot.checkpoint_comet_hash, start.comet_hash);

    let sidecar = &batch.blobs.sidecar;
    let hashes: Vec<_> = sidecar.versioned_hashes().collect();
    assert_eq!(batch.blobs.versioned_hashes, hashes);
    assert_eq!(sidecar.blobs.len(), hashes.len());
    let payload = payload_in(&sidecar.blobs);
    assert_eq!(payload.len(), batch.blobs.payload_bytes);
    let decoded = published(&payload);
    assert_eq!(decoded.len() as u64, h - p);
    let mut txs = 0;
    let mut cuts = Vec::new();
    for (height, block) in (p + 1..=h).zip(&decoded) {
        let decided = &chain.blocks[&height];
        assert_eq!(block.header.number, height);
        assert_eq!(block.header.parent_hash, parent);
        assert_eq!(block.header, decided.execution.header);
        assert_eq!(block.transactions.len(), 2);
        assert!(block.transactions == decided.execution.transactions, "transactions at {height}");
        txs += block.transactions.len() as u64;
        parent = block.header.hash_slow();
        if height < h {
            cuts.push(cut_leaf(height, parent, decided.comet_hash));
        }
    }
    assert_eq!(batch.leaves, cuts);
    assert_eq!(input.lastBlockHash, parent);
    assert_eq!(input.lastCometHash, chain.blocks[&h].comet_hash);
    assert_eq!(input.lastStateRoot, chain.blocks[&h].execution.header.state_root);
    let reference = input.l1ReferenceBlockNumber.to::<u64>();
    assert_eq!(batch.reference_hash, chain::l1_hash(reference));
    [p, h, decoded.len() as u64, txs, hashes.len() as u64, cuts.len() as u64, reference]
}

#[derive(Default)]
struct Seen {
    job: Option<Job>,
    at_send: u64,
    job_l1: u64,
    fields: [u64; 7],
}

struct Tap {
    backend: Arc<Backend>,
    seen: Mutex<Seen>,
}

impl Tap {
    fn observe(&self, batch: &PreparedBatch, sending: Option<&Bytes>) {
        let chain = self.backend.chain.state();
        let mut seen = self.seen.lock().unwrap();
        seen.fields = inspect(batch, &chain);
        seen.job_l1 = batch.snapshot.l1_block_number;
        assert_eq!(batch.snapshot.l1_block_hash, chain::l1_hash(seen.job_l1));
        let job = seen.job.get_or_insert_with(|| {
            assert_eq!(batch.snapshot, chain.snapshot);
            let reference = chain.finalized.min(chain.snapshot.l1_block_number - 1);
            assert_eq!(batch.input.l1ReferenceBlockNumber.to::<u64>(), reference);
            Job { batch: batch.clone(), proof: None }
        });
        assert!(&job.batch == batch, "prepared bytes changed during the job");
        assert_eq!(job.proof.as_ref(), sending);
        if sending.is_some() {
            seen.at_send = chain.snapshot.checkpoint_height;
        }
    }
}

#[async_trait]
impl ProofProvider for Tap {
    async fn prove(&self, batch: &PreparedBatch) -> std::result::Result<Bytes, ProofError> {
        self.observe(batch, None);
        let proof = self.backend.prove(batch).await?;
        self.seen.lock().unwrap().job.as_mut().unwrap().proof = Some(proof.clone());
        Ok(proof)
    }
}

#[async_trait]
impl LandingSender for Tap {
    fn sender(&self) -> Address {
        self.backend.sender()
    }

    async fn land(&self, batch: &PreparedBatch, proof: &Bytes) -> Result<LandingReceipt> {
        self.observe(batch, Some(proof));
        let next = self.backend.chain.inbox().l1_block_number + 1;
        let mut receipt = self.backend.land(batch, proof).await?;
        self.backend.chain.state().at_l1(next);
        receipt.block_number = next;
        Ok(receipt)
    }
}

// The upstream mock pins every receipt to one block. Each inclusion in
// these multi-step histories needs a distinct canonical Inbox snapshot.
fn peer(state: &mut State, at: u64) {
    let next = state.snapshot.l1_block_number + 1;
    state.land(at);
    state.at_l1(next);
}

type Input = [u64; 6];

async fn run(steps: Vec<Input>) -> Vec<[u64; 24]> {
    let mut fixture = Fixture::new(110);
    let chain = Arc::new(Chain::new(100, 110));
    for (&height, block) in chain.state().blocks.iter_mut() {
        block.execution.transactions = vec![
            chain::noise(40, 4 * height + 1).into(),
            chain::noise(17_000, 4 * height + 3).into(),
        ];
    }
    fixture.chain = chain.clone();
    Arc::get_mut(&mut fixture.backend).unwrap().chain = chain.clone();
    let tap = Arc::new(Tap { backend: fixture.backend.clone(), seen: Mutex::default() });
    let builder = BatchBuilder::new(chain.clone(), chain.clone(), fixture.max_blocks);
    let mut runner = Runner::new(builder, chain.clone(), tap.clone(), tap.clone(), fixture.config);
    let mut rows = Vec::new();
    for [mode, step, finalized, before, during, reply] in steps {
        let (start, reads, start_l1) = {
            let mut state = chain.state();
            if before != 0 {
                peer(&mut state, before);
            }
            state.finalized = finalized;
            (
                state.snapshot.checkpoint_height,
                state.block_reads.len(),
                state.snapshot.l1_block_number,
            )
        };
        let (proofs, sends) = {
            let mut control = fixture.control();
            if during != 0 {
                control.on_prove = Some(Box::new(move |state| peer(state, during)));
            }
            control.landing = if reply == 3 { Landing::Revert } else { Landing::Success };
            control.refuse = match reply {
                0 | 3 => None,
                1 => Some(ProofError::Temporary("busy".into())),
                2 => Some(ProofError::ResourceLimit),
                4 => Some(ProofError::Cancelled("cancelled".into())),
                _ => panic!("unknown reply {reply}"),
            };
            (control.proofs.len(), control.lands.len())
        };
        let result = match runner.step().await {
            Ok(StepOutcome::Waiting) => 1,
            Ok(StepOutcome::Rebuild) => 2,
            Ok(StepOutcome::Settled) => 3,
            Err(LanderError::Temporary(_)) => 4,
            Err(LanderError::Proof(_)) => 5,
            Err(LanderError::Transaction(_)) => 6,
            other => panic!("unexpected lander result {other:?}"),
        };
        let mut seen = tap.seen.lock().unwrap();
        let held = if let Some(job) = &runner.job {
            let original = seen.job.as_ref().unwrap();
            assert!(job.batch == original.batch && job.proof == original.proof);
            if job.proof.is_some() { 2 } else { 1 }
        } else {
            seen.job = None;
            0
        };
        let control = fixture.control();
        assert!(control.on_prove.is_none() && control.refuse.is_none());
        let state = chain.state();
        assert_eq!(state.snapshot.l1_block_hash, chain::l1_hash(state.snapshot.l1_block_number));
        let [p, h, blocks, txs, blobs, cuts, reference] = std::mem::take(&mut seen.fields);
        rows.push([
            mode,
            step,
            finalized,
            before,
            during,
            reply,
            start,
            std::mem::take(&mut seen.at_send),
            (state.block_reads.len() - reads) as u64,
            (control.proofs.len() - proofs) as u64,
            (control.lands.len() - sends) as u64,
            p,
            h,
            blocks,
            txs,
            blobs,
            cuts,
            reference,
            held,
            result,
            state.snapshot.checkpoint_height,
            start_l1,
            std::mem::take(&mut seen.job_l1),
            state.snapshot.l1_block_number,
        ]);
    }
    rows
}

fn native() -> Vec<Vec<Input>> {
    const D: [u64; 4] = [15, 0, 0, 0];
    [
        vec![[10, 0, 0, 0], D],
        vec![[15, 0, 105, 0], D],
        vec![[15, 0, 110, 0], D],
        vec![[15, 0, 105, 1], D],
        vec![[15, 0, 0, 3], [15, 105, 0, 0]],
        vec![[15, 0, 0, 2], D, D],
        vec![[15, 0, 0, 2], [15, 102, 0, 0]],
        vec![[15, 0, 0, 3], [15, 110, 0, 0]],
        vec![[15, 0, 109, 0], D],
        vec![[15, 0, 0, 4], [16, 105, 0, 0]],
        vec![[15, 0, 0, 1], [15, 110, 0, 0]],
        vec![[15, 0, 101, 0], D],
    ]
    .into_iter()
    .enumerate()
    .map(|(i, steps)| {
        steps
            .into_iter()
            .enumerate()
            .map(|(j, [f, b, d, r])| [i as u64 + 1, j as u64 + 1, f, b, d, r])
            .collect()
    })
    .collect()
}

#[tokio::test]
#[ignore = "paired with the publication model"]
async fn replay() {
    println!("ETNA-WORKSPACE {}", env!("CARGO_MANIFEST_DIR"));
    let cases = match std::env::var("ETNA_LANDER_CASES") {
        Ok(json) => serde_json::from_str(&json).unwrap(),
        Err(std::env::VarError::NotPresent) => native(),
        Err(error) => panic!("{error}"),
    };
    for case in cases {
        println!("ETNA {}", serde_json::to_string(&run(case).await).unwrap());
    }
}
