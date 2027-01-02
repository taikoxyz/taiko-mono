//! Join two stock Comet executions at the last actual generation-zero block.
use super::*;
use crate::{
    GenesisDoc,
    app::start::{GENESIS_FILE, TRUST_ROOT_FILE},
    committee::SignerSource,
    config::SwitchConfig,
    envelope::EtnaEnvelope,
    fallback::getFallbackKeysCall,
    generation::RecoveryStart,
    rules,
    server::{AbciHandler, serve_with},
    store::{AppState, FallbackReason},
    switch::{IMPLEMENTATION_SLOT, l2_signal_service_address},
    test_utils::{RECOVERY_MAX_ANCHOR_AGE, fallback_list, inbox_words_state, test_options},
};
use alloy_primitives::Address;
use alloy_sol_types::SolCall;
use etna_core::staking::snapshot_slots;
use serde_json::{Value, json};
use std::{path::Path, sync::Arc, time::Duration};
use tokio::{process::Command, sync::oneshot, time::timeout};

pub(super) const START: u64 = 120;
const RECOVERY: u64 = 100;
const MILLI: u64 = 100_000_000;

struct Checkpoint {
    engine: MockEngine,
    height: u64,
    hash: B256,
    comet: B256,
    chain_id: String,
}

// Recovery starts a new generation without rewriting the previous landing.
pub(super) fn mark_recovery(words: &mut Vec<(B256, U256)>, height: u64, at: u64, keys: B256) {
    words.push((inbox::slot(inbox::RECOVERY_GENERATION), U256::from(1)));
    words.extend(inbox::generation_slots(1).into_iter().zip([
        U256::from(height),
        U256::from(at),
        U256::from(Fixture::l1_timestamp(at)),
        keys.into(),
        U256::from(RECOVERY_MAX_ANCHOR_AGE),
    ]));
}

// The landing precedes the generation record. Preserve its original
// parent and generation across the recovery and the new anchor.
fn inputs(fx: &Fixture, prior: Option<&Checkpoint>, mode: u64) -> (MockL1, MockEngine, u64) {
    let l1 = fx.l1();
    let mut facts = fx.inbox.clone();
    facts.min_total_stake = U256::from(7000 * MILLI);
    let first = fx.genesis.l1_0 + 1;
    fx.advance_l1(&l1, first, &facts);
    let Some(c) = prior else { return (l1, fx.engine(), first) };
    let el = c.engine.state().chain[&c.height].clone();
    assert_eq!(el.hash_slow(), c.hash);
    let extra = rules::decode_extra_data(&el.extra_data).unwrap();
    assert_eq!((extra.generation, extra.miss_bitmap), (0, 8));
    assert_ne!(c.comet, B256::ZERO);
    facts.last_checkpoint_height = c.height;
    facts.last_checkpoint_hash = c.hash;
    facts.last_checkpoint_comet_hash = c.comet;
    let mut words = facts.slots();
    // The fixture default assumes a six-block landing. Here the range
    // starts at START for every checkpoint height.
    words.push((inbox::landing_record_slots(c.height)[0], U256::from(START)));
    let insert = |n, words| {
        l1.insert_block(
            l1_header(n, Fixture::l1_timestamp(n)),
            inbox_words_state(fx.params.inbox, words),
        )
    };
    insert(RECOVERY - 1, words.clone());
    // At c=127 the new record names a different pair. By the time
    // the app starts, the live list has already moved back.
    let keys = if c.height == 127 { fallback_list(&[2, 6]) } else { fx.fallback_keys.clone() };
    mark_recovery(&mut words, c.height, RECOVERY, keys.hash());
    let mut at_recovery = words.clone();
    at_recovery.push((inbox::slot(inbox::FALLBACK_KEYS_HASH), keys.hash().into()));
    let at = insert(RECOVERY, at_recovery);
    l1.state().call_answers_at.insert(at.hash(), keys.abi_encode().into());
    // The two executions from the same checkpoint differ only at the
    // new anchor. The snapshot holds 10.5 while live stake is 11.
    if c.height == 127 {
        let minimum = if mode == 4 { 10_501 } else { 10_500 };
        words.push((inbox::slot(inbox::MIN_TOTAL_STAKE), U256::from(minimum * MILLI)));
    }
    insert(RECOVERY + 10, words);
    l1.set_finalized(RECOVERY + 10);
    (l1, c.engine.reopen(), RECOVERY + 10)
}

// A nonzero Etna start needs the last Unzen block, the checkpoint's
// state root and both built-in implementations on the own EL.
pub(super) fn supply_start(fx: &Fixture, l1: &MockL1, engine: &MockEngine) {
    let config = fx.params.switch.as_ref().unwrap();
    let start = fx.el_chain.last().unwrap();
    assert_eq!(start.number, START);
    l1.plant_start_checkpoint(
        fx.params.inbox,
        Address::with_last_byte(0x57),
        START,
        (START, start.state_root),
    );
    l1.state().unzen_finalized_hash = Some((config.unzen_inbox, fx.genesis.genesis_hash));
    for (proxy, implementation) in [
        (l2_signal_service_address(fx.params.l2_chain_id), config.signal_service_implementation),
        (fx.params.staking, config.staking_implementation),
    ] {
        engine.set_storage(
            fx.genesis.genesis_hash,
            proxy,
            IMPLEMENTATION_SLOT,
            U256::from_be_bytes(implementation.into_word().0),
        );
    }
}

pub(super) fn published(app: &Node) -> GenesisDoc {
    let dir = app.store.start_dir();
    assert!(!dir.join(TRUST_ROOT_FILE).try_exists().unwrap());
    let raw = std::fs::read(dir.join(GENESIS_FILE)).expect("published generation genesis");
    let doc: GenesisDoc = serde_json::from_slice(&raw).unwrap();
    assert_eq!(app.store.load_original_genesis().unwrap().as_ref(), Some(&doc));
    doc
}

pub(super) async fn boot(
    l1: MockL1,
    engine: MockEngine,
    params: ChainParams,
    store: Store,
) -> Node {
    let mut app =
        timeout(Duration::from_secs(5), Node::open(l1, engine, params, store, test_options()))
            .await
            .expect("start decision timed out")
            .unwrap();
    app.align_startup().await.unwrap();
    assert!(!app.trust.is_ready() && app.trust.target.is_none());
    app
}

async fn startup_status(app: &mut Node, head: u64, phase: &str) -> Value {
    let answer = query(app, "/status").await;
    assert_eq!(answer.code, tendermint::abci::Code::Ok);
    let status = serde_json::from_slice::<Value>(&answer.value).unwrap();
    assert_eq!(status["head"], head);
    assert_eq!(status["trust_phase"], phase);
    status
}

async fn open(
    fx: &Fixture,
    prior: Option<&Checkpoint>,
    mode: u64,
    dir: &Path,
) -> (Node, GenesisDoc, [Value; 2]) {
    let (l1, engine, tip) = inputs(fx, prior, mode);
    if prior.is_none() {
        supply_start(fx, &l1, &engine);
    }
    let mut app = boot(l1, engine, fx.params.clone(), Store::new(dir.to_owned())).await;
    let frontier = app.own_anchor(tip).await.unwrap();
    let doc = published(&app);
    let state = app.state().unwrap();
    let origin = prior.map_or((START, fx.genesis.genesis_hash), |c| (c.height, c.hash));
    assert_eq!((state.last_height, state.parent.hash), origin);
    assert_eq!(state.generation, u64::from(prior.is_some()));
    assert_eq!(state.last_comet_hash, B256::ZERO);
    assert_eq!(doc.app_hash, alloy_primitives::hex::encode_upper(origin.1));
    assert_eq!(doc.chain_id, state.chain_id);
    if let Some(c) = prior {
        assert_ne!(doc.chain_id, c.chain_id);
    }
    let expected = if prior.map(|c| c.height) == Some(127) { [2, 6] } else { [1, 2] };
    assert_eq!(state.next_validators, snapshot::expected_fallback(&expected));
    assert_eq!(state.anchor.inbox.fallback_keys_hash, fallback_list(&expected).hash());
    assert_eq!(frontier.inbox.fallback_keys_hash, fx.fallback_keys.hash());
    // The start alone is insufficient. Check the fork time at the
    // latest finalized L1 point even after a landing has settled S.
    let unready = startup_status(&mut app, origin.0, "acquiring").await;
    assert!(unready["trust_target"].is_null());
    app.refresh_trust().await.unwrap();
    assert!(!app.trust.is_ready());
    assert!(
        app.trust.reason.as_deref().is_some_and(|why| why.contains("fork time is unavailable"))
    );
    let catching = startup_status(&mut app, origin.0, "catching_up").await;
    app.l1().state().etna_fork_time =
        Some((fx.params.inbox, fx.params.switch.as_ref().unwrap().fork_timestamp));
    app.refresh_trust().await.unwrap();
    assert!(app.trust.is_ready(), "{:?}", app.trust.reason);
    let target = app.trust.target.as_ref().unwrap();
    assert_eq!((target.l1_number, target.l1_hash), (tip, frontier.hash));
    assert_eq!(target.generation, u64::from(prior.is_some()));
    assert_eq!((target.height, target.hash), origin);
    assert_eq!(target.comet_hash, Some(prior.map_or(B256::ZERO, |c| c.comet)));
    assert_eq!(catching["trust_target"], serde_json::to_value(target).unwrap());
    (app, doc, [unready, catching])
}

// Restart the application after it commits the first recovery block.
// Keep the Comet executor and the EL database. Acquire trust afresh.
async fn resume(node: &mut Node) {
    let original = published(node);
    let l1 = MockL1::default();
    *l1.state() = std::mem::take(&mut *node.l1().state());
    let mut fresh = boot(l1, node.engine().reopen(), node.params.clone(), node.store.clone()).await;
    assert_eq!(published(&fresh), original);
    assert_eq!(fresh.state(), node.state());
    assert!(fresh.pending.is_none() && fresh.verdicts.0.is_empty());
    fresh.refresh_trust().await.unwrap();
    assert!(fresh.trust.is_ready(), "{:?}", fresh.trust.reason);
    assert_eq!(fresh.trust.target, node.trust.target);
    *node = fresh;
}

struct Storage {
    history: snapshot::History,
    slot: B256,
    seats: Vec<(u64, u64)>,
}

// The lists are local caches outside AppHash. Encode their contents,
// including key identity, and compare every other field verbatim.
fn cached(state: &AppState) -> u64 {
    let mut mask = 0u64;
    for (hash, keys) in &state.fallback_keys {
        assert_eq!(*hash, keys.hash());
        mask |= if *keys == fallback_list(&[1, 2]) {
            1
        } else {
            assert_eq!(*keys, fallback_list(&[2, 6]));
            2
        };
    }
    mask
}

fn compare_states(warm: &AppState, cold: &AppState) -> [u64; 2] {
    let mut expected = cold.clone();
    let live = fallback_list(&[1, 2]);
    assert_eq!(warm.anchor.inbox.fallback_keys_hash, live.hash());
    expected.fallback_keys.insert(live.hash(), live);
    assert_eq!(warm, &expected);
    [cached(warm), cached(cold)]
}

// The generation list comes from R. The current list comes from
// the later anchor, once, even if the application reopens.
fn check_lists(node: &Node, needs_live: bool) {
    let read = |hash| L1Call::CallAt {
        address: node.params.inbox,
        input: getFallbackKeysCall {}.abi_encode().into(),
        hash,
    };
    let mut expected = vec![read(node.l1().state().headers[&RECOVERY].hash())];
    if needs_live {
        expected.push(read(node.l1().state().headers[&(RECOVERY + 10)].hash()));
    }
    assert_eq!(fallback::list_calls(node.l1()), expected);
}

struct Pair {
    app: Node,
    cold: Node,
    recovery: Option<RecoveryStart>,
    storage: Arc<Storage>,
    end: u64,
    rows: Vec<[u64; 7]>,
    done: Option<oneshot::Sender<(Checkpoint, Vec<[u64; 7]>)>>,
    reads: [usize; 2],
}

impl Pair {
    async fn execute(&mut self, req: request::FinalizeBlock) -> Result<Response, AbciError> {
        assert!(self.app.trust.is_ready() && self.cold.trust.is_ready());
        let h = req.height.value();
        let before = self.app.state().unwrap().clone();
        assert_eq!(before.last_height + 1, h);
        assert!(self.app.verdicts.get(&req.hash).is_some());
        assert!(self.cold.verdicts.get(&req.hash).is_none());
        let [tx] = req.txs.as_slice() else { panic!("expected one envelope") };
        let env = EtnaEnvelope::decode(tx).unwrap();
        let header = &env.block.header;
        assert_eq!((header.number, header.parent_hash), (h, before.parent.hash));
        let extra = rules::decode_extra_data(&header.extra_data).unwrap();
        let bitmap = u64::try_from(extra.miss_bitmap).unwrap();
        let hash = header.hash_slow();
        let words = &self.storage.history[&h].words;
        let (step, seat) = self.storage.seats[(h - START - 1) as usize];
        assert_eq!(step, h);
        for node in [&self.app, &self.cold] {
            node.engine().set_staking_words(hash, node.params.staking, words);
            node.engine().set_storage(
                hash,
                node.params.staking,
                self.storage.slot,
                U256::from(seat),
            );
        }
        let id = B256::from_slice(req.hash.as_bytes());
        let out = self.app.handle(Request::FinalizeBlock(req.clone())).await?;
        let replayed = self.cold.handle(Request::FinalizeBlock(req)).await?;
        let Response::FinalizeBlock(ref result) = out else { panic!("missing response") };
        let Response::FinalizeBlock(other) = replayed else { panic!("missing cold response") };
        assert_eq!(result.validator_updates, other.validator_updates);
        assert_eq!(result.app_hash, other.app_hash);
        assert_eq!(result.app_hash.as_bytes(), hash.as_slice());
        let next = self.app.pending.as_ref().unwrap();
        let [warm, cold] = compare_states(next, self.cold.pending.as_ref().unwrap());
        assert_eq!(next.recovery, self.recovery, "pending recovery record at {h}");
        assert_eq!((next.parent.hash, next.last_comet_hash), (hash, id));
        assert_eq!(next.generation, extra.generation);
        assert_eq!(next.signers.next, Some(before.signers.after));
        let after = &next.signers.after;
        let minimum = next.anchor.inbox.min_total_stake;
        assert_eq!(after.total_stake, Some(words.total_stake));
        assert_eq!(after.min_total_stake, Some(minimum));
        let below = words.total_stake < minimum;
        if below {
            assert_eq!(after.source, SignerSource::Fallback);
            assert_eq!(after.snapshot_height, None);
            assert_eq!(after.fallback_reason, Some(FallbackReason::BelowMinTotalStake));
            assert_eq!(after.fallback_keys_hash, Some(next.anchor.inbox.fallback_keys_hash));
        } else {
            assert_eq!(after.source, SignerSource::Candidate);
            assert_eq!(after.snapshot_height, Some(h));
            assert_eq!(after.fallback_reason, None);
        }
        if self.recovery.as_ref().map(|r| r.height) == Some(127) {
            assert_eq!(next.anchor.number, RECOVERY + 10);
            assert_eq!(next.anchor.hash, self.app.l1().state().headers[&(RECOVERY + 10)].hash());
            check_lists(&self.app, true);
            check_lists(&self.cold, below);
        }
        let delta = super::super::finalize::updates_of(result);
        snapshot::check_updates(&before.next_validators, &next.next_validators, &delta);
        // The expected slot comes from Solidity. Check every live lookup
        // against the hash of the parent, even if its value never changes.
        let slots = snapshot_slots();
        for (i, node) in [&self.app, &self.cold].into_iter().enumerate() {
            let calls = node.engine().calls();
            let mut read = false;
            for call in &calls[self.reads[i]..] {
                if let EngineCall::StorageAt { address, slots: keys, hash: at } = call {
                    if keys.iter().all(|key| slots.contains(key)) {
                        continue
                    }
                    assert_eq!(*address, node.params.staking);
                    assert_eq!(*at, before.parent.hash);
                    assert_eq!(keys.as_slice(), [self.storage.slot]);
                    read = true;
                }
            }
            assert_eq!(read, bitmap != 0, "key lookup at {h} by node {i}");
            self.reads[i] = calls.len();
        }
        let threshold = u64::try_from(minimum).unwrap();
        assert_eq!(threshold % MILLI, 0);
        self.rows.push([
            h,
            extra.generation,
            bitmap,
            delta.len() as u64,
            warm,
            cold,
            threshold / MILLI,
        ]);
        Ok(out)
    }
}

impl AbciHandler for Pair {
    async fn handle_request(&mut self, req: Request) -> Result<Response, AbciError> {
        match req {
            Request::InitChain(ref init) => {
                self.cold.handle(Request::InitChain(init.clone())).await?;
                self.app.handle(req).await
            }
            Request::FinalizeBlock(block) => self.execute(block).await,
            Request::Commit => {
                self.cold.handle(Request::Commit).await?;
                let reply = self.app.handle(Request::Commit).await?;
                let state = self.app.state().unwrap();
                let committed = compare_states(state, self.cold.state().unwrap());
                assert_eq!(state.recovery, self.recovery, "committed recovery record");
                assert_eq!(&self.rows.last().unwrap()[4..6], &committed);
                for node in [&self.app, &self.cold] {
                    assert_eq!(node.store.load().unwrap().as_ref(), node.state());
                }
                if state.last_height == self.end {
                    let cut = Checkpoint {
                        engine: self.app.engine().reopen(),
                        height: self.end,
                        hash: state.parent.hash,
                        comet: state.last_comet_hash,
                        chain_id: state.chain_id.clone(),
                    };
                    assert!(
                        self.done
                            .take()
                            .unwrap()
                            .send((cut, std::mem::take(&mut self.rows)))
                            .is_ok()
                    );
                } else if state.generation == 1 && self.rows.len() == 1 {
                    for (i, node) in [&mut self.app, &mut self.cold].into_iter().enumerate() {
                        resume(node).await;
                        self.reads[i] = node.engine().calls().len();
                    }
                }
                Ok(reply)
            }
            _ => self.app.handle(req).await,
        }
    }
}

async fn run(
    fx: &Fixture,
    prior: Option<&Checkpoint>,
    mode: u64,
    storage: Arc<Storage>,
    home: &Path,
) -> (Checkpoint, Vec<[u64; 17]>) {
    let generation = u64::from(prior.is_some());
    let end = if generation == 1 {
        132
    } else if mode == 4 {
        127
    } else {
        125 + mode
    };
    let root = tempfile::tempdir().unwrap();
    let (app, doc, [unready, catching]) = open(fx, prior, mode, &root.path().join("app")).await;
    let (cold, other, _) = open(fx, prior, mode, &root.path().join("cold")).await;
    assert_eq!(doc, other);
    // Both paths could agree on a shifted checkpoint. Compare each
    // against the earlier execution and the fixed generation record.
    let recovery = prior.map(|c| RecoveryStart {
        generation: 1,
        height: c.height,
        l1_number: RECOVERY,
        el_hash: c.hash,
        comet_hash: c.comet,
        fallback_keys_hash: fallback_list(if c.height == 127 { &[2, 6] } else { &[1, 2] }).hash(),
        max_anchor_age: RECOVERY_MAX_ANCHOR_AGE,
    });
    for node in [&app, &cold] {
        assert_eq!(node.state().unwrap().recovery, recovery);
    }
    let genesis = app.store.start_dir().join(GENESIS_FILE);
    let (done, mut finished) = oneshot::channel();
    // The switch checks have already read both implementation slots.
    // Only classify storage lookups made by the following blocks.
    let reads = [app.engine().calls().len(), cold.engine().calls().len()];
    let handler = Pair { app, cold, recovery, storage, end, rows: vec![], done: Some(done), reads };
    let address = abci_address();
    let input = root.path().join("case.json");
    std::fs::write(
        &input,
        json!({
            "mode": mode, "generation": generation, "socket": address, "genesis": genesis,
            "home": home, "previous": prior.map_or("", |c| c.chain_id.as_str()),
            "unready": unready, "catching": catching,
        })
        .to_string(),
    )
    .unwrap();
    let command = async {
        wait_abci(&address).await;
        Command::new("./etna-restart.test")
            .args(["-test.run=^TestEtnaGeneration$", "-test.v", "-test.timeout=35s"])
            .env("ETNA_GENERATION_INPUT", input)
            .kill_on_drop(true)
            .output()
            .await
            .unwrap()
    };
    let output = tokio::select! {
        stop=serve_with(handler,&address,|msg:&str| panic!("{msg}"))=>panic!("ABCI stopped: {stop:?}"),
        result=timeout(Duration::from_secs(45),command)=>result.expect("generation timeout"),
    };
    let stdout = String::from_utf8(output.stdout).unwrap();
    assert!(
        output.status.success() && stdout.contains("--- PASS: TestEtnaGeneration "),
        "generation {generation} mode {mode}: {stdout} {}",
        String::from_utf8_lossy(&output.stderr)
    );
    let (cut, headers) = finished.try_recv().unwrap();
    let lines: Vec<_> = stdout.lines().filter_map(|line| line.strip_prefix("COMET ")).collect();
    assert_eq!(lines.len(), 1);
    let sets: Vec<[u64; 11]> = serde_json::from_str(lines[0]).unwrap();
    assert_eq!(sets.len(), headers.len());
    let rows = headers
        .into_iter()
        .zip(sets)
        .map(
            |(
                [h, g, bitmap, count, warm, cold, minimum],
                [
                    step,
                    signing,
                    following,
                    queued,
                    updates,
                    waiting,
                    catching,
                    ready,
                    before,
                    after,
                    old,
                ],
            )| {
                assert_eq!((h, g, count), (step, generation, updates));
                [
                    mode, h, g, bitmap, signing, following, queued, updates, warm, cold, minimum,
                    waiting, catching, ready, before, after, old,
                ]
            },
        )
        .collect();
    (cut, rows)
}

#[tokio::test]
#[ignore = "requires the contract observations and stock launcher staged by generation.py"]
async fn replay() {
    let mut fx = Fixture::build(GenesisSpec { genesis_height: START, ..GenesisSpec::new(2) });
    fx.params.switch = Some(SwitchConfig {
        unzen_inbox: Address::with_last_byte(0x54),
        fork_timestamp: fx.el_chain.last().unwrap().timestamp + 1,
        signal_service_implementation: Address::with_last_byte(0x55),
        staking_implementation: Address::with_last_byte(0x56),
    });
    let inputs: Vec<(u64, B256, Vec<(u64, u64)>)> =
        serde_json::from_slice(&std::fs::read("seat-words.json").unwrap()).unwrap();
    let samples = snapshot::read_samples(1..=4, 121..=132);
    assert_eq!(samples.len(), inputs.len());
    let mut baseline = None;
    for ((mode, history), (case, slot, seats)) in samples.into_iter().zip(inputs) {
        assert_eq!((mode, history.len()), (case, seats.len()));
        let storage = Arc::new(Storage { history, slot, seats });
        let home = tempfile::tempdir().unwrap();
        let (cut, mut rows) = run(&fx, None, mode, storage.clone(), home.path()).await;
        if mode == 2 {
            baseline = Some((cut.hash, cut.comet));
        } else if mode == 4 {
            assert_eq!(baseline, Some((cut.hash, cut.comet)));
        }
        let (_, suffix) = run(&fx, Some(&cut), mode, storage, home.path()).await;
        rows.extend(suffix);
        println!("ETNA {}", serde_json::to_string(&rows).unwrap());
    }
}
