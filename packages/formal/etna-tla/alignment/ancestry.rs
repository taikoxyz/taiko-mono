//! Join at an ancestor of the finalized checkpoint and poll trust between commits.
use super::{
    super::{
        alignment::{read_record, schedules},
        proposal::decide,
    },
    *,
};
use crate::{
    AppState, TrustRoot,
    app::{
        Status,
        trust::{MATCHED_RETRY, TrustPhase},
    },
    l1::layout::inbox,
    test_utils::{EngineCall, GenesisSpec, L1Call, l1_header},
};
use tendermint::abci::Code;
use tokio::time::{Duration, Instant, advance};

mod socket;
mod worker;

const IMPORT: u64 = 8;
const FLOOR: u64 = IMPORT - 2;
const PROOF_DELAY: Duration = Duration::from_millis(40);
const PROBE: Duration = Duration::from_millis(5);

// Decide the whole prefix before either landing. The standard multi-height
// fixture would land every parent, including block 9 between 8 and 10.
async fn producer(fx: &Fixture) -> Producer {
    let dir = tempfile::tempdir().unwrap();
    let mut app = initialized(fx, dir.path()).await;
    let mut decided = vec![];
    for _ in 1..=S {
        let block = propose(&mut app).await;
        let (verdict, req) = judge(&mut app, &block).await;
        assert_eq!(verdict, response::ProcessProposal::Accept);
        decided.push((finalize_req(&req), decide(&mut app, &req).await));
    }
    Producer { app, decided, _dir: dir }
}

#[tokio::test(start_paused = true)]
async fn replay() {
    let (fx, peer) = inputs().await;
    let history = History::new(fx, peer);
    for case in schedules(cases()) {
        let (&mode, steps) = case.split_first().unwrap();
        let rows = history.execute(mode, steps).await;
        println!("ETNA {}", serde_json::to_string(&rows).unwrap());
    }
}

#[tokio::test(start_paused = true)]
async fn prefixes() {
    let (fx, peer) = inputs().await;
    let history = History::new(fx, peer);
    for case in schedules(vec![]) {
        let [base, initial, steps @ ..] = case.as_slice() else { panic!("missing prefix inputs") };
        let rows = history.prefix(*base, *initial, steps).await;
        println!("ETNA {}", serde_json::to_string(&rows).unwrap());
    }
}

fn cases() -> Vec<Vec<u64>> {
    vec![
        vec![8, 1, 3, 2, 3, 2, 3, 2, 3, 2, 3],
        vec![9, 1, 2, 2, 4, 2, 3, 2, 3],
        vec![10, 1, 2, 2, 2, 2, 4, 3],
        vec![11, 1, 2, 2, 3, 5, 4, 2, 3, 2, 3],
        vec![12, 1, 2, 2, 3, 2, 2, 5, 4, 3],
        vec![13, 1, 2, 2, 3, 5, 2, 2, 3],
        vec![14, 1, 2, 2, 3, 5, 3, 2, 2, 3],
        vec![15, 1, 2, 2, 3, 5, 6, 7, 8, 3, 2, 2, 3],
        vec![16, 1, 2, 2, 3, 5, 4, 6, 3, 2, 2, 3],
        vec![17, 1, 6, 3, 2, 2, 3, 5, 3, 2, 2, 3],
        vec![18, 1, 2, 2, 3, 5, 6, 2, 2, 7, 8, 3],
        vec![19, 1, 2, 2, 3, 6, 5, 7, 8, 4, 2, 2, 3],
        vec![20, 1, 3, 2, 5, 3, 2, 2, 2, 3],
        vec![21, 1, 2, 2, 2, 2, 3, 5, 3],
        vec![22, 1, 2, 2, 4, 5, 3, 2, 2, 3],
        vec![23, 1, 2, 2, 2, 2, 4, 5, 4, 3],
        vec![24, 1, 2, 2, 2, 2, 3, 6, 5, 7, 8, 3],
        vec![25, 1, 2, 5, 2, 2, 2, 3],
        vec![26, 1, 2, 2, 9, 3, 2, 2, 3],
        vec![27, 1, 9, 2, 2, 9, 2, 2, 3],
        vec![28, 1, 2, 2, 3, 9, 3, 2, 2, 3],
        vec![29, 1, 2, 2, 2, 2, 4, 9, 3],
        vec![30, 1, 2, 2, 2, 2, 3, 9, 7, 8, 3],
        vec![31, 1, 2, 2, 2, 2, 9, 9, 3],
        vec![32, 1, 2, 2, 9, 4, 9, 3, 2, 2, 3],
        vec![33, 1, 2, 2, 2, 2, 3, 9, 7, 8, 9, 7, 8, 3],
        vec![34, 1, 10, 3, 2, 2, 2, 2, 3],
        vec![35, 1, 2, 2, 10, 9, 3, 2, 2, 3],
        vec![36, 1, 3, 11, 3, 2, 2, 3, 2, 2, 3],
        vec![37, 1, 2, 4, 11, 2, 3, 2, 2, 3],
        vec![38, 1, 2, 2, 3, 11, 3, 5, 2, 2, 3],
        vec![39, 1, 2, 2, 3, 2, 5, 11, 3, 2, 3],
        vec![40, 1, 2, 2, 2, 2, 3, 11, 3],
        vec![41, 1, 2, 2, 3, 6, 5, 11, 3, 2, 2, 3],
        vec![42, 1, 2, 2, 2, 2, 3, 5, 3, 11, 4, 3],
        vec![43, 1, 3, 2, 5, 11, 3, 2, 2, 2, 3],
        vec![44, 1, 2, 2, 2, 2, 4, 11, 3],
        vec![45, 1, 3, 2, 2, 3, 6, 5, 11, 3, 2, 2, 3],
        vec![46, 1, 3, 2, 2, 3, 2, 5, 11, 3, 2, 3],
        vec![47, 1, 3, 2, 2, 2, 2, 3, 11, 3],
        vec![48, 1, 3, 11, 3, 2, 11, 3, 2, 3, 2, 2, 3],
        vec![49, 1, 3, 11, 3, 11, 3, 2, 2, 3, 2, 2, 3],
        vec![50, 1, 3, 2, 2, 3, 11, 3, 6, 5, 11, 3, 2, 2, 3],
        vec![51, 1, 3, 2, 2, 3, 11, 3, 2, 5, 11, 3, 2, 3],
        vec![52, 1, 2, 2, 2, 2, 3, 11, 4, 11, 3],
        vec![53, 1, 2, 2, 2, 2, 3, 11, 11, 3],
        vec![54, 1, 12, 2, 2, 3, 2, 2, 3],
        vec![55, 1, 2, 2, 12, 3, 2, 2, 3],
        vec![56, 1, 2, 2, 2, 2, 13, 3],
        vec![57, 1, 2, 2, 2, 2, 12, 3],
        vec![58, 1, 2, 2, 4, 12, 2, 3, 2, 3],
        vec![59, 1, 2, 2, 4, 12, 11, 3, 2, 2, 3],
        vec![60, 1, 2, 2, 2, 2, 4, 13, 3],
        vec![61, 1, 3, 2, 2, 11, 12, 3, 2, 2, 3],
        vec![62, 1, 3, 11, 3, 2, 2, 3, 5, 2, 2, 6, 6, 3],
        vec![63, 1, 2, 2, 11, 3, 5, 2, 2, 6, 7, 8, 6, 7, 8, 4, 3],
        vec![64, 1, 3, 11, 3, 11, 3, 2, 11, 3, 2, 3, 5, 11, 3, 2, 2, 3],
        vec![65, 1, 2, 2, 2, 2, 3, 11, 11, 11, 3, 5, 3],
        vec![66, 1, 3, 2, 2, 11, 3, 5, 2, 2, 6, 6, 11, 3],
        vec![67, 1, 3, 14, 3, 15, 14, 3, 15, 14, 3, 15, 14, 3, 15, 3],
        vec![68, 1, 3, 2, 14, 3, 15, 3, 5, 2, 2, 3],
        vec![69, 1, 3, 2, 2, 3, 2, 14, 5, 3, 15, 3],
        vec![70, 1, 3, 2, 14, 5, 3, 15, 2, 2, 3],
        vec![71, 1, 3, 2, 2, 2, 14, 5, 3, 15, 3],
        vec![72, 1, 3, 2, 2, 3, 2, 14, 5, 4, 15, 3],
        vec![73, 1, 2, 2, 2, 14, 4, 3, 15, 3],
        vec![74, 1, 2, 2, 2, 14, 15, 3],
        vec![75, 1, 3, 2, 2, 3, 2, 14, 5, 6, 3, 15, 3],
        vec![76, 1, 2, 2, 2, 14, 12, 3, 15, 3],
        vec![77, 1, 3, 14, 11, 2, 3, 2, 3, 2, 2, 3],
        vec![78, 1, 3, 2, 14, 3, 11, 2, 3, 5, 2, 2, 3],
        vec![79, 1, 3, 2, 2, 3, 14, 5, 11, 2, 3, 2, 3],
        vec![80, 1, 3, 2, 2, 3, 2, 14, 5, 3, 11, 2, 3],
        vec![81, 1, 3, 2, 11, 3, 2, 3, 2, 2, 3],
        vec![82, 1, 3, 2, 2, 3, 11, 3, 5, 2, 2, 3],
        vec![83, 1, 3, 2, 2, 3, 2, 5, 11, 3, 2, 3],
        vec![84, 1, 3, 2, 2, 3, 2, 2, 5, 3, 11, 3],
        vec![85, 1, 3, 2, 6, 3, 2, 3, 5, 4, 6, 3, 2, 2, 3],
        vec![86, 1, 3, 2, 2, 3, 6, 5, 11, 6, 3, 2, 2, 3],
    ]
}

async fn inputs() -> (Fixture, Producer) {
    let mut spec = GenesisSpec::new(1);
    spec.params.unsettled_limit = S;
    let fx = Fixture::build(spec);
    let peer = producer(&fx).await;
    (fx, peer)
}

fn landing_pin(fx: &Fixture) -> u64 {
    fx.l1().state().finalized + 2
}

// When both L1 blocks prove height 10, the first pin already includes
// that landing. Otherwise the first pin only proves height 8.
fn final_pin(mode: u64, landed: u64) -> u64 {
    landed + u64::from(matches!(mode, 20..=25 | 42 | 57 | 60 | 71))
}

fn initial_pin(mode: u64, tip: u64) -> u64 {
    if matches!(mode, 11..=25 | 38 | 39 | 41..=43 | 45 | 46 | 50 | 51 | 54..=66 | 68..=72 | 75 | 76 | 78..=80 | 82..=86)
    {
        tip - 1
    } else {
        tip
    }
}

type Node = App<MockL1, MockEngine>;

// An executed decision is visible to the EL while ABCI still serves its parent.
#[derive(Debug, PartialEq)]
struct Staged {
    before: AppState,
    after: AppState,
    request: request::FinalizeBlock,
    reply: response::FinalizeBlock,
}

impl Staged {
    async fn finalize(
        app: &mut Node,
        req: request::FinalizeBlock,
    ) -> Result<(Self, response::FinalizeBlock), AbciError> {
        assert!(app.pending.is_none());
        let before = app.state().unwrap().clone();
        let (height, id) = (req.height.value(), req.hash);
        assert_eq!(height, before.last_height + 1);
        let reply = finalize(app, req.clone()).await?;
        let after = app.pending.clone().unwrap();
        assert_eq!((after.last_height, after.parent.number), (height, height));
        assert_eq!(after.last_comet_hash.as_slice(), id.as_bytes());
        assert_eq!(after.parent.hash.as_slice(), reply.app_hash.as_bytes());
        assert_eq!(after.trust_root, before.trust_root);
        let staged = Self { before, after, request: req, reply: reply.clone() };
        staged.check(app);
        Ok((staged, reply))
    }

    fn check(&self, app: &Node) {
        assert_eq!(app.pending.as_ref(), Some(&self.after));
        self.check_parent(app);
    }

    fn check_reopened(&self, app: &Node) {
        assert!(app.pending.is_none());
        self.check_parent(app);
    }

    fn check_parent(&self, app: &Node) {
        assert_eq!(app.state(), Some(&self.before));
        assert_eq!(app.store.load().unwrap().as_ref(), Some(&self.before));
        let h = self.after.last_height;
        assert!(app.store.load_at(h).unwrap().is_none());
        let el = app.engine().state();
        // Executing an already canonical ancestor keeps the imported suffix.
        assert_eq!(el.chain.last_key_value().unwrap().0, &h.max(IMPORT));
        assert_eq!(el.chain[&h].hash_slow(), self.after.parent.hash);
        assert_eq!(el.chain[&h].parent_hash, self.before.parent.hash);
    }

    async fn commit(self, app: &mut Node) -> Result<response::Commit, AbciError> {
        self.check(app);
        let reply = commit(app).await?;
        assert!(app.pending.is_none());
        assert_eq!(app.state(), Some(&self.after));
        assert_eq!(app.store.load().unwrap(), Some(self.after));
        Ok(reply)
    }
}

// Script only the first finalized-number answer. All subsequent canonical
// checks and proofs still use the node's original L1 history.
fn script(l1: &MockL1, step: u64, pin: u64) -> u64 {
    let reported = match step {
        9 => pin - 1,
        10 => pin - 2,
        _ => pin,
    };
    if step == 6 {
        let error = L1Error::Rpc("finalized unavailable".into());
        l1.state().finalized_script.push_back(Err(error));
    } else if reported != pin {
        l1.state().finalized_script.push_back(Ok(reported));
    }
    reported
}

struct Failure {
    at: Instant,
    delay: Duration,
    reason: &'static str,
}

impl Failure {
    async fn intervening_event(&self) {
        let before = self.at.elapsed();
        advance(Duration::from_secs(1)).await;
        assert!(before < self.at.elapsed() && self.at.elapsed() < MATCHED_RETRY);
    }

    // Probe one millisecond early. Reaching the deadline does not itself poll.
    async fn boundary(&self, app: &mut Node, step: u64) {
        assert_eq!(self.delay, MATCHED_RETRY);
        let before = app.status().unwrap();
        let head = info(app).await.unwrap();
        let saved = app.store.load().unwrap();
        let tick = Duration::from_millis(1);
        if step == 7 {
            advance(MATCHED_RETRY - tick - self.at.elapsed()).await;
            assert_eq!(self.at.elapsed(), MATCHED_RETRY - tick);
            app.refresh_trust().await.unwrap();
        } else {
            assert_eq!(step, 8);
            advance(tick).await;
            assert_eq!(self.at.elapsed(), MATCHED_RETRY);
        }
        assert_eq!(info(app).await.unwrap(), head);
        assert!(app.l1().calls().is_empty());
        assert_eq!(app.status().unwrap(), before);
        assert_eq!(app.store.load().unwrap(), saved);
    }
}

fn fields(status: &Status, root: TrustRoot, tip: u64, published: u64) -> [u64; 8] {
    let (target, record, observed) = status.trust_target.as_ref().map_or((0, 0, 0), |t| {
        (t.height, u64::from(t.comet_hash.is_some()), 101 - (tip - t.l1_number))
    });
    let phase = match status.trust_phase {
        TrustPhase::Acquiring => 0,
        TrustPhase::CatchingUp => 1,
        TrustPhase::Ready => 2,
    };
    [status.head, root.height, root.trust_height, phase, target, record, observed, published]
}

struct History {
    fx: Fixture,
    peer: Producer,
    imported: TrustRoot,
    landed: u64,
    l1: MockL1,
    genesis: String,
}

impl History {
    fn new(fx: Fixture, peer: Producer) -> Self {
        let chain = peer.app.engine().state().chain.clone();
        let landing = |h, parent| (h, parent, chain[&h].hash_slow(), peer.comet_hash(h));
        let imported = TrustRoot {
            height: FLOOR,
            app_hash: chain[&FLOOR].hash_slow(),
            trust_height: IMPORT,
            trust_hash: peer.comet_hash(IMPORT),
        };
        let l1 = fx.l1();
        let landed = landing_pin(&fx);
        let ancestor = landing(IMPORT, 0);
        plant_landings(&fx, &l1, landed - 1, &[ancestor]);
        plant_landings(&fx, &l1, landed, &[landing(S, IMPORT), ancestor]);
        // Link the two landings, then extend L1 with the entire second state unchanged.
        for n in landed - 1..=landed + 1 {
            let mut header = l1_header(n, Fixture::l1_timestamp(n));
            header.parent_hash = l1.state().headers[&(n - 1)].hash();
            let accounts = l1.state().states[&n.min(landed)].clone();
            l1.insert_block(header, accounts);
        }
        let doc = peer.app.store.load_original_genesis().unwrap().unwrap();
        let genesis = format!("{}\n", doc.to_json_pretty());
        Self { fx, peer, imported, landed, l1, genesis }
    }

    fn checkpoint(&self, pin: u64) -> u64 {
        if pin == self.fx.genesis.l1_0 {
            0
        } else if pin < self.landed {
            IMPORT
        } else {
            S
        }
    }

    fn anchor_read(&self, block: u64) -> L1Call {
        L1Call::AccountWitness {
            address: self.fx.params.inbox,
            slots: inbox::anchor_slots(),
            block,
        }
    }

    fn record_read(&self, block: u64) -> L1Call {
        let mut slots = inbox::landing_record_slots(self.checkpoint(block)).to_vec();
        slots.push(inbox::generation_slots(0)[0]);
        L1Call::AccountWitness { address: self.fx.params.inbox, slots, block }
    }

    // MockL1 captures proof_delay on entry but logs the witness on return. Removing
    // the delay mid-call must leave this proof asleep and the next one undelayed.
    async fn advance_during_proof<F: Future>(
        &self,
        l1: &MockL1,
        pin: u64,
        retry_record: bool,
        started: Instant,
        pending: F,
    ) -> F::Output {
        use L1Call::{CanonicalHash, Finalized, Header};
        use tokio::time::timeout;

        tokio::pin!(pending);
        assert!(timeout(PROBE, &mut pending).await.is_err());
        let mut reads = vec![Finalized, Header(pin)];
        if !retry_record {
            reads.extend([Finalized, CanonicalHash(pin)]);
        }
        assert_eq!(l1.calls(), reads);
        assert_eq!(l1.state().finalized, pin);
        assert!(started.elapsed() < PROOF_DELAY);
        l1.state().proof_delay = None;
        l1.set_finalized(pin + 1);
        let result = timeout(Duration::from_millis(100), pending).await.unwrap();
        assert!(started.elapsed() >= PROOF_DELAY);
        if !retry_record {
            reads.extend([self.anchor_read(pin), Header(pin)]);
        }
        reads.push(self.record_read(pin));
        assert_eq!(l1.calls(), reads);
        assert_eq!(l1.state().finalized, pin + 1);
        result
    }

    async fn poll_across_finality(&self, app: &mut Node, step: u64, pin: u64) {
        let retry_record = app.trust.target.is_some();
        let l1 = app.l1.clone();
        l1.state().proof_delay = Some(PROOF_DELAY);
        let pending = self.poll(app, if step == 13 { 4 } else { 3 }, pin);
        let result =
            self.advance_during_proof(&l1, pin, retry_record, Instant::now(), pending).await;
        assert!(result.is_none());
    }

    async fn open(&self, dir: &Path, l1: MockL1, engine: MockEngine) -> Node {
        let pin = l1.state().finalized;
        let store = Store::new(dir.to_path_buf());
        let mut app =
            App::open(l1, engine, self.fx.params.clone(), store, test_options()).await.unwrap();
        // The session pin comes from the start decision, before the first worker poll.
        let calls = app.l1().calls();
        assert_eq!(calls.first(), Some(&L1Call::Finalized));
        assert!(calls.contains(&self.anchor_read(pin)));
        assert!(!calls.iter().any(|call| match call {
            L1Call::Header(n) |
            L1Call::CanonicalHash(n) |
            L1Call::AccountWitness { block: n, .. } => *n > pin,
            _ => false,
        }));
        app.align_startup().await.unwrap();
        app
    }

    async fn startup(&self, dir: &Path, pin: u64) -> Node {
        let l1 = self.fx.l1();
        copy_l1(&self.l1, &l1);
        l1.set_finalized(pin);
        let engine = engine_at(&self.peer.app.engine().state().chain, 0, IMPORT);
        let app = self.open(dir, l1, engine).await;
        let calls = app.l1().calls();
        for h in [S, IMPORT] {
            assert_eq!(
                calls.contains(&L1Call::AccountWitness {
                    address: self.fx.params.inbox,
                    slots: inbox::landing_record_slots(h).to_vec(),
                    block: pin,
                }),
                h <= self.checkpoint(pin)
            );
        }
        self.published_height(dir, FLOOR);
        app
    }

    async fn restart(&self, mut old: Node, dir: &Path, opened_at: u64) -> Node {
        let saved = old.store.load().unwrap().unwrap();
        assert_eq!(old.state(), Some(&saved));
        let before = info(&mut old).await.unwrap();
        assert_eq!(before.last_block_height.value(), saved.last_height);
        assert_eq!(before.last_block_app_hash.as_bytes(), saved.parent.hash.as_slice());
        let (l1, engine) = (old.l1.clone(), old.engine.clone());
        drop(old);
        let mut app = self.resume(dir, &l1, &engine, &saved, opened_at).await;
        assert_eq!(info(&mut app).await.unwrap(), before);
        app
    }

    async fn resume(
        &self,
        dir: &Path,
        source: &MockL1,
        engine: &MockEngine,
        saved: &AppState,
        opened_at: u64,
    ) -> Node {
        assert_eq!(saved.trust_root, Some(self.imported));
        self.published_height(dir, opened_at);
        let l1 = self.fx.l1();
        copy_l1(source, &l1);
        let app = self.open(dir, l1, engine.reopen()).await;
        assert_eq!(app.state(), Some(saved));
        assert_eq!(app.store.load().unwrap().as_ref(), Some(saved));
        assert!(app.pending.is_none());
        assert!(app.store.load_at(saved.last_height + 1).unwrap().is_none());
        // Startup aligns to the latest durable app state without discarding an EL suffix.
        {
            let old = engine.state();
            let new = app.engine().state();
            assert_eq!(new.chain, old.chain);
            assert_eq!(new.historical_state, old.historical_state);
            assert!(!new.calls.iter().any(|c| matches!(c, EngineCall::NewPayload(_))));
        }
        // Resume republishes the durable root only at the original execution floor.
        self.published_height(dir, saved.last_height);
        assert_eq!(app.trust.phase(), TrustPhase::Acquiring);
        assert!(app.trust.reason.is_none() && app.trust.target.is_none());
        app
    }

    // Commits move the head but leave this launch's published files untouched.
    fn published_height(&self, dir: &Path, opened_at: u64) -> u64 {
        let (genesis, root) = published(dir);
        assert_eq!(genesis, self.genesis);
        assert_eq!(root.is_some(), opened_at == FLOOR);
        if let Some(root) = root {
            assert_eq!(root, serde_json::to_value(self.imported).unwrap());
            root["trust_height"].as_u64().unwrap()
        } else {
            let path = Store::new(dir.to_path_buf()).start_dir().join(TRUST_ROOT_FILE);
            assert!(!path.try_exists().unwrap());
            0
        }
    }

    async fn poll(&self, app: &mut Node, step: u64, pin: u64) -> Option<Failure> {
        let known = app.trust.target.clone();
        let previous = known.as_ref().map(|t| t.l1_number);
        let reported = script(app.l1(), step, pin);
        let wait = match step {
            6 => Some("finalized unavailable"),
            9 if previous.is_some_and(|n| n > reported) => Some("below the observed"),
            10 => {
                assert!(known.is_none());
                assert_eq!(reported, self.fx.genesis.l1_0);
                Some("below the known")
            }
            _ => None,
        };
        let facts = self.anchor_read(reported);
        if let Some(reason) = wait {
            let phase = app.trust.phase();
            app.refresh_trust().await.unwrap();
            assert!(app.l1().state().finalized_script.is_empty());
            let calls = app.l1().calls();
            if step == 10 {
                // Genesis is below the imported root. Only the anchor proof is needed.
                assert_eq!(calls.first(), Some(&L1Call::Finalized));
                let proofs = calls.iter().filter(|c| matches!(c, L1Call::AccountWitness { .. }));
                assert_eq!(proofs.collect::<Vec<_>>(), [&facts]);
            } else {
                assert_eq!(calls, [L1Call::Finalized]);
            }
            assert_eq!(app.trust.target, known);
            assert_eq!(app.trust.phase(), phase);
            let delay = if app.trust.is_ready() { MATCHED_RETRY } else { Duration::ZERO };
            return Some(Failure { at: Instant::now(), delay, reason });
        }
        let latest = self.checkpoint(reported);
        let cached = known.filter(|t| t.height == latest).and_then(|t| t.comet_hash);
        if step != 4 && cached.is_some() {
            app.refresh_trust().await.unwrap();
            assert_eq!(app.trust.target.as_ref().unwrap().comet_hash, cached);
            let record = inbox::landing_record_slots(latest);
            assert!(!app.l1().calls().iter().any(|call| {
                matches!(call, L1Call::AccountWitness { address, slots, .. }
                    if *address == self.fx.params.inbox && slots.iter().any(|s| record.contains(s)))
            }));
        } else {
            read_record(app, step == 4, latest, reported).await.unwrap();
        }
        assert!(app.l1().state().finalized_script.is_empty());
        let calls = app.l1().calls();
        assert!(calls.contains(&L1Call::Finalized));
        assert_eq!(app.trust.target.as_ref().unwrap().l1_number, reported);
        // A known landing can save the record read, never the new anchor proof.
        assert_eq!(calls.contains(&facts), previous != Some(reported));
        let reason = app.trust.reason.as_deref();
        if step == 4 {
            assert!(reason.unwrap().contains("record unavailable"));
        } else if app.state().unwrap().last_height < latest {
            assert!(reason.unwrap().contains("below the checkpoint"));
        } else {
            assert!(reason.is_none());
        }
        None
    }

    // Each prefix opens a fresh store and independent L1 and EL copies.
    async fn prefix(&self, base: u64, initial: u64, steps: &[u64]) -> Vec<[u64; 14]> {
        assert!(matches!(base, IMPORT | S) && matches!(initial, 100 | 101));
        assert_eq!(steps.first(), Some(&1));
        let tip = self.landed + u64::from(base == S);
        let mut pin = tip - (101 - initial);
        let dir = tempfile::tempdir().unwrap();
        let mut app = self.startup(dir.path(), pin).await;
        let mut session = app.l1().state().finalized;
        let mut opened_at = FLOOR;
        let mut cursor = FLOOR;
        let mut paused: Option<Failure> = None;
        let mut rows = Vec::with_capacity(steps.len());
        for (i, &step) in steps.iter().enumerate() {
            app.l1().state().calls.clear();
            if let Some(failed) = &paused &&
                matches!(step, 2 | 5)
            {
                failed.intervening_event().await;
            }
            match step {
                1 if i == 0 => {}
                2 if cursor < S => {
                    run_blocks(&mut app, &self.peer.above(cursor)[..1]).await;
                    cursor += 1;
                }
                3 | 4 | 6 if paused.is_none() => {
                    let wait = self.poll(&mut app, step, pin).await;
                    assert_eq!(wait.is_some(), step == 6);
                    if let Some(failed) = &wait {
                        assert!(app.trust.reason.as_deref().unwrap().contains(failed.reason));
                    }
                    // An unready worker can try again without advancing its clock.
                    paused = wait.filter(|failed| !failed.delay.is_zero());
                }
                5 if pin < tip => {
                    pin = tip;
                    app.l1().set_finalized(pin);
                }
                8 => {
                    let failed = paused.take().expect("no retry timer");
                    failed.boundary(&mut app, 7).await;
                    failed.boundary(&mut app, 8).await;
                }
                11 => {
                    app = self.restart(app, dir.path(), opened_at).await;
                    opened_at = cursor;
                    session = app.l1().state().finalized;
                    if let Some(failed) = paused.take() {
                        assert!(failed.at.elapsed() < failed.delay);
                    }
                }
                _ => panic!("unexpected prefix action {step}"),
            }
            let reply = query(&mut app, "/status").await;
            let (status, root) = self.check_status(&app, cursor, pin, tip, &reply);
            let seen = info(&mut app).await.unwrap();
            assert_eq!(seen.last_block_height.value(), status.head);
            assert_eq!(
                seen.last_block_app_hash.as_bytes(),
                app.state().unwrap().parent.hash.as_slice()
            );
            assert!(app.store.load_at(cursor + 1).unwrap().is_none());
            if matches!(step, 5 | 8) {
                assert!(app.l1().calls().is_empty());
            }
            if let Some(failed) = &paused {
                assert!(status.trust_reason.as_deref().unwrap().contains(failed.reason));
            }
            let published = self.published_height(dir.path(), opened_at);
            let finalized = app.l1().state().finalized;
            let mut row = [0; 14];
            row[..5].copy_from_slice(&[
                step,
                base,
                initial,
                101 - (tip - session),
                101 - (tip - finalized),
            ]);
            row[5..13].copy_from_slice(&fields(&status, root, tip, published));
            row[13] = u64::from(paused.is_some());
            rows.push(row);
        }
        rows
    }

    async fn execute(&self, mode: u64, steps: &[u64]) -> Vec<[u64; 10]> {
        let expected_restarts = match mode {
            8..=35 | 54..=58 | 60 | 67..=76 | 85 => 0,
            36..=47 | 59 | 61..=63 | 77..=84 | 86 => 1,
            48..=53 | 66 => 2,
            65 => 3,
            64 => 4,
            _ => panic!("unexpected mode {mode}"),
        };
        assert_eq!(steps.first(), Some(&1));
        let dir = tempfile::tempdir().unwrap();
        // The two landing pins map to 100 and 101. An earlier genesis read uses 99.
        let tip = final_pin(mode, self.landed);
        let initial = initial_pin(mode, tip);
        let mut pin = initial;
        let mut app = self.startup(dir.path(), pin).await;
        let initial_info = info(&mut app).await.unwrap();
        assert_eq!(initial_info.last_block_height.value(), FLOOR);
        assert_eq!(initial_info.last_block_app_hash.as_bytes(), self.imported.app_hash.as_slice());
        let mut cursor = FLOOR;
        let mut opened_at = FLOOR;
        let mut restarts = 0;
        let mut failure: Option<Failure> = None;
        let mut pending = None;
        let mut discarded: Option<Staged> = None;
        let mut rows = vec![];
        let mut statuses = vec![];
        for (i, &step) in steps.iter().enumerate() {
            app.l1().state().calls.clear();
            if let Some(failed) = &failure &&
                matches!(step, 2 | 5)
            {
                // Separate each intervening event from the failed poll. Resetting
                // the deadline here must be visible at the original retry time.
                failed.intervening_event().await;
            }
            match step {
                1 if i == 0 => {}
                2 if pending.is_none() => {
                    if let Some(old) = discarded.take() {
                        // Replay the original decision, never a block rebuilt from the EL.
                        let (staged, _) =
                            Staged::finalize(&mut app, old.request.clone()).await.unwrap();
                        assert_eq!(staged, old);
                        staged.commit(&mut app).await.unwrap();
                    } else {
                        run_blocks(&mut app, &self.peer.above(cursor)[..1]).await;
                    }
                    cursor += 1;
                }
                14 if pending.is_none() => {
                    let (request, expected) = &self.peer.above(cursor)[0];
                    let (staged, reply) =
                        Staged::finalize(&mut app, request.clone()).await.unwrap();
                    assert_eq!(&reply, expected);
                    pending = Some(staged);
                }
                15 => {
                    pending.take().expect("missing FinalizeBlock").commit(&mut app).await.unwrap();
                    cursor += 1;
                }
                3 | 4 | 6 | 9 | 10 => {
                    if let Some(failed) = failure.take() {
                        // These histories omit the idle interval between attempts.
                        if matches!(mode, 62 | 66 | 75) &&
                            matches!(step, 3 | 6) &&
                            steps[i - 1] == 6
                        {
                            assert_eq!(failed.delay, MATCHED_RETRY);
                            advance(MATCHED_RETRY).await;
                        }
                        assert_eq!(failed.at.elapsed(), failed.delay);
                    }
                    failure = self.poll(&mut app, step, pin).await;
                }
                12 | 13 if pin < tip => {
                    self.poll_across_finality(&mut app, step, pin).await;
                    pin += 1;
                }
                5 if pin < tip => {
                    // External finality changes independently of the trust worker.
                    pin = tip;
                    app.l1().set_finalized(pin);
                }
                7 | 8 => failure.as_ref().unwrap().boundary(&mut app, step).await,
                11 => {
                    assert_eq!(pending.is_some(), matches!(mode, 77..=80));
                    app = self.restart(app, dir.path(), opened_at).await;
                    if let Some(old) = pending.take() {
                        old.check_reopened(&app);
                        assert_eq!(steps.get(i + 1), Some(&2));
                        discarded = Some(old);
                    }
                    opened_at = cursor;
                    restarts += 1;
                    if let Some(failed) = failure.take() {
                        // The fresh process polls before the old retry deadline.
                        assert!(failed.at.elapsed() < failed.delay);
                    }
                }
                _ => panic!("unexpected action {step}"),
            }
            let reply = query(&mut app, "/status").await;
            let (status, root) = if let Some(staged) = &pending {
                let seen = info(&mut app).await.unwrap();
                assert_eq!(seen.last_block_height.value(), cursor);
                assert_eq!(
                    seen.last_block_app_hash.as_bytes(),
                    staged.before.parent.hash.as_slice()
                );
                staged.check(&app);
                self.check_committed(&app, cursor, pin, tip, &reply)
            } else {
                self.check_status(&app, cursor, pin, tip, &reply)
            };
            if matches!(step, 5 | 7 | 8) {
                assert!(app.l1().calls().is_empty());
            }
            if let Some(failed) = &failure {
                assert!(status.trust_reason.as_deref().unwrap().contains(failed.reason));
            }
            let published = self.published_height(dir.path(), opened_at);
            let mut row = [0; 10];
            row[..2].copy_from_slice(&[mode, step]);
            row[2..].copy_from_slice(&fields(&status, root, tip, published));
            rows.push(row);
            statuses.push(status);
        }
        assert_eq!((cursor, pin), (S, tip));
        assert_eq!(restarts, expected_restarts);
        assert!(failure.is_none() && pending.is_none() && discarded.is_none());
        if matches!(mode, 77..=84) {
            // Only decisions above the reopened height were sent to the EL again.
            let payloads: Vec<_> = app
                .engine()
                .calls()
                .into_iter()
                .filter_map(|call| match call {
                    EngineCall::NewPayload(hash) => Some(hash),
                    _ => None,
                })
                .collect();
            let suffix: Vec<_> = self
                .peer
                .above(opened_at)
                .iter()
                .map(|(_, reply)| B256::from_slice(reply.app_hash.as_bytes()))
                .collect();
            assert_eq!(payloads, suffix);
        }
        if matches!(mode, 8 | 17 | 20 | 27 | 34 | 36 | 43 | 45..=51 | 54 | 61 | 62 | 64 | 66..=72 | 75 | 81..=86)
        {
            assert_eq!(
                worker::replay(self, steps, initial, initial_info).await,
                statuses,
                "mode {mode}"
            );
        }
        rows
    }

    fn check_status(
        &self,
        app: &Node,
        cursor: u64,
        pin: u64,
        tip: u64,
        reply: &response::Query,
    ) -> (Status, TrustRoot) {
        assert!(app.pending.is_none());
        self.check_committed(app, cursor, pin, tip, reply)
    }

    fn check_committed(
        &self,
        app: &Node,
        cursor: u64,
        pin: u64,
        tip: u64,
        reply: &response::Query,
    ) -> (Status, TrustRoot) {
        assert_eq!(reply.code, Code::Ok, "{}", reply.log);
        let status: Status = serde_json::from_slice(&reply.value).unwrap();
        assert_eq!(app.status().as_ref(), Some(&status));
        let saved = app.store.load().unwrap().unwrap();
        assert_eq!(app.state(), Some(&saved));
        assert!(app.store.fatal_evidence().unwrap().is_none());
        assert_eq!(
            (reply.height.value(), status.head, saved.last_height),
            (cursor, cursor, cursor)
        );
        assert_eq!(status.generation, 0);
        assert_eq!(
            (status.anchor, saved.anchor.hash),
            (self.fx.genesis.l1_0, self.fx.l1_header.hash())
        );
        // Capture both heights from the app store. The launcher file is session-specific.
        let root = saved.trust_root.unwrap();
        assert_eq!(root, self.imported);
        let floor = app.store.load_at(root.height).unwrap().unwrap();
        assert_eq!((floor.last_height, floor.parent.hash), (root.height, root.app_hash));
        assert_eq!(saved.parent.hash, self.peer.app.engine().state().chain[&cursor].hash_slow());
        assert_eq!(saved.parent.hash, app.engine().state().chain[&cursor].hash_slow());
        assert_eq!(
            saved.last_comet_hash,
            if cursor == root.height { B256::ZERO } else { self.peer.comet_hash(cursor) }
        );
        assert_eq!(app.l1().state().finalized, pin);
        if let Some(t) = &status.trust_target {
            // Between polls a historical target still names its original L1 block.
            let at = t.l1_number;
            assert!((tip - 1..=pin).contains(&at));
            assert_eq!(t.l1_hash, self.l1.state().headers[&at].hash());
            assert_eq!(t.height, self.checkpoint(at));
            assert_eq!((t.inbox, t.generation), (self.fx.params.inbox, 0));
            assert_eq!(t.hash, self.peer.app.engine().state().chain[&t.height].hash_slow());
            if let Some(id) = t.comet_hash {
                assert_eq!(id, self.peer.comet_hash(t.height));
            }
            if status.trust_phase == TrustPhase::Ready {
                // The reported landing may be older than the committed head.
                assert!(status.head >= t.height);
                let committed = app.store.load_at(t.height).unwrap().unwrap();
                assert_eq!(t.hash, committed.parent.hash);
                assert_eq!(t.comet_hash, Some(committed.last_comet_hash));
            }
        }
        (status, root)
    }
}
