//! Reads landing payloads back; only tests need this.

use std::io::Read;

use abci::ExecutionBlock;
use alloy_eips::eip4844::Blob;
use protocol::shasta::BlobCoder;

/// The execution blocks a V6 payload `0x06 || zlib(rlp([ExecutionBlock, ...]))` publishes.
pub fn published(payload: &[u8]) -> Vec<ExecutionBlock> {
    assert_eq!(payload[0], 6);
    let mut list = Vec::new();
    flate2::read::ZlibDecoder::new(&payload[1..]).read_to_end(&mut list).unwrap();
    alloy_rlp::decode_exact(&list).unwrap()
}

/// The payload `blobs` hold, in transaction order.
pub fn payload_in(blobs: &[Blob]) -> Vec<u8> {
    blobs.iter().flat_map(|blob| BlobCoder::decode_blob(blob).unwrap()).collect()
}
