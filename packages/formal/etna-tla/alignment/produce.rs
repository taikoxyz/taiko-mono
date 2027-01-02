//! Prove and land the two blocks above ABCI's first checkpoint.
use super::{
    exchange::{Poll, Prefix},
    *,
};
use crate::{
    comet::DecidedBlock,
    test_utils::payload::{payload_in, published},
};

fn supply(chain: &Chain, prefix: &Prefix) {
    let mut state = chain.state();
    for (height, (bytes, comet_hash)) in (1..=3).zip(&prefix.blocks) {
        let execution = abci::EtnaEnvelope::decode(bytes).unwrap().block;
        assert_eq!(execution.header.number, height);
        assert!(!comet_hash.is_zero());
        state.blocks.insert(height, DecidedBlock { execution, comet_hash: *comet_hash });
    }
    state.chain_id = prefix.chain_id.clone();
    state.finalized = 66;
    let first = &state.blocks[&1];
    state.snapshot = LandingSnapshot {
        l1_block_number: 67,
        l1_block_hash: prefix.headers[1],
        l1_chain_id: prefix.l1,
        l2_chain_id: prefix.l2,
        inbox: prefix.inbox,
        config_hash: prefix.config,
        generation: prefix.generation,
        max_batch_blocks: 2,
        checkpoint_height: 1,
        checkpoint_hash: first.execution.header.hash_slow(),
        checkpoint_comet_hash: first.comet_hash,
    };
}

fn inspect(batch: &PreparedBatch, chain: &State) {
    let input = &batch.input;
    assert_eq!(batch.snapshot, chain.snapshot);
    assert_eq!(input.parentHeight.to::<u64>(), 1);
    assert_eq!(batch.last_height(), 3);
    let sidecar = &batch.blobs.sidecar;
    assert_eq!(batch.blobs.versioned_hashes, sidecar.versioned_hashes().collect::<Vec<_>>());
    let payload = payload_in(&sidecar.blobs);
    assert_eq!(payload.len(), batch.blobs.payload_bytes);
    let decoded = published(&payload);
    assert_eq!(decoded.len(), 2);
    let mut parent = batch.snapshot.checkpoint_hash;
    for (height, block) in (2..=3).zip(decoded) {
        assert_eq!(block, chain.blocks[&height].execution);
        assert_eq!(block.header.parent_hash, parent);
        parent = block.header.hash_slow();
        if height == 2 {
            assert_eq!(batch.leaves, [cut_leaf(height, parent, chain.blocks[&height].comet_hash)]);
        }
    }
    assert_eq!(input.lastBlockHash, parent);
    assert_eq!(input.lastCometHash, chain.blocks[&3].comet_hash);
    assert_eq!(input.lastStateRoot, chain.blocks[&3].execution.header.state_root);
}

struct Tap {
    backend: Arc<Backend>,
    headers: [B256; 4],
    job: Mutex<Option<Job>>,
    receipt: Mutex<Option<LandingReceipt>>,
}

#[async_trait]
impl LandingSource for Tap {
    async fn snapshot(&self) -> Result<LandingSnapshot> {
        let snapshot = self.backend.chain.inbox();
        assert_eq!(snapshot.l1_block_hash, self.canonical_hash(snapshot.l1_block_number).await?);
        Ok(snapshot)
    }

    async fn finalized_number(&self) -> Result<u64> {
        self.backend.chain.finalized_number().await
    }

    async fn canonical_hash(&self, number: u64) -> Result<B256> {
        assert!((66..=69).contains(&number));
        Ok(self.headers[(number - 66) as usize])
    }

    async fn validate_reference(
        &self,
        snapshot: &LandingSnapshot,
        number: u64,
        hash: B256,
    ) -> Result<()> {
        assert_eq!(snapshot, &self.backend.chain.inbox());
        assert_eq!((number, hash), (66, self.headers[0]));
        Ok(())
    }
}

#[async_trait]
impl ProofProvider for Tap {
    async fn prove(&self, batch: &PreparedBatch) -> std::result::Result<Bytes, ProofError> {
        inspect(batch, &self.backend.chain.state());
        assert_eq!(batch.input.l1ReferenceBlockNumber.to::<u64>(), 66);
        assert_eq!(batch.reference_hash, self.headers[0]);
        let result = self.backend.prove(batch).await;
        let mut seen = self.job.lock().unwrap();
        let job = seen.get_or_insert_with(|| Job { batch: batch.clone(), proof: None });
        assert!(job.batch == *batch && job.proof.is_none());
        job.proof = result.as_ref().ok().cloned();
        result
    }
}

#[async_trait]
impl LandingSender for Tap {
    fn sender(&self) -> Address {
        self.backend.sender()
    }

    async fn land(&self, batch: &PreparedBatch, proof: &Bytes) -> Result<LandingReceipt> {
        {
            let seen = self.job.lock().unwrap();
            let job = seen.as_ref().unwrap();
            assert!(job.batch == *batch);
            assert_eq!(job.proof.as_ref(), Some(proof));
        }
        let mut receipt = self.backend.land(batch, proof).await?;
        // Replace the backend's fixed mining block before Runner reads L1 again.
        receipt.block_number = if receipt.success { 69 } else { 68 };
        let hash = self.canonical_hash(receipt.block_number).await?;
        let snapshot = &mut self.backend.chain.state().snapshot;
        snapshot.l1_block_number = receipt.block_number;
        snapshot.l1_block_hash = hash;
        assert!(self.receipt.lock().unwrap().replace(receipt).is_none());
        Ok(receipt)
    }
}

async fn run(prefix: &Prefix, replies: Vec<u64>) -> Vec<Poll> {
    let fixture = Fixture::new(3);
    supply(&fixture.chain, prefix);
    let tap = Arc::new(Tap {
        backend: fixture.backend.clone(),
        headers: prefix.headers,
        job: Mutex::default(),
        receipt: Mutex::default(),
    });
    let builder = BatchBuilder::new(fixture.chain.clone(), tap.clone(), fixture.max_blocks);
    let mut runner = Runner::new(builder, tap.clone(), tap.clone(), tap.clone(), fixture.config);
    let mut polls = Vec::new();
    for reply in replies {
        let mut expected = fixture.chain.inbox();
        let reads = fixture.chain.state().block_reads.len();
        let (proofs, sends) = {
            let mut control = fixture.control();
            control.landing = if reply == 3 { Landing::Revert } else { Landing::Success };
            control.refuse = match reply {
                0 | 3 => None,
                1 => Some(ProofError::Temporary("busy".into())),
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
        let after = tap.snapshot().await.unwrap();
        let mut seen = tap.job.lock().unwrap();
        let observed = seen.as_ref().unwrap();
        let held = if let Some(job) = &runner.job {
            assert!(job.batch == observed.batch && job.proof == observed.proof);
            if job.proof.is_some() { 2 } else { 1 }
        } else {
            0
        };
        let input = &observed.batch.input;
        let receipt = tap.receipt.lock().unwrap().take();
        let control = fixture.control();
        assert!(control.refuse.is_none());
        let sends = control.lands.len() - sends;
        let proofs = control.proofs.len() - proofs;
        assert_eq!(sends, usize::from(receipt.is_some()));
        assert!(proofs + sends > 0);
        assert_eq!(result == 3, receipt.is_some_and(|r| r.success));
        if let Some(r) = receipt {
            expected.l1_block_number = r.block_number;
            expected.l1_block_hash = prefix.headers[(r.block_number - 66) as usize];
            if r.success {
                expected.checkpoint_height = input.lastHeight.to();
                expected.checkpoint_hash = input.lastBlockHash;
                expected.checkpoint_comet_hash = input.lastCometHash;
            }
        }
        assert_eq!(after, expected);
        polls.push(Poll {
            reply,
            reads: (fixture.chain.state().block_reads.len() - reads) as u64,
            proofs: proofs as u64,
            sends: sends as u64,
            held,
            result,
            receipt: receipt.map_or(0, |r| r.block_number),
            latest: after.l1_block_number,
            pin: after.l1_block_hash,
            checkpoint: after.checkpoint_height,
            parent: input.parentHeight.to(),
            height: input.lastHeight.to(),
            el: input.lastBlockHash,
            comet: input.lastCometHash,
            state_root: input.lastStateRoot,
        });
        if held == 0 {
            *seen = None;
        }
    }
    polls
}

#[tokio::test]
#[ignore = "requires the ABCI supply prefix"]
async fn replay() {
    println!("ETNA-WORKSPACE {}", env!("CARGO_MANIFEST_DIR"));
    let path = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("supply.json");
    let prefix: Prefix = serde_json::from_slice(&std::fs::read(path).unwrap()).unwrap();
    let cases: Vec<(u64, Vec<u64>)> = match std::env::var("ETNA_LANDER_CASES") {
        Ok(json) => serde_json::from_str(&json).unwrap(),
        Err(std::env::VarError::NotPresent) => vec![
            (1, vec![0]),
            (2, vec![1, 0]),
            (3, vec![3, 0]),
            (4, vec![1, 3, 0]),
            (5, vec![4, 0]),
            (6, vec![1, 1, 0]),
            (7, vec![1, 4, 3, 0]),
            (8, vec![1, 1]),
            (9, vec![3]),
        ],
        Err(error) => panic!("{error}"),
    };
    for (mode, replies) in cases {
        let polls = run(&prefix, replies).await;
        println!("ETNA {}", serde_json::to_string(&(mode, polls)).unwrap());
    }
}
