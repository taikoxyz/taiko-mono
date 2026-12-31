//! Continue all three recovered stores through the first four G1 consensus heights.
use super::*;
use crate::{
    AppState,
    app::start::GENESIS_FILE,
    committee::SignerSource,
    envelope::EtnaEnvelope,
    key::ConsensusKey,
    rules,
    server::{AbciHandler, serve_with},
    store::FallbackReason,
    test_utils::{init_chain_request, test_key},
};
use etna_core::staking::{StakingWords, snapshot_slots};
use std::{
    fs,
    sync::{Arc, Mutex},
    time::Duration,
};
use tendermint::{abci::types::BlockSignatureInfo, block::BlockIdFlag};
use tokio::{process::Command, task::JoinSet, time::timeout};

const CHECKPOINT: u64 = 126;
const FIRST: u64 = 127;
const EPOCH_BOUNDARY: u64 = 128;
const LAST: u64 = 130;
const UNIT: u64 = 1_000_000_000;
pub(super) const MINIMUM: u64 = 3 * UNIT + 2;

// The Go genesis state starts from the published document, so it
// requires an InitChain response without any overrides.
pub(super) fn check_init(reply: &response::InitChain, parent: B256) {
    assert_eq!(reply.app_hash.as_bytes(), parent.as_slice());
    assert!(reply.consensus_params.is_none());
    assert!(reply.validators.is_empty());
}

// Independent of Forge and of the client's candidate decoder. The
// generation change at 127 and epoch boundary at 128 are both full stores.
fn seats(mode: u64, h: u64) -> Vec<(ConsensusKey, u64)> {
    let first = match (mode, h) {
        (0, _) | (3, FIRST) => return vec![],
        (1 | 3, _) | (4, EPOCH_BOUNDARY..) => 2,
        (2, _) | (4, FIRST) => 1,
        _ => panic!("unexpected mode {mode} at {h}"),
    };
    let mut members = vec![(test_key(first), 1), (test_key(3), 2)];
    members.sort();
    members
}

fn check_sample(h: u64, sample: &snapshot::Sample, members: &[(ConsensusKey, u64)]) {
    assert_eq!(sample.success, 1);
    assert_eq!(sample.full, h.min(EPOCH_BOUNDARY));
    let words = &sample.words;
    assert_eq!(words.snapshot_height, U256::from(h));
    let total: u64 = members.iter().map(|(_, power)| power * UNIT + 1).sum();
    assert_eq!(words.total_stake, U256::from(total));
    assert_eq!(total, if members.is_empty() { 0 } else { MINIMUM });
    check_records(words, members);
}

// Check both words of every occupied seat, including the packed power.
// Seats can be sparse. Their physical order does not set voting order.
pub(super) fn check_records(words: &StakingWords, members: &[(ConsensusKey, u64)]) {
    let mut expected: Vec<_> = members
        .iter()
        .map(|&(key, power)| {
            [
                U256::from_be_bytes(key.x().0),
                U256::from(key.prefix()) | (U256::from(power) << 8usize),
            ]
        })
        .collect();
    let mut occupied: Vec<_> =
        words.records.iter().copied().filter(|pair| *pair != [U256::ZERO; 2]).collect();
    expected.sort();
    occupied.sort();
    assert_eq!(occupied, expected);
}

pub(super) fn code(state: &AppState) -> u64 {
    let keys = [test_key(1), test_key(2), test_key(3)];
    state
        .next_validators
        .iter()
        .map(|(key, power)| {
            assert!((1..=2).contains(power));
            let i = keys.iter().position(|k| k == key).unwrap();
            power << (2 * i)
        })
        .sum()
}

fn trusted(app: &Node) {
    assert!(app.trust.is_ready(), "{:?}", app.trust.reason);
    let target = app.trust.target.as_ref().unwrap();
    let recovery = app.state().unwrap().recovery.as_ref().unwrap();
    let pin = app.l1().state().finalized;
    assert_eq!((target.generation, target.height, target.l1_number), (1, CHECKPOINT, pin));
    assert_eq!(target.l1_hash, app.l1().state().headers[&pin].hash());
    assert_eq!((target.hash, target.comet_hash), (recovery.el_hash, Some(recovery.comet_hash)));
}

// Recreate the app, own-L1 wrapper and mock EL from durable data. As in
// Comet's handshake, a start without a G1 commit reports zero and takes
// InitChain again. A later restart reports the actual persisted height.
async fn reopen(app: &mut Node, cut: u64) {
    let disk = app.store.load().unwrap().unwrap();
    let genesis = generation::published(app);
    assert_eq!(app.state(), Some(&disk));
    assert_eq!(disk.last_height, cut);
    assert!(app.pending.is_none());
    let l1 = MockL1::default();
    *l1.state() = std::mem::take(&mut *app.l1().state());
    *app = generation::boot(l1, app.engine().reopen(), app.params.clone(), app.store.clone()).await;
    assert_eq!(app.state(), Some(&disk));
    assert_eq!(generation::published(app), genesis);
    assert!(app.pending.is_none() && app.verdicts.0.is_empty());
    let status = info(app).await.unwrap();
    if cut == CHECKPOINT {
        assert_eq!(status.last_block_height.value(), 0);
        assert!(status.last_block_app_hash.as_bytes().is_empty());
        let reply = init_chain(app, init_chain_request(&genesis)).await.unwrap();
        check_init(&reply, disk.parent.hash);
    } else {
        assert_eq!(status.last_block_height.value(), cut);
        assert_eq!(status.last_block_app_hash.as_bytes(), disk.parent.hash.as_slice());
    }
    let pin = app.l1().state().finalized;
    read_record(app, false, CHECKPOINT, pin).await.unwrap();
    trusted(app);
}

// The RPC engine requires a canonical block for storage reads. Preloading
// mock words must not let a read at the new hash precede forkchoice.
pub(super) fn check_reads(app: &Node, start: usize, el: B256, records: bool) {
    let calls = app.engine().calls();
    let mut installed = false;
    let mut reads = Vec::new();
    for call in &calls[start..] {
        match call {
            EngineCall::Forkchoice { head, .. } => {
                assert!(!installed);
                assert_eq!(*head, el);
                installed = true;
            }
            EngineCall::StorageAt { address, hash, slots } => {
                assert!(installed, "staking read before forkchoice");
                assert_eq!((*address, *hash), (app.params.staking, el));
                reads.push(slots.as_slice());
            }
            _ => {}
        }
    }
    let slots = snapshot_slots();
    let wanted = [&slots[..2], &slots[2..]];
    assert_eq!(reads, &wanted[..if records { 2 } else { 1 }]);
}

async fn apply(
    app: &mut Node,
    mode: u64,
    history: &snapshot::History,
    req: request::FinalizeBlock,
) -> Result<Response, AbciError> {
    let parent = app.state().unwrap().clone();
    let h = req.height.value();
    assert_eq!(h, parent.last_height + 1);
    let votes = &req.decided_last_commit.votes;
    if h == FIRST {
        assert!(votes.is_empty());
    } else {
        // H-3 decided the signers of H-1. G1 runs its first two
        // heights from the same recovery key list.
        let prior = app.store.load_at((h - 3).max(CHECKPOINT)).unwrap().unwrap();
        assert_eq!(votes.len(), prior.next_validators.len());
        for (key, power) in prior.next_validators {
            let vote =
                votes.iter().find(|v| v.validator.address == key.address().into_array()).unwrap();
            assert_eq!(vote.validator.power.value(), power);
            assert_eq!(vote.sig_info, BlockSignatureInfo::Flag(BlockIdFlag::Commit));
        }
    }
    let [tx] = req.txs.as_slice() else { panic!("expected one G1 envelope") };
    let env = EtnaEnvelope::decode(tx).unwrap();
    let header = &env.block.header;
    let el = header.hash_slow();
    let id = B256::from_slice(req.hash.as_bytes());
    assert_eq!((header.number, header.parent_hash), (h, parent.parent.hash));
    let extra = rules::decode_extra_data(&header.extra_data).unwrap();
    assert_eq!((extra.generation, extra.miss_bitmap), (1, 0));
    let accepted = app.verdicts.get(&req.hash).unwrap();
    assert_eq!(accepted.block.header, *header);
    let anchor = accepted.anchor.clone();
    let members = seats(mode, h);
    let sample = &history[&h];
    check_sample(h, sample, &members);
    let words = &sample.words;
    app.engine().set_staking_words(el, app.params.staking, words);
    let start = app.engine().state().calls.len();
    let out = app.handle(Request::FinalizeBlock(req)).await?;
    let Response::FinalizeBlock(ref result) = out else { unreachable!() };
    let pending = app.pending.as_ref().unwrap();
    assert_eq!(result.app_hash.as_bytes(), el.as_slice());
    assert_eq!(result.tx_results.len(), 1);
    assert_eq!(result.tx_results[0].code, Code::Ok);
    assert_eq!((pending.generation, pending.last_height), (1, h));
    assert_eq!((pending.last_comet_hash, pending.parent.hash), (id, el));
    assert_eq!(pending.recovery, parent.recovery);
    assert_eq!(pending.anchor, anchor);
    assert_eq!(pending.signers.next, Some(parent.signers.after));
    let status = pending.signers.after;
    assert_eq!(status.total_stake, Some(words.total_stake));
    assert_eq!(status.min_total_stake, Some(U256::from(MINIMUM)));
    let expected = if members.is_empty() {
        assert_eq!(status.source, SignerSource::Fallback);
        assert_eq!(status.fallback_reason, Some(FallbackReason::BelowMinTotalStake));
        assert_eq!(status.fallback_keys_hash, Some(pending.anchor.inbox.fallback_keys_hash));
        assert_eq!(status.snapshot_height, None);
        snapshot::expected_fallback(&[1, 2, 3])
    } else {
        assert_eq!(status.source, SignerSource::Candidate);
        assert_eq!(status.snapshot_height, Some(h));
        assert_eq!(status.fallback_reason, None);
        members
    };
    assert_eq!(pending.next_validators, expected);
    snapshot::check_updates(&parent.next_validators, &expected, &finalize::updates_of(result));
    let checkpoint = pending.recovery.as_ref().unwrap().el_hash;
    assert_eq!(pending.anchor.inbox.last_checkpoint_hash, checkpoint);
    assert_eq!(
        successor::NextBlock::writes_since(app, start),
        [EngineCall::Forkchoice { head: el, safe: el, finalized: checkpoint }]
    );
    check_reads(app, start, el, !words.total_stake.is_zero());
    let chain = &app.engine().state().chain;
    assert_eq!(chain.last_key_value(), Some((&h, header)));
    assert_eq!(app.state(), Some(&parent));
    assert_eq!(app.store.load().unwrap().as_ref(), Some(&parent));
    Ok(out)
}

// Record each successful ABCI operation independently of Go's vote sets.
// Rows cover 126..130, with columns for reopen, prepare, process and commit.
struct Peer {
    app: Node,
    bit: u64,
    mode: u64,
    cut: u64,
    pin: u64,
    history: Arc<snapshot::History>,
    events: Arc<Mutex<[[u64; 4]; 5]>>,
}

impl AbciHandler for Peer {
    async fn handle_request(&mut self, req: Request) -> Result<Response, AbciError> {
        let app = &mut self.app;
        let h = app.state().unwrap().last_height + 1;
        if h == EPOCH_BOUNDARY &&
            matches!(&req, Request::PrepareProposal(_) | Request::ProcessProposal(_)) &&
            app.l1().state().finalized == 69
        {
            // Comet votes use the system clock. Advance the timestamp
            // without changing the Inbox or the original recovery record.
            let state = app.l1().state().states[&69].clone();
            app.l1().insert_block(l1_header(self.pin, Fixture::l1_timestamp(self.pin)), state);
            app.l1().set_finalized(self.pin);
        }
        let (height, col, out) = match req {
            Request::Flush => return app.handle(req).await,
            Request::Echo(e) => {
                assert_eq!(e.message, "reopen");
                reopen(app, self.cut).await;
                (h - 1, 0, Response::Echo(response::Echo { message: "ready".into() }))
            }
            Request::PrepareProposal(ref p) => {
                assert_eq!(p.height.value(), h);
                let out = app.handle(req).await?;
                assert!(
                    matches!(&out, Response::PrepareProposal(p) if p.txs.len() == 1),
                    "{:?}",
                    app.halt
                );
                (h, 1, out)
            }
            Request::ProcessProposal(ref p) => {
                assert_eq!(p.height.value(), h);
                let hash = p.hash;
                let start = app.engine().state().calls.len();
                let out = app.handle(req).await?;
                assert!(
                    matches!(out, Response::ProcessProposal(response::ProcessProposal::Accept)),
                    "{:?}",
                    app.halt
                );
                let block = app.verdicts.get(&hash).unwrap();
                assert_eq!(block.anchor.number, if h == FIRST { 69 } else { self.pin });
                assert_eq!(block.anchor.inbox.min_total_stake, U256::from(MINIMUM));
                assert_eq!(
                    block.anchor.hash,
                    app.l1().state().headers[&block.anchor.number].hash()
                );
                assert_eq!(
                    (
                        block.anchor.inbox.recovery_generation,
                        block.anchor.inbox.last_checkpoint_height
                    ),
                    (1, CHECKPOINT)
                );
                assert_eq!(
                    successor::NextBlock::writes_since(app, start),
                    [EngineCall::NewPayload(block.block.header.hash_slow())]
                );
                assert!(app.pending.is_none());
                assert_eq!(app.store.load().unwrap().as_ref(), app.state());
                (h, 2, out)
            }
            Request::FinalizeBlock(p) => return apply(app, self.mode, &self.history, p).await,
            Request::Commit => {
                let pending = app.pending.clone().unwrap();
                let out = app.handle(req).await?;
                assert_eq!(app.state(), Some(&pending));
                assert_eq!(app.store.load().unwrap().as_ref(), Some(&pending));
                assert!(app.pending.is_none() && app.verdicts.0.is_empty());
                (h, 3, out)
            }
            _ => panic!("unexpected G1 request {req:?}"),
        };
        let mask = &mut self.events.lock().unwrap()[(height - CHECKPOINT) as usize][col];
        assert_eq!(*mask & self.bit, 0);
        *mask |= self.bit;
        Ok(out)
    }
}

pub(super) async fn run(
    fx: &Fixture,
    root: &Path,
    nodes: Vec<Node>,
    stores: &[Store],
    mode: u64,
    cut: u64,
    history: Arc<snapshot::History>,
) -> Vec<Vec<u64>> {
    assert_eq!((nodes.len(), stores.len()), (3, 3));
    assert!(matches!(cut, 0 | CHECKPOINT..=LAST));
    let baseline = nodes[0].state().unwrap().clone();
    let genesis = generation::published(&nodes[0]);
    let publications: Vec<_> =
        nodes.iter().map(|node| node.store.start_dir().join(GENESIS_FILE)).collect();
    let old: Vec<_> = stores.iter().map(|store| store.load().unwrap().unwrap()).collect();
    assert_eq!(baseline.genesis.genesis_height, 123);
    assert_eq!(baseline.last_height, CHECKPOINT);
    // The generation record seeds an artificial parent. Only the
    // first proposal's anchor supplies the threshold for the H+2 set.
    assert_eq!(baseline.anchor.inbox.min_total_stake, U256::MAX);
    assert_eq!(genesis.initial_height, FIRST.to_string());
    rules::check_chain_id(&genesis.chain_id, &fx.params, 1).unwrap();
    let recovery_time = nodes[0].l1().state().headers[&69].timestamp();
    assert_eq!(baseline.next_validators, snapshot::expected_fallback(&[1, 2, 3]));
    assert_eq!(baseline.anchor.inbox.fallback_keys_hash, fx.fallback_keys.hash());
    assert_eq!(baseline.signers.next, Some(baseline.signers.after));
    assert_eq!(baseline.signers.after.source, SignerSource::Fallback);
    assert_eq!(baseline.signers.after.fallback_reason, Some(FallbackReason::GenerationStart));
    let ports = [AbciPort::reserve(), AbciPort::reserve(), AbciPort::reserve()];
    let sockets = ports.each_ref().map(AbciPort::address);
    let input = root.join("rollover.json");
    fs::write(
        &input,
        json!({
            "sockets": sockets, "genesis": publications, "mode": mode, "cut": cut,
            "recoveryTime": recovery_time,
            "parentHash": baseline.parent.hash.as_slice(), "oldChain": old[0].chain_id,
        })
        .to_string(),
    )
    .unwrap();
    let pin = successor::fresh_pin(1);
    assert!(pin > 69);
    let events = Arc::new(Mutex::new([[0; 4]; 5]));
    let mut workers = JoinSet::new();
    let mut fresh = Vec::new();
    for (i, (app, port)) in nodes.into_iter().zip(ports).enumerate() {
        trusted(&app);
        assert_eq!(app.state(), Some(&baseline));
        assert_eq!(generation::published(&app), genesis);
        assert_eq!(app.l1().state().headers[&69].timestamp(), recovery_time);
        fresh.push(app.store.clone());
        let peer = Peer {
            app,
            bit: 1 << i,
            mode,
            cut,
            pin,
            history: history.clone(),
            events: events.clone(),
        };
        let addr = port.address();
        drop(port);
        workers.spawn(async move { serve_with(peer, &addr, |msg: &str| panic!("{msg}")).await });
    }
    let drive = async {
        for addr in &sockets {
            wait_abci(addr).await;
        }
        Command::new("./etna-wire.test")
            .args(["-test.run=^TestEtnaRecoveryRollover$", "-test.v", "-test.timeout=25s"])
            .env("ETNA_BALLOT_INPUT", input)
            .kill_on_drop(true)
            .output()
            .await
            .unwrap()
    };
    let output = tokio::select! {
        biased;
        stopped = workers.join_next() => panic!("G1 worker stopped: {stopped:?}"),
        result = timeout(Duration::from_secs(30), drive) => result.expect("G1 consensus timeout"),
    };
    workers.shutdown().await;
    let stdout = String::from_utf8(output.stdout).unwrap();
    assert!(
        output.status.success() &&
            stdout.lines().any(|s| s.starts_with("--- PASS: TestEtnaRecoveryRollover (")),
        "mode {mode} cut {cut}: {stdout} {}",
        String::from_utf8_lossy(&output.stderr),
    );
    let mut lines = stdout.lines().filter_map(|line| line.strip_prefix("ETNA-ROLLOVER "));
    let mut rows: Vec<Vec<u64>> = serde_json::from_str(lines.next().unwrap()).unwrap();
    assert!(lines.next().is_none());
    assert_eq!(rows.len(), 4);
    let events = *events.lock().unwrap();
    let mut reopened = events[0][0];
    assert_eq!(reopened, if cut == CHECKPOINT { 7 } else { 0 });
    for (i, store) in fresh.iter().enumerate() {
        assert_eq!(store.state_heights().unwrap(), (CHECKPOINT..=LAST).collect::<Vec<_>>());
        assert!(store.fatal_evidence().unwrap().is_none());
        assert_eq!(store.load_original_genesis().unwrap().as_ref(), Some(&genesis));
        assert_eq!(store.load_at(CHECKPOINT).unwrap().as_ref(), Some(&baseline));
        assert_eq!(stores[i].load().unwrap().as_ref(), Some(&old[i]));
    }
    let mut parent = baseline;
    for (index, row) in rows.iter_mut().enumerate() {
        let h = index as u64 + FIRST;
        assert_eq!(row.len(), 13);
        assert_eq!(row[0], h);
        let [restart, prepared, processed, committed] = events[index + 1];
        assert_eq!(restart, if h == cut { 7 } else { 0 });
        assert_eq!([prepared, processed, committed], [row[1], 7, 7]);
        reopened |= restart;
        let state = fresh[0].load_at(h).unwrap().unwrap();
        for store in &fresh[1..] {
            assert_eq!(store.load_at(h).unwrap().as_ref(), Some(&state));
        }
        for store in stores {
            if let Some(previous) = store.load_at(h).unwrap() {
                assert_ne!(previous.parent.hash, state.parent.hash);
                assert_ne!(previous.last_comet_hash, state.last_comet_hash);
            }
        }
        assert_eq!(state.signers.next, Some(parent.signers.after));
        let source = match state.signers.after.source {
            SignerSource::Fallback => 1,
            SignerSource::Candidate => 2,
        };
        row.extend([reopened, prepared, processed, committed, code(&parent), code(&state), source]);
        let sample = &history[&h];
        // Split total stake into units and remainder for TLC's integer range.
        let stake = u64::try_from(state.signers.after.total_stake.unwrap()).unwrap();
        row.extend([
            u64::try_from(sample.words.snapshot_height).unwrap(),
            sample.full,
            stake / UNIT,
            stake % UNIT,
        ]);
        parent = state;
    }
    rows
}
