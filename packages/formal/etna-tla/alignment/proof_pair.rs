//! Control task replies at the HTTP boundary of the stock provider and Runner.
use super::*;
use crate::{
    raiko2::{Raiko2Config, Raiko2ProofProvider},
    test_utils::http::{Request, serve},
};
use alloy::sol_types::{SolType, sol_data};
use alloy_primitives::U256;
use serde_json::{Value, json};

type Row = [u64; 14];

// Mask 1 = SGX, 2 = SP1. The server can hold either task in "proving"
// while its sibling completes. It never receives the expected Runner outcome.
struct Service {
    backend: Arc<Backend>,
    mode: u64,
    first: u64,
    job: Value,
    posted: u64,
    polled: u64,
    completed: u64,
    failed: u64,
    provider: u64,
    reads: usize,
    sends: usize,
    rows: Vec<Row>,
}

impl Service {
    fn required(&self) -> u64 {
        if self.mode == 7 { 1 } else { 3 }
    }

    fn range(&self) -> [u64; 2] {
        let input = &self.job["statement"]["input"];
        ["parent_height", "last_height"]
            .map(|key| serde_json::from_value::<U256>(input[key].clone()).unwrap().to())
    }

    // Opaque fixture bytes identify the task and its full range.
    fn payload(&self, task: u64) -> Bytes {
        let [p, h] = self.range();
        Bytes::from(vec![task as u8, p as u8, h as u8])
    }

    fn sample(&mut self, event: u64, held: u64, result: u64) {
        let [p, h] = if self.job.is_null() { [0, 0] } else { self.range() };
        let control = self.backend.control.lock().unwrap();
        let state = self.backend.chain.state();
        self.rows.push([
            self.mode,
            self.first,
            event,
            p,
            h,
            self.posted,
            self.completed,
            self.failed,
            (state.block_reads.len() - self.reads) as u64,
            held,
            result,
            (control.lands.len() - self.sends) as u64,
            state.snapshot.checkpoint_height,
            self.provider,
        ]);
    }

    fn advance(&self, height: u64) {
        let mut state = self.backend.chain.state();
        let at = state.snapshot.l1_block_number + 1;
        state.land(height);
        state.at_l1(at);
    }

    fn submit(&mut self, body: Value) -> Value {
        let task = match body["proof_type"].as_str() {
            Some("sgx") => 1,
            Some("sp1") => 2,
            other => panic!("unexpected proof type {other:?}"),
        };
        assert_eq!(self.posted & task, 0);
        let job = &body["job"];
        assert_eq!(job["schema"], "raiko2-etna-host-request-v1");
        assert!(!job["original_blobs"].as_array().unwrap().is_empty());
        // Compare the whole job, including the blobs. A retained job stays
        // identical even when a rival lands during the first attempt.
        if self.job.is_null() {
            self.job = job.clone();
        } else {
            assert_eq!(job, &self.job);
        }
        self.posted |= task;
        let [p, h] = self.range();
        let id = format!("task-{task}-{p}-{h}");
        if self.rows.len() >= 3 {
            // On retry, both POST replies already contain completed tasks.
            self.completed |= task;
            return json!({"task_id":id,"status":"completed","proof":self.payload(task)});
        }
        if self.posted == self.required() {
            self.sample(1, 0, 0);
        }
        json!({"task_id":id,"status":"registered"})
    }

    fn poll(&mut self, id: &str) -> Value {
        let task = match id {
            "task-1-0-12" => 1,
            "task-2-0-12" => 2,
            _ => panic!("unexpected task {id}"),
        };
        assert!(self.rows.len() < 3 || (self.mode == 6 && task != self.first));
        self.polled |= task;
        let initial = self.completed | self.failed == 0;
        // A cancelled wait may have one outstanding request. Never deliver
        // another terminal response after the first error in case 6.
        if self.rows.len() >= 3 ||
            self.failed != 0 ||
            self.polled != self.required() ||
            (initial && task != self.first)
        {
            return json!({"task_id":id,"status":"proving"});
        }
        assert_eq!(self.completed & task, 0);
        let reply = if self.mode == 6 || (!initial && matches!(self.mode, 1 | 2 | 4)) {
            self.failed |= task;
            let status = if self.mode == 4 { "cancelled" } else { "failed" };
            let code = if self.mode == 2 { "resource_limit" } else { "temporary" };
            json!({"task_id":id,"status":status,"etna":{"error_code":code}})
        } else {
            self.completed |= task;
            json!({"task_id":id,"status":"completed","proof":self.payload(task)})
        };
        if initial {
            self.sample(2, 0, 0);
            match self.mode {
                1 | 4 => self.advance(6),
                5 => self.advance(12),
                _ => (),
            }
        }
        reply
    }

    fn respond(&mut self, request: &Request) -> (u16, Value) {
        let data = match (request.method.as_str(), request.path.as_str()) {
            ("POST", "/v4/proof/etna") => self.submit(request.json()),
            ("GET", path) => self.poll(path.strip_prefix("/v4/tasks/").unwrap()),
            other => panic!("unexpected route {other:?}"),
        };
        (200, json!({"status":"ok","data":data}))
    }

    fn retained(&self, runner: &Runner) -> u64 {
        runner.job.as_ref().map_or(0, |job| {
            assert_eq!(self.job["expected_statement_hash"], json!(job.batch.statement_hash));
            assert_eq!(self.job["original_blobs"], json!(job.batch.blobs.sidecar.blobs));
            1 + u64::from(job.proof.is_some())
        })
    }

    fn returned(&mut self, runner: &Runner, outcome: Result<StepOutcome>) {
        // The test schedules a second step only if Runner::run could continue.
        if let Err(error) = &outcome {
            assert!(error.is_retryable(), "terminal result {error:?}");
        }
        let result = match outcome {
            Ok(StepOutcome::Rebuild) => 2,
            Ok(StepOutcome::Settled) => 3,
            Err(LanderError::Proof(_)) => 5,
            Err(LanderError::Transaction(_)) => 6,
            other => panic!("unexpected outcome {other:?}"),
        };
        let digest = &self.job["expected_statement_hash"];
        let held = self.retained(runner);
        {
            let control = self.backend.control.lock().unwrap();
            for (statement, proof) in &control.lands[self.sends..] {
                assert_eq!(json!(statement), *digest);
                // The ABI is an array of (uint8, bytes) pairs in verifier order.
                type Parts = sol_data::Array<(sol_data::Uint<8>, sol_data::Bytes)>;
                let pairs = Parts::abi_decode(proof).unwrap();
                let mut expected = vec![(4, self.payload(1))];
                if self.mode != 7 {
                    expected.push((6, self.payload(2)));
                }
                assert_eq!(pairs, expected);
                if let Some(job) = &runner.job {
                    assert_eq!(job.proof.as_ref(), Some(proof));
                }
            }
        }
        self.sample(self.rows.len() as u64 + 1, held, result);
    }

    fn retry(&mut self, runner: &Runner) {
        if self.mode == 3 {
            self.advance(6);
        }
        self.sends = self.backend.control.lock().unwrap().lands.len();
        self.reads = self.backend.chain.state().block_reads.len();
        self.posted = 0;
        self.completed = 0;
        self.failed = 0;
        self.provider = 0;
        let held = self.retained(runner);
        if held == 0 {
            self.job = Value::Null;
        }
        self.sample(4, held, 0);
    }
}

// The Runner can return Rebuild for several reasons. Record the actual
// provider result as well, before the Runner makes that choice.
struct Observer {
    inner: Raiko2ProofProvider,
    service: Arc<Mutex<Service>>,
}

#[async_trait]
impl ProofProvider for Observer {
    async fn prove(&self, batch: &PreparedBatch) -> std::result::Result<Bytes, ProofError> {
        let result = self.inner.prove(batch).await;
        let mut s = self.service.lock().unwrap();
        assert_eq!(s.job["expected_statement_hash"], json!(batch.statement_hash));
        assert_eq!(s.job["original_blobs"], json!(batch.blobs.sidecar.blobs));
        assert_eq!(s.provider, 0);
        s.provider = match &result {
            Ok(_) => 1,
            Err(ProofError::Temporary(reason)) => {
                assert!(reason.contains("failed"), "unexpected temporary reply {reason}");
                2
            }
            Err(ProofError::ResourceLimit(_)) => 3,
            Err(ProofError::Cancelled(_)) => 4,
            Err(other) => panic!("unexpected reply {other:?}"),
        };
        result
    }
}

async fn run([mode, first]: [u64; 2]) -> Vec<Row> {
    let f = Fixture::new(12);
    let service = Arc::new(Mutex::new(Service {
        backend: f.backend.clone(),
        mode,
        first,
        job: Value::Null,
        posted: 0,
        polled: 0,
        completed: 0,
        failed: 0,
        provider: 0,
        reads: 0,
        sends: 0,
        rows: vec![],
    }));
    let http = service.clone();
    let (url, _) = serve(move |request| http.lock().unwrap().respond(request)).await;
    let provider = Raiko2ProofProvider::new(Raiko2Config {
        url,
        api_key: None,
        poll_interval: Duration::from_millis(1),
        request_timeout: Duration::from_secs(3),
        sgx_only: mode == 7,
    })
    .unwrap();
    let mut runner =
        f.with_proofs(Arc::new(Observer { inner: provider, service: service.clone() }));
    if mode == 3 {
        f.control().landing = Landing::Revert;
    }
    let result = runner.step().await;
    service.lock().unwrap().returned(&runner, result);
    if matches!(mode, 1..=4 | 6) {
        f.control().landing = Landing::Success;
        service.lock().unwrap().retry(&runner);
        let result = runner.step().await;
        service.lock().unwrap().returned(&runner, result);
    }
    service.lock().unwrap().rows.clone()
}

#[tokio::test]
#[ignore = "paired with ProofPairTrace"]
async fn replay() {
    println!("ETNA-WORKSPACE {}", env!("CARGO_MANIFEST_DIR"));
    let cases: Vec<[u64; 2]> = match std::env::var("ETNA_LANDER_CASES") {
        Ok(json) => serde_json::from_str(&json).unwrap(),
        Err(std::env::VarError::NotPresent) => {
            vec![[0, 2], [1, 1], [2, 2], [3, 1], [4, 2], [5, 1], [6, 2]]
        }
        Err(error) => panic!("{error}"),
    };
    for case in cases {
        println!("ETNA {}", serde_json::to_string(&run(case).await).unwrap());
    }
}
