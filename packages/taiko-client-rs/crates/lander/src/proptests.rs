//! Property tests of the landing payload codec, which reads blobs anyone can post. Case counts
//! keep each property to a few seconds in a debug build.

/// The V6 payload codec.
mod payload_codec;
/// Generators shared with `batch`'s prefix selection property.
pub(crate) mod strategies;
