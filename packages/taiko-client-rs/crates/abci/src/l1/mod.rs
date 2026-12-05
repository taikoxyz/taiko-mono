//! L1 layer: raw headers, Inbox layout, proof verification and witness decoding (no I/O), plus
//! the node's own L1 view ([`source`]) and calldata event reads ([`forced_tx`]).

/// Exact-block calldata forced inclusion event acquisition.
pub mod forced_tx;
/// The raw L1 header witnesses carry, read by position.
pub mod header;
/// Storage slots of the Inbox, and the L2 staking contract's layout.
pub mod layout;
/// EIP-1186 account and storage proof verification.
pub mod mpt;
/// The [`L1Source`] trait over the operator's own L1 node and its JSON-RPC implementation.
pub mod source;
/// Anchor and genesis Inbox witness verification into facts.
pub mod witness;

pub use header::{L1HeaderError, RawL1Header};
pub use mpt::{MptError, VerifiedStorage, verify_account_witness};
pub use source::{
    L1Error, L1Source, OwnFinality, ReadBounded, RpcL1Source, header_at, own_finality,
    own_finality_at,
};
pub use witness::{WitnessError, verify_anchor_witness, verify_genesis_inbox};
