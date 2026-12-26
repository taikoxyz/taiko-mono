//! Prometheus metrics of the ABCI app, in the process-wide default registry.
//!
//! A collector that cannot register is logged and keeps counting unexported: metrics never stop
//! the node.

use alloy_primitives::U256;
use once_cell::sync::Lazy;
use prometheus::{
    Gauge, Histogram, HistogramOpts, IntCounter, IntCounterVec, IntGauge, IntGaugeVec, Opts,
};

use crate::{
    committee::SignerSource,
    store::{FallbackReason, Signers},
};

/// Histogram buckets for handler latencies, in seconds.
pub const DURATION_SECONDS_BUCKETS: &[f64] =
    &[0.005, 0.01, 0.025, 0.05, 0.1, 0.25, 0.5, 1.0, 2.5, 5.0, 10.0, 30.0];

/// Registers the ABCI app's Prometheus collectors.
#[derive(Clone, Copy, Debug)]
pub struct AbciMetrics;

impl AbciMetrics {
    /// Registers every collector with the default registry (idempotent).
    pub fn init() {
        Lazy::force(&METRICS);
    }
}

/// Sets `gauge` to `value`, saturating at `i64::MAX`.
pub(crate) fn set_u64(gauge: &IntGauge, value: u64) {
    gauge.set(i64::try_from(value).unwrap_or(i64::MAX));
}

/// Publishes the signing-set metrics of `signers`; an unknown set keeps its last values.
pub(crate) fn publish_signers(signers: &Signers) {
    let next = signers.next.as_ref().map(|status| ("next", status));
    for (set, status) in next.into_iter().chain([("after", &signers.after)]) {
        let source = match status.source {
            SignerSource::Candidate => 0,
            SignerSource::Fallback => 1,
        };
        METRICS.signing_source.with_label_values(&[set]).set(source);
        for reason in FallbackReason::ALL {
            let raised = i64::from(status.fallback_reason == Some(reason));
            METRICS.fallback_reason.with_label_values(&[set, reason.label()]).set(raised);
        }
    }
    let float = |value: Option<U256>| value.map_or(0.0, f64::from);
    METRICS.candidate_total_stake.set(float(signers.after.total_stake));
    METRICS.min_total_stake.set(float(signers.after.min_total_stake));
}

/// The ABCI app's collectors.
pub(crate) struct Metrics {
    /// `abci_proposals_built_total`: `PrepareProposal` answers carrying a block.
    pub(crate) proposals_built: IntCounter,
    /// `abci_proposals_placeholder_total`: empty proposals made when the node cannot build a
    /// valid block.
    pub(crate) proposals_placeholder: IntCounter,
    /// `abci_process_accepted_total`: `ProcessProposal` answers `ACCEPT`.
    pub(crate) process_accepted: IntCounter,
    /// `abci_process_rejected_total{reason}`: `ProcessProposal` answers `REJECT`.
    pub(crate) process_rejected: IntCounterVec,
    /// `abci_process_seconds`: `ProcessProposal` latency.
    pub(crate) process_seconds: Histogram,
    /// `abci_finalize_seconds`: `FinalizeBlock` latency (EL retries included).
    pub(crate) finalize_seconds: Histogram,
    /// `abci_head`: the last committed height (L2 block number).
    pub(crate) head: IntGauge,
    /// `abci_generation`: the recovery generation of the running chain.
    pub(crate) generation: IntGauge,
    /// `abci_unsettled_depth`: committed head minus the anchored `lastCheckpoint.height`.
    pub(crate) unsettled_depth: IntGauge,
    /// `abci_anchor_age_seconds`: the head's timestamp minus its anchor's.
    pub(crate) anchor_age_seconds: IntGauge,
    /// `abci_max_anchor_age_seconds`: the generation's `maxAnchorAge`.
    pub(crate) max_anchor_age_seconds: IntGauge,
    /// `abci_signing_source{set}`: 0 = candidate, 1 = fallback keys, for head+1 (`next`) and
    /// head+2 (`after`).
    pub(crate) signing_source: IntGaugeVec,
    /// `abci_fallback_reason{set,reason}`: 1 for the reason the fallback keys sign `set`.
    pub(crate) fallback_reason: IntGaugeVec,
    /// `abci_candidate_total_stake`: the snapshot stake that decided head+2's set, in base units;
    /// 0 when no snapshot was read. A float gauge, as a uint256 does not fit an integer one.
    pub(crate) candidate_total_stake: Gauge,
    /// `abci_min_total_stake`: the head anchor's `minTotalStake`; 0 at a generation's start.
    pub(crate) min_total_stake: Gauge,
    /// `abci_l1_finality_lag`: own L1 finalized number minus the committed anchor's. Up to 32 is
    /// normal: L1 finalizes 32 blocks at a time, and the anchor catches up at the next multiple of
    /// 64 after `--anchor.hold`.
    pub(crate) l1_finality_lag: IntGauge,
    /// `abci_checkpoint_trust_phase`: acquiring=0, catching_up=1, ready=2.
    pub(crate) checkpoint_trust_phase: IntGauge,
    /// `abci_checkpoint_target_l1`: finalized proof snapshot number, or zero before acquisition.
    pub(crate) checkpoint_target_l1: IntGauge,
    /// `abci_checkpoint_target_l2`: pinned L2 checkpoint height, or zero before acquisition.
    pub(crate) checkpoint_target_l2: IntGauge,
    /// `abci_checkpoint_distance`: target height minus committed height, saturating at zero.
    pub(crate) checkpoint_distance: IntGauge,
    /// `abci_halted`: 1 during a liveness pause or after a safety halt, 0 otherwise.
    pub(crate) halted: IntGauge,
}

/// The collectors, registered on first use.
pub(crate) static METRICS: Lazy<Metrics> = Lazy::new(|| Metrics {
    proposals_built: counter(
        "abci_proposals_built_total",
        "PrepareProposal answers carrying a block",
    ),
    proposals_placeholder: counter(
        "abci_proposals_placeholder_total",
        "PrepareProposal answers with a placeholder proposal (no transactions)",
    ),
    process_accepted: counter("abci_process_accepted_total", "ProcessProposal ACCEPT answers"),
    process_rejected: register(
        IntCounterVec::new(
            Opts::new("abci_process_rejected_total", "ProcessProposal REJECT answers by reason"),
            &["reason"],
        )
        .expect("valid counter vector options"),
    ),
    process_seconds: histogram("abci_process_seconds", "ProcessProposal latency in seconds"),
    finalize_seconds: histogram("abci_finalize_seconds", "FinalizeBlock latency in seconds"),
    head: gauge("abci_head", "Last committed height"),
    generation: gauge("abci_generation", "Recovery generation of the running chain"),
    unsettled_depth: gauge(
        "abci_unsettled_depth",
        "Committed head minus the anchored lastCheckpoint height, in L2 blocks",
    ),
    anchor_age_seconds: gauge(
        "abci_anchor_age_seconds",
        "Committed head's timestamp minus its L1 anchor's, in seconds",
    ),
    max_anchor_age_seconds: gauge(
        "abci_max_anchor_age_seconds",
        "Age in seconds above which a block's L1 anchor makes the block invalid",
    ),
    signing_source: register(
        IntGaugeVec::new(
            Opts::new(
                "abci_signing_source",
                "Source of the set signing head+1 (set=next) and head+2 (set=after): \
                 candidate=0 fallback=1",
            ),
            &["set"],
        )
        .expect("valid gauge vector options"),
    ),
    fallback_reason: register(
        IntGaugeVec::new(
            Opts::new(
                "abci_fallback_reason",
                "1 for the reason the fallback keys sign the set (next or after), 0 otherwise",
            ),
            &["set", "reason"],
        )
        .expect("valid gauge vector options"),
    ),
    candidate_total_stake: register(
        Gauge::new(
            "abci_candidate_total_stake",
            "Stored total stake of the candidate snapshot that decided the set signing head+2, \
             in base units",
        )
        .expect("valid gauge options"),
    ),
    min_total_stake: register(
        Gauge::new(
            "abci_min_total_stake",
            "minTotalStake the head's anchor proves, which the candidate total stake must reach",
        )
        .expect("valid gauge options"),
    ),
    l1_finality_lag: gauge(
        "abci_l1_finality_lag",
        "Own L1 finalized block minus the committed anchor block, in L1 blocks",
    ),
    checkpoint_trust_phase: gauge(
        "abci_checkpoint_trust_phase",
        "Acquiring=0 catching_up=1 ready=2 halted=3",
    ),
    checkpoint_target_l1: gauge("abci_checkpoint_target_l1", "Finalized L1 checkpoint proof block"),
    checkpoint_target_l2: gauge("abci_checkpoint_target_l2", "Pinned L2 checkpoint height"),
    checkpoint_distance: gauge(
        "abci_checkpoint_distance",
        "Pinned checkpoint height minus committed height",
    ),
    halted: gauge(
        "abci_halted",
        "1 during a liveness pause (last proposal refused) or after a safety halt, 0 otherwise",
    ),
});

/// A registered integer counter.
fn counter(name: &str, help: &str) -> IntCounter {
    register(IntCounter::new(name, help).expect("valid counter options"))
}

/// A registered integer gauge.
fn gauge(name: &str, help: &str) -> IntGauge {
    register(IntGauge::new(name, help).expect("valid gauge options"))
}

/// A registered latency histogram over [`DURATION_SECONDS_BUCKETS`].
fn histogram(name: &str, help: &str) -> Histogram {
    let opts = HistogramOpts::new(name, help).buckets(DURATION_SECONDS_BUCKETS.to_vec());
    register(Histogram::with_opts(opts).expect("valid histogram options"))
}

/// Registers `collector` with the default registry; a failure is only logged.
fn register<C: prometheus::core::Collector + Clone + 'static>(collector: C) -> C {
    if let Err(error) = prometheus::register(Box::new(collector.clone())) {
        tracing::warn!(%error, "could not register an abci Prometheus collector");
    }
    collector
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn init_registers_every_series() {
        AbciMetrics::init();
        METRICS.process_rejected.with_label_values(&["envelope"]).inc();
        METRICS.signing_source.with_label_values(&["next"]).set(1);
        METRICS.fallback_reason.with_label_values(&["next", "stale_snapshot"]).set(1);
        let names: Vec<String> =
            prometheus::gather().iter().map(|family| family.get_name().to_string()).collect();
        for name in [
            "abci_proposals_built_total",
            "abci_proposals_placeholder_total",
            "abci_process_accepted_total",
            "abci_process_rejected_total",
            "abci_process_seconds",
            "abci_finalize_seconds",
            "abci_head",
            "abci_generation",
            "abci_unsettled_depth",
            "abci_anchor_age_seconds",
            "abci_max_anchor_age_seconds",
            "abci_signing_source",
            "abci_fallback_reason",
            "abci_candidate_total_stake",
            "abci_min_total_stake",
            "abci_l1_finality_lag",
            "abci_halted",
        ] {
            assert!(names.iter().any(|n| n == name), "{name} missing from {names:?}");
        }
    }

    #[test]
    fn set_u64_saturates() {
        let gauge = IntGauge::new("abci_set_u64_test", "test").unwrap();
        set_u64(&gauge, 7);
        assert_eq!(gauge.get(), 7);
        set_u64(&gauge, u64::MAX);
        assert_eq!(gauge.get(), i64::MAX);
    }
}
