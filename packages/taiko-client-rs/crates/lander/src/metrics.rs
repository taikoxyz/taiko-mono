//! The lander's Prometheus metrics. No label holds hashes, credentials or RPC error text.

use std::sync::LazyLock;

use base_tx_manager::{SendOutcome, TxMetrics};
use prometheus::{Counter, IntCounter, IntCounterVec, IntGauge, Opts};

use crate::{LanderError, tx::LandingReceipt};

/// Idempotent access to the process-wide default-registry collectors.
#[derive(Clone, Copy, Debug)]
pub struct LanderMetrics;

impl LanderMetrics {
    /// Register every collector and mark whether the dummy proof provider is in use.
    pub fn init(dummy_provider: bool) {
        METRICS.dummy_provider.set(i64::from(dummy_provider));
    }

    /// Observe the coherent on-chain checkpoint and latest collected decided height.
    pub fn progress(landed: u64, decided: u64) {
        set_u64(&METRICS.landed_height, landed);
        set_u64(&METRICS.decided_height, decided);
        set_u64(&METRICS.unsettled_depth, decided.saturating_sub(landed));
    }

    /// Observe complete encoded blocks and ordered blobs of the current prepared job.
    pub fn batch(blocks: usize, blobs: usize, payload_bytes: usize) {
        set_u64(&METRICS.batch_blocks, u64::try_from(blocks).unwrap_or(u64::MAX));
        set_u64(&METRICS.batch_blobs, u64::try_from(blobs).unwrap_or(u64::MAX));
        set_u64(&METRICS.payload_bytes, u64::try_from(payload_bytes).unwrap_or(u64::MAX));
    }

    /// Count a confirmed landing by its outcome, and what it paid on L1.
    pub fn landing(receipt: &LandingReceipt) {
        let outcome = if receipt.success { "settled" } else { "reverted" };
        METRICS.landings.with_label_values(&[outcome]).inc();
        METRICS.l1_fees_eth.inc_by(receipt.fee as f64 / 1e18);
    }

    /// Count a retry using only the shared finite operational classification.
    pub fn retry(error: &LanderError) {
        let reason = match error {
            LanderError::Temporary(_) => "rpc_or_finality",
            LanderError::Proof(_) => "proof",
            LanderError::InsufficientFunds => "insufficient_funds",
            LanderError::Transaction(_) => "transaction",
            LanderError::Unavailable(_) => "history_unavailable",
            LanderError::Stale(_) => "competing_checkpoint_or_reference",
            _ => return,
        };
        METRICS.retries.with_label_values(&[reason]).inc();
    }
}

impl TxMetrics for LanderMetrics {
    fn record_tx_max_fee(&self, _: f64) {}

    fn record_gas_bump(&self) {
        METRICS.tx_gas_bumps.inc();
    }

    fn record_send_latency(&self, _: u64, _: SendOutcome) {}

    fn record_inclusion_latency(&self, _: u64) {}

    fn record_current_nonce(&self, _: u64) {}

    fn record_publish_error(&self) {
        METRICS.tx_publish_errors.inc();
    }

    fn record_basefee(&self, _: f64) {}

    fn record_tipcap(&self, _: f64) {}

    fn record_blob_fee_cap(&self, _: f64) {}

    fn record_blob_tx_landed(&self, _: f64, _: u64) {}

    fn record_rpc_error(&self) {}

    fn record_tx_confirmed(&self) {}

    fn record_tx_failed(&self) {}
}

/// The runner's collectors; all gauges saturate rather than wrap at the signed metric limit.
struct Metrics {
    /// Explicit dummy-proof-provider indicator.
    dummy_provider: IntGauge,
    /// Latest coherent Inbox checkpoint height.
    landed_height: IntGauge,
    /// Latest collected CometBFT decided height.
    decided_height: IntGauge,
    /// Decided height minus landed height.
    unsettled_depth: IntGauge,
    /// Complete blocks in the current prepared batch.
    batch_blocks: IntGauge,
    /// Blobs in the current prepared batch.
    batch_blobs: IntGauge,
    /// Encoded V6 payload size before blob field-element coding.
    payload_bytes: IntGauge,
    /// Confirmed landings by outcome.
    landings: IntCounterVec,
    /// ETH that confirmed landings paid on L1.
    l1_fees_eth: Counter,
    /// Timed replacements with higher fees.
    tx_gas_bumps: IntCounter,
    /// Publishes that got no answer or an RPC error.
    tx_publish_errors: IntCounter,
    /// Retry attempts by finite operational class.
    retries: IntCounterVec,
}

/// Initialized once per process, independently of whether the HTTP exporter is enabled.
static METRICS: LazyLock<Metrics> = LazyLock::new(|| {
    let retries = register(
        IntCounterVec::new(
            Opts::new("lander_retries_total", "Retry attempts by operational class"),
            &["reason"],
        )
        .expect("valid retry metric"),
    );
    for reason in [
        "rpc_or_finality",
        "proof",
        "insufficient_funds",
        "transaction",
        "history_unavailable",
        "competing_checkpoint_or_reference",
    ] {
        let _ = retries.with_label_values(&[reason]);
    }
    let landings = register(
        IntCounterVec::new(
            Opts::new("lander_landings_total", "Confirmed landings by outcome"),
            &["outcome"],
        )
        .expect("valid landing metric"),
    );
    for outcome in ["settled", "reverted"] {
        let _ = landings.with_label_values(&[outcome]);
    }
    Metrics {
        dummy_provider: gauge(
            "lander_dummy_provider",
            "1 when using the dummy 0x00 proof provider, 0 with Raiko2",
        ),
        landed_height: gauge("lander_landed_height", "Latest coherent Inbox checkpoint height"),
        decided_height: gauge("lander_decided_height", "Latest CometBFT decided height"),
        unsettled_depth: gauge("lander_unsettled_depth", "Decided minus landed L2 height"),
        batch_blocks: gauge("lander_batch_blocks", "Complete blocks in the prepared batch"),
        batch_blobs: gauge("lander_batch_blobs", "Blobs in the prepared batch"),
        payload_bytes: gauge("lander_payload_bytes", "Encoded batch bytes before blob coding"),
        landings,
        l1_fees_eth: register(
            Counter::new(
                "lander_l1_fees_eth_total",
                "ETH that confirmed landings paid on L1, reverted ones included",
            )
            .expect("valid fee metric"),
        ),
        tx_gas_bumps: counter(
            "lander_tx_gas_bumps_total",
            "Timed replacements of landing transactions with higher fees",
        ),
        tx_publish_errors: counter(
            "lander_tx_publish_errors_total",
            "Landing transactions whose publish got no answer or an RPC error",
        ),
        retries,
    }
});

/// Register an integer counter.
fn counter(name: &str, help: &str) -> IntCounter {
    register(IntCounter::new(name, help).expect("valid lander counter"))
}

/// Register an integer gauge with invariant static options.
fn gauge(name: &str, help: &str) -> IntGauge {
    register(IntGauge::new(name, help).expect("valid lander gauge"))
}

/// Register lazily; instrumentation failures cannot stop landing.
fn register<C: prometheus::core::Collector + Clone + 'static>(collector: C) -> C {
    if let Err(error) = prometheus::register(Box::new(collector.clone())) {
        tracing::warn!(%error, "could not register a lander Prometheus collector");
    }
    collector
}

/// Saturate a u64 observation at the largest signed Prometheus sample.
fn set_u64(gauge: &IntGauge, value: u64) {
    gauge.set(i64::try_from(value).unwrap_or(i64::MAX));
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::test_utils::exported_metrics;

    #[test]
    fn observations_saturate_without_wrapping() {
        let gauge =
            IntGauge::new("lander_local_saturation_test", "Unregistered test gauge").unwrap();
        set_u64(&gauge, 42);
        assert_eq!(gauge.get(), 42);
        set_u64(&gauge, u64::MAX);
        assert_eq!(gauge.get(), i64::MAX);
    }

    #[test]
    fn a_failure_counts_under_its_own_reason() {
        LanderMetrics::init(true);
        for (reason, error) in [
            ("proof", LanderError::Proof("late".into())),
            ("insufficient_funds", LanderError::InsufficientFunds),
            ("transaction", LanderError::Transaction("not confirmed".into())),
        ] {
            assert!(error.is_retryable(), "{error}");
            let sample = format!("lander_retries_total{{reason=\"{reason}\"}}");
            assert!(exported_metrics().contains(&format!("{sample} 0\n")));
            LanderMetrics::retry(&error);
            assert!(exported_metrics().contains(&format!("{sample} 1\n")));
        }
    }

    #[test]
    fn the_transaction_manager_counts_bumps_and_publish_errors() {
        LanderMetrics.record_gas_bump();
        LanderMetrics.record_gas_bump();
        LanderMetrics.record_publish_error();
        let exported = exported_metrics();
        assert!(exported.contains("lander_tx_gas_bumps_total 2\n"));
        assert!(exported.contains("lander_tx_publish_errors_total 1\n"));
    }

    #[test]
    fn exports_progress_and_batches_without_unbounded_labels() {
        LanderMetrics::init(true);
        LanderMetrics::progress(10, 14);
        LanderMetrics::batch(4, 2, 160_000);
        LanderMetrics::retry(&LanderError::Temporary("arbitrary source error".into()));
        let names: Vec<_> =
            prometheus::gather().iter().map(|family| family.get_name().to_string()).collect();
        for name in [
            "lander_dummy_provider",
            "lander_landed_height",
            "lander_decided_height",
            "lander_unsettled_depth",
            "lander_batch_blocks",
            "lander_batch_blobs",
            "lander_payload_bytes",
            "lander_retries_total",
        ] {
            assert!(names.iter().any(|n| n == name), "missing {name}");
        }
    }
}
