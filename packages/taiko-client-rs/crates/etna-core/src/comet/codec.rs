//! Canonical block and commit protobuf decoding.
use super::native::{Block, Commit, RawBlock, RawCommit};
use alloc::string::{String, ToString};
use prost::Message;

/// A block or commit decoding failure.
#[derive(Debug, thiserror::Error)]
pub enum CodecError {
    /// Not a block protobuf.
    #[error("invalid original CometBFT block protobuf: {0}")]
    MalformedBlock(String),
    /// Not the canonical encoding.
    #[error("noncanonical original block protobuf")]
    NoncanonicalBlock,
    /// Structurally invalid block.
    #[error("invalid original CometBFT block: {0}")]
    InvalidBlock(String),
    /// The decoded block differs from the one supplied.
    #[error("original block differs from domain projection")]
    ProjectionMismatch,
    /// Not a commit protobuf.
    #[error("invalid restored CometBFT commit protobuf: {0}")]
    MalformedCommit(String),
    /// Not the canonical encoding.
    #[error("noncanonical restored commit protobuf")]
    NoncanonicalCommit,
    /// Structurally invalid commit.
    #[error("invalid restored CometBFT commit: {0}")]
    InvalidCommit(String),
}

/// Decodes canonical block bytes into the raw block and its view. Callers must bound the size.
pub fn decode_canonical_block(bytes: &[u8]) -> Result<(RawBlock, Block), CodecError> {
    let raw = RawBlock::decode(bytes).map_err(|e| CodecError::MalformedBlock(e.to_string()))?;
    if raw.encode_to_vec() != bytes {
        return Err(CodecError::NoncanonicalBlock);
    }
    let block = Block::try_from(raw.clone()).map_err(CodecError::InvalidBlock)?;
    Ok((raw, block))
}

/// Decodes canonical commit bytes; re-encoding rejects unknown fields.
pub fn decode_canonical_commit(bytes: &[u8]) -> Result<Commit, CodecError> {
    let raw = RawCommit::decode(bytes).map_err(|e| CodecError::MalformedCommit(e.to_string()))?;
    if raw.encode_to_vec() != bytes {
        return Err(CodecError::NoncanonicalCommit);
    }
    raw.try_into().map_err(CodecError::InvalidCommit)
}

/// Decodes canonical block bytes and requires them to match `projection`.
pub fn checked_block_proto(bytes: &[u8], projection: &Block) -> Result<RawBlock, CodecError> {
    let (raw, block) = decode_canonical_block(bytes)?;
    if block != *projection {
        return Err(CodecError::ProjectionMismatch);
    }
    Ok(raw)
}
