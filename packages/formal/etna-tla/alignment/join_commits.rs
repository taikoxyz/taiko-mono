//! Observe the pinned ABCI application's durable commits in emission order.

use alloy_primitives::B256;
use anyhow::{Context, Result, ensure};

const COMMITTED: &str = "abci::app::finalize: block committed height=";

/// Require the first commit past the checkpoint, even for an empty prefix.
/// Later progress is outside the interval, so the last log line may be in flight.
pub fn through(log: &str, first: u64, checkpoint: u64) -> Result<Vec<(u64, B256)>> {
    commits(log, first, checkpoint, true)
}

/// The stopped process must have committed exactly this interval, possibly empty on restart.
pub fn terminal(log: &str, first: u64, checkpoint: u64) -> Result<Vec<(u64, B256)>> {
    commits(log, first, checkpoint, false)
}

fn commits(log: &str, first: u64, checkpoint: u64, successor: bool) -> Result<Vec<(u64, B256)>> {
    let mut next = first;
    let mut records = vec![];
    for line in log.lines() {
        let Some((_, fields)) = line.split_once(COMMITTED) else { continue };
        let (height, hash) = fields.split_once(" hash=").context("missing commit hash")?;
        let h: u64 = height.parse()?;
        let id: B256 = hash.parse()?;
        ensure!(h == next, "expected commit {next}, observed {h}");
        if h > checkpoint {
            ensure!(successor, "unexpected commit {h} after held checkpoint {checkpoint}");
            return Ok(records);
        }
        records.push((h, id));
        next = h.checked_add(1).context("height overflow")?;
    }
    if !successor && next.checked_sub(1) == Some(checkpoint) {
        return Ok(records);
    }
    anyhow::bail!("missing commit {next} before or immediately after checkpoint {checkpoint}")
}

#[test]
fn requires_exact_terminal_commits() {
    let hash = B256::repeat_byte(7);
    let record = |h| format!("INFO {COMMITTED}{h} hash={hash}\n");
    let prefix = format!("{}{}stopped\n", record(9), record(10));
    assert_eq!(terminal(&prefix, 9, 10).unwrap(), [(9, hash), (10, hash)]);
    assert!(terminal("restarted\nstopped\n", 11, 10).unwrap().is_empty());
    assert!(terminal(&record(11), 11, 10).is_err());
    for invalid in [
        record(9),
        record(10),
        format!("{prefix}{}", record(11)),
        format!("{prefix}{}", record(10)),
        prefix.replace(&hash.to_string(), "bad"),
        prefix.replace("10 hash=", "9 hash="),
    ] {
        assert!(terminal(&invalid, 9, 10).is_err());
    }
}

#[test]
fn requires_commit_order_hashes_and_the_successor() {
    let hash = B256::repeat_byte(7);
    let record = |h| format!("INFO {COMMITTED}{h} hash={hash}\n");
    let log = |heights: &[u64]| heights.iter().copied().map(record).collect::<String>();
    let prefix = format!("starting\n{}{}other log\n{}", record(9), record(10), record(11));
    assert_eq!(through(&prefix, 9, 10).unwrap(), [(9, hash), (10, hash)]);
    assert!(through(&record(1), 1, 0).unwrap().is_empty());
    for heights in [&[][..], &[8, 9, 10, 11], &[9, 11], &[10, 9, 11], &[9, 9, 10, 11], &[9, 10]] {
        assert!(through(&log(heights), 9, 10).is_err());
    }
    let missing = prefix.replace(&format!(" hash={hash}"), "");
    assert!(through(&missing, 9, 10).is_err());
    assert!(through(&prefix.replace(&hash.to_string(), "zz"), 9, 10).is_err());
    assert!(through(&prefix.replace("10 hash=", "x hash="), 9, 10).is_err());
}
