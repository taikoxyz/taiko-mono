//! L1 layer: raw headers, Inbox layout, proof verification and witness decoding (no I/O), plus
//! the node's own L1 view ([`source`]).

pub mod header;
pub mod layout;
pub mod mpt;
pub mod source;
pub mod witness;

pub use header::{L1HeaderError, RawL1Header};
pub use mpt::{MptError, VerifiedStorage, verify_account_witness};
pub use source::{
    L1Error, L1Source, OwnFinality, ReadBounded, RpcL1Source, header_at, own_finality,
};
pub use witness::{WitnessError, verify_anchor_witness};
