//! Exact stock evidence age semantics and constant predecessor-header framing.
use super::*;

/// Stock evidence expiry at committed state s: both evidence age limits (blocks and duration)
/// strictly exceeded, to the nanosecond. Future evidence never expires.
pub fn evidence_expired(
    post_height: u64,
    post_time: tendermint::Time,
    evidence_height: u64,
    evidence_time: tendermint::Time,
) -> bool {
    use abci::genesis::{EVIDENCE_MAX_AGE_DURATION, EVIDENCE_MAX_AGE_NUM_BLOCKS};
    post_height.checked_sub(evidence_height).is_some_and(|age| age > EVIDENCE_MAX_AGE_NUM_BLOCKS) &&
        post_time.duration_since(evidence_time).is_ok_and(|age| age > EVIDENCE_MAX_AGE_DURATION)
}

/// Prove the window (w, s] holds every height within either evidence age limit at s and the
/// latest anchor-witness block. It stops at the start or at an expired w (linked by w + 1's
/// LastBlockID); times increase, so lower heights expired too. A longer window is accepted; the
/// caller checks w >= o.
pub(super) fn verify_complete_window(
    w: u64,
    heights: &[(u64, tendermint::Time)],
    boundary: Option<&tendermint::block::Header>,
    context: WindowContext,
) -> Result<(), ImportError> {
    let WindowContext { start, terminal, latest_anchor } = context;
    let (_, time) = heights.last().ok_or_else(|| unavailable("empty evidence window"))?;
    if w > start {
        let header = boundary.ok_or_else(|| unavailable("missing evidence boundary header"))?;
        if !evidence_expired(terminal, *time, w, header.time) {
            return Err(unavailable("window omits still-admissible evidence height w"));
        }
    }
    let mut first = heights
        .iter()
        .find(|(h, t)| !evidence_expired(terminal, *time, *h, *t))
        .map(|(h, _)| *h)
        .ok_or_else(|| candidate("terminal evidence context absent"))?;
    first = first.min(latest_anchor);
    if first <= w {
        return Err(unavailable("window omits required evidence-age or anchor height"));
    }
    Ok(())
}

/// Independently authenticated generation facts required to prove the window complete.
pub(super) struct WindowContext {
    /// Fixed generation start, never a selected checkpoint.
    pub start: u64,
    /// Selected landed height whose post-state evaluates s+1 evidence.
    pub terminal: u64,
    /// Latest retained block containing an anchor witness.
    pub latest_anchor: u64,
}
