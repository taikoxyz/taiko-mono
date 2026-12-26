//! Taiko protocol constants and types.

pub mod codec;
pub mod metrics;
pub mod shasta;
/// Deterministic fixed-k secp256k1 signer. Depends only on `alloy-primitives`/`k256`, so it is
/// available without the `net` feature for zkVM guests (e.g. raiko2) that must regenerate the
/// canonical golden-touch anchor signature.
pub mod signer;
/// Provider/event-scanner subscription source abstraction.
#[cfg(feature = "net")]
pub mod subscription_source;

pub use signer::{FixedKSigner, FixedKSignerError};
