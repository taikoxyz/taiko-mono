//! Taiko Shasta driver implementation.
//!
//! This crate provides the driver component responsible for:
//! - Syncing with L1 beacon chain for checkpoint sync
//! - Processing L1 inbox events to derive L2 blocks
//! - Handling preconfirmation payloads for block production

pub(crate) mod anchor_tx;
pub mod config;
/// L1-to-L2 derivation pipelines and manifest handling.
pub mod derivation;
pub mod driver;
pub mod error;
pub mod metrics;
pub mod preconf_ingress_sync;
pub mod production;
pub mod sync;
#[cfg(test)]
pub(crate) mod test_support;

pub use config::DriverConfig;
pub use driver::Driver;
pub use error::DriverError;
pub use production::{PreconfPayload, PreconfSubmissionOutcome};
pub use sync::{ConfirmedSyncSnapshot, SyncPipeline, SyncStage, event::EventSyncer};
