//! Run the real AppService timer between the launcher's signing barriers.
use super::*;
use std::{fs, path::PathBuf, sync::mpsc};
use tokio::time::{Instant, pause, resume};

const MISSED: &str = "finalized endpoint unavailable";
const MISSING_RECORD: &str = "landing record unavailable";

pub(super) struct Clock {
    file: PathBuf,
    start: Option<Instant>,
    hold: Option<mpsc::Sender<()>>,
    record_miss: bool,
    until: u64,
    seconds: u64,
    reads: u64,
    records: Vec<[u64; 3]>,
}

impl Clock {
    pub(super) fn new(root: &Path) -> Self {
        Self {
            file: root.join("worker.json"),
            start: None,
            hold: None,
            record_miss: false,
            until: 0,
            seconds: 0,
            reads: 0,
            records: Vec::new(),
        }
    }

    fn release(&mut self, until: u64) {
        assert_eq!(self.seconds, self.until);
        if self.seconds == 0 {
            // Let Tokio run to the worker's own interval deadline. The
            // launcher and all socket deadlines in Go use real time.
            pause();
        }
        self.until = until;
        self.hold.take();
    }

    pub(super) fn release_exit(&mut self) {
        assert!(if self.record_miss { self.seconds == 1 } else { matches!(self.seconds, 0 | 30) });
        self.release(self.seconds + 1);
    }

    // The worker cannot poll while it handles Echo. Acknowledge completion
    // only on a later request, once all released callbacks actually ran.
    pub(super) fn command(&mut self, app: &Node, action: &str) -> String {
        let (from, to) = match action {
            "retry-failure" | "retry-record" => (0, 1),
            "retry-match" if self.record_miss => (1, 2),
            "retry-wait" => (1, 30),
            "retry-match" => (30, 31),
            _ => panic!("unknown clock command"),
        };
        if self.until == from {
            assert_eq!(app.trust.is_ready(), !self.record_miss);
            if from == 0 {
                self.record_miss = action == "retry-record";
            }
            self.release(to);
        }
        assert_eq!(self.until, to);
        if self.seconds < to {
            return "pending".into();
        }
        if action == "retry-match" {
            self.until = 0;
            self.hold.take();
            resume();
        }
        format!("done-{action}")
    }

    pub(super) async fn tick(&mut self, app: &mut Node, exit: bool) -> Result<(), AbciError> {
        if self.until == 0 {
            return Ok(());
        }
        let start = *self.start.get_or_insert_with(Instant::now);
        assert!(self.seconds < self.until);
        self.seconds += 1;
        assert_eq!(start.elapsed(), Duration::from_secs(self.seconds - 1));
        let miss = self.seconds == 1 && !exit;
        let prior = app.trust.target.clone().unwrap();
        let prior_target = if self.record_miss && !miss { (68, 3, 0) } else { (66, 1, 0) };
        assert_eq!((prior.l1_number, prior.height, prior.generation), prior_target);
        let l1 = app.l1.clone();
        let before = l1.state().calls.len();
        if miss {
            assert!(app.trust.is_ready() && app.trust.reason.is_none());
            if self.record_miss {
                assert_eq!(l1.state().finalized, 68);
                l1.state().proof_fail_slot =
                    Some((inbox::landing_record_slots(3)[0], L1Error::Rpc(MISSING_RECORD.into())));
            } else {
                l1.state().finalized_script.push_back(Err(L1Error::Rpc(MISSED.into())));
            }
        }
        let result = app.refresh_trust().await;
        if self.record_miss && miss {
            l1.state().proof_fail_slot = None;
        }
        assert_eq!(start.elapsed(), Duration::from_secs(self.seconds - 1));
        let calls = &l1.calls()[before..];
        // own_anchor may recheck finality. Count worker turns that actually
        // reach L1, independently of the proposal path.
        self.reads += u64::from(!calls.is_empty());
        let evidence = app.store.fatal_evidence().unwrap();
        let backoff = !self.record_miss && !exit && self.seconds < 31;
        if exit || backoff {
            assert_eq!(app.trust.target.as_ref(), Some(&prior));
        }
        if !backoff {
            assert_eq!(calls.first(), Some(&L1Call::Finalized));
            check_witnesses(app, calls, prior.l1_number, exit);
        }
        if exit {
            assert!(
                matches!(&result, Err(AbciError::SafetyHalt(reason)) if reason.contains(SUPERSEDED))
            );
            assert!(evidence.as_deref().unwrap().contains(SUPERSEDED));
        } else {
            assert!(result.is_ok() && evidence.is_none());
            assert_eq!(app.trust.is_ready(), !(miss && self.record_miss));
            if backoff {
                assert!(app.trust.reason.as_deref().unwrap().contains(MISSED));
                if miss {
                    assert_eq!(calls, [L1Call::Finalized]);
                    assert!(l1.state().finalized_script.is_empty());
                } else {
                    assert!(calls.is_empty());
                }
            } else {
                if miss {
                    assert!(app.trust.reason.as_deref().unwrap().contains(MISSING_RECORD));
                } else {
                    assert!(app.trust.reason.is_none());
                }
                let target = app.trust.target.as_ref().unwrap();
                let pin = l1.state().finalized;
                let height = if pin == 66 { 1 } else { 3 };
                assert!(matches!(pin, 66 | 68));
                assert_eq!((target.l1_number, target.height, target.generation), (pin, height, 0));
                assert_eq!(target.l1_hash, l1.state().headers[&pin].hash());
                let state = app.store.load_at(height).unwrap().unwrap();
                assert_eq!(target.hash, state.parent.hash);
                assert_eq!(target.comet_hash, (!miss).then_some(state.last_comet_hash));
            }
        }
        if self.seconds == self.until {
            self.records.push([self.seconds, self.reads, u64::from(evidence.is_some())]);
            fs::write(&self.file, serde_json::to_vec(&self.records).unwrap()).unwrap();
            // Inhibit automatic advancement during the next socket exchange.
            // Dropping the sender releases the driver for the next group.
            let (hold, wait) = mpsc::channel();
            tokio::task::spawn_blocking(move || {
                let _ = wait.recv_timeout(Duration::from_secs(35));
            });
            self.hold = Some(hold);
        }
        result
    }
}

// Inspect only the worker's own calls. A proposal may already have
// authenticated the same anchor without requesting the landing record.
fn check_witnesses(app: &Node, calls: &[L1Call], prior: u64, exit: bool) {
    let pin = app.l1().state().finalized;
    let mut witnesses = calls.iter().filter_map(|call| match call {
        L1Call::AccountWitness { address, slots, block } => {
            assert_eq!((*address, *block), (app.params.inbox, pin));
            Some(slots)
        }
        _ => None,
    });
    if pin != prior {
        let anchor = witnesses.next().expect("missing Inbox anchor proof");
        assert!(inbox::anchor_slots().iter().all(|s| anchor.contains(s)));
    }
    if !exit && pin == 68 {
        let record = witnesses.next().expect("missing landing record on retry");
        assert!(inbox::landing_record_slots(3).iter().all(|s| record.contains(s)));
        assert!(record.contains(&inbox::generation_slots(0)[0]));
    }
    assert!(witnesses.next().is_none());
}

// The last worker sample survives the fatal exit. Only after App::open
// has refused the persisted halt may the parent report evidence code 2.
pub(super) fn report(root: &Path, stdout: &str, durable: &AppState, blocked: bool) {
    let records: Vec<[u64; 3]> =
        serde_json::from_slice(&fs::read(root.join("worker.json")).unwrap()).unwrap();
    let mut records = records.into_iter();
    let mut logs = stdout.lines().filter_map(|line| line.strip_prefix("ETNA "));
    let mut rows: Vec<Vec<u64>> = serde_json::from_str(logs.next().unwrap()).unwrap();
    assert!(logs.next().is_none());
    assert_eq!(rows.last().unwrap()[1], 49);
    let mut current = [0, 0, 0];
    for row in &mut rows {
        assert_eq!(row.len(), 10);
        match row[1] {
            29 | 46..=48 | 50 => current = records.next().unwrap(),
            49 => {
                assert_eq!(row[2], durable.last_height + 39);
                assert_eq!(current[2], u64::from(blocked));
                if blocked {
                    current[2] = 2;
                }
            }
            _ => {}
        }
        row.extend(current);
    }
    assert!(records.next().is_none());
    println!("ETNA {}", json!(rows));
}

// Supply the release order independently of both the TLC export and the
// Python input grid. No expected status, vote or disk result enters Go.
#[tokio::test]
#[ignore = "requires the staged etna-comet test binary built by recovery_vote.py"]
async fn replay() {
    let mut native = Vec::new();
    for (mode, tail) in [
        (352, vec![]),
        (362, vec![27]),
        (372, vec![27, 28]),
        (382, vec![27, 28]),
        (392, vec![31]),
        (402, vec![31, 32]),
        (412, vec![31, 33]),
        (422, vec![31, 33, 32]),
        (432, vec![31, 33, 32, 27]),
        (442, vec![31, 32, 33, 27]),
        (452, vec![31, 32, 27]),
        (462, vec![31, 32, 27]),
        (472, vec![31, 33, 32, 27, 34]),
        (482, vec![31, 33, 32, 27, 34, 35]),
        (492, vec![31, 33, 32, 27, 34, 35, 36]),
        (502, vec![31, 33, 32, 27, 34, 35, 36, 37]),
        (512, vec![31, 32, 27, 34, 35, 36, 33, 37]),
        (522, vec![31, 32, 27, 34, 35, 36, 37, 33]),
        (532, vec![31, 32, 27, 34, 35, 36, 37]),
        (542, vec![31, 32, 27, 33, 34, 35, 36, 37]),
        (552, vec![31, 32, 27, 34, 33, 35, 36, 37]),
        (562, vec![31, 32, 27, 34, 35, 33, 36, 37]),
    ] {
        let mut case = vec![mode, 1, 9, 3, 12];
        match mode {
            382 => {}
            352..=402 | 462 => case.push(24),
            _ => case.push(23),
        }
        case.extend([18, 14]);
        if matches!(mode, 352 | 412) {
            let mut fast = case.clone();
            fast.extend(&tail);
            fast.extend([29, 30, 49]);
            native.push(fast);
        }
        if case.contains(&23) {
            let mut missing = case.clone();
            missing.push(50);
            missing.extend(&tail);
            if matches!(mode, 452 | 532) {
                missing.push(48);
            } else {
                missing.extend([29, 30]);
            }
            missing.push(49);
            native.push(missing);
        }
        case.push(46);
        if let Some(i) = tail.iter().position(|&step| step == 33) {
            case.extend(&tail[..=i]);
            case.push(47);
            case.extend(&tail[i + 1..]);
        } else {
            case.push(47);
            case.extend(tail);
        }
        if matches!(mode, 382 | 452 | 532) {
            case.push(48);
        } else {
            case.extend([29, 30]);
        }
        case.push(49);
        native.push(case);
    }
    run_cases(schedules(native)).await;
}
